#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""图片角色卡编解码 / 安全核验模块（契约 §1~§3）。

职责边界：
- 字节 / 像素 / chunk 上限与 PIL 二次核验（防压缩炸弹、坏图、非角色图片）；
- JPEG 内嵌角色卡解析预留（COM 注释 + 标准 base64 JSON）；
- 服务端测试 / 复用用的 PNG、WebP chunk 构造与封面准备；
- **不把 JSON 画进像素**：角色卡内容只进元数据 chunk，封面像素由真实图片生成。

本模块不写任何书库文件；落库路径由 ``local_library`` 负责。
"""

from __future__ import annotations

import base64
import hashlib
import io
import json
import struct
from typing import Any, Dict, List, Optional, Tuple

# ---------------------------------------------------------------------------
# 安全上限（与 card_formats.py 保持镜像；改一处须同步另一处）
# ---------------------------------------------------------------------------
MAX_IMAGE_BYTES = 16 * 1024 * 1024          # 单张图片 16 MiB
MAX_CHUNK_BYTES = 2 * 1024 * 1024          # 单个内嵌 chunk 2 MiB
MAX_ZLIB_OUTPUT = 32 * 1024 * 1024          # zlib 解压后 32 MiB
MAX_IMAGE_PIXELS = 4096 * 4096             # 解码像素总数上限
COVER_MAX_SIDE = 512                        # 封面最长边（留作后续重编码用）

_PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
_JPEG_MAGIC = b"\xff\xd8\xff"


def detect_kind(data: bytes) -> Optional[str]:
    """按魔数判定图片格式：``png / webp / jpeg``；非图片返回 None。"""
    if not data:
        return None
    if data[:8] == _PNG_MAGIC:
        return "png"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "webp"
    if data[:3] == _JPEG_MAGIC:
        return "jpeg"
    return None


def verify_image(data: bytes) -> Dict[str, Any]:
    """PIL 二次核验：可解码、格式已知、像素总数未超限。

    返回 ``{"format", "size": (w, h), "pixels"}``；失败抛 ``ValueError``。
    不渲染、不重编码；仅做打开 + verify + 尺寸核验。
    """
    if not data:
        raise ValueError("空图片")
    if len(data) > MAX_IMAGE_BYTES:
        raise ValueError("图片超过大小上限（%d MiB）" % (MAX_IMAGE_BYTES // 1024 // 1024))
    try:
        from PIL import Image
    except Exception as exc:  # pragma: no cover - PIL 缺失时拒绝解码，不静默放行
        raise ValueError("图像解码模块不可用：%s" % type(exc).__name__)
    Image.MAX_IMAGE_PIXELS = MAX_IMAGE_PIXELS
    try:
        with Image.open(io.BytesIO(data)) as img:
            img.verify()
        with Image.open(io.BytesIO(data)) as img:
            w, h = img.size
            pixels = w * h
    except Exception as exc:
        raise ValueError("图片解码失败：%s" % type(exc).__name__)
    if pixels > MAX_IMAGE_PIXELS:
        raise ValueError("图片像素超过上限（%d 像素）" % MAX_IMAGE_PIXELS)
    return {"format": img.format or detect_kind(data), "size": (w, h), "pixels": pixels}


def _decode_payload(value: bytes) -> Optional[Dict[str, Any]]:
    if not value:
        return None
    try:
        decoded = base64.b64decode(value)
        obj = json.loads(decoded.decode("utf-8"))
    except Exception:
        return None
    return obj if isinstance(obj, dict) else None


# ---------------------------------------------------------------------------
# JPEG 内嵌解析（COM 注释段；EXIF UserComment / APP13 为预留扩展位）
# ---------------------------------------------------------------------------

def decode_jpeg_card(data: bytes) -> Optional[Dict[str, Any]]:
    """从 JPEG 注释段（COM / APP13）提取 base64 JSON 角色卡对象。

    标准 Tavern JPEG 较少见；EXIF UserComment 与 APP13 Stipple 完整解析列为后续扩展。
    解析不到返回 None，由上层给出可读 400 错误，不伪造字段。
    """
    if not data or data[:3] != _JPEG_MAGIC:
        return None
    i = 2
    n = len(data)
    candidates: List[bytes] = []
    while i + 1 < n:
        if data[i] != 0xFF:
            i += 1
            continue
        marker = data[i + 1]
        if marker in (0xD8, 0xD9):
            i += 2
            continue
        if 0xD0 <= marker <= 0xD7:
            i += 2
            continue
        if i + 4 > n:
            break
        seg_len = int.from_bytes(data[i + 2:i + 4], "big")
        if seg_len < 2 or i + 2 + seg_len > n:
            break
        seg = data[i + 4:i + 2 + seg_len]
        if marker in (0xFE, 0xED):  # COM / APP13 注释
            candidates.append(seg)
        i += 2 + seg_len
    for seg in candidates:
        obj = _decode_payload(seg.strip())
        if obj is not None:
            return obj
    return None


# ---------------------------------------------------------------------------
# PNG / WebP chunk 构造（测试与服务端复用；JSON 只进元数据，不进像素）
# ---------------------------------------------------------------------------

def _png_chunk(ctype: bytes, body: bytes) -> bytes:
    chunk = ctype + body
    crc = struct.pack(">I", _crc32(chunk))
    return struct.pack(">I", len(body)) + chunk + crc


def _crc32(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0xEDB88320 if crc & 1 else 0)
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF


def prepare_cover(data: bytes) -> Tuple[bytes, str]:
    """核验封面字节并返回 ``(原始字节, 扩展名)``；扩展名跟真实解码格式走。

    PNG 复用视觉字节；WebP/JPEG 核验后保留原格式，不把 WebP/JPEG 字节命名为 .png。
    """
    kind = detect_kind(data)
    if kind is None:
        raise ValueError("不是可识别的图片格式")
    verify_image(data)
    ext = {"png": "png", "webp": "webp", "jpeg": "jpg"}[kind]
    return data, ext


def content_sha256(data: bytes) -> str:
    """稳定内容哈希（直传落地文件名用）。"""
    return hashlib.sha256(data).hexdigest()
