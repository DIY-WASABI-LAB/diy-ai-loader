# -*- coding: utf-8 -*-
"""世界书（角色卡关联知识库）后端存储模块。

职责：
    - 定位数据根（复用 ``libroot.get_root``），世界书单文件 ``data/worldbooks.json``；
    - 条目 / 世界书字段归一化（长度、枚举、类型、去重）；
    - 原子写（同目录唯一临时文件 + flush/fsync + ``os.replace``）；
    - 可选外部写锁（serve 传入 ``WRITE_LOCK``）；未传时模块内 ``threading.RLock`` 兜底；
    - 损坏 JSON 安全回落空列表，不抛错。

纯标准库、Python 3.13 兼容；不记录密钥、完整提示词或用户输入。
"""
from __future__ import annotations

import json
import os
import re
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Optional

import libroot

# ---------------------------------------------------------------------------
# 路径与常量
# ---------------------------------------------------------------------------

ROOT, _ROOT_SRC = libroot.get_root(__file__)
WORLDBOOKS_FILE: Path = ROOT / "data" / "worldbooks.json"

_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")
_POSITION_VALUES = {"before", "after", "append"}

_MAX_BOOKS = 200          # 单文件最多世界书数量（与条目上限口径一致）
_MAX_ENTRIES = 200        # 每本世界书最多条目
_MAX_TITLE = 120
_MAX_CONTENT = 20000
_MAX_KEY = 80
_MAX_KEYS = 50
_MAX_DESCRIPTION = 2000
_MAX_TAGS = 20
_MAX_TAG_LEN = 40
_MAX_PRIORITY = 999
_DEFAULT_PRIORITY = 5
_MAX_BOUND_CARDS = 500
_MAX_BOUND_ERR_ID = 80

# 模块内兜底锁；外部传入 lock 时优先使用外部锁。
_internal_lock = threading.RLock()


# ---------------------------------------------------------------------------
# 基础归一化工具
# ---------------------------------------------------------------------------

def _coerce_str(value: Any, limit: int) -> str:
    """把任意值收敛为限长字符串；None / 容器类型给出安全短表示。"""
    if value is None:
        return ""
    if isinstance(value, str):
        text = value
    elif isinstance(value, (dict, list)):
        try:
            text = json.dumps(value, ensure_ascii=False)
        except Exception:
            text = str(value)
    else:
        text = str(value)
    return text.strip()[:limit]


def _coerce_int(value: Any, default: int, low: int, high: int) -> int:
    """收敛为整数并夹到 ``[low, high]``；非法值回落默认值。"""
    try:
        num = int(value)
    except (TypeError, ValueError):
        return default
    return max(low, min(high, num))


def _coerce_tags(value: Any) -> list[str]:
    """标签归一化：去空、去重、限长限数量。"""
    if isinstance(value, str):
        raw = [x for x in re.split(r"[,，、\s]+", value) if x]
    elif isinstance(value, (list, tuple)):
        raw = list(value)
    else:
        raw = []
    out: list[str] = []
    seen: set[str] = set()
    for item in raw:
        tag = _coerce_str(item, _MAX_TAG_LEN)
        if not tag or tag in seen:
            continue
        seen.add(tag)
        out.append(tag)
        if len(out) >= _MAX_TAGS:
            break
    return out


def _split_keys(value: Any) -> list[str]:
    """关键词归一化：list/str 均可，按空白 / 中英文逗号 / 顿号拆分，去重限长。"""
    if isinstance(value, (list, tuple)):
        raw: list[Any] = list(value)
    elif isinstance(value, str):
        raw = [x for x in re.split(r"[,，、\s]+", value) if x]
    else:
        raw = []
    out: list[str] = []
    seen: set[str] = set()
    for item in raw:
        if not isinstance(item, str):
            item = _coerce_str(item, _MAX_KEY)
        key = item.strip()[:_MAX_KEY]
        if not key or key in seen:
            continue
        seen.add(key)
        out.append(key)
        if len(out) >= _MAX_KEYS:
            break
    return out


def normalize_bound_card_ids(
    value: Any,
    existing: Optional[dict[str, Any]] = None,
    valid_card_ids: Optional[set[str]] = None,
    strict: bool = False,
) -> list[str]:
    """归一化世界书绑定的角色卡 id 列表。

    - value 为 None 时：更新沿用既有 boundCardIds（并只保留当前仍存在的卡）；
    - 显式传入（含空数组）以传入为准；
    - 严格模式（保存请求显式携带 boundCardIds）下，非法格式或不存在的卡 id 抛 ValueError；
      非严格模式（读路径/旧数据兼容）丢弃非法项，不抛错；
    - 去重并限制最多 ``_MAX_BOUND_CARDS`` 条。
    """
    if value is None:
        raw = existing.get("boundCardIds") if isinstance(existing, dict) else []
        explicit = False
    else:
        raw = value
        explicit = True

    if isinstance(raw, str):
        raw_items: list[Any] = [x for x in re.split(r"[,，\s]+", raw) if x]
    elif isinstance(raw, (list, tuple)):
        raw_items = list(raw)
    else:
        raw_items = []

    out: list[str] = []
    seen: set[str] = set()
    for item in raw_items:
        if not isinstance(item, str):
            if strict and explicit:
                raise ValueError("绑定的角色卡 id 非法")
            continue
        cid = item.strip()
        if not cid or cid in seen:
            continue
        if not _ID_RE.match(cid) or ".." in cid or "/" in cid or "\\" in cid:
            if strict and explicit:
                raise ValueError("绑定的角色卡 id 非法")
            continue
        if valid_card_ids is not None and cid not in valid_card_ids:
            if strict and explicit:
                raise ValueError("绑定的角色卡不存在：" + cid[:_MAX_BOUND_ERR_ID])
            continue
        seen.add(cid)
        out.append(cid)
        if len(out) >= _MAX_BOUND_CARDS:
            break
    return out


# ---------------------------------------------------------------------------
# 条目 / 世界书归一化
# ---------------------------------------------------------------------------

def normalize_entries(entries: Any) -> list[dict[str, Any]]:
    """归一化世界书条目列表。

    每条合法字段：
        - ``title``：字符串，<=120；
        - ``keys``：list/str，按空白 / 逗号拆分为去重字符串列表，每项 <=80，最多 50；
        - ``content``：字符串，<=20000；
        - ``enabled``：bool，默认 True；
        - ``priority``：int，夹到 0..999，默认 5；
        - ``position``：仅 ``before/after/append``，非法值回落 ``before``。

    非 dict 项丢弃；空标题且空内容项丢弃；最多 200 条。
    """
    if not isinstance(entries, (list, tuple)):
        return []
    out: list[dict[str, Any]] = []
    for raw in entries:
        if not isinstance(raw, dict):
            continue
        title = _coerce_str(raw.get("title"), _MAX_TITLE)
        content = _coerce_str(raw.get("content"), _MAX_CONTENT)
        if not title and not content:
            continue
        keys = _split_keys(raw.get("keys") or raw.get("key") or raw.get("name"))
        enabled = bool(raw.get("enabled", True))
        priority = _coerce_int(raw.get("priority"), _DEFAULT_PRIORITY, 0, _MAX_PRIORITY)
        position = raw.get("position") or "before"
        if position not in _POSITION_VALUES:
            position = "before"
        out.append({
            "title": title,
            "keys": keys,
            "content": content,
            "enabled": enabled,
            "priority": priority,
            "position": position,
        })
        if len(out) >= _MAX_ENTRIES:
            break
    return out


def _new_id() -> str:
    """生成安全新 id：``wb-`` + 10 位十六进制。"""
    return "wb-" + uuid.uuid4().hex[:10]


def normalize_book(payload: Any, existing: Optional[dict[str, Any]] = None,
                   valid_card_ids: Optional[set[str]] = None) -> dict[str, Any]:
    """归一化一本世界书记录。

    - 书名必填（``title`` <=120），缺失 / 空串抛 ``ValueError``；
    - id 走安全白名单 ``^[A-Za-z0-9._-]{1,120}$``；新建时生成 ``wb-<10hex>``；
    - 保留 ``description``(<=2000)、``tags``(list<=20)、``source``；
    - ``entries`` 经 :func:`normalize_entries` 归一化；
    - ``createdAt`` / ``updatedAt`` 为 int 时间戳；更新时沿用既有 ``createdAt``。

    返回字段：``id, title, description, tags, entries, entryCount,
    createdAt, updatedAt, source``。
    """
    if not isinstance(payload, dict):
        raise ValueError("世界书内容必须是对象")

    title = _coerce_str(payload.get("title"), _MAX_TITLE)
    if not title:
        raise ValueError("书名必填")

    raw_id = payload.get("id")
    if raw_id is not None and str(raw_id).strip():
        book_id = str(raw_id).strip()
        if not _ID_RE.match(book_id):
            raise ValueError("世界书 id 非法")
    elif existing and existing.get("id"):
        book_id = str(existing["id"])
    else:
        book_id = _new_id()

    now = int(time.time())
    created_at = now
    if isinstance(existing, dict) and isinstance(existing.get("createdAt"), int):
        created_at = existing["createdAt"]

    description = _coerce_str(payload.get("description"), _MAX_DESCRIPTION)
    tags = _coerce_tags(payload.get("tags"))
    source = _coerce_str(payload.get("source"), 200)
    entries = normalize_entries(payload.get("entries"))
    has_bound_key = "boundCardIds" in payload
    bound_ids = normalize_bound_card_ids(
        payload.get("boundCardIds") if has_bound_key else None,
        existing=existing,
        valid_card_ids=valid_card_ids,
        strict=has_bound_key,
    )

    return {
        "id": book_id,
        "title": title,
        "description": description,
        "tags": tags,
        "entries": entries,
        "entryCount": len(entries),
        "boundCardIds": bound_ids,
        "createdAt": created_at,
        "updatedAt": now,
        "source": source,
    }


# ---------------------------------------------------------------------------
# 读取 / 原子写
# ---------------------------------------------------------------------------

def _load_raw() -> list[dict[str, Any]]:
    """读取原始记录列表；文件缺失或 JSON 损坏时安全回落空列表。"""
    if not WORLDBOOKS_FILE.exists():
        return []
    try:
        with WORLDBOOKS_FILE.open("r", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError, UnicodeDecodeError):
        return []
    if not isinstance(data, list):
        return []
    return [item for item in data if isinstance(item, dict)]


def _atomic_write(records: list[dict[str, Any]]) -> None:
    """原子写：同目录唯一临时文件 + flush/fsync + ``os.replace``。"""
    WORLDBOOKS_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = WORLDBOOKS_FILE.with_name(
        WORLDBOOKS_FILE.name + ".%d.%d.%s.tmp" % (
            os.getpid(), threading.get_ident(), uuid.uuid4().hex[:8])
    )
    try:
        with tmp.open("w", encoding="utf-8", newline="") as fh:
            fh.write(json.dumps(records, ensure_ascii=False, separators=(",", ":")))
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, WORLDBOOKS_FILE)
    except Exception:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise


def _lock_ctx(lock: Any) -> Any:
    """优先外部锁；未传则用模块内兜底 ``RLock``。"""
    return lock if lock is not None else _internal_lock


def _safe_id(book_id: Any) -> Optional[str]:
    """白名单 + 防路径穿越校验；非法返回 None。"""
    if not isinstance(book_id, str):
        return None
    book_id = book_id.strip()
    if not _ID_RE.match(book_id):
        return None
    if ".." in book_id or "/" in book_id or "\\" in book_id:
        return None
    return book_id


# ---------------------------------------------------------------------------
# 对外 CRUD
# ---------------------------------------------------------------------------

def _decorate_record(rec: dict[str, Any]) -> dict[str, Any]:
    """深拷贝记录并为旧数据补全 boundCardIds（只做格式清洗，不校验存在性）。"""
    out = json.loads(json.dumps(rec, ensure_ascii=False))
    out["boundCardIds"] = normalize_bound_card_ids(
        out.get("boundCardIds", []), valid_card_ids=None, strict=False)
    return out


def list_worldbooks() -> list[dict[str, Any]]:
    """返回全部世界书记录（深拷贝，调用方不可改回内部状态）。"""
    with _internal_lock:
        records = _load_raw()
    return [_decorate_record(rec) for rec in records]


def get_worldbook(book_id: Any) -> Optional[dict[str, Any]]:
    """按 id 取单本世界书；不存在或 id 非法返回 None。"""
    safe_id = _safe_id(book_id)
    if safe_id is None:
        return None
    with _internal_lock:
        for rec in _load_raw():
            if rec.get("id") == safe_id:
                return _decorate_record(rec)
    return None


def save_worldbook(payload: Any, lock: Any = None,
                   valid_card_ids: Optional[set[str]] = None) -> dict[str, Any]:
    """新建或更新一本世界书。

    - 带安全 id 且存在：更新既有项；不存在抛 ``ValueError("世界书不存在")``；
    - 不带 id：新建并追加；
    - 记录数超过 ``_MAX_BOOKS`` 时抛 ``ValueError``。
    """
    with _lock_ctx(lock):
        records = _load_raw()
        existing: Optional[dict[str, Any]] = None

        raw_id = payload.get("id") if isinstance(payload, dict) else None
        if raw_id is not None and str(raw_id).strip():
            safe_id = _safe_id(raw_id)
            if safe_id is None:
                raise ValueError("世界书 id 非法")
            for rec in records:
                if rec.get("id") == safe_id:
                    existing = rec
                    break
            if existing is None:
                raise ValueError("世界书不存在")

        record = normalize_book(payload, existing=existing, valid_card_ids=valid_card_ids)

        if existing is not None:
            for idx, rec in enumerate(records):
                if rec.get("id") == record["id"]:
                    records[idx] = record
                    break
        else:
            if len(records) >= _MAX_BOOKS:
                raise ValueError("世界书数量已达上限")
            records.append(record)

        _atomic_write(records)
        return json.loads(json.dumps(record, ensure_ascii=False))


def delete_worldbook(book_id: Any, lock: Any = None) -> bool:
    """删除指定世界书。

    id 走白名单 / 防路径穿越校验；未找到抛 ``ValueError("世界书不存在")``；
    删除成功返回 True。
    """
    safe_id = _safe_id(book_id)
    if safe_id is None:
        raise ValueError("世界书不存在")

    with _lock_ctx(lock):
        records = _load_raw()
        remaining = [rec for rec in records if rec.get("id") != safe_id]
        if len(remaining) == len(records):
            raise ValueError("世界书不存在")
        _atomic_write(remaining)
        return True
