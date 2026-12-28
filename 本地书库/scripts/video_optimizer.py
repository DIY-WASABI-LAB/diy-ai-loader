"""视频无损存储、显示分辨率自适应与版权授权检查。

本模块只做三件事：

1. 版权信息：登记状态/依据/许可，仅作标签与记录（内容级不拦截，按用户口径）。
2. 无损处理：默认流复制（stream copy）换容器；可选的 max-lossless 模式只把未压缩
   视频/PCM 音频无损重编码为 FFV1/FLAC（输出 MKV，明确不是流复制，浏览器通常不可直接播放），
   其余流复制；两者都校验解码内容一致。转码、放大、HLS 多档/高分辨率变体不属于这里的无损。
3. 播放侧分辨率提示：根据显示器物理分辨率判断是否需要客户端放大渲染（非 AI 超分）。
4. 内嵌文本字幕枚举与提取（FFmpeg，ffprobe 可选）。

所有 FFmpeg 调用都是独立进程，不把上游地址/密钥拼进 shell；未安装 FFmpeg 时只报告不可用，
不会冒充完成优化。FFmpeg 由部署方自行提供（许可与分发责任由提供方承担）。
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import time
from datetime import date
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple
from urllib.parse import urljoin


def _no_window_kwargs() -> Dict[str, Any]:
    """Windows：子进程不弹出控制台黑框（CREATE_NO_WINDOW + STARTF_USESHOWWINDOW/SW_HIDE）。"""
    if os.name != "nt":
        return {}
    kw: Dict[str, Any] = {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0)}
    si = subprocess.STARTUPINFO()
    si.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    si.wShowWindow = 0  # SW_HIDE
    kw["startupinfo"] = si
    return kw


# ---------------------------------------------------------------------------
# 版权授权门
# ---------------------------------------------------------------------------

RIGHTS_STATUSES = {
    "unknown": "未确认",
    "authorized": "已获授权",
    "self-created": "自制内容",
    "user-owned": "自有版权",
    "public-domain": "公版",
    "cc": "CC 许可",
}
RIGHTS_USES = ("play", "store", "optimize", "download")
RIGHTS_USE_LABELS = {
    "play": "播放",
    "store": "存储到本地",
    "optimize": "无损优化/转封装",
    "download": "下载导出",
}
_DERIVED_ALL_USES = frozenset(RIGHTS_USES)
_GATE_USES = frozenset(("store", "optimize", "download"))


def _now_ts() -> int:
    return int(time.time())


def _clip(value: Any, limit: int = 2000) -> str:
    text = str(value if value is not None else "").strip()
    return text[:limit]


def _allowed_uses(raw: Any) -> Optional[set]:
    if not isinstance(raw, (list, tuple, set)):
        return None
    out = set()
    for item in raw:
        use = str(item or "").strip().lower()
        if use in RIGHTS_USES:
            out.add(use)
    return out


def _parse_day(value: Any) -> Optional[date]:
    text = _clip(value, 40)
    if not text:
        return None
    for fmt in ("%Y-%m-%d", "%Y/%m/%d"):
        try:
            return date.fromisoformat(text.replace("/", "-") if fmt == "%Y/%m/%d" else text)
        except ValueError:
            continue
    return None


def _analyze_cc(license_name: str) -> Dict[str, Any]:
    """保守解析 CC 许可标识。无法识别时视为未提供有效许可。"""
    text = _clip(license_name, 200).lower()
    if not text:
        return {"valid": False, "nc": False, "nd": False, "sa": False, "cc0": False}
    if "cc0" in text or "零许可" in text or "公有领域" in text:
        return {"valid": True, "nc": False, "nd": False, "sa": False, "cc0": True}
    normalized = re.sub(r"[^a-z0-9]+", "-", text).strip("-")
    tokens = set(normalized.split("-"))
    has_cc = "cc" in tokens or "creativecommons" in normalized
    has_license_parts = any(part in {"by", "nc", "nd", "sa"} for part in tokens)
    if not (has_cc or has_license_parts) or "by" not in tokens:
        # 允许 "CC BY-NC-ND 4.0" 之外的 "BY-NC" 简写，但仍要求出现 BY 或 CC0。
        return {"valid": False, "nc": False, "nd": False, "sa": False, "cc0": False}
    return {
        "valid": True,
        "nc": "nc" in tokens or "非商业" in text,
        "nd": "nd" in tokens or "禁止演绎" in text or "不得改编" in text,
        "sa": "sa" in tokens or "相同方式共享" in text,
        "cc0": False,
    }


def _derive_uses(status: str, license_name: str, commercial: bool, valid_until: str) -> Tuple[set, List[str]]:
    restrictions: List[str] = []
    if status == "unknown":
        return set(), ["rights_unknown"]
    expires = _parse_day(valid_until)
    if expires is not None and expires < date.today():
        return set(), ["rights_expired"]
    if status in ("authorized", "self-created", "user-owned", "public-domain"):
        return set(_DERIVED_ALL_USES), restrictions
    if status == "cc":
        analysis = _analyze_cc(license_name)
        if not analysis["valid"]:
            return set(), ["cc_license_missing"]
        uses = set(_DERIVED_ALL_USES)
        if analysis["nc"] and commercial:
            uses -= {"store", "optimize", "download"}
            restrictions.append("cc_noncommercial")
        if analysis["nd"]:
            uses.discard("optimize")
            restrictions.append("cc_no_derivatives")
        return uses, restrictions
    return set(), ["rights_status_invalid"]


def normalize_rights(raw: Any, commercial: bool = True) -> Dict[str, Any]:
    """规范化授权记录；返回值可直接作为 API/索引字段使用。"""
    source = raw if isinstance(raw, dict) else {}
    status = _clip(source.get("status"), 40).lower()
    if status not in RIGHTS_STATUSES:
        status = "unknown"
    license_name = _clip(source.get("license"), 200)
    license_url = _clip(source.get("licenseUrl") or source.get("license_url"), 500)
    if license_url and not re.match(r"^https?://", license_url, re.I):
        license_url = ""
    holder = _clip(source.get("copyrightHolder") or source.get("holder"), 300)
    territory = _clip(source.get("territory"), 120)
    valid_until = _clip(source.get("validUntil") or source.get("valid_until"), 40)
    if valid_until and _parse_day(valid_until) is None:
        valid_until = ""
    basis = _clip(source.get("basis") or source.get("evidence"), 2000)
    notes = _clip(source.get("notes") or source.get("note"), 1000)
    confirmed_at = source.get("confirmedAt") or source.get("confirmed_at")
    try:
        confirmed_at = int(confirmed_at) if confirmed_at not in (None, "") else None
    except (TypeError, ValueError):
        confirmed_at = None

    derived, restrictions = _derive_uses(status, license_name, commercial, valid_until)
    declared = _allowed_uses(source.get("allowedUses"))
    final_uses = derived if declared is None else derived & declared
    # 播放不是后台授权表单控制项：只要当前授权状态有效，就保留播放能力；
    # 未确认/过期/无效状态仍从 derived 中移除。
    if "play" in derived:
        final_uses.add("play")
    return {
        "status": status,
        "statusLabel": RIGHTS_STATUSES.get(status, RIGHTS_STATUSES["unknown"]),
        "basis": basis,
        "license": license_name,
        "licenseUrl": license_url,
        "copyrightHolder": holder,
        "territory": territory,
        "validUntil": valid_until if _parse_day(valid_until) is not None else "",
        "notes": notes,
        "confirmedAt": confirmed_at,
        "commercialUse": bool(commercial),
        "derivedUses": [use for use in RIGHTS_USES if use in derived],
        "restrictions": restrictions,
        "allowedUses": [use for use in RIGHTS_USES if use in final_uses],
    }


def validate_rights_input(raw: Any, commercial: bool = True) -> Dict[str, Any]:
    """验证后台表单输入；不满足证据要求时抛出 ValueError（供 API 返回 400）。"""
    if not isinstance(raw, dict):
        raise ValueError("rights must be an object")
    out = normalize_rights(raw, commercial=commercial)
    status = out["status"]
    if status == "unknown":
        return out
    if not out["basis"]:
        raise ValueError("登记授权状态必须填写授权依据（授权书/购买凭证/自建说明/公版依据等）")
    if status == "cc":
        if not out["license"]:
            raise ValueError("CC 许可必须填写具体许可名称（例如 CC BY 4.0 / CC BY-NC-ND 4.0）")
        if not _analyze_cc(out["license"])["valid"]:
            raise ValueError("无法识别 CC 许可名称；请填写完整的 CC 许可标识，例如 CC BY 4.0")
    if out["validUntil"] and out["validUntil"] < date.today().isoformat():
        # 并不阻止登记历史记录，但此状态实际无可用授权；由 gate 返回过期原因。
        pass
    return out


def rights_gate(rights: Any, use: str, commercial: bool = True, *, personal_local: bool = False) -> Dict[str, Any]:
    """版权信息查询接口（内容级不拦截）。

    用户已明确：版权口径只针对架构，不对视频内容或用户个人操作做权利审查/拦截。
    因此这里只返回状态/标签/建议，``allowed`` 恒为 True（未知使用类型除外）；
    真正的架构级合规（不绕过 DRM、保留水印/元数据、FFmpeg/codec 许可）由其他层执行。
    """
    use = str(use or "").strip().lower()
    if use not in RIGHTS_USES:
        return {"allowed": False, "code": "RIGHTS_USE_INVALID", "message": "未知的版权使用类型"}
    normalized = normalize_rights(rights, commercial=commercial)
    allowed_uses = set(normalized["allowedUses"])
    if use in allowed_uses:
        return {"allowed": True, "code": "RIGHTS_ALLOWED", "message": "已登记版权信息", "rights": normalized}
    if personal_local and normalized["status"] == "unknown":
        return {
            "allowed": True,
            "code": "PERSONAL_LOCAL_USE",
            "message": "本地个人使用；版权信息仅作记录",
            "rights": normalized,
            "personalLocalUse": True,
        }
    return {
        "allowed": True,
        "code": "CONTENT_RIGHTS_INFO_ONLY",
        "message": "版权信息仅作记录，不影响下载、优化、归档或播放",
        "rights": normalized,
        "advisory": True,
    }


def rights_badge(rights: Any, commercial: bool = True) -> Dict[str, Any]:
    normalized = normalize_rights(rights, commercial=commercial)
    return {
        "status": normalized["status"],
        "label": "未登记（可选）" if normalized["status"] == "unknown" else normalized["statusLabel"],
        "allowedUses": normalized["allowedUses"],
        "restrictions": normalized["restrictions"],
        "license": normalized["license"],
        "expires": normalized["validUntil"],
    }


# ---------------------------------------------------------------------------
# 配置与 FFmpeg 发现
# ---------------------------------------------------------------------------

DEFAULT_CONFIG = {
    "ffmpegPath": "",
    "ffprobePath": "",
    "commercialUse": True,
    "personalUseLocal": True,
    "timeoutSeconds": 3600,
    "adaptivePlayback": True,
    "sharpenStrength": 0.35,
    "maxConcurrentJobs": 1,
}
TOOL_PROBE_TIMEOUT = 12
_TOOL_PROBE_CACHE: Dict[str, Any] = {}


def config_path(root: Path) -> Path:
    return Path(root) / "data" / "video-optimizer.json"


def load_config(root: Path) -> Dict[str, Any]:
    path = config_path(root)
    out = dict(DEFAULT_CONFIG)
    try:
        raw = json.loads(path.read_text(encoding="utf-8-sig")) if path.exists() else {}
    except (OSError, ValueError):
        raw = {}
    if isinstance(raw, dict):
        out.update({key: value for key, value in raw.items() if key in DEFAULT_CONFIG})
    out["commercialUse"] = bool(out.get("commercialUse", True))
    out["personalUseLocal"] = bool(out.get("personalUseLocal", True))
    out["adaptivePlayback"] = bool(out.get("adaptivePlayback", True))
    try:
        out["timeoutSeconds"] = max(30, min(86400, int(out.get("timeoutSeconds") or 3600)))
    except (TypeError, ValueError):
        out["timeoutSeconds"] = 3600
    try:
        out["sharpenStrength"] = max(0.0, min(1.0, float(out.get("sharpenStrength") or 0.35)))
    except (TypeError, ValueError):
        out["sharpenStrength"] = 0.35
    try:
        out["maxConcurrentJobs"] = max(1, min(4, int(out.get("maxConcurrentJobs") or 1)))
    except (TypeError, ValueError):
        out["maxConcurrentJobs"] = 1
    return out


def _resolve_tool_path(root: Path, configured: Any) -> Optional[str]:
    text = _clip(configured, 1000)
    if not text:
        return None
    path = Path(os.path.expandvars(os.path.expanduser(text)))
    if not path.is_absolute():
        path = Path(root) / path
    try:
        if path.is_file():
            return str(path.resolve())
    except OSError:
        return None
    return None


def _tool_works(path: str, expected: str) -> Tuple[bool, str]:
    """能力探测：真实启动 `-version`，不只判断文件存在。结果按路径+mtime 缓存。"""
    try:
        candidate = Path(path)
        stat = candidate.stat()
        key = str(candidate.resolve())
        cached = _TOOL_PROBE_CACHE.get(key)
        if cached and cached.get("mtime_ns") == stat.st_mtime_ns and cached.get("size") == stat.st_size:
            return bool(cached.get("ok")), str(cached.get("error") or "")
        proc = _run([str(candidate), "-version"], TOOL_PROBE_TIMEOUT)
        text = _decode(proc.stdout) + "\n" + _decode(proc.stderr)
        ok = proc.returncode == 0 and expected.lower() in text.lower()
        if ok:
            error = ""
        elif proc.returncode != 0:
            error = f"启动/探测失败（退出码 {proc.returncode}；Win7 常见为缺少 UCRT）"
        else:
            error = "版本输出不符合预期"
        _TOOL_PROBE_CACHE[key] = {"mtime_ns": stat.st_mtime_ns, "size": stat.st_size, "ok": ok, "error": error}
        return ok, error
    except subprocess.TimeoutExpired:
        return False, f"探测超时（>{TOOL_PROBE_TIMEOUT}s）"
    except Exception as exc:
        return False, f"{type(exc).__name__}: {str(exc)[:120]}"


def _first_working_tool(root: Path, candidates: List[Tuple[str, Any]], expected: str) -> Dict[str, Any]:
    errors: List[str] = []
    for source, configured in candidates:
        raw = _clip(configured, 1000)
        if not raw:
            continue
        path = _resolve_tool_path(root, raw)
        if not path:
            errors.append(f"{source}: 文件不存在或不可读")
            continue
        ok, error = _tool_works(path, expected)
        if ok:
            return {"path": path, "source": source, "error": "", "tried": errors}
        errors.append(f"{source}: {error}")
    return {"path": None, "source": "", "error": "；".join(errors)[:600], "tried": errors}


def discover_tools(root: Path, config: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    """工具优先级：DIYAI_FFMPEG > 兼容别名 VIDEO_OPTIMIZER_FFMPEG > data 配置 > 随包。

    不扫描 PATH，不依赖其他产品目录，也不 import imageio-ffmpeg；没有可启动的
    CLI 时 available=False，上层必须禁用 FFmpeg 相关能力。
    """
    cfg = config or load_config(root)
    env_ffmpeg_primary = os.environ.get("DIYAI_FFMPEG", "")
    env_ffmpeg_alias = os.environ.get("VIDEO_OPTIMIZER_FFMPEG", "")
    env_ffprobe_primary = os.environ.get("DIYAI_FFPROBE", "")
    env_ffprobe_alias = os.environ.get("VIDEO_OPTIMIZER_FFPROBE", "")
    ffmpeg = _first_working_tool(root, [
        ("env:DIYAI_FFMPEG", env_ffmpeg_primary),
        ("env:VIDEO_OPTIMIZER_FFMPEG", env_ffmpeg_alias),
        ("config:ffmpegPath", cfg.get("ffmpegPath")),
        ("bundled:tools/ffmpeg/ffmpeg.exe", "tools/ffmpeg/ffmpeg.exe" if os.name == "nt" else "tools/ffmpeg/ffmpeg"),
    ], "ffmpeg version")
    ffprobe = _first_working_tool(root, [
        ("env:DIYAI_FFPROBE", env_ffprobe_primary),
        ("env:VIDEO_OPTIMIZER_FFPROBE", env_ffprobe_alias),
        ("config:ffprobePath", cfg.get("ffprobePath")),
        ("bundled:tools/ffmpeg/ffprobe.exe", "tools/ffmpeg/ffprobe.exe" if os.name == "nt" else "tools/ffmpeg/ffprobe"),
    ], "ffprobe version")
    if not ffprobe["path"] and ffmpeg["path"]:
        sibling = Path(ffmpeg["path"]).with_name("ffprobe.exe" if os.name == "nt" else "ffprobe")
        if sibling.is_file():
            ok, error = _tool_works(str(sibling), "ffprobe version")
            if ok:
                ffprobe = {"path": str(sibling), "source": "sibling:ffprobe", "error": ""}
            else:
                ffprobe["error"] = error
    return {
        "ffmpeg": ffmpeg["path"],
        "ffprobe": ffprobe["path"],
        "available": bool(ffmpeg["path"]),
        "ffmpegSource": ffmpeg["source"],
        "ffmpegError": ffmpeg["error"],
        "ffmpegProbeErrors": ffmpeg.get("tried") or [],
        "ffprobeSource": ffprobe["source"],
        "ffprobeError": ffprobe["error"],
        "ffprobeProbeErrors": ffprobe.get("tried") or [],
    }


def tool_status(root: Path) -> Dict[str, Any]:
    cfg = load_config(root)
    tools = discover_tools(root, cfg)
    ok = bool(tools["ffmpeg"])
    return {
        "available": ok,
        "ffmpegAvailable": ok,
        "ffprobeAvailable": bool(tools["ffprobe"]),
        "source": tools.get("ffmpegSource") or "",
        "ffmpegSource": tools.get("ffmpegSource") or "",
        "ffmpegPath": tools.get("ffmpeg") or "",
        "ffmpegError": tools.get("ffmpegError") or "",
        "probeErrors": tools.get("ffmpegProbeErrors") or [],
        "ffprobeSource": tools.get("ffprobeSource") or "",
        "ffprobeError": tools.get("ffprobeError") or "",
        "commercialUse": cfg["commercialUse"],
        "personalUseLocal": cfg["personalUseLocal"],
        "adaptivePlayback": cfg["adaptivePlayback"],
        "sharpenStrength": cfg["sharpenStrength"],
        "maxConcurrentJobs": cfg["maxConcurrentJobs"],
        "message": "FFmpeg 可用" if ok else "本机缺少可用 FFmpeg/UCRT，视频优化不可用；原播放/归档不受影响",
        "detail": tools.get("ffmpegError") or "",
    }


def _run(cmd: List[str], timeout: int) -> subprocess.CompletedProcess:
    return subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        check=False,
        text=False,
        **_no_window_kwargs(),
    )


def _decode(raw: Any) -> str:
    if isinstance(raw, bytes):
        return raw.decode("utf-8", errors="replace")
    return str(raw or "")


class OptimizationCancelled(RuntimeError):
    pass


def _run_controlled(
    cmd: List[str],
    timeout: int,
    *,
    progress=None,
    cancel_event=None,
    duration: Optional[float] = None,
) -> Dict[str, Any]:
    """运行 FFmpeg 子进程；支持取消、超时和 `-progress pipe:1` 进度读取。"""
    if progress is None and cancel_event is None:
        proc = _run(cmd, timeout)
        return {"returncode": proc.returncode, "stdout": proc.stdout or b"", "stderr": proc.stderr or b"", "cancelled": False, "timed_out": False}
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                **_no_window_kwargs())
    except Exception as exc:
        return {"returncode": -1, "stdout": b"", "stderr": str(exc).encode("utf-8", "replace"), "cancelled": False, "timed_out": False}
    out_chunks: List[bytes] = []
    err_chunks: List[bytes] = []

    def drain(stream, chunks, parse_progress: bool):
        try:
            while True:
                line = stream.readline()
                if not line:
                    break
                chunks.append(line)
                if parse_progress and progress is not None and duration and duration > 0:
                    text = _decode(line).strip()
                    if text.startswith("out_time_us=") or text.startswith("out_time_ms="):
                        try:
                            raw_value = int(text.split("=", 1)[1].strip())
                            seconds = raw_value / 1_000_000.0
                            progress(max(0.0, min(1.0, seconds / duration)))
                        except (TypeError, ValueError):
                            pass
        except Exception:
            pass
        finally:
            try:
                stream.close()
            except Exception:
                pass

    import threading
    t_out = threading.Thread(target=drain, args=(proc.stdout, out_chunks, True), daemon=True)
    t_err = threading.Thread(target=drain, args=(proc.stderr, err_chunks, False), daemon=True)
    t_out.start()
    t_err.start()
    start = time.monotonic()
    cancelled = False
    timed_out = False
    while proc.poll() is None:
        if cancel_event is not None and cancel_event.is_set():
            cancelled = True
            try:
                proc.terminate()
            except Exception:
                pass
            try:
                proc.wait(timeout=5)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
                proc.wait()
            break
        if time.monotonic() - start > timeout:
            timed_out = True
            try:
                proc.kill()
            except Exception:
                pass
            proc.wait()
            break
        time.sleep(0.1)
    try:
        proc.wait(timeout=5)
    except Exception:
        try:
            proc.kill()
        except Exception:
            pass
    t_out.join(timeout=2)
    t_err.join(timeout=2)
    return {
        "returncode": proc.returncode if proc.returncode is not None else -1,
        "stdout": b"".join(out_chunks),
        "stderr": b"".join(err_chunks),
        "cancelled": cancelled,
        "timed_out": timed_out,
    }


# ---------------------------------------------------------------------------
# 探测与 HLS 选择
# ---------------------------------------------------------------------------

_VIDEO_EXTS = {".mp4", ".mkv", ".webm", ".avi", ".mov", ".m4v", ".ts", ".flv", ".wmv"}
_MP4_VIDEO_CODECS = {"h264", "hevc", "av1", "mpeg4", "vp9"}
_MP4_AUDIO_CODECS = {"aac", "mp3", "ac3", "eac3", "alac", "flac", "opus"}
_MP4_SUBTITLE_CODECS = {"mov_text", "webvtt"}
# max-lossless 只允许把未压缩视频/PCM 音频无损重编码为 FFV1/FLAC；
# 已压缩流（H.264/HEVC/AAC 等）不做重编码。
_MAX_RAW_VIDEO_CODECS = {"rawvideo", "v210"}


def _parse_ffmpeg_intro(stderr: str) -> Dict[str, Any]:
    """在 ffprobe 不可用时，从 ffmpeg 的输入信息中提取最基本的元数据。"""
    out: Dict[str, Any] = {"streams": [], "format": ""}
    for match in re.finditer(r"Stream #0:(\d+)(?:\[[^\]]*\])?(?:\([^)]*\))?: (\w+): ([^,\s]+)[^\n]*", stderr):
        idx, kind, codec = int(match.group(1)), str(match.group(2)).lower(), match.group(3)
        line = match.group(0)
        stream: Dict[str, Any] = {"index": idx, "codec_type": kind, "codec_name": codec}
        res = re.search(r"(?<![\d.])(\d{2,5})x(\d{2,5})(?![\d.])", line)
        if res:
            stream["width"], stream["height"] = int(res.group(1)), int(res.group(2))
        # ffmpeg 的简介行不总是提供 sample_rate，能取到就取，取不到留空。
        rate = re.search(r"(\d+)\s*Hz", line)
        if rate:
            stream["sample_rate"] = int(rate.group(1))
        language = re.search(r"Stream #0:\d+(?:\[[^\]]*\])?\(([^)]*)\):", line)
        if language:
            stream.setdefault("tags", {})["language"] = language.group(1).strip()
        # FFmpeg 简介不直接给 channels 字段，这里从常见声道布局推断；
        # 源与目标用同一解析器，足以做“是否发生过变化”的比较。
        if kind == "audio":
            layout = re.search(
                r",\s*(mono|stereo|2 channels|5\.1(?:\([^)]*\))?|7\.1(?:\([^)]*\))?|[12]\.\d(?:\([^)]*\))?|\d+\s*channels)",
                line,
            )
            if layout:
                label = layout.group(1)
                if label in ("mono", "1 channels"):
                    stream["channels"] = 1
                elif label in ("stereo", "2 channels"):
                    stream["channels"] = 2
                else:
                    match_channels = re.search(r"(\d+)\s*channels", label)
                    if match_channels:
                        stream["channels"] = int(match_channels.group(1))
                    else:
                        lead = re.match(r"(\d+)\.(\d+)", label)
                        if lead:
                            stream["channels"] = int(lead.group(1)) + int(lead.group(2))
        if "(attached pic)" in line:
            stream["disposition"] = {"attached_pic": 1}
        out["streams"].append(stream)
    dur = re.search(r"Duration: (\d+):(\d+):(\d+(?:\.\d+)?)", stderr)
    if dur:
        out["duration"] = int(dur.group(1)) * 3600 + int(dur.group(2)) * 60 + float(dur.group(3))
    fmt = re.search(r"Input #0, ([^,]+),", stderr)
    if fmt:
        out["format"] = fmt.group(1)
    return out


def probe_media(path: Path, root: Optional[Path] = None, timeout: Optional[int] = None) -> Dict[str, Any]:
    """读取视频流信息。优先 ffprobe；缺失时回退 ffmpeg 的输入简介。"""
    root = Path(root) if root is not None else Path(path).resolve().parent
    cfg = load_config(root)
    tools = discover_tools(root, cfg)
    timeout = timeout or cfg["timeoutSeconds"]
    if tools["ffprobe"]:
        cmd = [
            tools["ffprobe"], "-v", "error", "-print_format", "json",
            "-show_format", "-show_streams", str(path),
        ]
        try:
            proc = _run(cmd, min(timeout, 120))
            if proc.returncode == 0:
                data = json.loads(_decode(proc.stdout) or "{}")
                streams = data.get("streams") if isinstance(data.get("streams"), list) else []
                out = {
                    "streams": streams,
                    "format": str((data.get("format") or {}).get("format_name") or ""),
                    "duration": _float_or_none((data.get("format") or {}).get("duration")),
                    "size": _int_or_none((data.get("format") or {}).get("size")),
                    "source": "ffprobe",
                }
            else:
                out = _probe_with_ffmpeg(path, tools["ffmpeg"], timeout)
        except Exception:
            out = _probe_with_ffmpeg(path, tools["ffmpeg"], timeout)
    else:
        out = _probe_with_ffmpeg(path, tools["ffmpeg"], timeout)
    streams = out.get("streams") or []
    video_streams = [s for s in streams if s.get("codec_type") == "video"]
    primary_video = next((s for s in video_streams if not (s.get("disposition") or {}).get("attached_pic")), video_streams[0] if video_streams else None)
    out["video"] = primary_video
    out["width"] = _int_or_none(primary_video.get("width")) if primary_video else None
    out["height"] = _int_or_none(primary_video.get("height")) if primary_video else None
    out["videoCodecs"] = [s.get("codec_name") for s in video_streams]
    out["audioCodecs"] = [s.get("codec_name") for s in streams if s.get("codec_type") == "audio"]
    out["subtitleCodecs"] = [s.get("codec_name") for s in streams if s.get("codec_type") == "subtitle"]
    tags = " ".join(str(x) for x in (
        [s.get("codec_tag_string") for s in streams] + [s.get("codec_name") for s in streams]
        + [(out.get("format") or "")],
    ))
    out["encrypted"] = bool(
        out.get("encrypted")
        or out.get("drmHint")
        or re.search(r"(^|[^a-z])(encv|enca|drms|cenc|pssh|widevine|playready|encrypted)([^a-z]|$)", tags.lower())
    )
    out["drm"] = out["encrypted"]
    out["path"] = str(path)
    return out


def _int_or_none(value: Any) -> Optional[int]:
    try:
        return int(value) if value not in (None, "") else None
    except (TypeError, ValueError):
        return None


def _float_or_none(value: Any) -> Optional[float]:
    try:
        return float(value) if value not in (None, "") else None
    except (TypeError, ValueError):
        return None


def _probe_with_ffmpeg(path: Path, ffmpeg: Optional[str], timeout: int) -> Dict[str, Any]:
    if not ffmpeg:
        return {"streams": [], "format": "", "duration": None, "size": None, "source": "none"}
    try:
        proc = _run([ffmpeg, "-hide_banner", "-nostdin", "-i", str(path)], min(timeout, 120))
        text = _decode(proc.stderr)
        out = _parse_ffmpeg_intro(text)
        out.setdefault("streams", [])
        out.setdefault("format", "")
        out.setdefault("duration", None)
        out.setdefault("size", None)
        out["drmHint"] = bool(re.search(
            r"(encv|enca|drms|cenc|pssh|widevine|playready|encrypted\s+video|encrypted\s+audio)",
            text, re.I,
        ))
        out["source"] = "ffmpeg"
        return out
    except Exception:
        return {"streams": [], "format": "", "duration": None, "size": None, "source": "error"}


_TEXT_SUBTITLE_CODECS = {
    "subrip", "ass", "ssa", "webvtt", "mov_text", "text", "sami", "microdvd",
    "jacosub", "realtext", "stl", "subviewer", "subviewer1", "vplayer",
    "pjs", "mpl2",
}


def list_subtitle_streams(path: Path, root: Optional[Path] = None, timeout: Optional[int] = None) -> List[Dict[str, Any]]:
    """列出可由 FFmpeg 转成 WebVTT 的内嵌文本字幕流。

    只依赖 FFmpeg；ffprobe 可选。位图字幕（PGS/DVD）不支持浏览器文本轨，忽略。
    """
    root = Path(root) if root is not None else Path(path).resolve().parent
    cfg = load_config(root)
    tools = discover_tools(root, cfg)
    if not tools["available"]:
        return []
    try:
        probe = probe_media(path, root, timeout=timeout or cfg["timeoutSeconds"])
    except Exception:
        return []
    out: List[Dict[str, Any]] = []
    for stream in probe.get("streams") or []:
        if not isinstance(stream, dict) or stream.get("codec_type") != "subtitle":
            continue
        codec = str(stream.get("codec_name") or "").lower()
        if codec not in _TEXT_SUBTITLE_CODECS:
            continue
        tags = stream.get("tags") if isinstance(stream.get("tags"), dict) else {}
        language = str(tags.get("language") or "").strip()
        title = str(tags.get("title") or "").strip()
        out.append({
            "streamIndex": _int_or_none(stream.get("index")),
            "codec": codec,
            "language": language,
            "title": title,
        })
    return out


def extract_subtitle_vtt(path: Path, stream_index: int, root: Optional[Path] = None, timeout: Optional[int] = None) -> bytes:
    """用 FFmpeg 把指定内嵌文本字幕流转为 WebVTT 字节。"""
    root = Path(root) if root is not None else Path(path).resolve().parent
    cfg = load_config(root)
    tools = discover_tools(root, cfg)
    if not tools["available"]:
        raise RuntimeError("FFmpeg 不可用")
    cmd = [
        tools["ffmpeg"], "-hide_banner", "-loglevel", "error", "-nostdin",
        "-i", str(path), "-map", f"0:{int(stream_index)}",
        "-vn", "-an", "-dn", "-c:s", "webvtt", "-f", "webvtt", "-",
    ]
    proc = _run(cmd, timeout or cfg["timeoutSeconds"])
    if proc.returncode != 0:
        message = _decode(proc.stderr).strip().splitlines()
        raise RuntimeError(message[-1] if message else "subtitle extraction failed")
    data = proc.stdout or b""
    if not data.strip():
        raise RuntimeError("empty subtitle output")
    return data


def parse_hls_playlist(text: str, base_url: str) -> Dict[str, Any]:
    """解析 HLS 主/媒体清单；主清单按分辨率优先、码率次优选最高档。"""
    lines = [line.strip() for line in str(text or "").splitlines()]
    encrypted = False
    variants: List[Dict[str, Any]] = []
    segments: List[str] = []
    pending: Optional[Dict[str, Any]] = None
    for line in lines:
        if line.startswith("#EXT-X-KEY"):
            if not re.search(r"METHOD=NONE", line, re.I):
                encrypted = True
        elif line.startswith("#EXT-X-SESSION-KEY"):
            if not re.search(r"METHOD=NONE", line, re.I):
                encrypted = True
        elif line.startswith("#EXT-X-STREAM-INF"):
            attrs = line.split(":", 1)[1] if ":" in line else ""
            resolution = re.search(r"RESOLUTION=(\d+)x(\d+)", attrs, re.I)
            bandwidth = re.search(r"(?:AVERAGE-)?BANDWIDTH=(\d+)", attrs, re.I)
            pending = {
                "width": int(resolution.group(1)) if resolution else 0,
                "height": int(resolution.group(2)) if resolution else 0,
                "bandwidth": int(bandwidth.group(1)) if bandwidth else 0,
            }
        elif line.startswith("#EXT-X-I-FRAME-STREAM-INF"):
            continue
        elif line and not line.startswith("#"):
            target = urljoin(base_url, line)
            if pending is not None:
                pending["url"] = target
                variants.append(pending)
                pending = None
            else:
                segments.append(target)
    best = None
    if variants:
        best = max(variants, key=lambda item: (item["width"] * item["height"], item["bandwidth"], item["width"], item["height"]))
    return {
        "variants": variants,
        "variant": best,
        "segments": [] if best is not None else segments,
        "encrypted": encrypted,
    }


def _streams_compatible_with_mp4(streams: Iterable[Dict[str, Any]]) -> bool:
    for stream in streams:
        kind = stream.get("codec_type")
        codec = str(stream.get("codec_name") or "").lower()
        if kind == "video":
            if (stream.get("disposition") or {}).get("attached_pic"):
                continue
            if codec not in _MP4_VIDEO_CODECS:
                return False
        elif kind == "audio":
            if codec not in _MP4_AUDIO_CODECS:
                return False
        elif kind == "subtitle":
            if codec not in _MP4_SUBTITLE_CODECS:
                return False
        elif kind in ("data", "attachment", "unknown"):
            return False
    return True


def _encode_hash_args(stream: Dict[str, Any]) -> Optional[List[str]]:
    kind = stream.get("codec_type")
    index = stream.get("index")
    if index is None:
        return None
    if kind == "video":
        if (stream.get("disposition") or {}).get("attached_pic"):
            return None
        return ["-map", f"0:{index}", "-an", "-sn", "-dn", "-c:v", "rawvideo", "-fps_mode", "passthrough", "-f", "hash", "-hash", "sha256", "-"]
    if kind == "audio":
        return ["-map", f"0:{index}", "-vn", "-sn", "-dn", "-c:a", "pcm_s16le", "-f", "hash", "-hash", "sha256", "-"]
    return None


def _decoded_hash(ffmpeg: str, path: Path, stream: Dict[str, Any], timeout: int, cancel_event=None) -> Optional[str]:
    args = _encode_hash_args(stream)
    if not args:
        return None
    try:
        proc = _run_controlled([ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-i", str(path)] + args, timeout, cancel_event=cancel_event)
    except Exception:
        return None
    if proc.get("cancelled"):
        raise OptimizationCancelled("verification cancelled")
    if proc.get("timed_out") or proc.get("returncode") != 0:
        return None
    match = re.search(r"SHA256=([0-9a-fA-F]+)", _decode(proc.get("stdout")))
    return match.group(1).lower() if match else None


def _compare_streams(src_probe: Dict[str, Any], out_probe: Dict[str, Any], mode: str = "lossless") -> List[str]:
    reasons: List[str] = []
    src_streams = [s for s in (src_probe.get("streams") or []) if isinstance(s, dict)]
    out_streams = [s for s in (out_probe.get("streams") or []) if isinstance(s, dict)]
    if len(src_streams) != len(out_streams):
        return ["stream_count_changed"]
    for index, (left, right) in enumerate(zip(src_streams, out_streams)):
        if left.get("codec_type") != right.get("codec_type"):
            reasons.append(f"stream_{index}_type_changed")
            continue
        lc = str(left.get("codec_name") or "").lower()
        rc = str(right.get("codec_name") or "").lower()
        # 流复制模式要求 codec 不变；max-lossless 模式只允许 raw->FFV1 / PCM->FLAC。
        codec_ok = lc == rc
        if not codec_ok and mode == "max-lossless":
            if lc in _MAX_RAW_VIDEO_CODECS and rc == "ffv1":
                codec_ok = True
            if lc.startswith("pcm_") and rc == "flac":
                codec_ok = True
        if not codec_ok:
            reasons.append(f"stream_{index}_codec_changed")
        for field in ("width", "height"):
            if left.get("codec_type") == "video" and not (left.get("disposition") or {}).get("attached_pic"):
                if _int_or_none(left.get(field)) != _int_or_none(right.get(field)):
                    reasons.append(f"stream_{index}_{field}_changed")
        for field in ("sample_rate", "channels"):
            if left.get("codec_type") == "audio":
                if _int_or_none(left.get(field)) != _int_or_none(right.get(field)):
                    reasons.append(f"stream_{index}_{field}_changed")
    left_duration = _float_or_none(src_probe.get("duration"))
    right_duration = _float_or_none(out_probe.get("duration"))
    if left_duration is not None and right_duration is not None:
        if abs(left_duration - right_duration) > max(1.0, left_duration * 0.001):
            reasons.append("duration_changed")
    return reasons


def verify_media_equal(
    ffmpeg: str,
    src: Path,
    out: Path,
    src_probe: Dict[str, Any],
    out_probe: Dict[str, Any],
    timeout: int,
    *,
    mode: str = "lossless",
    progress=None,
    cancel_event=None,
) -> Tuple[bool, List[str]]:
    reasons = _compare_streams(src_probe, out_probe, mode=mode)
    if reasons:
        return False, reasons
    src_streams = [s for s in (src_probe.get("streams") or []) if isinstance(s, dict)]
    out_streams = [s for s in (out_probe.get("streams") or []) if isinstance(s, dict)]
    hashable = [
        (index, left, right) for index, (left, right) in enumerate(zip(src_streams, out_streams))
        if left.get("codec_type") in ("video", "audio")
        and not (left.get("disposition") or {}).get("attached_pic")
    ]
    if progress is not None and not hashable:
        progress(1.0)
    for order, (index, left, right) in enumerate(hashable):
        if cancel_event is not None and cancel_event.is_set():
            raise OptimizationCancelled("verification cancelled")
        left_hash = _decoded_hash(ffmpeg, src, left, timeout, cancel_event=cancel_event)
        right_hash = _decoded_hash(ffmpeg, out, right, timeout, cancel_event=cancel_event)
        if left_hash is None or right_hash is None:
            return False, [f"stream_{index}_hash_unavailable"]
        if left_hash != right_hash:
            return False, [f"stream_{index}_content_changed"]
        if progress is not None:
            try:
                progress((order + 1) / len(hashable))
            except Exception:
                pass
    return True, []


# ---------------------------------------------------------------------------
# 无损重封装
# ---------------------------------------------------------------------------

class VideoOptimizeError(RuntimeError):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def _output_suffix(src: Path, probe: Dict[str, Any], mode: str = "lossless") -> str:
    streams = probe.get("streams") or []
    ext = src.suffix.lower()
    if mode == "max-lossless":
        return ".mkv"
    if ext in (".mp4", ".m4v", ".mov") and _streams_compatible_with_mp4(streams):
        return ".mp4"
    if ext in (".ts", ".flv") and _streams_compatible_with_mp4(streams):
        return ".mp4"
    # MKV 中的 H.264/AAC 等常可直接换封装到 MP4，获得更好的浏览器兼容性；
    # 但保留字幕/附件时改 MKV 更安全，避免丢失流。
    if _streams_compatible_with_mp4(streams) and not any(s.get("codec_type") in ("attachment", "data") for s in streams):
        if ext == ".mkv" and not any(s.get("codec_type") == "subtitle" for s in streams):
            return ".mp4"
    if ext in (".mkv", ".webm"):
        return ext
    return ""


def _ffmpeg_copy_args(ffmpeg: str, src: Path, target: Path, src_probe: Dict[str, Any], mode: str = "lossless") -> List[str]:
    streams = src_probe.get("streams") or []
    args = [
        ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-progress", "pipe:1", "-nostats",
        "-i", str(src), "-map", "0", "-map_metadata", "0", "-map_chapters", "0",
        "-c", "copy",
    ]
    target_ext = target.suffix.lower()
    if mode == "max-lossless" and target_ext == ".mkv":
        raw_video_ordinals = []
        pcm_audio_ordinals = []
        video_ordinal = 0
        audio_ordinal = 0
        for stream in streams:
            if not isinstance(stream, dict):
                continue
            kind = stream.get("codec_type")
            codec = str(stream.get("codec_name") or "").lower()
            if kind == "video":
                if not (stream.get("disposition") or {}).get("attached_pic") and codec in _MAX_RAW_VIDEO_CODECS:
                    raw_video_ordinals.append(video_ordinal)
                video_ordinal += 1
            elif kind == "audio":
                if codec.startswith("pcm_"):
                    pcm_audio_ordinals.append(audio_ordinal)
                audio_ordinal += 1
        for ordinal in raw_video_ordinals:
            args += [f"-c:v:{ordinal}", "ffv1"]
        for ordinal in pcm_audio_ordinals:
            args += [f"-c:a:{ordinal}", "flac"]
        if raw_video_ordinals:
            args += ["-level", "3", "-g", "1"]
        args += ["-f", "matroska"]
        args.append(str(target))
        return args
    if target_ext == ".mp4":
        # HLS/FLV 的 AAC 常带 ADTS 头，封装进 MP4 前需要转成 ASC 描述；仅改封装参数，不解码。
        source_format = str(src_probe.get("format") or "").lower()
        audio_streams = [s for s in streams if s.get("codec_type") == "audio"]
        audio_has_aac = any(str(s.get("codec_name") or "").lower() == "aac" for s in audio_streams)
        all_audio_aac = bool(audio_streams) and all(str(s.get("codec_name") or "").lower() == "aac" for s in audio_streams)
        if audio_has_aac and all_audio_aac and (src.suffix.lower() in (".ts", ".flv") or "mpegts" in source_format or "flv" in source_format):
            args += ["-bsf:a", "aac_adtstoasc"]
        args += ["-movflags", "+faststart", "-f", "mp4"]
    args.append(str(target))
    return args


def _unique_target(src: Path, suffix: str) -> Path:
    if suffix == src.suffix.lower():
        return src
    target = src.with_suffix(suffix)
    if not target.exists():
        return target
    for index in range(2, 1000):
        candidate = src.with_name(f"{src.stem}.opt{index}{suffix}")
        if not candidate.exists():
            return candidate
    raise RuntimeError("no available target name")


def optimize_file(
    src: Path,
    root: Path,
    rights: Any,
    *,
    mode: str = "lossless",
    commercial: Optional[bool] = None,
    personal_local: bool = False,
    verify: bool = True,
    timeout: Optional[int] = None,
    progress=None,
    cancel_event=None,
) -> Dict[str, Any]:
    """对一个已落盘视频执行严格无损处理。

    - ``lossless``（默认）：只做 ``-c copy`` 流复制重封装；
    - ``max-lossless``：仅当存在未压缩视频/PCM 音频流时，把这些流无损重编码为
      FFV1/FLAC（输出 MKV），其余流复制；会做完整解码内容校验。该模式不是流复制，
      产物在浏览器中通常不可直接播放，调用方/界面必须明确标注。
    """
    src = Path(src)
    root = Path(root)
    cfg = load_config(root)
    mode = str(mode or "lossless").strip().lower()
    if mode not in ("lossless", "max-lossless"):
        return {"ok": False, "status": "unsupported", "code": "MODE_UNSUPPORTED", "message": "只支持 lossless 或 max-lossless", "verified": False}
    commercial = cfg["commercialUse"] if commercial is None else bool(commercial)
    gate = rights_gate(rights, "optimize", commercial=commercial, personal_local=personal_local)
    base = {
        "source": str(src),
        "sourceBytes": src.stat().st_size if src.exists() else 0,
        "mode": mode,
        "rights": gate.get("rights"),
    }

    def report(fraction: float, phase: str):
        if progress is not None:
            try:
                progress(max(0.0, min(1.0, float(fraction))), phase)
            except Exception:
                pass

    def cancelled_result():
        return {**base, "ok": False, "status": "cancelled", "code": "CANCELLED", "message": "任务已取消，原文件保留", "verified": False}

    if cancel_event is not None and cancel_event.is_set():
        return cancelled_result()
    if not gate["allowed"]:
        return {**base, "ok": False, "status": "refused", "code": gate["code"], "message": gate["message"], "verified": False}
    tools = discover_tools(root, cfg)
    if not tools["available"]:
        return {**base, "ok": False, "status": "no_ffmpeg", "code": "FFMPEG_UNAVAILABLE", "message": "本机缺少可用 FFmpeg/UCRT，视频优化不可用；原文件保留", "verified": False}
    ffmpeg = tools["ffmpeg"]
    timeout = timeout or cfg["timeoutSeconds"]
    if not src.is_file():
        return {**base, "ok": False, "status": "failed", "code": "SOURCE_MISSING", "message": "源文件不存在", "verified": False}
    report(0.02, "探测")
    try:
        src_probe = probe_media(src, root, timeout=timeout)
    except Exception as exc:
        return {**base, "ok": False, "status": "failed", "code": "PROBE_FAILED", "message": f"读取视频信息失败：{type(exc).__name__}", "verified": False}
    if cancel_event is not None and cancel_event.is_set():
        return cancelled_result()
    if src_probe.get("drm") or src_probe.get("encrypted"):
        return {**base, "ok": False, "status": "refused", "code": "RIGHTS_DRM", "message": "检测到加密/DRM 流，拒绝优化；不得绕过访问控制", "verified": False}
    if not src_probe.get("streams"):
        return {**base, "ok": False, "status": "failed", "code": "PROBE_EMPTY", "message": "无法读取视频流信息，已保留原文件", "verified": False}
    src_streams = src_probe.get("streams") or []
    has_raw_video = any(
        isinstance(s, dict) and s.get("codec_type") == "video"
        and not (s.get("disposition") or {}).get("attached_pic")
        and str(s.get("codec_name") or "").lower() in _MAX_RAW_VIDEO_CODECS
        for s in src_streams
    )
    has_pcm_audio = any(
        isinstance(s, dict) and s.get("codec_type") == "audio"
        and str(s.get("codec_name") or "").lower().startswith("pcm_")
        for s in src_streams
    )
    if mode == "max-lossless" and not (has_raw_video or has_pcm_audio):
        return {
            **base, "ok": False, "status": "unsupported", "code": "MAX_LOSSLESS_UNSUPPORTED",
            "message": "极致无损仅适用于未压缩视频/PCM 音频源；源已压缩，保留原文件",
            "verified": False, "probe": _probe_summary(src_probe),
        }
    suffix = _output_suffix(src, src_probe, mode)
    if not suffix:
        return {**base, "ok": False, "status": "unsupported", "code": "CONTAINER_UNSUPPORTED", "message": "当前容器/编码组合无法在不丢失流的前提下安全重封装", "verified": False, "probe": _probe_summary(src_probe)}
    target = _unique_target(src, suffix)
    tmp = src.with_name(f".{src.stem}.opt.{os.getpid()}.{int(time.time() * 1000)}.tmp{suffix}")
    try:
        args = _ffmpeg_copy_args(ffmpeg, src, tmp, src_probe, mode)
        report(0.05, "重封装" if mode == "lossless" else "无损重编码")
        proc = _run_controlled(
            args, timeout,
            progress=lambda fraction: report(0.05 + 0.65 * fraction, "重封装" if mode == "lossless" else "无损重编码"),
            cancel_event=cancel_event,
            duration=_float_or_none(src_probe.get("duration")),
        )
        if proc["cancelled"]:
            return cancelled_result()
        if proc["timed_out"]:
            return {**base, "ok": False, "status": "failed", "code": "FFMPEG_TIMEOUT", "message": "FFmpeg 处理超时，已保留原文件", "verified": False}
        if proc["returncode"] != 0 or not tmp.is_file() or tmp.stat().st_size == 0:
            message = _decode(proc["stderr"]).strip().splitlines()
            return {**base, "ok": False, "status": "failed", "code": "FFMPEG_FAILED", "message": (message[-1] if message else "FFmpeg 重封装失败")[:300], "verified": False}
        report(0.72, "校验")
        out_probe = probe_media(tmp, root, timeout=min(timeout, 300))
        verified = True
        reasons: List[str] = []
        if verify:
            verified, reasons = verify_media_equal(
                ffmpeg, src, tmp, src_probe, out_probe, timeout,
                mode=mode,
                progress=lambda fraction: report(0.72 + 0.26 * fraction, "校验"),
                cancel_event=cancel_event,
            )
        if cancel_event is not None and cancel_event.is_set():
            return cancelled_result()
        if not verified:
            return {**base, "ok": False, "status": "verify_failed", "code": "LOSSLESS_VERIFY_FAILED", "message": "校验未通过（" + ",".join(reasons[:4]) + "），已保留原文件", "verified": False, "reasons": reasons}
        before = src.stat().st_size
        after = tmp.stat().st_size
        report(0.99, "落盘")
        if after >= before:
            return {
                **base,
                "ok": True,
                "status": "already_optimal",
                "code": "ALREADY_OPTIMAL",
                "message": f"{'无损重编码' if mode == 'max-lossless' else '无损重封装'}后体积未减小（{before} → {after} 字节），保留原文件",
                "verified": True,
                "target": str(src),
                "beforeBytes": before,
                "afterBytes": after,
                "savedBytes": 0,
                "savedRatio": 0.0,
                "method": "lossless-reencode" if mode == "max-lossless" else "stream-copy",
                "container": out_probe.get("format") or suffix.lstrip("."),
                "playable": mode == "lossless" and target.suffix.lower() == ".mp4",
                "probe": _probe_summary(out_probe),
            }
        # 目标路径与原文件不同且已存在时，_unique_target 已给出不冲突路径；替换前再次确认。
        if target != src and target.exists():
            return {**base, "ok": False, "status": "failed", "code": "TARGET_CONFLICT", "message": "目标文件已存在，未覆盖", "verified": True}
        if target == src:
            os.replace(tmp, src)
        else:
            os.replace(tmp, target)
        report(1.0, "完成")
        return {
            **base,
            "ok": True,
            "status": "optimized",
            "code": "OPTIMIZED",
            "message": f"{'无损重编码' if mode == 'max-lossless' else '无损重封装'}完成：{before} → {after} 字节，节省 {before - after} 字节（{(before - after) * 100.0 / before:.2f}%）"
                       + ("（FFV1/FLAC；非流复制，浏览器可能不可播放）" if mode == "max-lossless" else ""),
            "verified": True,
            "target": str(target),
            "beforeBytes": before,
            "afterBytes": after,
            "savedBytes": before - after,
            "savedRatio": (before - after) / before if before else 0.0,
            "method": "lossless-reencode" if mode == "max-lossless" else "stream-copy",
            "container": out_probe.get("format") or suffix.lstrip("."),
            "playable": mode == "lossless" and target.suffix.lower() == ".mp4",
            "probe": _probe_summary(out_probe),
        }
    except OptimizationCancelled:
        return cancelled_result()
    except Exception as exc:
        return {**base, "ok": False, "status": "failed", "code": "OPTIMIZE_FAILED", "message": f"{type(exc).__name__}: {str(exc)[:240]}", "verified": False}
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass


def _probe_summary(probe: Dict[str, Any]) -> Dict[str, Any]:
    return {
        "width": probe.get("width"),
        "height": probe.get("height"),
        "duration": probe.get("duration"),
        "videoCodecs": probe.get("videoCodecs"),
        "audioCodecs": probe.get("audioCodecs"),
        "subtitleCodecs": probe.get("subtitleCodecs"),
        "format": probe.get("format"),
        "size": probe.get("size"),
        "encrypted": probe.get("encrypted"),
    }


# ---------------------------------------------------------------------------
# 播放侧分辨率策略
# ---------------------------------------------------------------------------

def display_plan(
    source_width: Optional[int],
    source_height: Optional[int],
    display_width: int,
    display_height: int,
    *,
    device_pixel_ratio: float = 1.0,
    rights: Any = None,
    commercial: bool = True,
) -> Dict[str, Any]:
    """根据源分辨率与显示器物理分辨率给出播放补齐建议（不触碰磁盘）。"""
    dpr = max(0.5, min(4.0, float(device_pixel_ratio or 1.0)))
    target_w = max(1, int(round(display_width * dpr)))
    target_h = max(1, int(round(display_height * dpr)))
    src_w = int(source_width or 0)
    src_h = int(source_height or 0)
    ratio = 1.0
    need = False
    if src_w > 0 and src_h > 0:
        ratio = max(target_w / src_w, target_h / src_h)
        need = ratio > 1.02
    gate = rights_gate(rights, "optimize", commercial=commercial) if rights is not None else None
    return {
        "sourceWidth": src_w or None,
        "sourceHeight": src_h or None,
        "displayWidth": target_w,
        "displayHeight": target_h,
        "devicePixelRatio": dpr,
        "scale": round(ratio, 3),
        "needsUpscale": need,
        "recommended": "client-upscale" if need else "native",
        "sourceSufficient": not need,
        "rights": gate,
        "note": "播放端只做客户端放大渲染（非 AI 超分），不写出新文件；若源分辨率已不低于显示器物理分辨率则保持原生播放。",
    }
