#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""通用 HTML 小说站抓取器。

现有 crawl.py 的小说链路只适配原站的 JSON API。这个模块补上普通 HTML
小说站的发现、详情、目录、正文解析，并把数据归一化成前端已经在用的格式：

  data/books-web.json                    网页小说索引（按书名+作者去重）
  books/<shard>/<book_id>.json           {"book": {...}, "chapters": [...]}
  books/<shard>/<book_id>/chapters/<id>.json  {"chapter": {...}}

模块不依赖站点专用 API；对常见模板做定向识别，对其余 HTML 小说站使用
“书籍链接聚类 + 详情页启发式”兜底。
"""
from __future__ import annotations

import hashlib
import html
import json
import os
import random
import re
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from urllib.parse import urljoin, urlsplit, urlunsplit

import os as _os, sys as _sys
_sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "_vendor"))
import requests
from bs4 import BeautifulSoup

import site_samples
import site_auth

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402
import netguard  # noqa: E402  SSRF 私网/回环/链路本地公共判定


def _no_window_kwargs() -> dict:
    """Windows：子进程不弹出控制台黑框（CREATE_NO_WINDOW + STARTF_USESHOWWINDOW/SW_HIDE）。"""
    if os.name != "nt":
        return {}
    kw: dict = {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0)}
    si = subprocess.STARTUPINFO()
    si.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    si.wShowWindow = 0  # SW_HIDE
    kw["startupinfo"] = si
    return kw

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
WEB_INDEX = DATA / "books-web.json"

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
TIMEOUT = 15
RETRIES = 2
MAX_DISCOVERY_PAGES = 80
MAX_DIRECTORY_PAGES = 80
MAX_BODY = 20 * 1024 * 1024
MAX_REDIRECT_HOPS = 8

_thread_local = threading.local()
_write_lock = threading.Lock()
_HOST_LOCK = threading.Lock()
_HOST_BACKOFF: dict[str, float] = {}

NAV_WORDS = {
    "首页", "书架", "我的书架", "阅读记录", "登录", "注册", "退出", "搜索",
    "分类", "排行", "排行榜", "全本", "完本", "新书", "书库", "目录",
    "上一页", "下一页", "上一章", "下一章", "返回", "返回分类", "电脑版",
    "手机版", "加入书架", "推荐本书", "开始阅读", "立即阅读", "查看目录",
    "查看更多章节", "完整目录", "章节目录", "直达底部", "TXT下载",
}
SITE_WORDS = ("小说", "书屋", "文学", "看书", "书斋", "书城", "阅读网", "网站")


def log(msg):
    print(msg, flush=True)


def _session():
    s = getattr(_thread_local, "s", None)
    if s is None:
        s = requests.Session()
        s.headers.update({
            "User-Agent": UA,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.6",
        })
        _thread_local.s = s
    return s


def _decode(raw: bytes, header_encoding: str = "") -> str:
    head = raw[:4096].decode("ascii", "ignore").lower()
    m = re.search(r'charset\s*=\s*["\']?([\w-]+)', head)
    enc = m.group(1) if m else ""
    if not enc and header_encoding and header_encoding.lower() not in ("iso-8859-1", "latin-1"):
        enc = header_encoding
    if enc and enc.lower() in ("gbk", "gb2312"):
        enc = "gb18030"
    if enc:
        try:
            return raw.decode(enc, errors="replace")
        except LookupError:
            pass
    # 没有声明编码时优先 UTF-8；GBK 页面通常不是合法 UTF-8，再用 GB18030 兜底。
    for fallback in ("utf-8", "gb18030"):
        try:
            return raw.decode(fallback)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace")


def _host_blocked_until(host: str) -> float:
    with _HOST_LOCK:
        return float(_HOST_BACKOFF.get(host, 0))


def _note_host_blocked(host: str, seconds: float):
    with _HOST_LOCK:
        _HOST_BACKOFF[host] = max(_HOST_BACKOFF.get(host, 0), time.time() + seconds)


def host_backoff_remaining(url):
    """当前 URL 所属 host 还要等多久（秒）；用于识别持续限流并让阶段尽快失败。"""
    try:
        return max(0.0, _host_blocked_until(host_of(url)) - time.time())
    except Exception:
        return 0.0


def _retry_after_seconds(resp, default):
    try:
        raw = str((getattr(resp, "headers", {}) or {}).get("Retry-After") or "").strip()
        if raw:
            return max(1.0, min(float(raw), 600.0))
    except Exception:
        pass
    return float(default)


def fetch_html(url, timeout=TIMEOUT, tries=RETRIES):
    """返回 (html, final_url)，失败返回 (None, url)。"""
    if not url:
        return None, url
    # SSRF：入口先拦非法 scheme/netloc 与私网/回环目标（与 card_web/site_samples 同口径）。
    blocked, reason = netguard.url_blocked(url)
    if blocked:
        log("novel-web fetch blocked %s (%s)" % (url, reason))
        return None, url
    host = host_of(url)
    last = None
    for i in range(max(1, tries)):
        wait = _host_blocked_until(host) - time.time()
        if wait > 0:
            time.sleep(min(wait, 60.0) + random.uniform(0.0, 1.0))
        r = None
        try:
            current = url
            # 关闭自动跟随，逐跳校验重定向目标；重定向到私网/环回/非法 scheme 立即拒绝。
            for _hop in range(MAX_REDIRECT_HOPS):
                r = _session().get(current, timeout=timeout, allow_redirects=False, stream=True,
                                   headers=site_auth.headers_for(current))
                if r.status_code in (301, 302, 303, 307, 308):
                    loc = r.headers.get("Location") or ""
                    r.close()
                    r = None
                    if not loc:
                        last = "redirect missing location"
                        break
                    nxt = urljoin(current, loc)
                    blocked_next, reason_next = netguard.url_blocked(nxt)
                    if blocked_next:
                        log("novel-web redirect blocked %s -> %s (%s)" % (current, nxt, reason_next))
                        return None, url
                    current = nxt
                    continue
                break
            if r is None:
                last = last or "too many redirects"
                time.sleep(0.7 * (i + 1))
                continue
            if r.status_code == 429:
                last = "HTTP 429"
                r.close()
                _note_host_blocked(host, _retry_after_seconds(r, 60))
                break
            if r.status_code == 503:
                last = "HTTP 503"
                r.close()
                _note_host_blocked(host, _retry_after_seconds(r, 30))
                break
            if r.status_code >= 400:
                last = "HTTP %s" % r.status_code
                r.close()
                if r.status_code in (401, 403, 404):
                    break
            else:
                chunks, size = [], 0
                for chunk in r.iter_content(65536):
                    if not chunk:
                        continue
                    size += len(chunk)
                    if size > MAX_BODY:
                        last = "body too large"
                        break
                    chunks.append(chunk)
                final = current
                header_encoding = r.encoding or ""
                r.close()
                if chunks:
                    return _decode(b"".join(chunks), header_encoding), final
        except Exception as e:
            last = "%s: %s" % (type(e).__name__, str(e)[:120])
            _note_host_blocked(host, 5)
        time.sleep(0.7 * (i + 1))
    if last:
        log("novel-web fetch failed %s (%s)" % (url, last))
    return None, url


def render_html(url, timeout=45):
    """用本机 Chrome 无头渲染 JS 页面，作为极少数“壳页”的兜底。

    N12 风险标注：本工具为本地手动调用的离线抽取工具，URL 来自远端发现链接。
    已去除 --no-sandbox（本机 Chrome 无头默认带沙箱；关闭沙箱会放大远端页面利用面）；
    临时 profile 用完即删，并禁用扩展/同步/后台网络/第三方存储。若个别环境必须带
    --no-sandbox 才能启动，属降级风险，需在工具说明中标注，发行版不得默认开启。
    """
    # B3-188：子进程参数逐项构造；URL 仅放行 http/https，拦截 javascript:/data: 等异常 scheme。
    parsed = urlsplit(url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        return None
    # SSRF：无头浏览器前拦截回环/链路本地/私网/保留地址（私网段可经 DIYAI_LIB_PRIVATE_ALLOW 放行）。
    blocked, _reason = netguard.url_blocked(url)
    if blocked:
        return None
    # B3-126~130：浏览器路径可经 NOVEL_WEB_BROWSER 覆盖；Windows 候选仅在 nt 平台拼接，
    # 非 nt 不再展开 %LOCALAPPDATA% 字面量。
    candidates = []
    env_browser = os.environ.get("NOVEL_WEB_BROWSER", "").strip()
    if env_browser:
        candidates.append(env_browser)
    if os.name == "nt":
        candidates += [
            r"C:\Program Files\Google\Chrome\Application\chrome.exe",
            r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
            os.path.expandvars(r"%LOCALAPPDATA%\Google\Chrome\Application\chrome.exe"),
            r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
            r"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
        ]
    else:
        candidates += ["/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/chromium-browser"]
    chrome = None
    for p in candidates:
        if p and os.path.exists(p):
            chrome = p
            break
    if not chrome:
        return None
    # 子进程上限跟随入参（原为硬编码 18s，稍慢的站必超时 → 学习直接失败）。
    budget = max(20, min(int(timeout or 45), 90))
    last_err = ""
    for attempt in (1, 2):
        profile = tempfile.mkdtemp(prefix="novel-chrome-")
        cmd = [chrome, "--headless=new", "--disable-gpu",
               "--disable-dev-shm-usage", "--disable-extensions", "--disable-sync",
               "--disable-background-networking", "--disable-default-apps",
               "--disable-third-party-cookies",
               "--virtual-time-budget=7000", "--user-data-dir=" + profile,
               "--dump-dom", url]
        try:
            with _render_semaphore:
                r = subprocess.run(cmd, capture_output=True, timeout=budget, **_no_window_kwargs())
            out = r.stdout.decode("utf-8", errors="replace") if (r.returncode == 0 and r.stdout) else ""
            # 空壳页（<body> 几乎没内容）不算渲染成功，换新 profile 再试一次。
            if out and len(out) > 400:
                return out
            last_err = "empty or rc=%s len=%s" % (r.returncode, len(out))
        except Exception as e:
            last_err = "%s: %s" % (type(e).__name__, str(e)[:100])
        finally:
            try:
                import shutil
                shutil.rmtree(profile, ignore_errors=True)
            except Exception:
                pass
    if last_err:
        log("novel-web render failed %s (%s)" % (url, last_err[:120]))
    return None


_render_semaphore = threading.Semaphore(2)


def canonical(url: str) -> str:
    if not url:
        return ""
    p = urlsplit(url.strip())
    if not p.scheme:
        return url.strip()
    path = re.sub(r"/{2,}", "/", p.path or "/")
    if not path:
        path = "/"
    # 去掉常见跟踪参数，保留可能影响内容的参数。
    query = p.query
    if query:
        kept = []
        for part in query.split("&"):
            if part and not re.match(r"^(utm_|spm|from|ref|share)", part, re.I):
                kept.append(part)
        query = "&".join(kept)
    return urlunsplit((p.scheme.lower(), p.netloc.lower(), path, query, ""))


def host_of(url: str) -> str:
    try:
        return urlsplit(url).netloc.lower()
    except Exception:
        return ""


def _host_slug(host: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", (host or "web").lower()).strip("-")
    return (s or "web")[:28]


def _abs(base: str, href: str) -> str:
    try:
        return canonical(urljoin(base, html.unescape(str(href or "").strip())))
    except Exception:
        return ""


def _txt(node_or_str) -> str:
    s = node_or_str.get_text(" ", strip=True) if hasattr(node_or_str, "get_text") else str(node_or_str or "")
    s = html.unescape(s)
    return re.sub(r"\s+", " ", s).strip()


def _norm_title(s: str) -> str:
    s = html.unescape(str(s or "")).lower()
    s = re.sub(r"(最新章节|全文阅读|无弹窗|txt下载|免费阅读|最新章节列表|章节目录)", "", s)
    s = re.sub(r"[《》「」“”\"'`·•,，.。!！?？:：;；/\\|_\-—()（）\[\]【】\s]", "", s)
    return s.strip()


def _norm_author(s: str) -> str:
    s = html.unescape(str(s or "")).lower()
    s = re.sub(r"^(作\s*者|著\s*者)[:：]?", "", s)
    s = re.sub(r"(著|作品)$", "", s)
    s = re.sub(r"[\s,，.。·•/\\|_\-—()（）\[\]【】]", "", s)
    return s.strip()


def book_id_for(url: str) -> str:
    u = canonical(url)
    return "web-%s-%s" % (_host_slug(host_of(u)), hashlib.sha1(u.encode("utf-8")).hexdigest()[:10])


def shard_of(book_id: str) -> str:
    return hashlib.sha1(str(book_id).encode("utf-8")).hexdigest()[:2]


def _meta(soup, *names):
    for name in names:
        node = soup.find("meta", attrs={"property": name})
        if node and node.get("content"):
            return _txt(node.get("content"))
        node = soup.find("meta", attrs={"name": name})
        if node and node.get("content"):
            return _txt(node.get("content"))
    return ""


def _clean_title(t: str) -> str:
    t = _txt(t)
    t = re.sub(r"^.*?>\s*", "", t)
    t = t.lstrip("> ")
    t = re.sub(r"[，,]\s*第\s*\d+\s*页\s*$", "", t)
    t = re.sub(r"[_|｜].*$", "", t) if re.search(r"[_|｜]", t) else t
    m = re.search(r"[-—]\s*([^-—]{1,20})$", t)
    if m and any(w in m.group(1) for w in SITE_WORDS):
        t = t[:m.start()].rstrip()
    t = re.sub(r"(最新章节列表|最新章节|章节目录|全文阅读|无弹窗|免费阅读|小说全文|小说)$", "", t)
    return t.strip(" 《》「」")[:240]


def _first_title(soup, page_url):
    # 先看 <title> 的书名段，再和 h1 对齐，避免选中站点名 h1。
    title_seg = _clean_title(soup.title.get_text(" ", strip=True)) if soup.title else ""
    if title_seg:
        for h in soup.find_all(["h1", "h2"]):
            c = _clean_title(h.get_text(" ", strip=True))
            if c and (c in title_seg or title_seg in c) and len(c) >= 2:
                return c
    t = _meta(soup, "og:novel:book_name", "og:title", "book:title")
    if t:
        c = _clean_title(t)
        if c:
            return c
    for h in soup.find_all(["h1", "h2"]):
        c = _clean_title(h.get_text(" ", strip=True))
        if not c or c in ("简介", "章节列表", "相关推荐", "目录"):
            continue
        if len(c) <= 3 and any(w in c for w in SITE_WORDS):
            continue
        if c:
            return c
    return title_seg


def _find_author(soup, text, page_url):
    a = _meta(soup, "og:novel:author", "author")
    if a:
        a = re.sub(r"^(作\s*者|著\s*者)[:：]?", "", _txt(a)).strip()
        if a:
            return a[:80]
    m = re.search(r"作\s*者\s*[:：]\s*([^\s|/<>]{1,40})", text)
    if m:
        return m.group(1).strip()[:80]
    for a in soup.find_all("a", href=True):
        href = a.get("href") or ""
        if re.search(r"/(author|user)/", href, re.I):
            t = _txt(a)
            if t and len(t) <= 40 and not re.search(r"(作者|更多|全部|排行)", t):
                return t[:80]
    return ""


def _find_cover(soup, page_url, title=""):
    page_path = urlsplit(page_url or "").path
    page_ids = re.findall(r"\d{3,}", page_path)
    page_id = page_ids[-1] if page_ids else ""

    candidates = []  # (src, source)
    u = _meta(soup, "og:image", "twitter:image")
    if u:
        candidates.append((u, "meta"))
    body_html = str(soup)
    for m in re.finditer(r'"(?:coverUrl|coverImg|cover_cdnUrls?|cover)"\s*:\s*"([^"]+)"', body_html):
        v = m.group(1).replace("\\/", "/")
        if v.startswith("http"):
            candidates.append((v, "json"))
    for img in soup.find_all("img"):
        src = img.get("data-src") or img.get("data-original") or img.get("src") or ""
        if src:
            candidates.append((src, "img"))

    best = None
    for src, source in candidates:
        if not src or re.search(r"(default|logo|blank|nopic|no-?cover|asset/fonts|\.gif$)", src, re.I):
            continue
        score = 0
        trusted = source in ("meta", "json")
        if trusted:
            score += 8
        if page_id and page_id in src:
            score += 12
        alt = ""
        for img in soup.find_all("img"):
            if (img.get("data-src") or img.get("data-original") or img.get("src") or "") == src:
                alt = _txt(img.get("alt") or "")
                parent = img.find_parent(["div", "li", "article", "a", "p"])
                pclass = " ".join(parent.get("class") or []) if parent else ""
                if re.search(r"(cover|book|pic|img|thumb|poster|book-img|info)", pclass, re.I):
                    score += 2
                break
        if title and alt and (title[:6] in alt or alt[:6] in title):
            score += 4
        if re.search(r"(cover|thumb|/img|/image/|book)", src, re.I):
            score += 1
        if score > (best[0] if best else -1):
            best = (score, _abs(page_url, src), trusted)
    if best and page_id and not best[2] and best[0] < 6:
        # 只匹配到站点推荐位的通用图，宁可显示“暂无封面”，也不要挂错书。
        return ""
    return best[1] if best else ""


def _find_description(soup, page_url):
    for sel in (
        ".intro", ".book-intro", ".bookinfo", ".book-info", ".description",
        "#intro", "#description", ".summary", ".desc", ".detail-intro",
        ".book_detail", ".book-detail", ".novel-intro",
    ):
        try:
            node = soup.select_one(sel)
        except Exception:
            node = None
        if node:
            t = _txt(node)
            if len(t) >= 20:
                return t[:1200]
    m = _meta(soup, "description", "og:description")
    if m and len(m) >= 20 and not re.search(r"(最新章节|无弹窗|免费阅读|小说网)", m):
        return m[:1200]
    text = _txt(soup.body or soup)
    m = re.search(r"简\s*介\s*[:：]?\s*(.{20,900}?)(?:章节列表|相关小说|相关推荐|阅读提示|开始阅读|目录)", text)
    if m:
        return m.group(1).strip()[:1200]
    return ""


def _find_words(text):
    m = re.search(r"字\s*数\s*[:：]?\s*([\d.]+)\s*(万)?\s*字", text)
    if not m:
        m = re.search(r"([\d.]+)\s*(万)?\s*字", text)
    if not m:
        return 0
    try:
        n = float(m.group(1))
        value = int(n * 10000) if m.group(2) else int(n)
        # “字数：2”这类多是页面上的序号或误匹配，不应当成真实字数。
        return value if value >= 10 else 0
    except Exception:
        return 0


def _find_category(text):
    m = re.search(r"(?:分\s*类|类\s*别)\s*[:：]\s*([^\s|/<>]{1,30})", text)
    if m:
        return m.group(1).strip()
    m = re.search(r"(玄幻小说|武侠小说|都市小说|历史小说|科幻小说|游戏小说|女生小说|"
                  r"其他小说|玄幻奇幻|仙侠修真|现代言情|古代言情|浪漫青春|悬疑灵异)", text)
    return m.group(1) if m else ""


def _find_status(text):
    m = re.search(r"状\s*态\s*[:：]\s*([^\s|/<>]{1,20})", text)
    if m:
        return m.group(1).strip()
    m = re.search(r"(连载中|已完结|连载|完结|全本)", text)
    return m.group(1) if m else ""


CN_DIGITS = {"零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
             "五": 5, "六": 6, "七": 7, "八": 8, "九": 9}
CN_UNITS = {"十": 10, "百": 100, "千": 1000}


def _cn_number(s: str):
    s = str(s or "").strip()
    if not s:
        return None
    if s.isdigit():
        return int(s)
    total = section = number = 0
    for ch in s:
        if ch in CN_DIGITS:
            number = CN_DIGITS[ch]
        elif ch in CN_UNITS:
            unit = CN_UNITS[ch]
            if number == 0:
                number = 1
            section += number * unit
            number = 0
        elif ch == "万":
            total += (section + number) * 10000
            section = number = 0
        elif ch in "零〇":
            continue
        else:
            return None
    return total + section + number


def chapter_number(title: str):
    t = _txt(title)
    m = re.search(r"(?:第\s*)?([0-9零〇一二两三四五六七八九十百千万]{1,15})\s*[章节回卷]", t)
    if m:
        return _cn_number(m.group(1))
    m = re.search(r"分卷阅读\s*(\d+)", t)
    if m:
        return int(m.group(1))
    m = re.search(r"^\s*(\d{1,5})\s*[、.．:：]?", t)
    if m:
        return int(m.group(1))
    m = re.search(r"Chapter\s*(\d+)", t, re.I)
    if m:
        return int(m.group(1))
    return None


def _chapter_like_text(t: str) -> bool:
    t = _txt(t)
    if not t or len(t) > 120:
        return False
    if t in NAV_WORDS or any(x in t for x in ("最新章节", "章节目录", "查看目录", "全部章节", "完整目录")):
        return False
    if re.search(r"第\s*[0-9零〇一二两三四五六七八九十百千万]{1,15}\s*[章节回卷]", t):
        return True
    if re.search(r"分卷阅读\s*\d+", t):
        return True
    if re.search(r"^\s*\d{1,5}\s*$", t):
        return True
    if re.search(r"Chapter\s*\d+", t, re.I):
        return True
    return False


def _chapter_href(href: str) -> bool:
    path = urlsplit(href).path.lower()
    if not path:
        return False
    if re.search(r"/(?:read|novel|chapter|content)/\d+/\d+(?:\.html?|/)?$", path):
        return True
    if re.search(r"^/\d+/\d+/\d+\.html?$", path):
        return True
    if re.search(r"/\d+/\d+/\d+\.html?$", path) and path.count("/") >= 3:
        return True
    return False


def _is_listing_url(url: str) -> bool:
    """标签、分类、搜索、榜单等聚合页不能当成小说详情页。"""
    path = urlsplit(str(url or "")).path.lower()
    return bool(re.search(
        r"/(tag-|tags?|category|categories|sort|rank|ranking|list|search|login|register|user|author)[^/]*(/|\.|$)",
        path))


def _chapter_belongs_to_book(book_url: str, chapter_url: str) -> bool:
    """按书籍/章节路径里的书号或目录段判断章节是否属于本书。

    小说站详情页常混入“推荐本书”的其它小说章节；这些链接的书号与详情页不一致，
    需要在入目录前剔除，避免同一本里抓到大量重复正文。
    """
    if not book_url or not chapter_url:
        return True
    book_p = urlsplit(book_url)
    chap_p = urlsplit(chapter_url)
    if book_p.netloc and chap_p.netloc and book_p.netloc.lower() != chap_p.netloc.lower():
        return False
    book_nums = re.findall(r"\d+", book_p.path)
    chap_nums = re.findall(r"\d+", chap_p.path)
    if book_nums and any(n in chap_nums for n in book_nums):
        return True
    book_segs = [x for x in book_p.path.split("/") if x]
    chap_segs = [x for x in chap_p.path.split("/") if x]
    if len(book_segs) >= 2 and book_segs[1] in chap_segs:
        return True
    # ztb_* 这类详情页路径不带章节目录段，先保留，正文阶段再按内容去重。
    if any(x.startswith("ztb_") for x in book_segs):
        return True
    return False


def _book_url(url: str) -> bool:
    path = urlsplit(url).path
    host = host_of(url)
    low = path.lower()
    if re.search(r"^/book/\d+(?:\.html?|/)?$", low):
        return True
    if re.search(r"^/index/\d+/?$", low):
        return True
    if re.search(r"^/segment/\d+\.html?$", low):
        return True
    if re.search(r"^/content/\d+\.html?$", low):
        return True
    if re.search(r"^/ztb_\d+\.html?$", low):
        return True
    if re.search(r"^/(?:novel|books?|xiaoshuo|txt|article)/\d+(?:/|\.html?)?$", low):
        return True
    if re.search(r"^/[^/]+/[^/]+\.html?$", low) and "sdasy" in host:
        return True
    return False


def _discovery_url(url: str, text: str) -> bool:
    path = urlsplit(url).path.lower()
    if not path:
        return False
    if re.search(r"/(login|register|passport|logout|user|author|search)(/|\.|$)", path):
        return False
    if _book_url(url) or _chapter_href(url):
        return False
    if path in ("/", ""):
        return True
    if re.search(r"/(sort|category|categories|tags?|tag-|top|rank|ranking|full|quanben|list|"
                 r"page|booklist|library|shuku|fenlei|mulu|all)(/|\.|$)", path):
        return True
    if re.search(r"/cat/\d+(/\d+)?(?:\.html)?$", path):
        return True
    if any(x in text for x in ("分类", "排行", "全部", "更多", "下一页", "完本", "书库", "标签", "专题")):
        return True
    return False


def _chapter_prefix(url: str) -> str:
    path = urlsplit(url or "").path
    m = re.match(r"^(/[^/]+/[^/]+/)(?:\d+|[^/]+)\.html?$", path)
    if m:
        return m.group(1)
    m = re.match(r"^(/[^/]+/)(?:\d+|[^/]+)\.html?$", path)
    return m.group(1) if m else ""


def _chapter_candidates(soup, page_url):
    anchors = soup.find_all("a", href=True)
    # 书页顶部常有“最新章节”小列表，完整目录在“正文 / 章节列表”标题之后。
    # 从最后一个目录标题往后取链接，能避开最新几章被排到目录最前面。
    start = None
    for tag in soup.find_all(["h1", "h2", "h3", "h4", "strong"]):
        t = _txt(tag)
        if len(t) <= 40 and re.search(r"(正\s*文|章节列表|全部章节|章节目录|目录列表)", t) \
                and "最新" not in t:
            start = tag
    if start is not None:
        anchors = start.find_all_next("a", href=True)

    raw = []
    for a in anchors:
        t = _txt(a)
        if not t or len(t) > 120:
            continue
        href = _abs(page_url, a.get("href"))
        if not href or href.startswith("javascript:") or href == canonical(page_url):
            continue
        if t in NAV_WORDS or any(x in t for x in ("上一页", "下一页", "目录", "书架", "首页")):
            continue
        if not (_chapter_like_text(t) or _chapter_href(href)):
            continue
        raw.append((a, t, href))

    # 详情页尾部常混入“相关小说/推荐”的章节链接；保留同一本书的目录前缀。
    if raw:
        groups = {}
        for a, t, href in raw:
            pref = _chapter_prefix(href)
            if pref:
                groups.setdefault(pref, []).append((a, t, href))
        if groups:
            pref, items = max(groups.items(), key=lambda kv: len(kv[1]))
            if len(items) >= 3 and len(items) >= len(raw) * 0.5:
                raw = items

    # 有些模板把最新章节和完整目录放在同一个 ul 里；优先选链接最多的列表容器。
    if raw:
        groups = {}
        for a, t, href in raw:
            node = None
            for parent in a.parents:
                if getattr(parent, "name", "") in ("ul", "ol"):
                    node = parent
                    break
                cls = " ".join(parent.get("class") or []) if hasattr(parent, "get") else ""
                if re.search(r"(section-list|chapter-list|list-chapter|book-list|dir-list)", cls, re.I):
                    node = parent
                    break
            if node is not None:
                groups.setdefault(id(node), (node, []))[1].append((a, t, href))
        if groups:
            best = max(groups.values(), key=lambda kv: len(kv[1]))
            if len(best[1]) >= max(3, int(len(raw) * 0.5)):
                raw = best[1]

    out, seen = [], set()
    for a, t, href in raw:
        if href in seen:
            continue
        seen.add(href)
        out.append({"title": t[:180], "url": href})

    # 只有明确整体倒序时才反转；多卷书每卷章节号会重新开始，不能按章号全局排序。
    nums = [chapter_number(x["title"]) for x in out]
    nums = [x for x in nums if x is not None]
    if len(nums) >= 3:
        desc = sum(1 for a, b in zip(nums, nums[1:]) if a > b)
        asc = sum(1 for a, b in zip(nums, nums[1:]) if a < b)
        if desc > asc * 2:
            out.reverse()
    return out


def _latest_before_catalog(soup, page_url):
    """取“正文/章节列表”标题之前的最新章节块（有的站会把它追加到目录末尾）。"""
    start = None
    for tag in soup.find_all(["h1", "h2", "h3", "h4", "strong"]):
        t = _txt(tag)
        if len(t) <= 40 and re.search(r"(正\s*文|章节列表|全部章节|章节目录|目录列表)", t) \
                and "最新" not in t:
            start = tag
    if start is None:
        return []
    out, seen = [], set()
    for a in reversed(list(start.find_all_previous("a", href=True))):
        t = _txt(a)
        if not _chapter_like_text(t):
            continue
        href = _abs(page_url, a.get("href"))
        if not href or href in seen:
            continue
        seen.add(href)
        out.append({"title": t[:180], "url": href})
        if len(out) >= 20:
            break
    if len(out) < 2:
        return []
    out.sort(key=lambda x: (chapter_number(x.get("title")) if chapter_number(x.get("title")) is not None else 10 ** 9))
    return out


def _directory_links(soup, page_url, full_only=False):
    out, seen = [], set()
    for a in soup.find_all("a", href=True):
        t = _txt(a)
        if not t:
            continue
        href = _abs(page_url, a.get("href"))
        if not href or href.startswith("javascript:") or href == canonical(page_url):
            continue
        if any(x in t for x in ("章节目录", "完整目录", "全部章节", "查看所有章节",
                                 "查看更多章节", "查看目录", "目录列表")):
            if href not in seen:
                seen.add(href)
                out.append(href)
        elif not full_only and t in ("下一页", "下页", "后一页"):
            if href not in seen:
                seen.add(href)
                out.append(href)
    return out


def _merge_chapters(base, extra):
    out, seen = [], set()
    for ch in list(base) + list(extra):
        u = ch.get("url")
        if not u or u in seen:
            continue
        seen.add(u)
        out.append(ch)
    return out


def _schema_text(soup: BeautifulSoup, schema: dict, field: str) -> str:
    sel = (schema.get("selectors") or {}).get(field + "Selector")
    if not sel:
        return ""
    try:
        node = soup.select_one(sel)
    except Exception:
        return ""
    return _txt(node) if node else ""


def _schema_chapters(soup: BeautifulSoup, page_url: str, schema: dict) -> list[dict]:
    selectors = schema.get("selectors") or {}
    nodes = []
    if selectors.get("chapterLinkSelector"):
        try:
            nodes = soup.select(selectors["chapterLinkSelector"])
        except Exception:
            nodes = []
    elif selectors.get("chapterContainerSelector"):
        try:
            nodes = soup.select(selectors["chapterContainerSelector"] + " a")
        except Exception:
            nodes = []
    out, seen = [], set()
    for a in nodes:
        href = a.get("href") or ""
        if not href or href.startswith("javascript:"):
            continue
        href = _abs(page_url, href)
        if href in seen:
            continue
        seen.add(href)
        out.append({"title": _txt(a)[:180], "url": href})
    return out


def _collect_directory(book_url, soup, chapters, seeds=None):
    queue = list(seeds) if seeds is not None else _directory_links(soup, book_url)
    visited = {canonical(book_url)}
    pages = 0
    while queue and pages < MAX_DIRECTORY_PAGES:
        url = queue.pop(0)
        if not url or url in visited:
            continue
        visited.add(url)
        html_text, final_url = fetch_html(url, tries=2)
        pages += 1
        if not html_text:
            continue
        s = BeautifulSoup(html_text, "lxml")
        new = _chapter_candidates(s, final_url or url)
        before = len(chapters)
        chapters = _merge_chapters(chapters, new)
        if len(chapters) == before and not _directory_links(s, final_url or url):
            continue
        for nxt in _directory_links(s, final_url or url):
            if nxt not in visited:
                queue.append(nxt)
    return chapters


def parse_book_page(html_text, page_url, fetch_directory=True):
    soup = BeautifulSoup(html_text, "lxml")
    schema = site_samples.get_schema(page_url) if page_url else {}
    text = _txt(soup.body or soup)
    title = _schema_text(soup, schema, "title") or _first_title(soup, page_url)
    author = _schema_text(soup, schema, "author") or _find_author(soup, text, page_url)
    desc = _schema_text(soup, schema, "description") or _find_description(soup, page_url)
    category = _find_category(text)
    status = _find_status(text)
    words = _find_words(text)
    cover = _find_cover(soup, page_url, title)
    chapters = _schema_chapters(soup, page_url, schema) or _chapter_candidates(soup, page_url)
    if fetch_directory:
        full_links = _directory_links(soup, page_url, full_only=True)
        if full_links:
            # 书页上的“最新章节”不是目录，直接以完整目录页为准。
            chapters = _collect_directory(page_url, soup, [], seeds=full_links)
        elif len(chapters) < 3:
            chapters = _collect_directory(page_url, soup, chapters)
        else:
            # 只有“下一页”式分页时，当前页就是目录第一页，保留再追加。
            more = _directory_links(soup, page_url)
            if more:
                latest = _latest_before_catalog(soup, page_url)
                latest_urls = {x["url"] for x in latest}
                chapters = _collect_directory(page_url, soup, chapters, seeds=more)
                if latest_urls:
                    # 末页会把顶部“最新章节”再追加一次；先剔除，再放回末尾。
                    chapters = [x for x in chapters if x["url"] not in latest_urls]
                if latest:
                    chapters = _merge_chapters(chapters, latest)
    chapters = [ch for ch in chapters if _chapter_belongs_to_book(page_url, ch.get("url") or "")]
    for i, ch in enumerate(chapters, 1):
        ch["index"] = i
        ch["id"] = "ch-" + hashlib.sha1(ch["url"].encode("utf-8")).hexdigest()[:16]
        ch["num_words"] = 0
    return {
        "title": title,
        "author": author,
        "description": desc,
        "category": category,
        "status": status,
        "words": words,
        "cover": cover,
        "chapters": chapters,
    }


def _card_info(a):
    """从书籍链接所在的卡片里补作者和封面。"""
    title = _txt(a)
    author = ""
    cover = ""
    parent = a
    for _ in range(3):
        parent = parent.find_parent(["li", "div", "article", "tr", "p"]) if parent else None
        if not parent:
            break
        txt = _txt(parent)
        m = re.search(r"作\s*者\s*[:：]\s*([^\s|/<>]{1,40})", txt)
        if m:
            author = m.group(1).strip()
        if not cover or len(txt) < 400:
            for img in parent.find_all("img"):
                src = img.get("data-src") or img.get("data-original") or img.get("src") or ""
                if src and not re.search(r"(default|logo|blank|nopic|no-?cover|asset/fonts|\.gif$)", src, re.I):
                    cover = src
                    break
        if author and cover:
            break
    return title, author, cover


def book_links_from_page(soup, page_url):
    out, seen = [], set()
    for a in soup.find_all("a", href=True):
        t = _txt(a)
        if not t or len(t) > 100 or t in NAV_WORDS:
            continue
        if _chapter_like_text(t):
            continue
        href = a.get("href")
        url = _abs(page_url, href)
        if not url or url.startswith("javascript:") or url == canonical(page_url):
            continue
        if _is_listing_url(url):
            continue
        if not _book_url(url):
            continue
        if url in seen:
            continue
        seen.add(url)
        title, author, cover = _card_info(a)
        title = _clean_title(title or t)
        if not title or title in NAV_WORDS:
            continue
        out.append({"url": url, "title": title, "author": author[:80],
                    "cover": _abs(page_url, cover) if cover else ""})
    # 未知模板兜底：把同一路径模板下出现多次的链接当成书籍入口。
    if not out:
        groups = {}
        for a in soup.find_all("a", href=True):
            t = _txt(a)
            if not t or len(t) > 80 or t in NAV_WORDS or _chapter_like_text(t):
                continue
            url = _abs(page_url, a.get("href"))
            if not url or url.startswith("javascript:"):
                continue
            path = urlsplit(url).path
            if _is_listing_url(url):
                continue
            if not re.search(r"\d", path):
                continue
            tpl = re.sub(r"\d+", "#", path)
            groups.setdefault(tpl, []).append((url, t, a))
        for tpl, items in sorted(groups.items(), key=lambda kv: -len(kv[1])):
            if len(items) < 5:
                continue
            for url, t, a in items:
                if url in seen:
                    continue
                seen.add(url)
                title, author, cover = _card_info(a)
                out.append({"url": url, "title": _clean_title(title or t),
                            "author": author[:80],
                            "cover": _abs(page_url, cover) if cover else ""})
    return out


def _merge_source(rec, cand):
    src = {
        "site": host_of(cand["url"]),
        "url": cand["url"],
        "title": cand.get("title") or "",
        "author": cand.get("author") or "",
        "fetchedAt": int(time.time()),
    }
    rec.setdefault("sources", [])
    if not any(x.get("url") == src["url"] for x in rec["sources"]):
        rec["sources"].append(src)
    if not rec.get("coverRemote") and cand.get("cover"):
        rec["coverRemote"] = cand["cover"]


def load_web_books():
    try:
        obj = json.loads(WEB_INDEX.read_text(encoding="utf-8"))
    except Exception:
        return []
    if isinstance(obj, dict):
        obj = obj.get("books") or []
    return [x for x in obj if isinstance(x, dict) and x.get("id")]


def save_web_books(books):
    WEB_INDEX.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps({"books": books, "updatedAt": int(time.time())},
                         ensure_ascii=False, separators=(",", ":"))
    with _write_lock:
        tmp = WEB_INDEX.with_name(WEB_INDEX.name + ".%d.tmp" % os.getpid())
        tmp.write_text(payload, encoding="utf-8")
        os.replace(tmp, WEB_INDEX)


def _record(cand):
    url = cand["url"]
    bid = book_id_for(url)
    now = int(time.time())
    rec = {
        "id": bid,
        "shard": shard_of(bid),
        "title": cand.get("title") or "未命名",
        "author": cand.get("author") or "",
        "slogan": "",
        "description": "",
        "category": "",
        "categoryId": "",
        "words": 0,
        "clicks": 0,
        "marks": 0,
        "latestChapter": "",
        "latestChapterId": "",
        "status": "",
        "created": now,
        "updated": now,
        "coverRemote": cand.get("cover") or "",
        "coverTiny": "",
        "cover": "",
        "source": host_of(url),
        "sourceUrl": url,
        "sourceType": "html",
    }
    _merge_source(rec, cand)
    return rec


def _find_duplicate(rec, books, by_key, by_title):
    key = _norm_title(rec["title"]) + "|" + _norm_author(rec.get("author"))
    if key in by_key:
        return by_key[key]
    t = _norm_title(rec["title"])
    if t in by_title:
        old = by_title[t]
        if not rec.get("author") or not old.get("author"):
            return old
    return None


def _reindex(books):
    by_key, by_title = {}, {}
    for b in books:
        k = _norm_title(b.get("title")) + "|" + _norm_author(b.get("author"))
        by_key.setdefault(k, b)
        by_title.setdefault(_norm_title(b.get("title")), b)
    return by_key, by_title


def crawl_site_index(base, max_pages=MAX_DISCOVERY_PAGES, max_books=0):
    """从入口页发现书籍并更新 data/books-web.json。"""
    start = canonical(base)
    books = load_web_books()
    by_id = {b.get("id"): b for b in books if b.get("id")}
    by_key, by_title = _reindex(books)
    queue, visited = [start], set()
    pages = 0
    added = merged = 0
    start_count = len(books)

    # 入口本身就是详情页时直接收录。
    def add_candidate(cand):
        nonlocal added, merged
        if not cand.get("url") or not cand.get("title"):
            return
        if _is_listing_url(cand.get("url")):
            return
        rec = _record(cand)
        old = by_id.get(rec.get("id")) or _find_duplicate(rec, books, by_key, by_title)
        if old:
            _merge_source(old, cand)
            if not old.get("author") and rec.get("author"):
                old["author"] = rec["author"]
            if not old.get("coverRemote") and rec.get("coverRemote"):
                old["coverRemote"] = rec["coverRemote"]
            old["updated"] = int(time.time())
            merged += 1
            return
        books.append(rec)
        by_id[rec["id"]] = rec
        by_key[_norm_title(rec["title"]) + "|" + _norm_author(rec.get("author"))] = rec
        by_title.setdefault(_norm_title(rec["title"]), rec)
        added += 1

    while queue and pages < max_pages:
        url = queue.pop(0)
        if not url or url in visited:
            continue
        visited.add(url)
        html_text, final_url = fetch_html(url, tries=3)
        pages += 1
        if not html_text:
            if host_backoff_remaining(url) > 30:
                log("novel-web index aborted: host rate-limited %s" % url)
                raise RuntimeError("novel-web index aborted: host rate-limited")
            continue
        soup = BeautifulSoup(html_text, "lxml")

        # 入口/分类页本身可能是书籍详情；首页不能因为“最新章节”被误判成书。
        chapters = _chapter_candidates(soup, final_url or url)
        if len(chapters) >= 2 and _book_url(final_url or url):
            parsed = parse_book_page(html_text, final_url or url, fetch_directory=True)
            if parsed.get("title"):
                add_candidate({
                    "url": final_url or url,
                    "title": parsed["title"],
                    "author": parsed.get("author") or "",
                    "cover": parsed.get("cover") or "",
                    "parsed": parsed,
                })
                # 详情页不再当发现页，避免把章节页加入队列。
                if _book_url(final_url or url):
                    continue

        for cand in book_links_from_page(soup, final_url or url):
            add_candidate(cand)
            if max_books and len(books) - start_count >= max_books:
                break

        if max_books and len(books) - start_count >= max_books:
            break

        for a in soup.find_all("a", href=True):
            t = _txt(a)
            nxt = _abs(final_url or url, a.get("href"))
            if not nxt or nxt in visited:
                continue
            if host_of(nxt) != host_of(start):
                continue
            if _discovery_url(nxt, t):
                queue.append(nxt)

        save_web_books(books)
        try:
            total_pages = pages + len(queue)
            prog = DATA / "progress-books.json"
            prog.parent.mkdir(parents=True, exist_ok=True)
            tmp_prog = prog.with_name(prog.name + ".%d.tmp" % os.getpid())
            tmp_prog.write_text(json.dumps({
                "stage": "index", "total": len(books), "pages_done": pages,
                "pages_total": max(pages, total_pages), "updated_at": int(time.time()),
            }, ensure_ascii=False), encoding="utf-8")
            os.replace(tmp_prog, prog)
        except Exception as e:
            log("progress-books: %r" % e)
        log("novel-web index: page %d, discovered=%d, added=%d, merged=%d, queue=%d"
            % (pages, len(books), added, merged, len(queue)))

    save_web_books(books)
    log("novel-web index done: pages=%d books=%d added=%d merged=%d"
        % (pages, len(books), added, merged))
    return len(books)


def _book_payload(book, parsed, final_url):
    bid = book["id"]
    chapters = []
    for i, ch in enumerate(parsed.get("chapters") or [], 1):
        cid = ch.get("id") or ("ch-" + hashlib.sha1(ch["url"].encode("utf-8")).hexdigest()[:16])
        chapters.append({
            "id": cid,
            "title": ch.get("title") or ("第%d章" % i),
            "num_words": 0,
            "url": ch["url"],
            "index": i,
        })
    meta = {
        "id": bid,
        "title": parsed.get("title") or book.get("title") or "未命名",
        "author": parsed.get("author") or book.get("author") or "",
        "description": parsed.get("description") or book.get("description") or "",
        "category": parsed.get("category") or book.get("category") or "",
        "status": parsed.get("status") or book.get("status") or "",
        "num_words": parsed.get("words") or book.get("words") or 0,
        "cover": parsed.get("cover") or book.get("coverRemote") or "",
        "source": host_of(final_url or book.get("sourceUrl") or ""),
        "sourceUrl": final_url or book.get("sourceUrl") or "",
        "sourceType": "html",
        "latestChapter": chapters[-1]["title"] if chapters else "",
        "latestChapterId": chapters[-1]["id"] if chapters else "",
    }
    return {"book": meta, "chapters": chapters}


def build_book_detail(book):
    url = book.get("sourceUrl")
    if not url:
        return None
    html_text, final_url = fetch_html(url, tries=3)
    if not html_text:
        return None
    parsed = parse_book_page(html_text, final_url or url, fetch_directory=True)
    if not parsed.get("title") and not parsed.get("chapters"):
        return None
    return _book_payload(book, parsed, final_url or url)


def update_web_book(book_id, meta):
    books = load_web_books()
    changed = False
    now = int(time.time())
    for b in books:
        if b.get("id") != book_id:
            continue
        for k in ("title", "author", "description", "category", "status"):
            if meta.get(k):
                b[k] = meta[k]
        b["words"] = meta.get("num_words") or b.get("words") or 0
        b["latestChapter"] = meta.get("latestChapter") or b.get("latestChapter") or ""
        b["latestChapterId"] = meta.get("latestChapterId") or b.get("latestChapterId") or ""
        if meta.get("cover") and not b.get("coverRemote"):
            b["coverRemote"] = meta["cover"]
        b["updated"] = now
        changed = True
    if changed:
        save_web_books(books)


def _chapter_title(soup, page_url):
    if soup.title:
        t = _clean_title(soup.title.get_text(" ", strip=True))
        if t and "最新章节" not in t and "章节更新" not in t and "章节目录" not in t:
            return t
    t = _meta(soup, "og:novel:chapter_name", "og:title")
    if t:
        c = _clean_title(t)
        if c and c not in ("最新章节",):
            return c
    for h in soup.find_all("h1"):
        cls = " ".join(h.get("class") or [])
        if re.search(r"(title|chapter|head)", cls, re.I):
            c = _clean_title(h.get_text(" ", strip=True))
            if c and not any(w in c for w in SITE_WORDS):
                return c
    for h in soup.find_all("h1"):
        c = _clean_title(h.get_text(" ", strip=True))
        if c and not h.get("class") == ["logo"] and not any(w in c for w in SITE_WORDS):
            return c
    return ""


def parse_chapter_page(html_text, page_url):
    soup = BeautifulSoup(html_text, "lxml")
    schema = site_samples.get_schema(page_url) if page_url else {}
    title = _chapter_title(soup, page_url)
    # 正文容器按文本长度选，避免选中导航。
    best = None
    schema_content_sel = (schema.get("selectors") or {}).get("contentSelector")
    if schema_content_sel:
        try:
            best = soup.select_one(schema_content_sel)
        except Exception:
            best = None
    selectors = (
        "#content", "#chaptercontent", "#chapter-content", "#booktext", "#nr1", "#novelcontent",
        ".novelcontent", ".tplubl", ".content", ".read-content", ".chapter-content", ".article-content",
        ".novel-content", ".book-content", ".text", "article", ".main-content",
    )
    for sel in selectors:
        try:
            nodes = soup.select(sel)
        except Exception:
            nodes = []
        for node in nodes:
            t = node.get_text(" ", strip=True)
            if len(t) > (len(best.get_text(" ", strip=True)) if best else 0):
                best = node
    if best is None:
        # 兜底：取页面中文本量最大的 div。
        divs = soup.find_all(["div", "article", "section"])
        best = max(divs, key=lambda d: len(d.get_text(" ", strip=True)), default=None)
    if best is None:
        return {"title": title, "content": "", "num_words": 0}

    for bad in best.select("script,style,ins,iframe,noscript,header,footer,nav,.ads,.ad,.advert,.recommend,.related"):
        bad.decompose()
    for br in best.find_all("br"):
        br.replace_with("\n")
    for p in best.find_all(["p", "div"]):
        if p.name == "div" and len(p.get_text(" ", strip=True)) < 2:
            continue
        p.append("\n")
    for img in best.find_all("img"):
        src = img.get("data-src") or img.get("data-original") or img.get("src") or ""
        if src:
            img.replace_with("\n![](%s)\n" % _abs(page_url, src))
        else:
            img.decompose()

    text = best.get_text("\n", strip=True)
    lines = []
    for line in text.splitlines():
        line = re.sub(r"[ \t\u3000]+", " ", line).strip()
        if not line:
            if lines and lines[-1] != "":
                lines.append("")
            continue
        if re.search(r"(请记住本站|本站域名|手机阅读|最新章节|加入书架|上一章|下一章|返回目录|"
                     r"上一页|下一页|目录|存书签|一秒记住|请勿开启浏览器阅读模式|"
                     r"如果出现文字缺失|取消转码|退出阅读模式|"
                     r"本章未完|点击下一页|百度搜|笔趣阁|海棠书屋|小马文学|望词书斋|智云小说|梨木看书)", line):
            continue
        lines.append(line)
    content = "\n".join(lines).strip()
    content = re.sub(r"\n{3,}", "\n\n", content)
    return {"title": title, "content": content, "num_words": len(re.sub(r"\s", "", content))}


def _embedded_content_urls(html_text, page_url):
    """部分站点的章节页只是壳，真正正文地址写在脚本变量里。"""
    out = []
    for m in re.finditer(r"var\s+\w+\s*=\s*['\"]([^'\"]+?\.html?)['\"]", html_text or ""):
        u = _abs(page_url, m.group(1))
        if not u or u == canonical(page_url):
            continue
        if re.search(r"/(?:book|index|content|segment|ztb_|novel)/", urlsplit(u).path) and \
                not re.search(r"/ztb_\d+/\d+_\d+\.html?$", urlsplit(u).path):
            continue
        if u not in out:
            out.append(u)
    return out[:3]


def _next_chapter_page(soup, page_url):
    for a in soup.find_all("a", href=True):
        t = _txt(a)
        if t in ("下一页", "下页", "后一页"):
            u = _abs(page_url, a.get("href"))
            if u and u != canonical(page_url):
                return u
    return ""


def fetch_chapter(url, dest: Path, log_fn=None):
    if not url:
        return False
    html_text, final_url = fetch_html(url, tries=2)
    if not html_text:
        return False
    parsed = parse_chapter_page(html_text, final_url or url)
    if len((parsed.get("content") or "")) < 300:
        rendered = render_html(final_url or url)
        if rendered:
            rp = parse_chapter_page(rendered, final_url or url)
            if len(rp.get("content") or "") > len(parsed.get("content") or ""):
                parsed = rp
                html_text = rendered
    if not parsed.get("content"):
        # 望词书斋等站点把正文地址写在 hhekgsv='/ztb_.../1.html' 里。
        for alt in _embedded_content_urls(html_text, final_url or url):
            alt_html, alt_url = fetch_html(alt, tries=2)
            if not alt_html:
                continue
            alt_parsed = parse_chapter_page(alt_html, alt_url or alt)
            if alt_parsed.get("content"):
                parsed = alt_parsed
                html_text, final_url = alt_html, alt_url or alt
                break
    if not parsed.get("content"):
        return False

    # 长章节常被拆成 _1/_2...，沿“下一页”补齐，避免只抓到第一页。
    parts = [parsed["content"]]
    seen = {canonical(final_url or url), canonical(url)}
    nxt = _next_chapter_page(BeautifulSoup(html_text, "lxml"), final_url or url)
    while nxt and nxt not in seen and len(parts) < 10:
        seen.add(nxt)
        nhtml, nurl = fetch_html(nxt, tries=2)
        if not nhtml:
            break
        np = parse_chapter_page(nhtml, nurl or nxt)
        if not np.get("content"):
            alt = _embedded_content_urls(nhtml, nurl or nxt)
            for au in alt:
                ah, af = fetch_html(au, tries=2)
                if ah:
                    ap = parse_chapter_page(ah, af or au)
                    if ap.get("content"):
                        np = ap
                        nhtml, nurl = ah, af or au
                        break
        if not np.get("content"):
            break
        parts.append(np["content"])
        nxt = _next_chapter_page(BeautifulSoup(nhtml, "lxml"), nurl or nxt)

    content = "\n\n".join(x.strip() for x in parts if x.strip())
    content = re.sub(r"\n{3,}", "\n\n", content)
    obj = {"chapter": {
        "id": dest.stem,
        "title": parsed.get("title") or dest.stem,
        "content": content,
        "num_words": len(re.sub(r"\s", "", content)),
        "sourceUrl": final_url or url,
    }}
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(dest.name + ".%d.tmp" % os.getpid())
    tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    os.replace(tmp, dest)
    return True


def is_known_novel_host(url):
    host = host_of(url)
    return any(x in host for x in (
        "bdcde.com", "gzqitao.com", "zhiyunxs.com", "xiaomawenxue.com",
        "sdasy.com", "limuks.com",
    ))
