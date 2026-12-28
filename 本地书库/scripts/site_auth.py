#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""通用站点登录凭证存储。

按入口网址保存 Cookie / Token / 自定义请求头，供角色卡、小说、影视等爬虫复用。
凭证仅保存在本机 data/site-auth.json；对外快照只返回“是否已配置”，不回显敏感值。
"""
from __future__ import annotations

import json
import os
import re
import sys
import threading
import time
from pathlib import Path
from urllib.parse import urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
AUTH_FILE = DATA / "site-auth.json"
LOCK = threading.RLock()

MAX_SECRET = 20000
MAX_HEADER_NAME = 80
MAX_NOTE = 300


def _read():
    try:
        obj = json.loads(AUTH_FILE.read_text(encoding="utf-8"))
    except Exception:
        return {"version": 1, "updatedAt": 0, "auth": {}}
    if not isinstance(obj, dict) or not isinstance(obj.get("auth"), dict):
        return {"version": 1, "updatedAt": 0, "auth": {}}
    return obj


def _write(obj):
    DATA.mkdir(parents=True, exist_ok=True)
    obj["updatedAt"] = int(time.time())
    tmp = AUTH_FILE.with_name(AUTH_FILE.name + ".%d.tmp" % os.getpid())
    tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    tmp.replace(AUTH_FILE)
    # B3-215：站点凭证本机落盘后收紧文件权限（仅属主可读写）；全量加密存储属设计项，另行落地。
    try:
        os.chmod(AUTH_FILE, 0o600)
    except OSError:
        pass


def clean_entry_url(value: str) -> str:
    raw = str(value or "").strip()
    if not raw or not re.match(r"^https?://", raw, re.I):
        return ""
    try:
        p = urlparse(raw)
    except Exception:
        return ""
    if not p.netloc:
        return ""
    path = (p.path or "").rstrip("/")
    return (p.scheme.lower() + "://" + p.netloc.lower() + path).rstrip("/")


def _host_of(url: str) -> str:
    try:
        return (urlparse(str(url or "")).hostname or "").lower().rstrip(".")
    except Exception:
        return ""


def _clean_headers(value):
    if not isinstance(value, dict):
        return {}
    out = {}
    for k, v in value.items():
        name = str(k or "").strip()
        val = str(v or "").strip()
        if not name or not val or len(name) > MAX_HEADER_NAME:
            continue
        if name.lower() in ("cookie", "authorization", "referer", "user-agent"):
            continue
        out[name] = val[:MAX_SECRET]
    return out


def load_auth():
    with LOCK:
        return _read()


def public_auth():
    obj = load_auth()
    out = {}
    for url, rec in (obj.get("auth") or {}).items():
        if not isinstance(rec, dict):
            continue
        has_secret = bool(rec.get("cookie") or rec.get("token") or rec.get("headers"))
        out[url] = {
            "url": url,
            "host": rec.get("host") or _host_of(url),
            "note": str(rec.get("note") or "")[:MAX_NOTE],
            "configured": has_secret,
            "updatedAt": int(rec.get("updatedAt") or 0),
        }
    return out


def save_auth(entry_url: str, cookie: str, token: str, headers: dict | None = None, note: str = ""):
    url = clean_entry_url(entry_url)
    if not url:
        raise ValueError("请输入有效的 http(s) 站点地址")
    cookie = str(cookie or "").strip()[:MAX_SECRET]
    token = str(token or "").strip()[:MAX_SECRET]
    note = str(note or "").strip()[:MAX_NOTE]
    clean_headers = _clean_headers(headers or {})
    if not cookie and not token and not clean_headers:
        raise ValueError("请至少填写 Cookie、Token 或一个自定义请求头")
    with LOCK:
        obj = _read()
        old = obj["auth"].get(url) if isinstance(obj["auth"].get(url), dict) else {}
        rec = {
            "url": url,
            "host": _host_of(url),
            "cookie": cookie or old.get("cookie") or "",
            "token": token or old.get("token") or "",
            "headers": clean_headers or old.get("headers") or {},
            "note": note,
            "updatedAt": int(time.time()),
        }
        obj["auth"][url] = rec
        _write(obj)
    return public_auth().get(url, {})


def delete_auth(entry_url: str):
    url = clean_entry_url(entry_url)
    with LOCK:
        obj = _read()
        obj["auth"].pop(url, None)
        _write(obj)
    return True


def _match(url: str):
    host = _host_of(url)
    if not host:
        return None
    obj = load_auth()
    best = None
    for entry, rec in (obj.get("auth") or {}).items():
        if not isinstance(rec, dict):
            continue
        entry_host = (rec.get("host") or _host_of(entry)).lower().rstrip(".")
        if entry_host and (host == entry_host or host.endswith("." + entry_host)):
            best = rec
            break
    return best


def headers_for(url: str) -> dict:
    """返回该站点应附加的请求头；未配置凭证时返回空字典。"""
    rec = _match(url)
    if not rec:
        return {}
    headers = {}
    cookie = str(rec.get("cookie") or "").strip()
    token = str(rec.get("token") or "").strip()
    if cookie:
        headers["Cookie"] = cookie
    if token:
        if token.lower().startswith("bearer "):
            headers["Authorization"] = token
        else:
            headers["Authorization"] = "Bearer " + token
    for k, v in (rec.get("headers") or {}).items():
        headers[str(k)] = str(v)
    return headers
