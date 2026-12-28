#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
本地书库公开页面离线归档工具。

只抓公开可访问接口；支持断点续跑，不覆盖已成功文件。
用法：
  python crawl.py apps-index
  python crawl.py apps-covers [--limit N]
  python crawl.py apps-details [--limit N]
  python crawl.py books-index
  python crawl.py books-covers [--limit N]
  python crawl.py books-details [--limit N]
  python crawl.py books-chapters [--limit N]
  python crawl.py build-index
"""
import argparse
import hashlib
import io
import ipaddress
import json
import os
import re
import socket
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from urllib.parse import urljoin, urlparse

import os as _os, sys as _sys
_sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "_vendor"))
import requests
from PIL import Image

# #163 入库管线挂载：HTML 设定抽取模块（同目录）；失败不阻断抓取
sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402
from writelock import index_write_lock  # noqa: E402
try:
    import card_extract
except Exception:  # pragma: no cover - 模块缺失时管线保持原样
    card_extract = None
try:
    import novel_web
except Exception:  # pragma: no cover - 通用 HTML 小说站模块缺失时保留原 API 链路
    novel_web = None
try:
    import movie_web
except Exception:  # pragma: no cover - 通用 HTML 影视站模块缺失时保留原链路
    movie_web = None
try:
    import card_web
except Exception:  # pragma: no cover - 站外角色卡模块缺失时保留原链路
    card_web = None
try:
    import site_auth
except Exception:  # pragma: no cover - 本机凭证模块缺失时保持公开抓取
    site_auth = None

# B-27：根目录去硬编码盘符；环境变量优先，否则按脚本上级目录解析。
ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
APPS = ROOT / "apps"
BOOKS = ROOT / "books"
COVERS_APPS = ROOT / "covers" / "apps"
COVERS_BOOKS = ROOT / "covers" / "books"
COVERS_SECTIONS = ROOT / "covers" / "sections"
APP_PAGES = DATA / "apps-pages"
BOOK_PAGES = DATA / "book-pages"
BOOK_CATEGORIES = DATA / "book-categories.json"
SECTIONS = DATA / "sections"
LOGS = ROOT / "logs"
for d in (DATA, APPS, BOOKS, COVERS_APPS, COVERS_BOOKS, COVERS_SECTIONS,
          APP_PAGES, BOOK_PAGES, SECTIONS, LOGS):
    d.mkdir(parents=True, exist_ok=True)

# 探索页顶部横向入口。recently_published 是主列表；其余入口单独抓，
# 这样“推荐/纯聊/日榜/周榜/月榜/总榜/自定义/工具/活动”都有真实来源。
APP_RANKINGS = [
    ("recommended", "推荐"),
    ("simple_chat", "纯聊"),
    ("recently_published", "最近发布"),
    ("daily_rank", "日榜"),
    ("weekly_rank", "周榜"),
    ("monthly_rank", "月榜"),
    ("overall_rank", "总榜"),
    ("customization", "自定义"),
    ("tool", "工具"),
    ("activity", "活动"),
]
RANKING_KEYS = {k for k, _ in APP_RANKINGS}
COVER_EXTS = ("gif", "webp", "png", "jpg", "jpeg", "avif")
RAW_KEYS = ("descriptionRaw", "description_raw", "rawDescription", "raw_description",
            "descriptionHTML", "description_html", "descriptionHtml", "rawHTML", "raw_html")

BASE = os.environ.get("DIYAI_BASE", "").rstrip("/")
HEADERS = {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                  "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.7",
}
TIMEOUT = 45
_thread_local = threading.local()
_progress_lock = threading.Lock()
LOG_LOCK = threading.Lock()
NET_LOCK = threading.Lock()
NET_BYTES = 0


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
NET_REQUESTS = 0
NET_5XX = 0
# R2-B-03：本进程运行批次标识，写入进度文件，服务端按批次归并分片、清理陈旧分片。
BATCH_ID = "%d-%d" % (os.getpid(), int(time.time()))
# R2-B-17：单响应体大小上限，防止异常上游大包叠加 worker 放大内存。
MAX_BODY_BYTES = 20 * 1024 * 1024

API_HOST_LOCK = threading.Lock()
API_HOST_BACKOFF = {}


def _api_host(url):
    try:
        return (urlparse(str(url or "")).hostname or "").lower().rstrip(".")
    except Exception:
        return ""


def _retry_after_seconds(resp, default):
    try:
        raw = str((getattr(resp, "headers", {}) or {}).get("Retry-After") or "").strip()
        if raw:
            return max(1.0, min(float(raw), 600.0))
    except Exception:
        pass
    return float(default)


def _api_host_wait(host, cap=30.0):
    if not host:
        return
    with API_HOST_LOCK:
        until = float(API_HOST_BACKOFF.get(host, 0.0))
    wait = until - time.time()
    if wait > 0:
        time.sleep(min(wait, cap))


def _api_host_block(host, seconds):
    if not host:
        return
    try:
        seconds = max(1.0, min(float(seconds), 600.0))
    except Exception:
        seconds = 60.0
    with API_HOST_LOCK:
        API_HOST_BACKOFF[host] = max(float(API_HOST_BACKOFF.get(host, 0.0)), time.time() + seconds)


def _host_part(url):
    """站点主机归一：去端口/大小写/前导 www.，用于按来源筛选。"""
    host = _api_host(url)
    return host[4:] if host.startswith("www.") else host


def base_is_novel_html():
    return bool(BASE and novel_web is not None and novel_web.is_known_novel_host(BASE))


def book_matches_base(b):
    """按当前 BASE 归类：HTML 站只跑本机 HTML 书；API 站只跑 API 书。"""
    if not isinstance(b, dict):
        return False
    src = str(b.get("sourceUrl") or "")
    if src and novel_web is not None and novel_web._is_listing_url(src):
        return False
    if base_is_novel_html():
        return bool(src) and _host_part(src) == _host_part(BASE)
    return not src and str(b.get("sourceType") or "") != "html"

# 运行时并发。命令行 --workers 优先，其次是各阶段自己的环境变量。
# 只改线程数不另起重复进程，避免同一张卡被多个爬虫同时抓、进度互相覆盖。
RUN_WORKERS = 0
MAX_WORKERS = 96
DEFAULT_WORKERS = {
    "apps-index": 24,
    "apps-details": 24,
    "apps-covers": 20,
    "sections": 8,
    "authors": 4,
    "books-index": 8,
    "books-details": 6,
    "books-covers": 20,
    "books-chapters": 8,
    "movies-index": 8,
    "movies-details": 16,
    "movies-covers": 16,
}


def worker_count(stage: str, env_name: str = "") -> int:
    raw = RUN_WORKERS
    if not raw and env_name:
        raw = os.environ.get(env_name) or 0
    if not raw:
        raw = os.environ.get("CRAWL_WORKERS") or DEFAULT_WORKERS.get(stage, 8)
    try:
        n = int(raw)
    except Exception:
        n = DEFAULT_WORKERS.get(stage, 8)
    return max(1, min(n, MAX_WORKERS))


def log(msg):
    line = time.strftime("[%Y-%m-%d %H:%M:%S] ") + str(msg)
    with LOG_LOCK:
        print(line, flush=True)
        # 管理器已把 stdout 重定向到 crawl.log 时不再重复写文件，避免每行出现两遍/交错。
        if not os.environ.get("DIYAI_CRAWL_STDIO_LOG"):
            log_path = LOGS / "crawl.log"
            _rotate_log_file(log_path)
            with open(log_path, "a", encoding="utf-8") as f:
                f.write(line + "\n")


def session():
    s = getattr(_thread_local, "s", None)
    if s is None:
        s = requests.Session()
        s.headers.update(HEADERS)
        _thread_local.s = s
    return s


def _ip_blocked(host):
    """N6：回环/私网/链路本地/组播/保留/未指定地址一律拒绝，防重定向打到内网。"""
    host = (host or "").lower().rstrip(".")
    if not host:
        return True
    candidates = [host]
    try:
        candidates += [ai[4][0] for ai in socket.getaddrinfo(host, None)]
    except OSError:
        pass
    for addr in candidates:
        try:
            ip = ipaddress.ip_address(addr)
        except ValueError:
            continue
        if (ip.is_loopback or ip.is_private or ip.is_link_local or ip.is_multicast
                or ip.is_reserved or ip.is_unspecified):
            return True
    return False


def _redirect_allowed(newurl):
    """N6：逐跳校验重定向目标；先拦回环/私网段，再限定配置站点及其子域。"""
    try:
        pu = urlparse(urljoin(BASE, newurl))
    except Exception:
        return False
    host = (pu.hostname or "").lower().rstrip(".")
    if _ip_blocked(host):
        return False
    base_host = (urlparse(BASE).hostname or "").lower().rstrip(".")
    if base_host and (host == base_host or host.endswith("." + base_host)):
        return True
    # 非站点白名单的公网主机本期不阻断（封面/章节图可能在 CDN 子域）；白名单收敛列入联调待办。
    return True


def atomic_json(path: Path, obj):
    """原子写 JSON；Windows 下遇到杀软/索引器短暂占用时重试，避免整批任务因写进度失败。"""
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
    last = None
    for i in range(8):
        tmp = path.with_name(path.name + ".%d.%d.tmp" % (os.getpid(), threading.get_ident()))
        try:
            tmp.write_text(payload, encoding="utf-8")
            os.replace(tmp, path)
            return
        except PermissionError as e:
            last = e
            try:
                if tmp.exists():
                    tmp.unlink()
            except Exception:
                pass
            time.sleep(0.06 * (i + 1))
        except Exception as e:
            last = e
            # R2-B-20：非 PermissionError 失败回落直写前，先清理残留 tmp，避免半截文件留在目录。
            try:
                if tmp.exists():
                    tmp.unlink()
            except Exception as e:
                log("tmp-cleanup: %r" % e)
            break
    try:
        path.write_text(payload, encoding="utf-8")
        return
    except Exception:
        if last:
            raise last


def write_progress(name: str, obj: dict):
    """进度文件自动带上本进程累计网络字节，供服务端算真实下载速度。"""
    obj = dict(obj or {})
    with NET_LOCK:
        obj.setdefault("bytes", NET_BYTES)
        obj.setdefault("requests", NET_REQUESTS)
    obj["batch"] = BATCH_ID
    atomic_json(DATA / ("progress-" + name + ".json"), obj)


def read_json(path: Path, default=None):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def get_bytes(url: str, timeout=TIMEOUT, tries=3):
    global NET_BYTES, NET_REQUESTS, NET_5XX
    if not url:
        return None
    host = _api_host(url)
    for attempt in range(tries):
        _api_host_wait(host, 30.0)
        r = None
        try:
            current = url
            # N6：关闭自动跟随，逐跳校验重定向主机，禁止跳回环/私网段。
            for hop in range(5):
                req_headers = dict(HEADERS)
                if site_auth is not None:
                    req_headers.update(site_auth.headers_for(current))
                r = session().get(current, headers=req_headers, timeout=timeout, stream=True,
                                  allow_redirects=False)
                if r.status_code in (301, 302, 303, 307, 308):
                    loc = r.headers.get("Location") or ""
                    r.close()
                    if not loc or not _redirect_allowed(loc):
                        r = None
                        break
                    current = urljoin(current, loc)
                    continue
                break
            if r is None:
                time.sleep(0.8 * (attempt + 1))
                continue
            if r.status_code == 200:
                chunks = []
                size = 0
                over = False
                for chunk in r.iter_content(chunk_size=65536):
                    if not chunk:
                        continue
                    size += len(chunk)
                    if size > MAX_BODY_BYTES:
                        over = True
                        break
                    chunks.append(chunk)
                r.close()
                if over:
                    continue
                raw = b"".join(chunks)
                if raw:
                    with NET_LOCK:
                        NET_BYTES += len(raw)
                        NET_REQUESTS += 1
                    return raw
            else:
                if r.status_code in (429, 503):
                    _api_host_block(host, _retry_after_seconds(r, 60 if r.status_code == 429 else 30))
                    r.close()
                    break
                if r.status_code >= 500:
                    with NET_LOCK:
                        NET_5XX += 1
                r.close()
                if r.status_code in (401, 403, 404):
                    break
        except Exception:
            pass
        time.sleep(0.8 * (attempt + 1))
    return None


def get_json(url: str, timeout=TIMEOUT, tries=3):
    data = get_bytes(url, timeout=timeout, tries=tries)
    if not data:
        return None
    try:
        return json.loads(data.decode("utf-8"))
    except Exception:
        return None


def future_ok(fut, label):
    try:
        return bool(fut.result())
    except Exception as e:
        log(f"{label}: skipped {type(e).__name__}: {str(e)[:160]}")
        return False


def shard(i: str) -> str:
    raw = hashlib.sha1(i.encode("utf-8")).hexdigest()[:2]
    return raw


def in_shard(value: str, shard_count: int, shard_index: int) -> bool:
    """多进程分片：同一个 id 只由一个进程处理，避免重复抓。"""
    if shard_count <= 1:
        return True
    h = int(hashlib.sha1(str(value).encode("utf-8")).hexdigest()[:8], 16)
    return h % shard_count == shard_index


def progress_name(base: str, shard_count: int, shard_index: int) -> str:
    return base if shard_count <= 1 else f"{base}-{shard_index}"


_SAFE_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")


def safe_id(value):
    """B-06：id 白名单字符校验；非法值返回 None，调用方跳过任务，不拼接文件名。"""
    v = str(value or "").strip()
    if not v or v in (".", "..") or "/" in v or "\\" in v or ".." in v:
        return None
    if not _SAFE_ID_RE.match(v):
        return None
    return v


def app_json_path(i: str):
    v = safe_id(i)
    if v is None:
        return None
    return APPS / shard(v) / (v + ".json")


def app_cover_path(i: str, ext: str = "jpg"):
    v = safe_id(i)
    if v is None:
        return None
    return COVERS_APPS / shard(v) / (v + "." + ext.lstrip("."))


def find_app_cover(i: str):
    """返回已存在的封面路径；兼容旧 .jpg 与新 .gif/.webp/.png。"""
    v = safe_id(i)
    if v is None:
        return None
    base = COVERS_APPS / shard(v)
    for ext in COVER_EXTS:
        p = base / (v + "." + ext)
        if p.exists() and p.stat().st_size > 0:
            return p
    return None


def remove_other_app_covers(i: str, keep: Path):
    v = safe_id(i)
    if v is None:
        return
    base = COVERS_APPS / shard(v)
    for ext in COVER_EXTS:
        p = base / (v + "." + ext)
        if p != keep and p.exists():
            try:
                p.unlink()
            except Exception as e:
                log("cover-unlink: %r" % e)


def book_cover_path(i: str, ext: str = "jpg"):
    v = safe_id(i)
    if v is None:
        return None
    return COVERS_BOOKS / shard(v) / (v + "." + ext.lstrip("."))


def find_book_cover(i: str):
    v = safe_id(i)
    if v is None:
        return None
    base = COVERS_BOOKS / shard(v)
    for ext in COVER_EXTS:
        p = base / (v + "." + ext)
        if p.exists() and p.stat().st_size > 0:
            return p
    return None


def book_json_path(i: str):
    v = safe_id(i)
    if v is None:
        return None
    return BOOKS / shard(v) / (v + ".json")


def chapter_json_path(book_id: str, chapter_id: str):
    bv, cv = safe_id(book_id), safe_id(chapter_id)
    if bv is None or cv is None:
        return None
    return BOOKS / shard(bv) / bv / "chapters" / (cv + ".json")


def strip_html(s: str) -> str:
    s = str(s or "")
    s = re.sub(r"(?is)<(script|style)[^>]*>.*?</\1>", " ", s)
    # B-15：兜底清理未闭合的 script/style 悬挂区块（开标签之后到文本末尾），避免漏网脚本/样式残留。
    s = re.sub(r"(?is)<script\b[^>]*>[\s\S]*", " ", s)
    s = re.sub(r"(?is)<style\b[^>]*>[\s\S]*", " ", s)
    s = re.sub(r"(?s)<[^>]+>", " ", s)
    s = (s.replace("&nbsp;", " ").replace("&amp;", "&").replace("&lt;", "<")
         .replace("&gt;", ">").replace("&quot;", '"').replace("&#39;", "'"))
    s = re.sub(r"\s+", " ", s).strip()
    return s


def looks_html(s: str) -> bool:
    t = str(s or "").lstrip().lower()
    return t.startswith("<!doctype html") or t.startswith("<html") or ("<body" in t and "</" in t)


def detail_parts(obj):
    """兼容详情 JSON 的 data.apps / data.app / 顶层 apps。"""
    if not isinstance(obj, dict):
        return {}, {}
    data = obj.get("data") if isinstance(obj.get("data"), dict) else obj
    app = data.get("apps") if isinstance(data.get("apps"), dict) else (
        data.get("app") if isinstance(data.get("app"), dict) else data)
    model = data.get("model_config") if isinstance(data.get("model_config"), dict) else (
        obj.get("model_config") if isinstance(obj.get("model_config"), dict) else {})
    return app if isinstance(app, dict) else {}, model if isinstance(model, dict) else {}


def rich_detail_status(obj):
    """判断这张卡是否有可还原的正文/页面资产。

    原站详情接口普遍没有 descriptionRaw 字段，很多卡把完整 HTML 放在
    description 里；扩展导出的卡则可能在顶层/详情里带 descriptionRaw。
    两者都算“有原文页面”。只有 description 为“无/空”且 pre_prompt 也为空
    的卡才标记为 no-raw。
    """
    app, model = detail_parts(obj)
    raw = ""
    candidates = []
    if isinstance(obj, dict):
        candidates.append(obj)
    data = obj.get("data") if isinstance(obj, dict) and isinstance(obj.get("data"), dict) else {}
    candidates.extend([data, app])
    for src in candidates:
        if not isinstance(src, dict):
            continue
        for k in RAW_KEYS:
            v = src.get(k)
            if isinstance(v, str) and v.strip():
                raw = v
                break
        if raw:
            break
    desc = str(app.get("description") or "")
    pre = str(model.get("pre_prompt") or app.get("pre_prompt") or "")
    if raw.strip():
        return True, "descriptionRaw"
    if looks_html(desc):
        return True, "description-html"
    plain = strip_html(desc)
    if plain and plain not in ("无", "暂无", "暂无介绍", "暂无简介"):
        return True, "description"
    if pre.strip():
        return True, "pre_prompt"
    return False, "none"


def app_rich_status(i: str):
    p = app_json_path(i)
    if not p or not p.exists():
        return None, "missing"
    obj = read_json(p, None)
    if not obj:
        return None, "bad"
    return rich_detail_status(obj)


def tags_of(item):
    out = []
    for t in item.get("tags") or []:
        if isinstance(t, dict):
            n = t.get("name")
        else:
            n = str(t)
        if n and n not in out:
            out.append(n)
    return out


# ------------------------- 角色卡索引 -------------------------


def _rank_url(ranking: str, page: int, limit: int = 100) -> str:
    return (f"{BASE}/go/api/explore/search?keywords=&ranking={ranking}"
            f"&page={page}&limit={limit}&order=default&app_type=0"
            f"&lang=zh-Hans&enable_anonymous=true")


def crawl_ranking_plan():
    """读取各入口第 1 页，记录页数，供下载进度面板计算总进度。"""
    plan = []
    for ranking, label in APP_RANKINGS:
        obj = get_json(_rank_url(ranking, 1))
        if not obj:
            continue
        d = obj.get("data", obj)
        total = int(d.get("total") or 0)
        pages = max(1, (total + 99) // 100)
        plan.append({"key": ranking, "label": label, "total": total, "pages": pages})
    atomic_json(DATA / "ranking-plan.json", {"rankings": plan, "updatedAt": int(time.time())})
    log(f"ranking-plan: {len(plan)} 个入口，共 {sum(x['pages'] for x in plan)} 页")


def crawl_apps_index(page_start=1, page_end=None, rankings=None, ranking_max_pages=0):
    """抓探索页各个横向入口，在内存里汇总去重，最后只写一份索引。

    交易所 API 的 page JSON 不再逐页落盘；所有页面先放进内存，全部抓完后
    由 build_apps_index() 一次性整理并原子写入 data/apps-index.json。
    """
    selected = [r for r in (rankings or [k for k, _ in APP_RANKINGS]) if r in RANKING_KEYS]
    if not selected:
        log("apps-index: 没有有效 ranking")
        return
    summary = {}
    seen = {}

    def merge_page(ranking, apps):
        for a in apps:
            i = a.get("id")
            if not i:
                continue
            if i not in seen:
                seen[i] = dict(a)
                seen[i]["_rankings"] = set()
            seen[i]["_rankings"].add(ranking)

    # 只抓某个入口/前几页时，先合并已有索引，避免把全量库覆盖成一小撮。
    full_run = (not rankings or set(selected) == RANKING_KEYS) and not page_start > 1 \
        and not page_end and not ranking_max_pages
    if full_run:
        crawl_ranking_plan()
    if not full_run:
        old = load_apps_index() if (DATA / "apps-index.json").exists() else []
        for a in old:
            i = a.get("id")
            if not i:
                continue
            seen[i] = dict(a)
            seen[i]["_rankings"] = set(a.get("rankings") or [])
            seen[i]["account_name"] = a.get("author") or seen[i].get("account_name")
            seen[i]["created_at"] = a.get("created") or seen[i].get("created_at")

    for ranking in selected:
        first = get_json(_rank_url(ranking, 1))
        if not first:
            log(f"apps-index[{ranking}]: 第一页读取失败")
            summary[ranking] = {"total": 0, "pages": 0, "ok": False}
            continue
        d = first.get("data", first)
        total = int(d.get("total") or 0)
        total_pages = max(1, (total + 99) // 100)
        end_page = min(total_pages, page_end or total_pages)
        if ranking_max_pages:
            end_page = min(end_page, ranking_max_pages)
        start_page = max(1, page_start)
        log(f"apps-index[{ranking}]: total={total}, pages={total_pages}, "
            f"range={start_page}-{end_page}, 内存汇总")

        # 第一页已经拿到，不再重复请求；直接并入内存去重表。
        if start_page <= 1:
            merge_page(ranking, d.get("apps") or [])

        def fetch_page(page, ranking=ranking):
            obj = get_json(_rank_url(ranking, page))
            if not obj:
                return page, False, []
            dd = obj.get("data", obj)
            return page, True, (dd.get("apps") or [])

        done = 0
        first_fetch = 2 if start_page <= 1 else start_page
        with ThreadPoolExecutor(max_workers=worker_count("apps-index", "API_WORKERS")) as ex:
            futs = [ex.submit(fetch_page, p) for p in range(first_fetch, end_page + 1)]
            for fut in as_completed(futs):
                try:
                    page, ok, apps = fut.result()
                except Exception as e:
                    log(f"apps-index[{ranking}] page skipped: {type(e).__name__}: {str(e)[:160]}")
                    continue
                if ok:
                    done += 1
                    merge_page(ranking, apps)
                if done and done % 50 == 0:
                    write_progress("apps", {"stage": "index", "ranking": ranking,
                                            "total": total, "pages_done": done,
                                            "pages_total": total_pages,
                                            "updated_at": int(time.time())})
                    log(f"apps-index[{ranking}]: +{done}/{max(0,end_page-first_fetch+1)}")
        summary[ranking] = {"total": total, "pages": total_pages, "ok": True}
        log(f"apps-index[{ranking}]: finished range {start_page}-{end_page}, +{done}")
    atomic_json(DATA / "rankings.json", {"rankings": summary,
                                        "updatedAt": int(time.time())})
    write_progress("apps", {"stage": "build", "rankings": summary,
                            "updated_at": int(time.time())})
    if not seen:
        log("apps-index: 没有抓到任何条目，保留旧索引")
        return
    # 所有页面数据都在内存里，最后只落一份索引。
    built = build_apps_index(seen=seen)
    write_progress("apps", {"stage": "index", "rankings": summary,
                            "unique": len(built), "updated_at": int(time.time())})
    # 索引更新后顺便刷新“分区”标签组，避免新卡漏分类。
    try:
        crawl_section_groups()
    except Exception as e:
        log(f"sections rebuild skipped: {type(e).__name__}: {str(e)[:120]}")


def load_apps_index():
    p = DATA / "apps-index.json"
    if p.exists():
        return read_json(p, []) or []
    return build_apps_index()


def build_apps_index(pages=None, seen=None):
    """把抓取结果在内存里去重、整理，最后只写一份 apps-index.json。

    pages 不为空时，使用内存中的页面数据；seen 不为空时直接使用已合并的
    去重结果；两者都为空时兼容读取旧版 data/apps-pages/page-*.json。
    """
    # 已确认无源封面的卡，在重建索引时必须保留清理标记，否则全量抓取会
    # 从接口把失效的 coverRemote 又写回来，重新制造无法下载的封面队列。
    old_for_covers = read_json(DATA / "apps-index.json", [])
    old_unavailable = {
        a.get("id"): a for a in old_for_covers
        if isinstance(a, dict) and a.get("coverUnavailable") and a.get("id")
    } if isinstance(old_for_covers, list) else {}
    if seen is None:
        seen = {}
        # 先保留已有索引里的卡：全量抓取时有一部分新卡只在内存索引里，
        # 没有对应的 page-*.json；直接从页面重建会把它们丢掉并造成 404。
        old = read_json(DATA / "apps-index.json", [])
        if isinstance(old, list):
            for a in old:
                i = a.get("id") if isinstance(a, dict) else None
                if not i:
                    continue
                seen[i] = dict(a)
                seen[i]["_rankings"] = set(a.get("rankings") or [])
        if pages is None:
            records = []
            page_files = sorted(APP_PAGES.glob("page-*.json")) + sorted(APP_PAGES.glob("*/page-*.json"))
            for p in page_files:
                obj = read_json(p, {}) or {}
                records.append({
                    "ranking": obj.get("ranking") or (p.parent.name if p.parent != APP_PAGES else "recently_published"),
                    "apps": obj.get("apps") or [],
                })
        else:
            records = pages
        for page in records:
            ranking = page.get("ranking") or "recently_published"
            for a in page.get("apps") or []:
                i = a.get("id")
                if not i:
                    continue
                if i not in seen:
                    seen[i] = dict(a)
                    seen[i]["_rankings"] = set()
                seen[i]["_rankings"].add(ranking)
    out = []
    for i, a in seen.items():
        summary = strip_html(a.get("summary") or a.get("memo") or "")[:360]
        rich, kind = app_rich_status(i)
        cover = find_app_cover(i)
        bad_cover = old_unavailable.get(i)
        cover_path = ""
        if cover is not None:
            cover_path = cover.relative_to(ROOT).as_posix()
        elif not bad_cover:
            # R2-B-06：safe_id 失败时路径函数返回 None，先判空，单条脏 id 不再 AttributeError 中断整批索引。
            cp = app_cover_path(i)
            cover_path = cp.relative_to(ROOT).as_posix() if cp is not None else ""
        item = {
            "id": i,
            "shard": shard(i),
            "name": strip_html(a.get("name") or "未命名")[:200],
            "author": strip_html(a.get("account_name") or "")[:120],
            "summary": summary,
            "tags": tags_of(a),
            "type": a.get("type"),
            "appType": a.get("app_type"),
            "mode": a.get("mode") or "",
            "category": strip_html(a.get("category") or a.get("category_name") or "")[:80],
            "score": a.get("score") or 0,
            "players": a.get("players_count") or 0,
            "likes": a.get("like_count") or 0,
            "rating": a.get("avg_rating_score"),
            "created": a.get("created_at") or a.get("published_at") or 0,
            "preLength": a.get("pre_prompt_length") or a.get("pre_length") or 0,
            "worldBookLength": a.get("world_book_length") or 0,
            "isPublic": bool(a.get("is_public")),
            "ageRating": a.get("age_rating"),
            "coverRemote": "" if bad_cover else (a.get("coverRemote") or a.get("cover") or ""),
            "coverTiny": "" if bad_cover else (a.get("coverTiny") or a.get("cover_tiny") or ""),
            "cover": cover_path,
            "rankings": sorted(a.get("_rankings") or []),
            "hasDetail": rich is not None,
            "hasRaw": rich if rich is not None else None,
            "richKind": kind,
        }
        if bad_cover:
            item["coverUnavailable"] = True
            item["coverUnavailableReason"] = bad_cover.get("coverUnavailableReason") or "remote-not-found"
        out.append(item)
    # B4-103：与 serve.py / books-index 同一把 data/locks/write.lock
    with index_write_lock(DATA):
        atomic_json(DATA / "apps-index.json", out)
        # 无正文清单只做“隐藏/清理”的判断依据，不直接删除卡片详情。
        no_raw = [a["id"] for a in out if a.get("hasRaw") is False]
        atomic_json(DATA / "apps-no-raw.json", {"count": len(no_raw), "ids": no_raw,
                                                "updatedAt": int(time.time())})
    log(f"apps-index built: {len(out)} unique cards, no-raw={len(no_raw)}")
    return out


# ------------------------- 角色卡封面/详情 -------------------------
def _image_magic_ext(raw: bytes) -> str:
    """N7：按文件头魔数识别真实图片格式；识别不出返回空串。"""
    if raw[:3] == b"\xff\xd8\xff":
        return "jpg"
    if raw[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if raw[:4] == b"GIF8":
        return "gif"
    if raw[:4] == b"RIFF" and raw[8:12] == b"WEBP":
        return "webp"
    return ""


# N7：非图片封面跳过计数（按进程累计，供进度/日志观察）。
_COVER_SKIP = {"count": 0}


def _image_kind(data: bytes):
    """返回 (扩展名, 是否动画)。GIF/APNG/动画 WebP 原样保留。"""
    try:
        im = Image.open(io.BytesIO(data))
        fmt = (im.format or "").lower()
        animated = bool(getattr(im, "is_animated", False) or getattr(im, "n_frames", 1) > 1)
        if animated:
            ext = fmt if fmt in ("gif", "webp", "png") else "gif"
            return ext, True
        if fmt == "png":
            return "png", False
        if fmt == "webp":
            return "webp", False
        if fmt == "gif":
            return "gif", False
        return "jpg", False
    except Exception:
        if data[:4] == b"GIF8":
            return "gif", True
        if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
            return "webp", True
        if data[:4] == b"\x89PNG":
            return "png", True
        return "jpg", False


def _save_cover(data: bytes, dest: Path, ext: str, animated: bool, box) -> bool:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if animated:
        dest.write_bytes(data)
        return True
    try:
        im = Image.open(io.BytesIO(data))
        # B-11：非动态图按源格式保留；只有照片类（JPEG/BMP/未知）才转 RGB JPEG。
        if ext == "png":
            im.save(dest, "PNG", optimize=True)
        elif ext == "webp":
            im.save(dest, "WEBP", quality=88, method=4)
        elif ext in ("gif", "avif"):
            dest.write_bytes(data)
        else:
            im = im.convert("RGB")
            im.thumbnail(box)
            im.save(dest, "JPEG", quality=86, optimize=True)
        return True
    except Exception:
        # N7：兜底分支先过魔数识别；非图片字节不落盘、记跳过计数，避免伪装字节按 .jpg/.png 落盘后回吐。
        if not _image_magic_ext(data):
            try:
                if dest.exists():
                    dest.unlink()
            except OSError:
                pass
            _COVER_SKIP["count"] += 1
            log("cover skipped: unrecognized image magic %s" % dest.name)
            return False
        dest.write_bytes(data)
        return True


def crawl_app_covers(limit=0, force=False, only_animated=False,
                     shard_count=1, shard_index=0):
    global NET_5XX
    NET_5XX = 0
    items = load_apps_index()
    if shard_count > 1:
        items = [a for a in items if in_shard(a["id"], shard_count, shard_index)]
    if limit:
        items = items[:limit]
    # 没有 coverRemote/coverTiny 的条目没有可下载封面，不能算进分母。
    # coverUnavailable 是已确认无法取回的缺图条目（旧站点 404 / 只有本地
    # 相对路径），不再反复扫描，避免空转。
    remote_items = [a for a in items
                    if safe_id(a.get("id"))
                    and (a.get("coverRemote") or a.get("coverTiny"))
                    and not a.get("coverUnavailable")]
    total = len(remote_items)
    done = sum(1 for a in remote_items if find_app_cover(a["id"]))
    prog = progress_name("apps_covers", shard_count, shard_index)
    queue = [a for a in remote_items
             if (force or only_animated or not find_app_cover(a["id"]))]
    if limit:
        queue = queue[:limit]
    write_progress(prog, {"stage": "covers", "total": total, "done": done,
                          "animated": 0, "queue": len(queue),
                          "shard": [shard_index, shard_count],
                          "updated_at": int(time.time())})
    log(f"apps-covers[{shard_index}/{shard_count}]: {done}/{total} already, "
        f"force={force}, only_animated={only_animated}, queue={len(queue)}")

    def work(a):
        i = a["id"]
        had = find_app_cover(i)
        url = a.get("coverRemote") or a.get("coverTiny") or ""
        data = get_bytes(url)
        if not data:
            return False, False, True, False
        ext, animated = _image_kind(data)
        # 只修复动态图时，已有静态封面且源也不是动态图就保持原样，不重压。
        if only_animated and had and not animated:
            return False, False, True, False
        dest = app_cover_path(i, ext)
        if dest is None:
            return False, False, True, False
        if not _save_cover(data, dest, ext, animated, (720, 720)):
            return False, False, True, False
        # 原始动态图/PNG 存好后移除旧的静态 .jpg，避免同一张卡两份封面。
        remove_other_app_covers(i, dest)
        return True, animated, True, had is None

    n = 0
    n_new = 0
    n_anim = 0
    n_checked = 0
    last_write = 0.0
    with ThreadPoolExecutor(max_workers=worker_count("apps-covers", "COVER_WORKERS")) as ex:
        futs = {ex.submit(work, a): a for a in queue}
        for fut in as_completed(futs):
            try:
                ok, animated, checked, added = fut.result()
            except Exception as e:
                log(f"apps-covers skipped: {type(e).__name__}: {str(e)[:120]}")
                continue
            if checked:
                n_checked += 1
            if ok:
                n += 1
                if added:
                    n_new += 1
                if animated:
                    n_anim += 1
                if n % 100 == 0:
                    log(f"apps-covers: +{n}/{len(queue)} (animated {n_anim}, "
                        f"total {done + n_new}/{total})")
            if n_checked:
                now = time.time()
                if n_checked % 100 == 0 or now - last_write >= 0.5:
                    write_progress(prog, {"stage": "covers", "total": total,
                                          "done": done + n_new, "animated": n_anim,
                                          "checked": n_checked, "queue": len(queue),
                                          "shard": [shard_index, shard_count],
                                          "updated_at": int(now)})
                    last_write = now
                if n_checked % 100 == 0:
                    log(f"apps-covers: checked {n_checked}/{len(queue)} "
                        f"(changed {n}, animated {n_anim})")
    if NET_5XX:
        write_progress(prog, {"stage": "covers", "status": "error",
                              "total": total, "done": done + n_new,
                              "animated": n_anim, "checked": n_checked,
                              "queue": len(queue), "bytes": NET_BYTES,
                              "shard": [shard_index, shard_count],
                              "lastError": f"上游 5xx {NET_5XX} 次",
                              "updated_at": int(time.time())})
        log(f"apps-covers failed: upstream 5xx {NET_5XX}")
        return 1
    write_progress(prog, {"stage": "covers", "status": "done",
                          "total": total, "done": done + n_new,
                          "animated": n_anim, "checked": n_checked,
                          "queue": len(queue), "bytes": NET_BYTES,
                          "shard": [shard_index, shard_count],
                          "updated_at": int(time.time())})
    log(f"apps-covers finished +{n}, new {n_new}, animated {n_anim}, "
        f"checked {n_checked}, total {done + n_new}/{total}")
    return 0


def crawl_app_details(limit=0, shard_count=1, shard_index=0):
    items = load_apps_index()
    # R2-B-13：详情阶段同样按分片归并，多进程并行时同一 id 不重复抓取。
    if shard_count > 1:
        items = [a for a in items if in_shard(str(a.get("id") or ""), shard_count, shard_index)]
    if limit:
        items = items[:limit]
    # B-06：非法 id 不进队列、不拼文件名。
    items = [a for a in items if safe_id(a.get("id"))]
    total = len(items)
    done = sum(1 for a in items if app_json_path(a["id"]).exists())
    queue = [a for a in items if not app_json_path(a["id"]).exists()][:limit or None]
    log(f"apps-details: {done}/{total} already, queue={len(queue)}")

    def work(a):
        i = a["id"]
        obj = get_json(f"{BASE}/go/api/apps/{i}")
        if not obj:
            return False
        # #163 抓取后、落盘前：HTML 抽取人设/世界书，只补空不覆盖既有字段；
        # 抽取异常不影响原始 payload 落盘。
        if card_extract is not None:
            try:
                rec = card_extract.extract_card(obj)
                if rec.get("status") == "ok":
                    card_extract.apply_to_detail(obj, rec)
            except Exception as _e:
                log(f"apps-details: extract skipped for {i}: {type(_e).__name__}")
        dest = app_json_path(i)
        if dest is None:
            return False
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_name(dest.name + ".%d.tmp" % os.getpid())
        tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, dest)
        return True

    n = 0
    with ThreadPoolExecutor(max_workers=worker_count("apps-details", "DETAIL_WORKERS")) as ex:
        futs = {ex.submit(work, a): a for a in queue}
        for fut in as_completed(futs):
            if future_ok(fut, "asset"):
                n += 1
            if (done + n) % 10 == 0:
                write_progress("apps_details", {"stage": "details", "total": total,
                                                "done": done + n, "updated_at": int(time.time())})
            if n % 50 == 0:
                log(f"apps-details: +{n}/{len(queue)} (total {done + n}/{total})")
    write_progress("apps_details", {"stage": "details", "total": total,
                                    "done": done + n, "updated_at": int(time.time())})
    log(f"apps-details finished +{n}, total {done + n}/{total}")


# ------------------------- 小说索引/详情/章节 -------------------------
def crawl_section_groups(limit=0):
    """按原站 `/sections` 的标签组建立“分区”，不再抓论坛帖子。

    原站顶部“分区”是标签分类浏览：/go/api/explore/tag-groups 返回
    主流XP、小众XP、幻想世界……等标签组。这里用角色卡索引里的 tags
    做本地归属，不重复请求几万页角色卡；同一张卡可属于多个组。
    """
    obj = get_json(f"{BASE}/go/api/explore/tag-groups")
    if not obj:
        log("sections: 标签组读取失败")
        return
    data = obj.get("data") or obj
    items = data.get("items") or []
    apps = load_apps_index()
    by_id = {a.get("id"): a for a in apps if isinstance(a, dict) and a.get("id")}
    groups = []
    for g in items:
        if not isinstance(g, dict):
            continue
        names = [str(g.get("tag_name") or "").strip()]
        children = []
        for c in g.get("children") or []:
            if not isinstance(c, dict):
                continue
            cn = str(c.get("tag_name") or "").strip()
            if cn:
                names.append(cn)
                children.append({"id": c.get("id") or "", "tagId": c.get("tag_id") or "",
                                 "name": cn})
        names = [n for n in dict.fromkeys(names) if n]
        ids = [aid for aid, a in by_id.items()
               if any(n in (a.get("tags") or []) for n in names)]
        # 与原站一致：按最近创建排序，前端再按榜单/时间筛选。
        ids.sort(key=lambda aid: (by_id[aid].get("created") or 0), reverse=True)
        groups.append({
            "id": g.get("id") or "",
            "tagId": g.get("tag_id") or "",
            "name": str(g.get("tag_name") or "").strip() or "未命名",
            "children": children,
            "count": len(ids),
            "appIds": ids,
        })
    atomic_json(DATA / "section-groups.json", {
        "groups": groups,
        "updatedAt": int(time.time()),
    })
    write_progress("sections", {"stage": "tag-groups", "total": len(groups),
                                "done": len(groups), "updated_at": int(time.time())})
    log(f"sections: {len(groups)} 个标签组，" +
        ", ".join(f"{g['name']}={g['count']}" for g in groups))


def crawl_sections(limit=0):
    """兼容旧命令：现在指向原站 /sections 的标签组，而不是论坛。"""
    crawl_section_groups(limit)


def crawl_authors(pages=2, page_size=100):
    """抓作者榜（/explore/starauthor）。默认前 200 位，含头像与作品数。"""
    authors = []
    total = None
    for page in range(1, max(1, pages) + 1):
        url = (f"{BASE}/console/api/account/author-ranking?page={page}"
               f"&page_size={page_size}&sort_by=total_overall_rank&sort_order=desc")
        obj = get_json(url)
        if not obj:
            log(f"authors: 第 {page} 页读取失败")
            break
        if total is None:
            total = int(obj.get("total") or 0)
        rows = obj.get("data") or []
        for r in rows:
            if not isinstance(r, dict):
                continue
            apps = ((r.get("author_app_list") or {}).get("installed_apps") or [])
            slim_apps = []
            for it in apps:
                a = it.get("app") if isinstance(it, dict) else None
                if not isinstance(a, dict):
                    continue
                slim_apps.append({
                    "id": a.get("id") or "",
                    "name": strip_html(a.get("name") or "")[:200],
                    "coverRemote": a.get("cover") or "",
                    "score": a.get("average_rating_score") or "",
                })
            authors.append({
                "rank": r.get("rank") or str(len(authors) + 1),
                "accountId": r.get("account_id") or "",
                "name": strip_html(r.get("name") or "匿名")[:120],
                "avatar": r.get("avatar") or "",
                "appCount": int(r.get("app_count") or len(slim_apps)),
                "followerCount": int(r.get("follower_count") or 0),
                "level": r.get("level") or 0,
                "totalOverallRank": str(r.get("total_overall_rank") or ""),
                "apps": slim_apps,
            })
        write_progress("authors", {"stage": "authors", "total": min(total or 0, pages * page_size),
                                   "done": len(authors), "updated_at": int(time.time())})
        log(f"authors: page {page}/{pages}, {len(authors)}/{total or '?'}")
        if not obj.get("has_more"):
            break
    if authors:
        def _rank_num(x):
            try:
                return int(str(x.get("rank") or "").strip() or 999999)
            except Exception:
                return 999999
        authors.sort(key=_rank_num)
        atomic_json(DATA / "authors-index.json", {
            "authors": authors,
            "updatedAt": int(time.time()),
        })
        log(f"authors: finished {len(authors)}")
    else:
        log("authors: 没有抓到作者，保留旧文件")


def crawl_books_index():
    limit = 100
    # 普通 HTML 小说站没有 /console/api 接口，直接走通用网页抓取。
    if novel_web is not None and novel_web.is_known_novel_host(BASE):
        log(f"books-index: HTML 小说站 {BASE}，使用通用网页抓取")
        novel_web.crawl_site_index(BASE)
        build_books_index()
        return
    first = get_json(f"{BASE}/console/api/books?page=1&limit={limit}", tries=1)
    if not first:
        if novel_web is not None:
            log(f"books-index: API 无响应，尝试按 HTML 小说站解析 {BASE}")
            novel_web.crawl_site_index(BASE)
            build_books_index()
        else:
            log("books-index: 第一页读取失败，且通用网页抓取模块不可用")
        return
    refresh_book_categories()
    total = int(first.get("total") or 0)
    total_pages = (total + limit - 1) // limit
    log(f"books-index: total={total}, pages={total_pages}, 内存汇总")
    all_books = list(first.get("books") or [])

    def fetch_page(page):
        obj = get_json(f"{BASE}/console/api/books?page={page}&limit={limit}")
        if not obj:
            return page, False, []
        return page, True, (obj.get("books") or [])

    done = 0
    with ThreadPoolExecutor(max_workers=worker_count("books-index", "API_WORKERS")) as ex:
        futs = [ex.submit(fetch_page, p) for p in range(2, total_pages + 1)]
        for fut in as_completed(futs):
            try:
                page, ok, books = fut.result()
            except Exception as e:
                log(f"books-index page skipped: {type(e).__name__}: {str(e)[:160]}")
                continue
            if ok:
                done += 1
                all_books.extend(books)
            if done and done % 20 == 0:
                write_progress("books", {"stage": "index", "total": total, "pages_done": done + 1,
                                          "pages_total": total_pages, "updated_at": int(time.time())})
                log(f"books-index: {done + 1}/{total_pages} pages")
    log(f"books-index: finished {done + 1}/{total_pages} pages, 内存汇总")
    build_books_index(all_books)


def load_books_index():
    p = DATA / "books-index.json"
    if p.exists():
        return read_json(p, []) or []
    return build_books_index()


def load_book_categories():
    obj = read_json(BOOK_CATEGORIES, {}) or {}
    items = obj.get("categories") if isinstance(obj, dict) else obj
    return [x for x in (items or []) if isinstance(x, dict) and x.get("id") and x.get("name")]


def refresh_book_categories():
    """原站 /console/api/categories；书籍列表里的 category 字段是旧文案，必须用 ID 映射。"""
    obj = get_json(f"{BASE}/console/api/categories")
    cats = (obj or {}).get("categories") or []
    out = [{"id": str(c.get("id")), "name": strip_html(c.get("name") or "")[:40],
            "slug": str(c.get("slug") or ""), "description": strip_html(c.get("description") or "")[:200]}
           for c in cats if isinstance(c, dict) and c.get("id") and c.get("name")]
    if out:
        atomic_json(BOOK_CATEGORIES, {"categories": out, "updatedAt": int(time.time())})
        log(f"book-categories: {len(out)} 个")
    else:
        log("book-categories: 未读取到分类，沿用本地映射")
    return out


def build_books_index(books=None):
    seen = {}
    if books is None:
        records = []
        for p in sorted(BOOK_PAGES.glob("page-*.json")):
            obj = read_json(p, {}) or {}
            records.extend(obj.get("books") or [])
    else:
        records = books
    cat_map = {x["id"]: x["name"] for x in load_book_categories()}
    for b in records:
        i = b.get("id")
        if not i or i in seen:
            continue
        seen[i] = b
    out = []
    for i, b in seen.items():
        cid = str(b.get("category_id") or "")
        category = cat_map.get(cid) or ("其它" if not cid else strip_html(b.get("category") or "")[:80])
        # R2-B-06：封面路径函数可能返回 None，先判空再取相对路径。
        bc = book_cover_path(i)
        cover_rel = bc.relative_to(ROOT).as_posix() if bc is not None else ""
        out.append({
            "id": i,
            "shard": shard(i),
            "title": strip_html(b.get("title") or "未命名")[:240],
            "author": strip_html(b.get("author") or "")[:120],
            "slogan": strip_html(b.get("slogan") or "")[:300],
            "description": strip_html(b.get("description") or "")[:600],
            "category": category,
            "categoryId": cid,
            "words": b.get("num_words") or 0,
            "clicks": b.get("num_clicks") or 0,
            "marks": b.get("num_marks") or 0,
            "latestChapter": strip_html(b.get("latest_chapter_title") or "")[:160],
            "latestChapterId": b.get("latest_chapter_id") or "",
            "status": b.get("status") or "",
            "created": b.get("created_at") or 0,
            "updated": b.get("updated_at") or 0,
            "coverRemote": b.get("cover") or "",
            "coverTiny": b.get("cover_tiny") or "",
            "cover": cover_rel,
        })
    # 合并通用 HTML 小说站索引：沿用同一份 books-index，前端无需区分来源。
    if novel_web is not None:
        web_books = novel_web.load_web_books()
        if web_books:
            by_id = {x.get("id"): x for x in out}
            by_key = {}
            for x in out:
                k = (novel_web._norm_title(x.get("title")) + "|" +
                     novel_web._norm_author(x.get("author")))
                by_key.setdefault(k, x)
            for w in web_books:
                # 防御性过滤：历史标签/分类页即使残留在 books-web，也不能再进书籍索引。
                if novel_web._is_listing_url(w.get("sourceUrl") or ""):
                    continue
                wid = w.get("id")
                if not wid:
                    continue
                if wid in by_id:
                    continue
                key = (novel_web._norm_title(w.get("title")) + "|" +
                       novel_web._norm_author(w.get("author")))
                duplicate = by_key.get(key)
                if duplicate is None and not w.get("author"):
                    duplicate = by_key.get(novel_web._norm_title(w.get("title")) + "|")
                if duplicate is not None:
                    duplicate.setdefault("sources", [])
                    for src in (w.get("sources") or []):
                        if src not in duplicate["sources"]:
                            duplicate["sources"].append(src)
                    if not duplicate.get("sourceUrl"):
                        duplicate["sourceUrl"] = w.get("sourceUrl") or ""
                    continue
                bc = book_cover_path(wid)
                cover_rel = bc.relative_to(ROOT).as_posix() if bc is not None else ""
                item = {
                    "id": wid,
                    "shard": shard(wid),
                    "title": strip_html(w.get("title") or "未命名")[:240],
                    "author": strip_html(w.get("author") or "")[:120],
                    "slogan": strip_html(w.get("slogan") or "")[:300],
                    "description": strip_html(w.get("description") or "")[:600],
                    "category": strip_html(w.get("category") or "其它")[:80] or "其它",
                    "categoryId": str(w.get("categoryId") or ""),
                    "words": w.get("words") or 0,
                    "clicks": w.get("clicks") or 0,
                    "marks": w.get("marks") or 0,
                    "latestChapter": strip_html(w.get("latestChapter") or "")[:160],
                    "latestChapterId": w.get("latestChapterId") or "",
                    "status": w.get("status") or "",
                    "created": w.get("created") or 0,
                    "updated": w.get("updated") or 0,
                    "coverRemote": w.get("coverRemote") or "",
                    "coverTiny": w.get("coverTiny") or "",
                    "cover": cover_rel,
                    "source": w.get("source") or "",
                    "sourceUrl": w.get("sourceUrl") or "",
                    "sourceType": w.get("sourceType") or "html",
                    "sources": w.get("sources") or [],
                }
                out.append(item)
                by_id[wid] = item
                by_key[key] = item
    out.sort(key=lambda x: (x.get("updated") or x.get("created") or 0), reverse=True)
    # B4-103：与 serve.py 共用 data/locks/write.lock，全量重建不得覆盖服务侧并发写
    with index_write_lock(DATA):
        atomic_json(DATA / "books-index.json", out)
    log(f"books-index built: {len(out)} unique books")
    return out


def crawl_book_covers(limit=0):
    items = load_books_index()
    if limit:
        items = items[:limit]
    # 没有 coverRemote/coverTiny 的小说没有可下载封面，不能算进分母。
    remote_items = [b for b in items if safe_id(b.get("id")) and (b.get("coverRemote") or b.get("coverTiny"))]
    total = len(remote_items)
    # B-11：完成判定复用多扩展名查找（gif/webp/png/jpg/avif），不再只认 .jpg。
    done = sum(1 for b in remote_items if find_book_cover(b["id"]))
    queue = [b for b in remote_items if not find_book_cover(b["id"])
             and (b.get("coverRemote") or b.get("coverTiny"))][:limit or None]
    log(f"books-covers: {done}/{total} already, queue={len(queue)}")

    def work(b):
        i = b["id"]
        data = get_bytes(b.get("coverRemote") or b.get("coverTiny") or "")
        if not data:
            return False
        ext, animated = _image_kind(data)
        dest = book_cover_path(i, ext)
        if dest is None:
            return False
        return _save_cover(data, dest, ext, animated, (720, 960))

    n = 0
    with ThreadPoolExecutor(max_workers=worker_count("books-covers", "COVER_WORKERS")) as ex:
        futs = {ex.submit(work, b): b for b in queue}
        for fut in as_completed(futs):
            if future_ok(fut, "asset"):
                n += 1
            if (done + n) % 10 == 0:
                write_progress("books_covers", {"stage": "covers", "total": total,
                                                 "done": done + n, "updated_at": int(time.time())})
    write_progress("books_covers", {"stage": "covers", "total": total,
                                     "done": done + n, "updated_at": int(time.time())})
    log(f"books-covers finished +{n}, total {done + n}/{total}")


def crawl_book_details(limit=0, shard_count=1, shard_index=0):
    items = load_books_index()
    # R2-B-13：详情阶段同样按分片归并，多进程并行时同一 id 不重复抓取。
    if shard_count > 1:
        items = [b for b in items if in_shard(str(b.get("id") or ""), shard_count, shard_index)]
    items = [b for b in items if book_matches_base(b)]
    if limit:
        items = items[:limit]
    # B-06：非法 id 不进队列、不拼文件名。
    items = [b for b in items if safe_id(b.get("id"))]
    total = len(items)
    done = sum(1 for b in items if book_json_path(b["id"]).exists())
    queue = [b for b in items if not book_json_path(b["id"]).exists()][:limit or None]
    log(f"books-details: mode={'html' if base_is_novel_html() else 'api'} base={BASE or '-'} {done}/{total} already, queue={len(queue)}")

    def work(b):
        i = b["id"]
        dest = book_json_path(i)
        if dest is None:
            return False
        if b.get("sourceUrl"):
            if novel_web is None:
                return False
            obj = novel_web.build_book_detail(b)
            if not obj:
                return False
            atomic_json(dest, obj)
            try:
                novel_web.update_web_book(i, obj.get("book") or {})
            except Exception as e:
                log("web-book-sync: %r" % e)
            return True
        obj = get_json(f"{BASE}/console/api/books/{i}")
        if not obj:
            return False
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_name(dest.name + ".%d.tmp" % os.getpid())
        tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, dest)
        return True

    n = 0
    fail = 0
    consecutive_fail = 0
    aborted = False
    last_report = [0.0]

    def report(force=False):
        now = time.time()
        if not force and now - last_report[0] < 1.0:
            return
        last_report[0] = now
        write_progress("books_details", {"stage": "details", "total": total,
                                         "done": done + n, "failed": fail,
                                         "completed": n + fail, "queue": len(queue),
                                         "updated_at": int(now)})

    report(True)
    ex = ThreadPoolExecutor(max_workers=worker_count("books-details", "DETAIL_WORKERS"))
    try:
        futs = {ex.submit(work, b): b for b in queue}
        for fut in as_completed(futs):
            if future_ok(fut, "asset"):
                n += 1
                consecutive_fail = 0
            else:
                fail += 1
                consecutive_fail += 1
            report()
            if (n + fail) % 50 == 0:
                log(f"books-details: +{n} ok, {fail} fail / {len(queue)} "
                    f"(total {done + n}/{total})")
            if consecutive_fail >= 50:
                aborted = True
                log(f"books-details: abort after {consecutive_fail} consecutive failures "
                    f"(ok={n}, fail={fail}, total={done + n}/{total})")
                ex.shutdown(wait=False, cancel_futures=True)
                break
    finally:
        ex.shutdown(wait=False, cancel_futures=True)
    report(True)
    if aborted:
        raise RuntimeError(f"books-details aborted after {consecutive_fail} consecutive failures")
    if n == 0 and fail > 0:
        raise RuntimeError(f"books-details: all {fail} requests failed (total {total}, done {done})")
    log(f"books-details finished +{n} ok, {fail} fail, total {done + n}/{total}")


def crawl_book_chapters(limit=0, shard_count=1, shard_index=0):
    books = load_books_index()
    # R2-B-13：章节阶段按书 id 分片归并，多进程并行时同一本书的章节不重复抓取。
    if shard_count > 1:
        books = [b for b in books if in_shard(str(b.get("id") or ""), shard_count, shard_index)]
    books = [b for b in books if book_matches_base(b)]
    chapters_total = 0
    existing_chapters = 0
    missing_total = 0
    first_tasks = []
    # R2-B-12：跨批次/并发 worker 复查存在性；已入队章节不再重复入队。
    queued = set()

    # 第一遍只扫描目录，记下“每本书缺的第一章”，不在内存里保存几百万个章节任务。
    # 旧实现会把 371 万章全部塞进 tasks 再排序，进程常驻内存会涨到 4GB 以上。
    # 扫描阶段只刷新“扫描进度”，保留上一次已下载章节数，避免刚启动时
    # 把进度条短暂打回 0；扫描完成后会写入本次真实的 total/done。
    previous = read_json(DATA / "progress-books_chapters.json", {}) or {}
    try:
        prev_done = int(previous.get("done") or 0)
    except Exception:
        prev_done = 0
    try:
        prev_total = int(previous.get("total") or 0)
    except Exception:
        prev_total = 0
    last_scan_write = [0.0]
    write_progress("books_chapters", {"stage": "scan", "total": prev_total,
                                      "done": prev_done, "queue": 0, "scanning": 0,
                                      "scan_total": len(books),
                                      "updated_at": int(time.time())})
    for book_i, b in enumerate(books):
        if book_i % 50 == 0:
            now = time.time()
            if now - last_scan_write[0] >= 1.0:
                last_scan_write[0] = now
                write_progress("books_chapters", {"stage": "scan", "total": prev_total,
                                                  "done": prev_done,
                                                  "queue": 0, "scanning": book_i,
                                                  "scan_total": len(books),
                                                  "updated_at": int(time.time())})
        bid = b.get("id")
        if not bid:
            continue
        p = book_json_path(bid)
        if not p or not p.exists():
            continue
        obj = read_json(p, {}) or {}
        chapters = obj.get("chapters") or []
        chapters_total += len(chapters)
        cdir = chapter_json_path(bid, "_").parent
        existing_ids = {x.stem for x in cdir.glob("*.json")} if cdir.exists() else set()
        present = 0
        first_missing = None
        first_idx1 = None
        for ch in chapters:
            cid = ch.get("id")
            if cid and cid in existing_ids:
                present += 1
            elif cid:
                if first_missing is None:
                    first_missing = ch
                if first_idx1 is None and str(ch.get("index")) == "1":
                    first_idx1 = ch
        existing_chapters += present
        missing_total += max(0, len(chapters) - present)
        first_pick = first_idx1 or first_missing
        if first_pick and first_pick.get("id"):
            queued.add(bid + "|" + str(first_pick.get("id")))
            first_tasks.append((bid, first_pick.get("id"), first_pick))

    if limit:
        first_tasks = first_tasks[:limit]
    queue_total = min(missing_total, limit) if limit else missing_total
    log(f"books-chapters: queue={queue_total}, known total={chapters_total}, "
        f"existing={existing_chapters}, first-batch={len(first_tasks)}")

    def work(task):
        bid, cid, ch = task
        dest = chapter_json_path(bid, cid)
        if dest is None:
            return False
        # R2-B-12：执行前复查文件存在性，并发/重复入队时不再重复抓取、互相覆盖。
        if dest.exists():
            return False
        if ch.get("url"):
            if novel_web is None:
                return False
            return novel_web.fetch_chapter(ch["url"], dest)
        obj = get_json(f"{BASE}/console/api/chapters/{cid}")
        if not obj:
            return False
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_name(dest.name + ".%d.tmp" % os.getpid())
        tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, dest)
        return True

    n = 0
    last_write = [0.0]

    def report(force=False):
        now = time.time()
        if not force and now - last_write[0] < 0.5:
            return
        last_write[0] = now
        write_progress("books_chapters", {"stage": "chapters", "total": chapters_total,
                                           "done": existing_chapters + n,
                                           "done_this_run": n, "queue": queue_total,
                                           "updated_at": int(time.time())})

    report(True)
    with ThreadPoolExecutor(max_workers=worker_count("books-chapters", "DETAIL_WORKERS")) as ex:
        def run_batch(batch):
            nonlocal n
            if not batch:
                return
            futs = {ex.submit(work, t): t for t in batch}
            for fut in as_completed(futs):
                if future_ok(fut, "chapter"):
                    n += 1
                report()
                if n > 0 and n % 100 == 0:
                    log(f"books-chapters: +{n}/{queue_total}")

        # 先补每本书的第一章，保证任何一本都能打开；第一批最多一万多个任务。
        run_batch(first_tasks)

        # 再按书流式补后续章节：一次只保留一本书的目录，避免 371 万任务常驻。
        if not limit or n < limit:
            batch = []
            for b in books:
                if limit and n + len(batch) >= limit:
                    break
                bid = b.get("id")
                if not bid:
                    continue
                p = book_json_path(bid)
                if not p or not p.exists():
                    continue
                obj = read_json(p, {}) or {}
                chapters = obj.get("chapters") or []
                cdir = chapter_json_path(bid, "_").parent
                existing_ids = {x.stem for x in cdir.glob("*.json")} if cdir.exists() else set()
                for ch in chapters:
                    if limit and n + len(batch) >= limit:
                        break
                    cid = ch.get("id")
                    key = bid + "|" + str(cid or "")
                    if not cid or cid in existing_ids or key in queued:
                        continue
                    queued.add(key)
                    batch.append((bid, cid, ch))
                    if len(batch) >= 1000:
                        run_batch(batch)
                        batch = []
                        if limit and n >= limit:
                            break
                if limit and n >= limit:
                    break
            run_batch(batch)

    report(True)
    log(f"books-chapters finished +{n}/{queue_total}")


def main():
    global RUN_WORKERS
    ap = argparse.ArgumentParser()
    ap.add_argument("stage", choices=[
        "apps-index", "apps-covers", "apps-details", "sections", "authors",
        "ranking-plan", "books-index", "books-covers", "books-details", "books-chapters",
        "movies-index", "movies-covers", "movies-details", "movies-prune",
        "shorts-index", "shorts-covers", "shorts-details",
        "cards-index", "cards-covers", "cards-details",
        "build-index"
    ])
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--page-start", type=int, default=1)
    ap.add_argument("--page-end", type=int, default=0)
    ap.add_argument("--rankings", default="", help="逗号分隔的 ranking；空=全部")
    ap.add_argument("--ranking-max-pages", type=int, default=0,
                    help="每个非主榜单最多抓前 N 页，0=全部")
    ap.add_argument("--force", action="store_true", help="封面/详情强制重下")
    ap.add_argument("--only-animated", action="store_true",
                    help="封面只修复动态图；已有静态封面且源为静态时不动")
    ap.add_argument("--workers", type=int, default=0,
                    help="并发线程数；0=按阶段默认（详情20、封面16、索引8）")
    ap.add_argument("--shard-count", type=int, default=1,
                    help="多进程分片总数；同一个 id 只由一个进程处理")
    ap.add_argument("--shard-index", type=int, default=0,
                    help="当前分片编号，从 0 开始")
    args = ap.parse_args()
    if args.workers:
        RUN_WORKERS = max(1, min(args.workers, MAX_WORKERS))
    shard_count = max(1, args.shard_count)
    shard_index = max(0, min(args.shard_index, shard_count - 1))
    ranking_list = [x.strip() for x in args.rankings.split(",") if x.strip()] or None
    if args.stage == "apps-index":
        crawl_apps_index(args.page_start, args.page_end or None,
                         rankings=ranking_list,
                         ranking_max_pages=args.ranking_max_pages)
    elif args.stage == "ranking-plan":
        crawl_ranking_plan()
    elif args.stage == "sections":
        crawl_sections(args.limit)
    elif args.stage == "authors":
        crawl_authors()
    elif args.stage == "apps-covers":
        rc = crawl_app_covers(args.limit, force=args.force, only_animated=args.only_animated,
                              shard_count=shard_count, shard_index=shard_index)
        if rc:
            sys.exit(rc)

    elif args.stage == "apps-details":
        crawl_app_details(args.limit, shard_count=shard_count, shard_index=shard_index)
    elif args.stage == "books-index":
        crawl_books_index()
    elif args.stage == "books-covers":
        crawl_book_covers(args.limit)
    elif args.stage == "books-details":
        crawl_book_details(args.limit, shard_count=shard_count, shard_index=shard_index)
    elif args.stage == "books-chapters":
        crawl_book_chapters(args.limit, shard_count=shard_count, shard_index=shard_index)
    elif args.stage == "cards-index":
        if card_web is None:
            raise RuntimeError("角色卡抓取模块未加载")
        card_web.discover_site(BASE, args.limit)
        card_web.build_index()
    elif args.stage == "cards-details":
        if card_web is None:
            raise RuntimeError("角色卡抓取模块未加载")
        card_web.crawl_details(args.limit)
        card_web.build_index()
    elif args.stage == "cards-covers":
        if card_web is None:
            raise RuntimeError("角色卡抓取模块未加载")
        card_web.crawl_covers(args.limit)
        card_web.build_index()
    elif args.stage == "movies-index":
        if movie_web is None:
            raise RuntimeError("影视抓取模块未加载")
        movie_web.discover_site(BASE)
        movie_web.build_index()
    elif args.stage == "movies-details":
        if movie_web is None:
            raise RuntimeError("影视抓取模块未加载")
        movie_web.crawl_details(args.limit)
        movie_web.build_index()
    elif args.stage == "movies-covers":
        if movie_web is None:
            raise RuntimeError("影视抓取模块未加载")
        movie_web.crawl_covers(args.limit)
        movie_web.build_index()
    elif args.stage == "movies-prune":
        if movie_web is None:
            raise RuntimeError("影视抓取模块未加载")
        print(movie_web.prune_movie_records())
    elif args.stage == "shorts-index":
        if movie_web is None:
            raise RuntimeError("短视频抓取模块未加载")
        movie_web.discover_site(BASE, kind="short")
        movie_web.build_index(kind="short")
    elif args.stage == "shorts-details":
        if movie_web is None:
            raise RuntimeError("短视频抓取模块未加载")
        movie_web.crawl_details(args.limit, kind="short")
        movie_web.build_index(kind="short")
    elif args.stage == "shorts-covers":
        if movie_web is None:
            raise RuntimeError("短视频抓取模块未加载")
        movie_web.crawl_covers(args.limit, kind="short")
        movie_web.build_index(kind="short")
    elif args.stage == "build-index":
        build_apps_index()
        build_books_index()
        if movie_web is not None:
            movie_web.build_index()
        if card_web is not None:
            card_web.build_index()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        log("crawl interrupted by user")
    except Exception:
        import traceback
        log("crawl FATAL:\n" + traceback.format_exc(limit=10))
        raise

