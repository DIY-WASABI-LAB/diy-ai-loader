"""本地视频字幕发现与格式转换。

支持：
- 与视频同目录（或同目录 subs/subtitles 子目录）同名的外挂字幕；
- SRT -> WebVTT 的内存转换（无外部工具）；
- ASS/SSA -> WebVTT（需要 FFmpeg，由调用方传入可执行文件）；
- 语言后缀识别（movie.zh.srt / movie.en.vtt / movie.chs.ass 等）。

本模块不下载网络字幕，也不做语音识别；内嵌字幕的枚举/提取由 video_optimizer 负责。
"""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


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


SUBTITLE_EXTS = {".vtt", ".srt", ".ass", ".ssa"}

# 常见语言码/别名 -> 规范语言码。值仅作为内部匹配，展示名由 LANGUAGE_NAMES 决定。
_LANG_ALIASES = {
    "zh": "zh", "zho": "zh", "chi": "zh", "cn": "zh", "chinese": "zh", "中文": "zh",
    "zh-cn": "zh-cn", "zh-hans": "zh-hans", "zh-sg": "zh-sg", "chs": "zh-cn",
    "简体": "zh-cn", "简体中文": "zh-cn", "简中": "zh-cn",
    "zh-tw": "zh-tw", "zh-hk": "zh-hk", "zh-hant": "zh-hant", "cht": "zh-tw",
    "繁體": "zh-tw", "繁体中文": "zh-tw", "繁體中文": "zh-tw", "繁中": "zh-tw",
    "en": "en", "eng": "en", "english": "en", "英语": "en", "英文": "en",
    "ja": "ja", "jp": "ja", "jpn": "ja", "japanese": "ja", "日语": "ja", "日文": "ja", "日本語": "ja",
    "ko": "ko", "kor": "ko", "korean": "ko", "韩语": "ko", "韩文": "ko", "한국어": "ko",
    "fr": "fr", "fre": "fr", "fra": "fr", "french": "fr",
    "de": "de", "ger": "de", "deu": "de", "german": "de",
    "es": "es", "spa": "es", "spanish": "es",
    "pt": "pt", "por": "pt", "portuguese": "pt",
    "ru": "ru", "rus": "ru", "russian": "ru",
    "it": "it", "ita": "it", "italian": "it",
    "ar": "ar", "ara": "ar", "arabic": "ar",
    "th": "th", "tha": "th", "thai": "th",
    "vi": "vi", "vie": "vi", "vietnamese": "vi",
    "id": "id", "ind": "id", "indonesian": "id",
    "ms": "ms", "may": "ms", "msa": "ms", "malay": "ms",
}

LANGUAGE_NAMES = {
    "zh": "中文", "zh-cn": "简体中文", "zh-hans": "简体中文", "zh-sg": "简体中文",
    "zh-tw": "繁體中文", "zh-hk": "繁體中文", "zh-hant": "繁體中文",
    "en": "English", "ja": "日本語", "ko": "한국어", "fr": "Français", "de": "Deutsch",
    "es": "Español", "pt": "Português", "ru": "Русский", "it": "Italiano",
    "ar": "العربية", "th": "ไทย", "vi": "Tiếng Việt", "id": "Bahasa Indonesia", "ms": "Bahasa Melayu",
    "und": "默认字幕",
}


def language_label(code: str, fallback: str = "") -> str:
    key = str(code or "").strip().lower().replace("_", "-")
    if key in LANGUAGE_NAMES:
        return LANGUAGE_NAMES[key]
    if "-" in key:
        base = key.split("-", 1)[0]
        if base in LANGUAGE_NAMES:
            return LANGUAGE_NAMES[base]
    return fallback or (key if key and key != "und" else "默认字幕")


def normalize_language(code: str) -> str:
    key = str(code or "").strip().lower().replace("_", "-")
    if key in _LANG_ALIASES:
        return _LANG_ALIASES[key]
    if "-" in key and key.split("-", 1)[0] in _LANG_ALIASES:
        return _LANG_ALIASES[key.split("-", 1)[0]]
    return key or "und"


def _language_from_suffix(suffix: str) -> Tuple[str, str]:
    raw = str(suffix or "").strip(" ._-[]()")
    if not raw:
        return "und", "默认字幕"
    low = raw.lower()
    if low in _LANG_ALIASES:
        code = _LANG_ALIASES[low]
        return code, language_label(code)
    tokens = [tok for tok in re.split(r"[._\-\s\[\]()]+", raw) if tok]
    for token in reversed(tokens):
        low_token = token.lower()
        if low_token in _LANG_ALIASES:
            code = _LANG_ALIASES[low_token]
            return code, language_label(code)
    # 语言后可能有 forced/sdh/hi 等标记；优先使用规范化后的未知标签本身。
    return "und", raw


def _read_text(path: Path) -> str:
    data = path.read_bytes()
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return data.decode("utf-16", errors="replace").lstrip("\ufeff")
    for enc in ("utf-8-sig", "gb18030", "cp1252"):
        try:
            return data.decode(enc)
        except UnicodeDecodeError:
            continue
    return data.decode("utf-8", errors="replace")


def srt_to_vtt(text: str) -> str:
    """把 SRT 文本转为 WebVTT。只转换时间轴分隔符与结构，不做翻译。"""
    raw = str(text or "").replace("\r\n", "\n").replace("\r", "\n").lstrip("\ufeff")
    lines = raw.split("\n")
    out: List[str] = ["WEBVTT", ""]
    i = 0
    while i < len(lines):
        line = lines[i].strip()
        if not line:
            i += 1
            continue
        # 常见 SRT：序号行 + 时间轴行；也有省略序号的文件。
        if re.fullmatch(r"\d+", line) and i + 1 < len(lines) and "-->" in lines[i + 1]:
            i += 1
            line = lines[i].strip()
        if "-->" not in line:
            i += 1
            continue
        out.append(line.replace(",", "."))
        i += 1
        while i < len(lines) and lines[i].strip() != "":
            out.append(lines[i].rstrip())
            i += 1
        out.append("")
    return "\n".join(out).rstrip() + "\n"


def vtt_bytes_from_sidecar(path: Path, fmt: str, ffmpeg: Optional[str] = None, timeout: int = 120) -> bytes:
    """读取外挂字幕并返回 WebVTT 字节。ASS/SSA 需要 FFmpeg。"""
    fmt = str(fmt or path.suffix).lower().lstrip(".")
    if fmt == "vtt":
        text = _read_text(path)
        if not re.match(r"^\ufeff?WEBVTT\b", text, re.I):
            text = "WEBVTT\n\n" + text
        return (text.lstrip("\ufeff").rstrip() + "\n").encode("utf-8")
    if fmt == "srt":
        return srt_to_vtt(_read_text(path)).encode("utf-8")
    if fmt in ("ass", "ssa"):
        if not ffmpeg:
            raise RuntimeError("FFmpeg 不可用，无法转换 ASS/SSA 字幕")
        cmd = [
            ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
            "-i", str(path), "-c:s", "webvtt", "-f", "webvtt", "-",
        ]
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, check=False,
                              **_no_window_kwargs())
        if proc.returncode != 0 or not (proc.stdout or b"").strip():
            detail = (proc.stderr or b"").decode("utf-8", errors="replace").strip().splitlines()
            raise RuntimeError(detail[-1] if detail else "ASS/SSA 字幕转换失败")
        return proc.stdout
    raise ValueError("unsupported subtitle format")


def discover_sidecars(video_path: Path) -> List[Dict[str, Any]]:
    """发现视频同名外挂字幕。

    搜索位置：视频同目录以及同目录的 subs/ subtitles/ 子目录。文件名必须是
    `<video-stem>.<lang>.<ext>` 或 `<video-stem>.<ext>`。
    """
    video_path = Path(video_path)
    base = video_path.stem
    base_lower = base.lower()
    seen = set()
    items: List[Dict[str, Any]] = []
    folders = [("同目录", video_path.parent)]
    for name in ("subs", "subtitles"):
        folder = video_path.parent / name
        if folder.is_dir():
            folders.append((name, folder))
    for source_label, folder in folders:
        try:
            candidates = sorted(folder.iterdir(), key=lambda p: p.name.lower())
        except OSError:
            continue
        for cand in candidates:
            try:
                if not cand.is_file() or cand.suffix.lower() not in SUBTITLE_EXTS:
                    continue
            except OSError:
                continue
            stem_lower = cand.stem.lower()
            if stem_lower == base_lower:
                suffix = ""
            elif stem_lower.startswith(base_lower + "."):
                suffix = cand.stem[len(base):]
            else:
                continue
            key = str(cand.resolve()).lower()
            if key in seen:
                continue
            seen.add(key)
            lang, label = _language_from_suffix(suffix)
            items.append({
                "path": cand,
                "format": cand.suffix.lower().lstrip("."),
                "language": lang,
                "label": label,
                "suffix": suffix,
                "source": "sidecar",
                "sourceLabel": source_label,
            })
    items.sort(key=lambda x: (0 if x["sourceLabel"] == "同目录" else 1, x["language"], x["path"].name.lower()))
    return items
