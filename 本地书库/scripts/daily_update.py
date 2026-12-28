#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
每天首次打开离线库时做一次增量更新：
1. 只认后台「抓取网址」：按配置里的 activeUrl 优先、其余网址依次兜底，逐个测接口，选一个可用的；
   一条网址都没配就跳过，不再从任何导航页自动找站；
2. 最近发布抓前 20 页；推荐/纯聊/日榜/周榜/月榜/总榜/自定义/工具/活动
   各抓前 2 页，保证每个顶部入口都是独立增量；
3. 合并进本地索引，并补齐新增角色卡的详情，避免列表里有卡、点开 404。
"""
import json
import os
import re
import sys
import threading
import time
import uuid
from datetime import datetime
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor, as_completed

import os as _os, sys as _sys
_sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "_vendor"))
import requests

# B-27：根目录去硬编码盘符；环境变量优先，否则按脚本上级目录解析。
sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402
ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
APP_PAGES = DATA / "apps-pages"
BOOK_PAGES = DATA / "book-pages"
LOGS = ROOT / "logs"
for d in (DATA, APP_PAGES, BOOK_PAGES, LOGS):
    d.mkdir(parents=True, exist_ok=True)

sys.path.insert(0, str(ROOT / "scripts"))
import crawl  # noqa: E402
try:
    import site_auth  # noqa: E402
except Exception:  # pragma: no cover - 凭证模块缺失时保持公开抓取
    site_auth = None

# 抓取来源唯一入口：后台「抓取网址」写的那份配置（data\crawler-config.json）。
CRAWLER_CONFIG = DATA / "crawler-config.json"
STATE = DATA / "last-daily-update.json"
DOMAIN_STATE = DATA / "active-domain.json"
LOCK = DATA / "daily-update.lock"

HEADERS = {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                  "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.7",
}
TIMEOUT = 12
MAX_APP_PAGES = 20
MAX_BOOK_PAGES = 10


def _auth_headers(url):
    h = dict(HEADERS)
    if site_auth is not None:
        h.update(site_auth.headers_for(url))
    return h
# N5：单响应体大小上限，超限按失败跳过，不全量读入大包。
MAX_BODY_BYTES = 20 * 1024 * 1024


def _read_capped(resp):
    """N5：分块读取并按字节上限截断；超限返回 None。"""
    chunks, size = [], 0
    try:
        for chunk in resp.iter_content(chunk_size=65536):
            if not chunk:
                continue
            size += len(chunk)
            if size > MAX_BODY_BYTES:
                return None
            chunks.append(chunk)
    finally:
        try:
            resp.close()
        except Exception:
            pass
    return b"".join(chunks)


def _json_capped(resp):
    raw = _read_capped(resp)
    if raw is None:
        return None
    try:
        return json.loads(raw.decode("utf-8"))
    except Exception:
        return None


def _rotate_log_file(path):
    # 20261215 修复：日志写前按大小轮转；超 OFFLINE_LIB_LOG_MAX_MB（默认 8MB）则旧文件改名为 .1（仅留一份）。
    try:
        max_mb = float(os.environ.get("OFFLINE_LIB_LOG_MAX_MB", "8") or 8)
        if path.exists() and path.stat().st_size > max_mb * 1024 * 1024:
            backup = path.with_suffix(path.suffix + ".1")
            if backup.exists():
                backup.unlink()
            os.replace(str(path), str(backup))
    except Exception:
        pass


def log(msg):
    line = time.strftime("[%Y-%m-%d %H:%M:%S] ") + str(msg)
    print(line, flush=True)
    log_path = LOGS / "daily-update.log"
    _rotate_log_file(log_path)
    with open(log_path, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def read_json(path, default=None):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except Exception:
        return default


def atomic_json(path, obj):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    # N4：tmp 名带 pid/线程号/随机后缀，对齐 serve.write_json_file，避免并发同写固定 .tmp 踩踏；
    # 写临时文件或 replace 失败时清理残留 tmp。
    tmp = path.with_name(path.name + ".%d.%d.%s.tmp" % (os.getpid(), threading.get_ident(), uuid.uuid4().hex[:8]))
    try:
        tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, path)
    except Exception:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise


def today():
    return datetime.now().strftime("%Y-%m-%d")


def configured_domains():
    """只认后台「抓取网址」：activeUrl 优先，其余网址按列表顺序兜底。

    配置为空 / 全部不是 http(s) 时返回空列表，调用方必须跳过本轮抓取，
    不再从任何导航页或内置示例域名自动找站。
    """
    cfg = read_json(CRAWLER_CONFIG, {}) or {}
    if not isinstance(cfg, dict):
        cfg = {}
    urls = []
    raw_urls = cfg.get("urls")
    if isinstance(raw_urls, list):
        urls = [str(u).strip() for u in raw_urls if isinstance(u, str)]
    active = str(cfg.get("activeUrl") or cfg.get("active_url") or "").strip()
    ordered = []
    for u in ([active] if active else []) + urls:
        u = u.rstrip("/")
        if not u or not re.match(r"^https?://", u, re.I):
            continue
        if u not in ordered:
            ordered.append(u)
    return ordered


def test_base(base):
    try:
        s = requests.Session()
        s.headers.update(HEADERS)
        u = (base + "/go/api/explore/search?keywords=&ranking=recently_published"
             "&page=1&limit=1&order=default&app_type=0&lang=zh-Hans&enable_anonymous=true")
        r = s.get(u, headers=_auth_headers(u), timeout=TIMEOUT, stream=True)
        if r.status_code != 200:
            r.close()
            return None
        obj = _json_capped(r)
        if not isinstance(obj, dict):
            return None
        data = obj.get("data", obj)
        if not isinstance(data.get("apps"), list):
            return None

        # 同时确认小说接口可用，避免选到只能读角色卡的节点。
        rb = s.get(base + "/console/api/books?page=1&limit=1", headers=_auth_headers(base),
                   timeout=TIMEOUT, stream=True)
        if rb.status_code != 200:
            rb.close()
            return None
        bobj = _json_capped(rb)
        if not isinstance(bobj, dict) or not isinstance(bobj.get("books"), list):
            return None
        return base
    except Exception:
        return None


def choose_base():
    candidates = configured_domains()
    if not candidates:
        log("抓取网址为空：跳过本次每日更新（不自动找站，请先在“管理抓取网站”里配置网址）")
        return ""
    log(f"候选域名: {', '.join(candidates)}")
    working = []
    with ThreadPoolExecutor(max_workers=min(8, len(candidates) or 1)) as ex:
        futs = {ex.submit(test_base, b): b for b in candidates}
        for fut in as_completed(futs):
            b = futs[fut]
            try:
                if fut.result():
                    working.append(b)
            except Exception as e:
                log("probe-check: %r" % e)
    # 保留配置里的顺序（activeUrl 在最前）
    ordered = [b for b in candidates if b in working]
    base = ordered[0] if ordered else ""
    atomic_json(DOMAIN_STATE, {
        "base": base,
        "checked_at": int(time.time()),
        "working": working,
        "candidates": candidates,
    })
    return base


def save_page(folder, prefix, date, page, items, total):
    path = folder / f"page-update-{date}-{page:05d}.json"
    atomic_json(path, {"page": page, "total": total, "update": True, prefix: items})
    return path


def _pid_alive(pid):
    """B-12：判断旧锁对应的进程是否仍存活，用于过期锁回收。"""
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return False
    if pid <= 0:
        return False
    if os.name != "nt":
        try:
            os.kill(pid, 0)
            return True
        except Exception:
            return False
    try:
        import ctypes
        kernel32 = ctypes.windll.kernel32
        handle = kernel32.OpenProcess(0x1000, False, pid)
        if not handle:
            return False
        try:
            code = ctypes.c_ulong()
            if kernel32.GetExitCodeProcess(handle, ctypes.byref(code)):
                return code.value == 259  # STILL_ACTIVE
            return True
        finally:
            kernel32.CloseHandle(handle)
    except Exception:
        return False


def _heartbeat():
    try:
        LOCK.write_text(json.dumps({
            "pid": os.getpid(),
            "startedAt": int(time.time()),
            "heartbeatAt": int(time.time()),
        }), encoding="utf-8")
    except Exception as e:
        log("heartbeat: %r" % e)


def _lock_stale():
    """旧锁是否可回收：记录进程已退出，或心跳超过 6 小时。"""
    try:
        info = json.loads(LOCK.read_text(encoding="utf-8"))
    except Exception:
        return (time.time() - LOCK.stat().st_mtime) >= 6 * 3600
    if not _pid_alive(info.get("pid")):
        return True
    return time.time() - int(info.get("heartbeatAt") or 0) >= 6 * 3600


def _acquire_lock():
    """R2-B-05：O_EXCL 原子独占获取；消除 exists→unlink→write 三步非原子的 TOCTOU。"""
    payload = json.dumps({
        "pid": os.getpid(),
        "startedAt": int(time.time()),
        "heartbeatAt": int(time.time()),
    })
    try:
        fd = os.open(LOCK, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
    except FileExistsError:
        if not _lock_stale():
            return False
        try:
            LOCK.unlink()
        except OSError:
            pass
        try:
            fd = os.open(LOCK, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
        except OSError:
            return False
    try:
        os.write(fd, payload.encode("utf-8"))
    finally:
        os.close(fd)
    return True


def _heartbeat_loop(stop_event):
    """长抓取窗口持续刷新心跳；30s 唤醒一次响应停止信号，避免超 6 小时被第二实例误判陈旧。"""
    while not stop_event.wait(30):
        _heartbeat()


def fetch_json(url):
    try:
        r = requests.get(url, headers=_auth_headers(url), timeout=TIMEOUT, stream=True)
        if r.status_code == 200:
            return _json_capped(r)
        r.close()
    except Exception as e:
        log("fetch-close: %r" % e)
    return None


def recent_apps(base, known_ids, date):
    saved = []
    new_ids = []
    no_new = 0
    for page in range(1, MAX_APP_PAGES + 1):
        u = (base + "/go/api/explore/search?keywords=&ranking=recently_published"
             f"&page={page}&limit=100&order=default&app_type=0&lang=zh-Hans&enable_anonymous=true")
        obj = fetch_json(u)
        if not obj:
            log(f"角色卡第 {page} 页读取失败")
            break
        data = obj.get("data", obj)
        apps = data.get("apps") or []
        total = data.get("total")
        page_new = []
        for a in apps:
            i = a.get("id")
            if i and i not in known_ids:
                page_new.append(a)
                known_ids.add(i)
                new_ids.append(i)
        if page_new:
            no_new = 0
            saved.append(save_page(APP_PAGES, "apps", date, page, apps, total))
        else:
            no_new += 1
        if no_new >= 2:
            break
    return saved, new_ids


def recent_ranking_pages(base, known_ids, date):
    """每个顶部入口各抓前两页，而不是只更新“最近发布”一个库。"""
    saved = []
    new_ids = []
    for ranking, label in crawl.APP_RANKINGS:
        if ranking == "recently_published":
            continue
        for page in range(1, 3):
            u = (base + "/go/api/explore/search?keywords=&ranking=" + ranking +
                 f"&page={page}&limit=100&order=default&app_type=0&lang=zh-Hans&enable_anonymous=true")
            obj = fetch_json(u)
            if not obj:
                log(f"{label}第 {page} 页读取失败")
                break
            data = obj.get("data", obj)
            apps = data.get("apps") or []
            total = data.get("total")
            page_new = []
            for a in apps:
                i = a.get("id")
                if i and i not in known_ids:
                    page_new.append(a)
                    known_ids.add(i)
                    new_ids.append(i)
            if page_new:
                folder = APP_PAGES / ranking
                folder.mkdir(parents=True, exist_ok=True)
                saved.append(save_page(folder, "apps", date, page, apps, total))
            if len(apps) < 100:
                break
    return saved, new_ids


def recent_books(base, known_ids, date):
    saved = []
    new_ids = []
    no_new = 0
    for page in range(1, MAX_BOOK_PAGES + 1):
        u = base + f"/console/api/books?page={page}&limit=100"
        obj = fetch_json(u)
        if not obj:
            log(f"小说第 {page} 页读取失败")
            break
        books = obj.get("books") or []
        total = obj.get("total")
        page_new = []
        for b in books:
            i = b.get("id")
            if i and i not in known_ids:
                page_new.append(b)
                known_ids.add(i)
                new_ids.append(i)
        if page_new:
            no_new = 0
            saved.append(save_page(BOOK_PAGES, "books", date, page, books, total))
        else:
            no_new += 1
        if no_new >= 2:
            break
    return saved, new_ids


def mark(state):
    state["date"] = today()
    state["updated_at"] = int(time.time())
    atomic_json(STATE, state)


def main():
    day = today()
    state = read_json(STATE, {}) or {}
    if state.get("date") == day and state.get("ok"):
        log("今天已经检查过，跳过")
        return 0

    # R2-B-05：锁改为 O_EXCL 原子独占获取；长抓取窗口由后台线程持续刷新心跳，消除 exists→unlink TOCTOU。
    if not _acquire_lock():
        log("另一个每日更新正在进行，跳过")
        return 0
    _hb_stop = threading.Event()
    _hb_thread = threading.Thread(target=_heartbeat_loop, args=(_hb_stop,), daemon=True)
    _hb_thread.start()

    try:
        base = choose_base()
        if not base:
            if not configured_domains():
                # 没配抓取网址：保留离线库原样，下次启动再看配置，不算失败。
                mark({"ok": False, "error": "no crawl url configured"})
                return 0
            log("配置的抓取网址都连不通，保留现有离线库")
            mark({"ok": False, "error": "no working domain"})
            return 1

        crawl.BASE = base
        log(f"本次使用域名: {base}")

        apps = read_json(DATA / "apps-index.json", []) or []
        books = read_json(DATA / "books-index.json", []) or []
        app_known = {a.get("id") for a in apps if a.get("id")}
        book_known = {b.get("id") for b in books if b.get("id")}

        app_saved, app_new = recent_apps(base, app_known, day)
        rank_saved, rank_new = recent_ranking_pages(base, app_known, day)
        app_saved += rank_saved
        app_new += rank_new
        book_saved, book_new = recent_books(base, book_known, day)

        if app_saved:
            crawl.build_apps_index()
            # 新卡先进入索引，再按索引补详情；补完重建一次，hasDetail 才是真实状态。
            log("补齐新增角色卡详情...")
            crawl.crawl_app_details()
            crawl.build_apps_index()
            _heartbeat()
        if book_saved:
            crawl.build_books_index()
            _heartbeat()

        log(f"新增角色卡: {len(app_new)}，新增小说: {len(book_new)}，入口页面: {len(app_saved)}")
        mark({
            "ok": True,
            "base": base,
            "new_apps": len(app_new),
            "new_books": len(book_new),
            "app_pages": [p.name for p in app_saved],
            "book_pages": [p.name for p in book_saved],
        })
        return 0
    except Exception as e:
        log(f"每日更新失败: {type(e).__name__}: {str(e)[:200]}")
        mark({"ok": False, "error": type(e).__name__ + ": " + str(e)[:160]})
        return 1
    finally:
        _hb_stop.set()
        try:
            _hb_thread.join(timeout=2)
        except Exception as e:
            log("hb-join: %r" % e)
        # 仅释放自己持有的锁，避免误删第二实例新建的锁。
        try:
            info = read_json(LOCK, {}) or {}
            if int(info.get("pid") or -1) == os.getpid():
                LOCK.unlink()
        except Exception as e:
            log("lock-release: %r" % e)


if __name__ == "__main__":
    raise SystemExit(main())
