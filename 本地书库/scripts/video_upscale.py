# -*- coding: utf-8 -*-
"""本地书库 · AI 超分播放（临时缓存）。

定位：只是播放增强，不是存储压缩，不写索引、不碰原片。
- 临时目录：local-files/_upscale-temp/<itemId>/；清单 _upscale-temp/<itemId>.json；
  TTL 24 小时，进入目录/查询时清理过期残留；缓存文件带目标档位与宽高。
- 目标档位：播放区域物理尺寸（CSS 像素 × DPR）按源画面比例换算，短边档位
  480/720/1080/1440/2160/2880/4320 全开放；4K 映射为 2160p（短边 2160）。
- 流式管道：FFmpeg 解帧到 PNG 管道 → sd-cli 单帧 upscale（独立进程，帧结束
  即释放显存）→ FFmpeg 经 stdin 收帧 + 音频 -c:a copy 合成 h264（veryfast/crf20）。
  全片帧不落盘、不整段载入内存，只保留当前单帧文件。
- 模型未配置：返回 configured=False；调用方照常播原片。
- 本模块不接入版权门/审计/无损优化/max-lossless/字幕逻辑。
"""
from __future__ import annotations

import hashlib
import json
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import threading
import time
import uuid
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional, Tuple

import video_optimizer as vo

TEMP_DIRNAME = "_upscale-temp"
CACHE_TTL_SECONDS = 24 * 3600
TIERS = (480, 720, 1080, 1440, 2160, 2880, 4320)
TIER_LABELS = {480: "480p", 720: "720p", 1080: "1080p", 1440: "1440p",
               2160: "4K", 2880: "5K", 4320: "8K"}
DEFAULT_MODEL_SCALE = 4
DEFAULT_FRAME_TIMEOUT = 300
_PNG_SIG = b"\x89PNG\r\n\x1a\n"
_MAX_PNG_FRAME = 256 * 1024 * 1024
_MODEL_EXTS = {".pth", ".pt", ".safetensors", ".ckpt", ".bin", ".gguf"}
_MODEL_RE = re.compile(r"(esrgan|upscale|realesrgan)", re.I)
_ITEM_RE = re.compile(r"^[A-Za-z0-9._-]{1,160}$")
_LOCK = threading.RLock()
_RUN_LOCK = threading.Lock()
_PROBE_CACHE: Dict[str, Tuple[int, int, Dict[str, Any]]] = {}
_ACTIVE: Dict[str, int] = {}
_CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


class UpscaleError(RuntimeError):
    pass


class UpscaleModelMissing(UpscaleError):
    pass


def _decode(raw: Any) -> str:
    if isinstance(raw, bytes):
        return raw.decode("utf-8", "replace")
    return str(raw or "")


def _tail_text(raw: bytes) -> str:
    text = _decode(raw or b"")
    text = re.sub(r"\s+", " ", text).strip()
    return text[-300:]


def _even(value: Any) -> int:
    try:
        n = int(round(float(value)))
    except (TypeError, ValueError):
        n = 2
    n = max(2, n)
    return n if n % 2 == 0 else n + 1


def _now(now: Optional[float] = None) -> float:
    return time.time() if now is None else float(now)


# ---------------------------------------------------------------------------
# 配置 / 引擎与模型发现
# ---------------------------------------------------------------------------

def _raw_config(root: Path) -> Dict[str, Any]:
    path = vo.config_path(Path(root))
    try:
        obj = json.loads(path.read_text(encoding="utf-8-sig")) if path.is_file() else {}
    except (OSError, ValueError):
        obj = {}
    return obj if isinstance(obj, dict) else {}


def load_config(root: Path) -> Dict[str, Any]:
    raw = _raw_config(root)
    def pick(env_name: str, key: str, default: Any = "") -> Any:
        env_value = os.environ.get(env_name)
        if env_value is not None and str(env_value).strip() != "":
            return env_value
        return raw.get(key, default)
    model = str(pick("DIYAI_UPSCALE_MODEL", "upscaleModelPath", "") or "").strip()
    cli = str(pick("DIYAI_SD_CLI", "sdCliPath", "") or "").strip()
    backend = str(pick("DIYAI_UPSCALE_BACKEND", "upscaleBackend", "") or "").strip()
    try:
        scale = int(pick("DIYAI_UPSCALE_MODEL_SCALE", "upscaleModelScale", DEFAULT_MODEL_SCALE) or DEFAULT_MODEL_SCALE)
    except (TypeError, ValueError):
        scale = DEFAULT_MODEL_SCALE
    scale = max(1, min(8, scale))
    try:
        frame_timeout = int(pick("DIYAI_UPSCALE_FRAME_TIMEOUT", "upscaleFrameTimeoutSeconds", DEFAULT_FRAME_TIMEOUT) or DEFAULT_FRAME_TIMEOUT)
    except (TypeError, ValueError):
        frame_timeout = DEFAULT_FRAME_TIMEOUT
    frame_timeout = max(30, min(3600, frame_timeout))
    return {
        "upscaleModelPath": model,
        "sdCliPath": cli,
        "upscaleBackend": backend,
        "upscaleModelScale": scale,
        "upscaleFrameTimeoutSeconds": frame_timeout,
    }


def _loader_root(root: Path) -> Path:
    return Path(root).resolve().parent


def _sd_dir(root: Path) -> Path:
    return _loader_root(root) / "引擎" / "sd"


def _resolve_existing(root: Path, raw: Any) -> Optional[Path]:
    text = str(raw or "").strip()
    if not text:
        return None
    expanded = Path(os.path.expandvars(os.path.expanduser(text)))
    candidates: List[Path] = []
    if expanded.is_absolute():
        candidates.append(expanded)
    else:
        candidates.append(Path(root) / expanded)
        candidates.append(_loader_root(root) / expanded)
    for cand in candidates:
        try:
            if cand.is_file():
                return cand.resolve()
        except OSError:
            continue
    return None


def _auto_model(root: Path) -> Optional[Path]:
    sd = _sd_dir(root)
    if not sd.is_dir():
        return None
    models_dir = sd / "models"
    search_roots = [models_dir] if models_dir.is_dir() else [sd]
    found: List[Tuple[int, float, Path]] = []
    for base in search_roots:
        try:
            for dirpath, dirnames, filenames in os.walk(base):
                # 不扫描明显无关的大目录
                dirnames[:] = [d for d in dirnames if d.lower() not in ("__pycache__", ".git")]
                for filename in filenames:
                    p = Path(dirpath) / filename
                    if p.suffix.lower() not in _MODEL_EXTS:
                        continue
                    if not _MODEL_RE.search(filename):
                        continue
                    parts = [x.lower() for x in p.parts]
                    rank = 0
                    if "upscale" in parts or "esrgan" in parts:
                        rank -= 2
                    if p.suffix.lower() == ".pth":
                        rank -= 1
                    try:
                        mtime = p.stat().st_mtime
                    except OSError:
                        mtime = 0.0
                    found.append((rank, -mtime, p))
        except OSError:
            continue
    if not found:
        return None
    found.sort(key=lambda row: (row[0], row[1]))
    return found[0][2].resolve()


def discover_engine(root: Path) -> Dict[str, Any]:
    cfg = load_config(root)
    cli = _resolve_existing(root, cfg["sdCliPath"])
    if cli is None:
        default_cli = _sd_dir(root) / ("sd-cli.exe" if os.name == "nt" else "sd-cli")
        try:
            if default_cli.is_file():
                cli = default_cli.resolve()
        except OSError:
            cli = None
    model = _resolve_existing(root, cfg["upscaleModelPath"])
    if model is None:
        model = _auto_model(root)
    return {
        "cli": cli,
        "model": model,
        "backend": cfg["upscaleBackend"],
        "scale": int(cfg["upscaleModelScale"]),
        "frameTimeout": int(cfg["upscaleFrameTimeoutSeconds"]),
    }


def _ffmpeg_paths(root: Path) -> Dict[str, Any]:
    cfg = vo.load_config(root)
    return vo.discover_tools(root, cfg)


def model_status(root: Path) -> Dict[str, Any]:
    engine = discover_engine(root)
    tools = _ffmpeg_paths(root)
    model = engine.get("model")
    cli = engine.get("cli")
    ffmpeg = tools.get("ffmpeg")
    configured = bool(model)
    if not configured:
        reason = "未配置超分模型"
    elif not cli:
        reason = "超分引擎不可用（未找到 sd-cli.exe）"
    elif not ffmpeg:
        reason = "FFmpeg 不可用，AI 超分不可用"
    else:
        reason = ""
    return {
        "configured": configured,
        "available": bool(configured and cli and ffmpeg),
        "modelName": model.name if model else "",
        "cliAvailable": bool(cli),
        "ffmpegAvailable": bool(ffmpeg),
        "reason": reason,
        "ttlHours": 24,
        "tiers": list(TIERS),
        "tierLabels": {str(k): v for k, v in TIER_LABELS.items()},
        "backend": engine.get("backend") or "auto",
        "frameBatch": 1,
        "modelScale": engine.get("scale"),
        "vramRelease": "sd-cli 单帧独立进程，帧结束即退出释放显存",
    }


# ---------------------------------------------------------------------------
# 探测与目标档位
# ---------------------------------------------------------------------------

def _rate_to_fps(value: Any, fallback: float = 30.0) -> float:
    text = str(value or "").strip()
    try:
        if "/" in text:
            a, b = text.split("/", 1)
            num, den = float(a), float(b)
            fps = num / den if den else 0.0
        else:
            fps = float(text)
    except (TypeError, ValueError, ZeroDivisionError):
        fps = 0.0
    if not (1.0 <= fps <= 240.0):
        return fallback
    return round(fps, 6)


def probe_source(root: Path, path: Path) -> Dict[str, Any]:
    path = Path(path)
    try:
        stat = path.stat()
    except OSError as exc:
        raise UpscaleError("本地视频文件不存在") from exc
    key = str(path.resolve())
    cached = _PROBE_CACHE.get(key)
    if cached and cached[0] == stat.st_mtime_ns and cached[1] == stat.st_size:
        return dict(cached[2])
    cfg = vo.load_config(root)
    timeout = max(30, min(120, int(cfg.get("timeoutSeconds") or 120)))
    raw = vo.probe_media(path, root, timeout=timeout)
    width = int(raw.get("width") or 0)
    height = int(raw.get("height") or 0)
    if width <= 0 or height <= 0:
        raise UpscaleError("读不到视频分辨率（可能不是可探测的视频文件）")
    video = raw.get("video") or {}
    fps = _rate_to_fps(video.get("avg_frame_rate")) if isinstance(video, dict) else 30.0
    if fps == 30.0 and isinstance(video, dict):
        alt = video.get("r_frame_rate")
        if alt:
            fps = _rate_to_fps(alt)
    try:
        duration = float(raw.get("duration") or 0.0)
    except (TypeError, ValueError):
        duration = 0.0
    info = {
        "width": width,
        "height": height,
        "duration": max(0.0, duration),
        "fps": fps,
        "videoCodec": str(video.get("codec_name") or "") if isinstance(video, dict) else "",
        "audioCodecs": [str(x) for x in (raw.get("audioCodecs") or []) if x],
        "fingerprint": f"{stat.st_mtime_ns}:{stat.st_size}",
    }
    _PROBE_CACHE[key] = (stat.st_mtime_ns, stat.st_size, dict(info))
    return info


def _tier_of(short_edge: int) -> int:
    return next((t for t in TIERS if t >= short_edge), TIERS[-1])


def plan_target(source_w: Any, source_h: Any, display_w: Any, display_h: Any) -> Dict[str, Any]:
    """按播放区域物理尺寸选档；不封顶到 4K（2160p），更高屏可到 2880p/4320p。"""
    out: Dict[str, Any] = {
        "needed": False,
        "tier": "",
        "tierLabel": "",
        "shortEdge": 0,
        "targetWidth": 0,
        "targetHeight": 0,
        "displayWidth": 0,
        "displayHeight": 0,
        "requiredShort": 0,
        "reason": "",
    }
    try:
        sw, sh = int(source_w), int(source_h)
    except (TypeError, ValueError):
        sw = sh = 0
    try:
        dw, dh = int(display_w), int(display_h)
    except (TypeError, ValueError):
        dw = dh = 0
    out["displayWidth"], out["displayHeight"] = max(0, dw), max(0, dh)
    if sw <= 0 or sh <= 0:
        out["reason"] = "源分辨率未知"
        return out
    if dw <= 0 or dh <= 0:
        out["reason"] = "缺少播放区域物理尺寸"
        return out
    fit = min(dw / float(sw), dh / float(sh))
    view_w, view_h = sw * fit, sh * fit
    if fit <= 1.0 + 1e-6:
        out["targetWidth"], out["targetHeight"] = sw, sh
        out["tier"], out["tierLabel"] = "native", "原生"
        out["reason"] = "源分辨率已满足当前显示，无需 AI 超分"
        return out
    required_short = int(math.ceil(min(view_w, view_h)))
    tier = _tier_of(required_short)
    src_short = min(sw, sh)
    if tier <= src_short:
        out["targetWidth"], out["targetHeight"] = sw, sh
        out["tier"], out["tierLabel"] = "native", "原生"
        out["requiredShort"] = required_short
        out["reason"] = "源分辨率已满足当前显示，无需 AI 超分"
        return out
    if sw >= sh:
        target_h = tier
        target_w = sw / float(sh) * target_h
    else:
        target_w = tier
        target_h = sh / float(sw) * target_w
    out.update({
        "needed": True,
        "tier": f"{tier}p",
        "tierLabel": TIER_LABELS.get(tier, f"{tier}p"),
        "shortEdge": tier,
        "targetWidth": _even(target_w),
        "targetHeight": _even(target_h),
        "requiredShort": required_short,
        "reason": "",
    })
    return out


# ---------------------------------------------------------------------------
# 临时缓存清单
# ---------------------------------------------------------------------------

def _temp_base(root: Path) -> Path:
    return Path(root) / "local-files" / TEMP_DIRNAME


def _check_item_id(item_id: str) -> str:
    iid = str(item_id or "").strip()
    if not iid or not _ITEM_RE.match(iid) or ".." in iid:
        raise UpscaleError("非法条目 ID")
    return iid


def episode_slug(episode_id: Any) -> str:
    text = str(episode_id or "").strip()
    if not text or text == "main":
        return "main"
    return "ep-" + hashlib.sha1(text.encode("utf-8")).hexdigest()[:12]


def _manifest_path(root: Path, item_id: str) -> Path:
    return _temp_base(root) / f"{_check_item_id(item_id)}.json"


def _read_manifest(path: Path) -> Dict[str, Any]:
    try:
        obj = json.loads(path.read_text(encoding="utf-8-sig")) if path.is_file() else {}
    except (OSError, ValueError):
        obj = {}
    if not isinstance(obj, dict):
        obj = {}
    entries = obj.get("entries")
    if not isinstance(entries, dict):
        entries = {}
    obj["entries"] = entries
    return obj


def _write_manifest(root: Path, item_id: str, manifest: Dict[str, Any]) -> None:
    base = _temp_base(root)
    base.mkdir(parents=True, exist_ok=True)
    path = _manifest_path(root, item_id)
    entries = manifest.get("entries") if isinstance(manifest.get("entries"), dict) else {}
    now = int(time.time())
    first = min((int(e.get("createdAt") or now) for e in entries.values() if isinstance(e, dict)), default=now)
    manifest = {
        "itemId": item_id,
        "createdAt": int(manifest.get("createdAt") or first),
        "updatedAt": now,
        "entries": entries,
    }
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
    os.replace(tmp, path)


def _resolve_temp_output(root: Path, rel: Any) -> Optional[Path]:
    text = str(rel or "").strip().replace("\\", "/")
    if not text or text.startswith("/") or re.match(r"^[A-Za-z]:", text):
        return None
    parts = [p for p in text.split("/") if p not in ("", ".")]
    if not parts or any(p == ".." for p in parts):
        return None
    base = _temp_base(root).resolve()
    try:
        target = (base.joinpath(*parts)).resolve()
        if target == base or not str(target).startswith(str(base) + os.sep):
            return None
        return target if target.is_file() else None
    except OSError:
        return None


def _entry_key(episode_key: str, target_w: int, target_h: int, tier: str) -> str:
    return f"{episode_key}|{tier}|{int(target_w)}x{int(target_h)}"


def _fingerprint(path: Path) -> str:
    try:
        stat = Path(path).stat()
    except OSError:
        return ""
    return f"{stat.st_mtime_ns}:{stat.st_size}"


def cached_entry(root: Path, item_id: str, episode_key: str, plan: Dict[str, Any],
                 source_path: Path, now: Optional[float] = None) -> Optional[Dict[str, Any]]:
    if not plan.get("needed"):
        return None
    iid = _check_item_id(item_id)
    epk = episode_slug(episode_key)
    key = _entry_key(epk, plan.get("targetWidth") or 0, plan.get("targetHeight") or 0,
                     plan.get("tier") or "")
    with _LOCK:
        manifest = _read_manifest(_manifest_path(root, iid))
        entry = manifest["entries"].get(key)
    if not isinstance(entry, dict):
        return None
    now_ts = _now(now)
    try:
        expires = float(entry.get("expiresAt") or 0)
    except (TypeError, ValueError):
        expires = 0.0
    if expires <= now_ts:
        return None
    if entry.get("sourceFingerprint") != _fingerprint(source_path):
        return None
    out = _resolve_temp_output(root, entry.get("outputRel"))
    if not out or out.stat().st_size <= 0:
        return None
    result = dict(entry)
    result["path"] = str(out)
    result["episodeKey"] = epk
    return result


def get_cached_by_tier(root: Path, item_id: str, epk_value: Any, tier: Any,
                       now: Optional[float] = None) -> Optional[Dict[str, Any]]:
    """供 /api/video-upscale/file 使用：按 manifest 的 epk+tier 找未过期缓存文件。"""
    iid = _check_item_id(item_id)
    epk = str(epk_value or "main")
    if epk != "main" and not re.match(r"^[A-Za-z0-9._-]{1,80}$", epk):
        return None
    tier_text = str(tier or "")
    if tier_text not in {f"{t}p" for t in TIERS}:
        return None
    now_ts = _now(now)
    with _LOCK:
        manifest = _read_manifest(_manifest_path(root, iid))
        entries = manifest.get("entries") or {}
    best = None
    for entry in entries.values():
        if not isinstance(entry, dict):
            continue
        if str(entry.get("tier") or "") != tier_text:
            continue
        if str(entry.get("episodeKey") or "") != epk:
            continue
        try:
            expires = float(entry.get("expiresAt") or 0)
        except (TypeError, ValueError):
            expires = 0.0
        if expires <= now_ts:
            continue
        out = _resolve_temp_output(root, entry.get("outputRel"))
        if not out or out.stat().st_size <= 0:
            continue
        if best is None or int(entry.get("createdAt") or 0) > int(best.get("createdAt") or 0):
            best = dict(entry)
    if best is None:
        return None
    best["path"] = str(_resolve_temp_output(root, best.get("outputRel")))
    return best


def _register_entry(root: Path, item_id: str, episode_id: Any, ep_id: str, plan: Dict[str, Any],
                    source_fp: str, output_path: Path, size: int, model_name: str) -> Dict[str, Any]:
    iid = _check_item_id(item_id)
    epk = episode_slug(episode_id)
    key = _entry_key(epk, plan["targetWidth"], plan["targetHeight"], plan["tier"])
    now = int(time.time())
    try:
        output_rel = output_path.resolve().relative_to(_temp_base(root).resolve()).as_posix()
    except (OSError, ValueError) as exc:
        raise UpscaleError("缓存文件路径越界") from exc
    entry = {
        "episodeKey": epk,
        "episodeId": str(ep_id or ""),
        "tier": plan["tier"],
        "tierLabel": plan["tierLabel"],
        "shortEdge": plan.get("shortEdge") or 0,
        "targetWidth": int(plan["targetWidth"]),
        "targetHeight": int(plan["targetHeight"]),
        "sourceFingerprint": str(source_fp or ""),
        "outputRel": output_rel,
        "size": int(size),
        "modelName": str(model_name or ""),
        "createdAt": now,
        "expiresAt": now + CACHE_TTL_SECONDS,
    }
    with _LOCK:
        manifest = _read_manifest(_manifest_path(root, iid))
        old = manifest["entries"].get(key)
        manifest["entries"][key] = entry
        if isinstance(old, dict) and old.get("outputRel") and old.get("outputRel") != output_rel:
            old_path = _resolve_temp_output(root, old.get("outputRel"))
            if old_path:
                try:
                    old_path.unlink()
                except OSError:
                    pass
        if not manifest.get("createdAt"):
            manifest["createdAt"] = now
        _write_manifest(root, iid, manifest)
    result = dict(entry)
    result["path"] = str(output_path.resolve())
    result["episodeKey"] = epk
    return result


def _remove_expired_entry(root: Path, item_id: str, key: str, output_rel: Any) -> int:
    removed = 0
    p = _resolve_temp_output(root, output_rel)
    if p:
        try:
            p.unlink()
            removed += 1
        except OSError:
            pass
    return removed


def cleanup_expired(root: Path, now: Optional[float] = None) -> Dict[str, Any]:
    """进入目录时清理 >24h 的残留（过期缓存、孤儿 work 目录）。"""
    now_ts = _now(now)
    cutoff_ts = now_ts - CACHE_TTL_SECONDS
    base = _temp_base(root)
    if not base.is_dir():
        return {"removedEntries": 0, "removedDirs": 0}
    removed_entries = 0
    removed_dirs = 0
    with _LOCK:
        active = set(_ACTIVE)
        # 1) 清单中的过期条目
        try:
            manifests = list(base.glob("*.json"))
        except OSError:
            manifests = []
        for manifest_path in manifests:
            item_id = manifest_path.stem
            if item_id in active:
                continue
            manifest = _read_manifest(manifest_path)
            entries = manifest.get("entries") or {}
            if not isinstance(entries, dict):
                entries = {}
            kept: Dict[str, Any] = {}
            changed = False
            for key, entry in entries.items():
                if not isinstance(entry, dict):
                    changed = True
                    continue
                try:
                    expires = float(entry.get("expiresAt") or 0)
                except (TypeError, ValueError):
                    expires = 0.0
                out = _resolve_temp_output(root, entry.get("outputRel"))
                if expires > now_ts and out:
                    kept[key] = entry
                else:
                    removed_entries += _remove_expired_entry(root, item_id, key, entry.get("outputRel"))
                    changed = True
            if kept:
                if changed:
                    manifest["entries"] = kept
                    try:
                        _write_manifest(root, item_id, manifest)
                    except OSError:
                        pass
            else:
                try:
                    manifest_path.unlink()
                except OSError:
                    pass
        # 2) 孤儿目录（崩溃/失败残留）：按目录最后修改时间超过 TTL 清理
        try:
            children = list(base.iterdir())
        except OSError:
            children = []
        for child in children:
            if not child.is_dir() or child.name in active:
                continue
            try:
                age_stamp = child.stat().st_mtime
            except OSError:
                continue
            if age_stamp < cutoff_ts:
                try:
                    shutil.rmtree(child, ignore_errors=True)
                    removed_dirs += 1
                except OSError:
                    pass
                continue
            # 目录整体较新但其中混有旧残留：删旧文件；不删当前正在写入的单帧文件
            try:
                for item in sorted(child.rglob("*"), key=lambda p: len(p.parts), reverse=True):
                    try:
                        if item.is_file() and item.stat().st_mtime < cutoff_ts:
                            item.unlink()
                        elif item.is_dir():
                            try:
                                if not any(item.iterdir()):
                                    item.rmdir()
                            except OSError:
                                pass
                    except OSError:
                        continue
            except OSError:
                pass
    return {"removedEntries": removed_entries, "removedDirs": removed_dirs}


@contextmanager
def _active_item(item_id: str):
    with _LOCK:
        _ACTIVE[item_id] = int(_ACTIVE.get(item_id) or 0) + 1
    try:
        yield
    finally:
        with _LOCK:
            left = int(_ACTIVE.get(item_id) or 0) - 1
            if left <= 0:
                _ACTIVE.pop(item_id, None)
            else:
                _ACTIVE[item_id] = left


@contextmanager
def _run_slot(cancel_event: Any = None):
    """AI 超分同时只跑一条流水线（单卡 sd-cli 单帧，不抢显存）。"""
    got = False
    while not got:
        if _RUN_LOCK.acquire(timeout=0.2):
            got = True
        elif cancel_event is not None and cancel_event.is_set():
            raise vo.OptimizationCancelled("job cancelled")
    try:
        yield
    finally:
        try:
            _RUN_LOCK.release()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# 子进程 / PNG 流
# ---------------------------------------------------------------------------

def _kill_process(proc: Optional[subprocess.Popen]) -> None:
    if proc is None:
        return
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
                try:
                    proc.wait(timeout=2)
                except Exception:
                    pass
    except Exception:
        pass


def _drain_stream(stream: Any, sink: bytearray, limit: int = 16384) -> None:
    try:
        while True:
            block = stream.read(4096)
            if not block:
                break
            sink.extend(block)
            if len(sink) > limit:
                del sink[: len(sink) - limit]
    except Exception:
        pass
    finally:
        try:
            stream.close()
        except Exception:
            pass


def _run_tool(cmd: List[str], timeout: int, cancel_event: Any = None) -> Tuple[int, str]:
    """跑一次性子进程；可取消、可超时；stdout 丢弃，stderr 留末尾。"""
    proc: Optional[subprocess.Popen] = None
    tail = bytearray()
    try:
        proc = subprocess.Popen(
            cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE, creationflags=_CREATE_NO_WINDOW,
        )
        thread = threading.Thread(target=_drain_stream, args=(proc.stderr, tail), daemon=True)
        thread.start()
        started = time.monotonic()
        while proc.poll() is None:
            if cancel_event is not None and cancel_event.is_set():
                _kill_process(proc)
                raise vo.OptimizationCancelled("job cancelled")
            if timeout and time.monotonic() - started > timeout:
                _kill_process(proc)
                raise UpscaleError(f"外部进程超时（>{timeout}s）")
            time.sleep(0.05)
        thread.join(timeout=2)
        return int(proc.returncode if proc.returncode is not None else -1), _tail_text(bytes(tail))
    finally:
        _kill_process(proc)


def _read_exact(stream: Any, size: int) -> Optional[bytes]:
    if size <= 0:
        return b""
    chunks: List[bytes] = []
    remaining = size
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            return None
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def _iter_png_stream(stream: Any) -> Iterator[bytes]:
    """从 FFmpeg image2pipe 输出按 PNG chunk 解析单帧字节（一次一块，不缓存整片）。

    image2pipe 的每一帧都以 PNG 签名开头，签名后的 chunk 一直到 IEND 为止。
    """
    sig = _read_exact(stream, 8)
    while sig:
        if sig != _PNG_SIG:
            raise UpscaleError("FFmpeg 帧流不是 PNG 数据")
        current = bytearray(sig)
        while True:
            head = _read_exact(stream, 8)
            if head is None:
                return
            try:
                length, chunk_type = struct.unpack(">I4s", head)
            except struct.error as exc:
                raise UpscaleError("PNG 帧流损坏") from exc
            if length > _MAX_PNG_FRAME:
                raise UpscaleError("单帧 PNG 超过内存保护上限")
            data = _read_exact(stream, length) if length else b""
            if data is None:
                raise UpscaleError("PNG 帧流提前结束")
            crc = _read_exact(stream, 4)
            if crc is None:
                raise UpscaleError("PNG 帧流提前结束")
            current += head
            current += data
            current += crc
            if chunk_type == b"IEND":
                yield bytes(current)
                break
        sig = _read_exact(stream, 8)


def _wait_process(proc: subprocess.Popen, timeout: int, cancel_event: Any = None,
                  label: str = "外部进程") -> int:
    started = time.monotonic()
    while proc.poll() is None:
        if cancel_event is not None and cancel_event.is_set():
            _kill_process(proc)
            raise vo.OptimizationCancelled("job cancelled")
        if timeout and time.monotonic() - started > timeout:
            _kill_process(proc)
            raise UpscaleError(f"{label}超时（>{timeout}s）")
        time.sleep(0.05)
    return int(proc.returncode if proc.returncode is not None else -1)


# ---------------------------------------------------------------------------
# 主流程：FFmpeg 流式解帧 → sd-cli 单帧 → FFmpeg 流式合成
# ---------------------------------------------------------------------------

def upscale_file(
    root: Path,
    source_path: Path,
    item_id: str,
    episode_id: str,
    probe: Dict[str, Any],
    plan: Dict[str, Any],
    *,
    cancel_event: Any = None,
    progress: Any = None,
) -> Dict[str, Any]:
    root = Path(root)
    source_path = Path(source_path)
    iid = _check_item_id(item_id)
    epk = episode_slug(episode_id)
    if not source_path.is_file():
        raise UpscaleError("原视频文件不存在")
    if not plan.get("needed"):
        return {"ok": True, "status": "native", "code": "NATIVE_SUFFICIENT",
                "message": "源分辨率已满足当前显示，无需 AI 超分"}
    engine = discover_engine(root)
    if not engine.get("model"):
        raise UpscaleModelMissing("未配置超分模型")
    if not engine.get("cli"):
        raise UpscaleError("超分引擎不可用（未找到 sd-cli.exe）")
    tools = _ffmpeg_paths(root)
    ffmpeg = tools.get("ffmpeg")
    if not ffmpeg:
        raise UpscaleError("FFmpeg 不可用，AI 超分不可用")
    try:
        stat = source_path.stat()
    except OSError as exc:
        raise UpscaleError("原视频文件不可读") from exc
    source_fp = f"{stat.st_mtime_ns}:{stat.st_size}"
    target_w = int(plan["targetWidth"])
    target_h = int(plan["targetHeight"])
    tier = str(plan["tier"])
    label = str(plan.get("tierLabel") or tier)
    model_scale = max(1, int(engine.get("scale") or DEFAULT_MODEL_SCALE))
    # 单帧输入先规整到 target/模型倍率，sd-cli 输出即目标尺寸；避免 8K 中间帧占显存。
    pre_w = _even(target_w / float(model_scale))
    pre_h = _even(target_h / float(model_scale))
    fps = float(probe.get("fps") or 30.0)
    fps_txt = ("%.6f" % fps).rstrip("0").rstrip(".")
    duration = float(probe.get("duration") or 0.0)
    total_frames = max(1, int(round(duration * fps))) if duration > 0 else 0
    frame_timeout = max(30, int(engine.get("frameTimeout") or DEFAULT_FRAME_TIMEOUT))
    has_audio = bool(probe.get("audioCodecs"))

    temp_base = _temp_base(root)
    item_dir = temp_base / iid
    work_dir = item_dir / ("work_" + uuid.uuid4().hex[:10])
    frame_in = work_dir / "frame_in.png"
    frame_out = work_dir / "frame_out.png"
    audio_path = work_dir / "audio.mka"
    work_out = work_dir / "out.mp4"
    final_dir = item_dir / epk
    final_path = final_dir / f"{tier}_{target_w}x{target_h}.mp4"

    def report(fraction: float, phase: str) -> None:
        if progress is None:
            return
        try:
            progress(max(0.0, min(1.0, float(fraction))), str(phase))
        except Exception:
            pass

    extractor: Optional[subprocess.Popen] = None
    composer: Optional[subprocess.Popen] = None
    ext_tail = bytearray()
    comp_tail = bytearray()
    ext_thread = comp_thread = None
    frames = 0
    with _run_slot(cancel_event), _active_item(iid):
        try:
            work_dir.mkdir(parents=True, exist_ok=True)
            report(0.01, f"准备 {label}")
            # 1) 音频先单独 -c:a copy 抽到 mka（视频流走管道，不落全片帧）
            if has_audio:
                audio_cmd = [
                    ffmpeg, "-hide_banner", "-y", "-nostats", "-loglevel", "error",
                    "-i", str(source_path), "-vn", "-map", "0:a:0",
                    "-c:a", "copy", str(audio_path),
                ]
                rc, tail = _run_tool(audio_cmd, max(60, min(frame_timeout, 600)), cancel_event)
                if rc != 0 or not audio_path.is_file() or audio_path.stat().st_size <= 0:
                    raise UpscaleError("音频提取失败（-c:a copy）" + (("：" + tail) if tail else ""))
            if cancel_event is not None and cancel_event.is_set():
                raise vo.OptimizationCancelled("job cancelled")

            # 2) 合成器先起：stdin 收单帧 PNG，音频 -c:a copy，libx264 veryfast crf20
            comp_cmd = [
                ffmpeg, "-hide_banner", "-y", "-nostats", "-loglevel", "error",
                "-f", "image2pipe", "-vcodec", "png", "-framerate", fps_txt, "-i", "pipe:0",
            ]
            if has_audio:
                comp_cmd += ["-i", str(audio_path)]
            comp_cmd += ["-map", "0:v:0"]
            if has_audio:
                comp_cmd += ["-map", "1:a:0", "-c:a", "copy", "-shortest"]
            comp_cmd += [
                "-vf", f"scale={target_w}:{target_h}:flags=lanczos,setsar=1",
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "20",
                "-pix_fmt", "yuv420p", "-r", fps_txt, "-movflags", "+faststart",
                str(work_out),
            ]
            composer = subprocess.Popen(
                comp_cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE, creationflags=_CREATE_NO_WINDOW,
            )
            comp_thread = threading.Thread(target=_drain_stream, args=(composer.stderr, comp_tail), daemon=True)
            comp_thread.start()

            # 3) 解帧器：FFmpeg 流式 PNG 到 stdout；只写当前一帧到磁盘
            vf = f"fps={fps_txt},scale={pre_w}:{pre_h}:flags=lanczos,setsar=1"
            ext_cmd = [
                ffmpeg, "-hide_banner", "-y", "-nostats", "-loglevel", "error",
                "-i", str(source_path), "-map", "0:V:0", "-an", "-sn", "-dn",
                "-vf", vf, "-f", "image2pipe", "-vcodec", "png", "pipe:1",
            ]
            extractor = subprocess.Popen(
                ext_cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, creationflags=_CREATE_NO_WINDOW,
            )
            ext_thread = threading.Thread(target=_drain_stream, args=(extractor.stderr, ext_tail), daemon=True)
            ext_thread.start()
            sd_cmd_base = [
                str(engine["cli"]), "--mode", "upscale", "--upscale-model", str(engine["model"]),
            ]
            if engine.get("backend"):
                sd_cmd_base += ["--backend", str(engine["backend"])]
            for png_bytes in _iter_png_stream(extractor.stdout):
                if cancel_event is not None and cancel_event.is_set():
                    raise vo.OptimizationCancelled("job cancelled")
                try:
                    frame_in.write_bytes(png_bytes)
                except OSError as exc:
                    raise UpscaleError("写当前帧失败") from exc
                try:
                    frame_out.unlink()
                except OSError:
                    pass
                rc, tail = _run_tool(
                    sd_cmd_base + ["-i", str(frame_in), "-o", str(frame_out)],
                    frame_timeout, cancel_event,
                )
                if rc != 0:
                    raise UpscaleError(f"AI 超分单帧失败（sd-cli 退出码 {rc}）" + (("：" + tail) if tail else ""))
                try:
                    out_bytes = frame_out.read_bytes() if frame_out.is_file() else b""
                except OSError:
                    out_bytes = b""
                if not out_bytes.startswith(_PNG_SIG) or len(out_bytes) <= 8:
                    raise UpscaleError("AI 超分单帧没有有效 PNG 输出")
                if composer is None or composer.stdin is None:
                    raise UpscaleError("合成器未启动")
                try:
                    composer.stdin.write(out_bytes)
                    composer.stdin.flush()
                except (BrokenPipeError, OSError) as exc:
                    raise UpscaleError("合成器提前退出（输出管道中断）") from exc
                frames += 1
                if total_frames:
                    frac = 0.05 + 0.90 * min(1.0, frames / float(total_frames))
                else:
                    frac = 0.05 + 0.85 * (1.0 - 1.0 / (1.0 + frames / 300.0))
                report(frac, f"AI 超分 {label}（第 {frames} 帧）")
            if frames <= 0:
                raise UpscaleError("没有从原片解出任何视频帧")
            ext_rc = _wait_process(extractor, frame_timeout, cancel_event, "解帧")
            if ext_rc != 0:
                raise UpscaleError(f"拆帧失败（FFmpeg 退出码 {ext_rc}）" + (("：" + _tail_text(bytes(ext_tail))) if ext_tail else ""))
            try:
                composer.stdin.close()
            except Exception:
                pass
            report(0.97, f"合成 {label}")
            comp_rc = _wait_process(composer, frame_timeout, cancel_event, "合成")
            if comp_rc != 0 or not work_out.is_file() or work_out.stat().st_size <= 0:
                raise UpscaleError(f"合成失败（FFmpeg 退出码 {comp_rc}）" + (("：" + _tail_text(bytes(comp_tail))) if comp_tail else ""))
            # 4) 落缓存 + 校验目标尺寸
            try:
                out_probe = vo.probe_media(work_out, root, timeout=max(30, min(120, frame_timeout)))
            except Exception:
                out_probe = {}
            ow, oh = int(out_probe.get("width") or 0), int(out_probe.get("height") or 0)
            if ow != target_w or oh != target_h:
                raise UpscaleError(f"超分输出尺寸不符：期望 {target_w}x{target_h}，实际 {ow}x{oh}")
            final_dir.mkdir(parents=True, exist_ok=True)
            try:
                os.replace(work_out, final_path)
                final_used = final_path
            except OSError:
                final_used = final_dir / f"{tier}_{target_w}x{target_h}_{uuid.uuid4().hex[:8]}.mp4"
                os.replace(work_out, final_used)
            size = final_used.stat().st_size
            entry = _register_entry(root, iid, episode_id, episode_id, plan, source_fp,
                                    final_used, size, engine["model"].name)
            report(1.0, f"完成 {label}")
            return {
                "ok": True,
                "status": "done",
                "tier": tier,
                "tierLabel": label,
                "targetWidth": target_w,
                "targetHeight": target_h,
                "preWidth": pre_w,
                "preHeight": pre_h,
                "frames": frames,
                "createdAt": entry["createdAt"],
                "expiresAt": entry["expiresAt"],
                "size": size,
                "outputRel": entry["outputRel"],
                "cachedPath": str(final_used),
                "episodeKey": epk,
                "episodeId": str(episode_id or ""),
                "modelName": engine["model"].name,
            }
        except vo.OptimizationCancelled:
            raise
        except UpscaleError:
            raise
        except Exception as exc:
            raise UpscaleError(f"AI 超分失败：{type(exc).__name__}: {str(exc)[:160]}") from exc
        finally:
            # 结束/取消/失败都清理工作目录（只留完成的缓存 mp4）
            for proc in (extractor, composer):
                _kill_process(proc)
            for thread in (ext_thread, comp_thread):
                try:
                    if thread is not None:
                        thread.join(timeout=1.5)
                except Exception:
                    pass
            try:
                shutil.rmtree(work_dir, ignore_errors=True)
            except Exception:
                pass
