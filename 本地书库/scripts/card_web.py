"""站外 HTML / API 角色卡抓取器。

把四个公开角色卡站的发现、详情、封面统一下载到本地书库已有的
apps/、covers/apps/ 目录，并把上架索引单独写在 data/cards-index.json，
由 serve.py 合并进角色卡列表，不直接改动 14 万条的 apps-index.json。

支持的站点：
- chat.xstavern.com：marketplace.php 列表接口
- taverncard.com：/zh 站点地图里的中文角色卡
- foreverse.cn：/zh/cards 精选角色卡
- tuniang.app：/cards 下的标准 chara_card_v2 JSON
"""

from __future__ import annotations

import hashlib
import html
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
from urllib.parse import urljoin, urlsplit, urlparse

import os as _os, sys as _sys
_sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "_vendor"))
import requests
from bs4 import BeautifulSoup

import novel_web as nw
import site_auth

try:
    import site_samples
except Exception:  # pragma: no cover
    site_samples = None

try:
    import card_formats as _card_formats
except Exception:  # pragma: no cover
    _card_formats = None


def _card_alt_greetings(card, opening=""):
    """站点解析透传备选开场白；只做保序/去空/去重，不改原站字段。"""
    if _card_formats is None or not isinstance(card, dict):
        return []
    data = card.get("data") if isinstance(card.get("data"), dict) else {}
    return _card_formats.find_alternate_greetings(card, data, primary=opening)

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402

try:
    from PIL import Image
except Exception:  # pragma: no cover
    Image = None

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
APPS = ROOT / "apps"
COVERS = ROOT / "covers" / "apps"
LOGS = ROOT / "logs"
WEB = DATA / "cards-web.json"
INDEX = DATA / "cards-index.json"
for d in (DATA, APPS, COVERS, LOGS):
    d.mkdir(parents=True, exist_ok=True)

UA = nw.UA
SAVE_LOCK = threading.Lock()

# R7-C-N01：JSON 接口 20MB 封顶；封面单图 12MB；重定向 ≤5 跳逐跳校验。
MAX_JSON_BYTES = 20 * 1024 * 1024
MAX_COVER_BYTES = 12 * 1024 * 1024
MAX_REDIRECT_HOPS = 5

# 合规收口：默认关闭成人向（NSFW）通道，列表/详情/下载请求都以 nsfw=0 取保守结果；
# 如产品决定放开，需先在前端补年龄确认与成人内容开关，再把 ALLOW_NSFW 置 True。
ALLOW_NSFW = False
NSFW_PARAM = '1' if ALLOW_NSFW else '0'


def _ip_blocked(host):
    # 与 crawl.py / movie_web.py 同口径：回环/私网/链路本地/组播/保留/未指定拒绝。
    # 不直接 import crawl（循环导入链），判定逻辑本地镜像。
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


def _valid_url(url):
    # R7-C-N01：scheme 限 http/https、需 netloc/hostname；拦私网/回环/链路本地目标。
    if not url or len(url) > 500:
        return False
    try:
        pu = urlparse(url)
    except Exception:
        return False
    if pu.scheme not in ("http", "https") or not pu.netloc or not pu.hostname:
        return False
    return not _ip_blocked(pu.hostname)


def _image_magic_ext(raw):
    # 对齐 crawl.py / movie_web.py N7 魔数识别；识别不出返回空串。
    if raw[:3] == b"\xff\xd8\xff":
        return "jpg"
    if raw[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if raw[:4] == b"GIF8":
        return "gif"
    if raw[:4] == b"RIFF" and raw[8:12] == b"WEBP":
        return "webp"
    return ""

BASE_OVERRIDES = {
    "chat.xstavern.com": "https://chat.xstavern.com/discover",
    "taverncard.com": "https://taverncard.com/zh",
    "www.taverncard.com": "https://www.taverncard.com/zh",
    "foreverse.cn": "https://foreverse.cn/zh/cards",
    "www.foreverse.cn": "https://foreverse.cn/zh/cards",
    "tuniang.app": "https://tuniang.app/cards/",
}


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
    line = "[%s] %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg)
    try:
        log_path = LOGS / "cards.log"
        _rotate_log_file(log_path)
        with log_path.open("a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass


def host_of(url):
    try:
        return urlsplit(url).netloc.lower()
    except Exception:
        return ""


def site_base(base):
    host = host_of(base)
    return BASE_OVERRIDES.get(host, str(base or "").rstrip("/"))


def shard_of(value):
    return hashlib.sha1(str(value).encode("utf-8")).hexdigest()[:2]


def _clean(value, limit=0):
    s = html.unescape(str(value or ""))
    s = re.sub(r"\s+", " ", s).strip()
    if limit and len(s) > limit:
        s = s[:limit].rstrip()
    return s


def _norm(value):
    return re.sub(r"[\W_]+", "", str(value or "").lower(), flags=re.UNICODE)


def _card_id(prefix, key):
    return "card-%s-%s" % (prefix, hashlib.sha1(str(key).encode("utf-8")).hexdigest()[:18])


def _detail_path(card_id):
    return APPS / shard_of(card_id) / (str(card_id) + ".json")


_COVER_INDEX_CACHE = {}


def _find_cover(card_id):
    folder = COVERS / shard_of(card_id)
    if not folder.exists():
        return ""
    names = _COVER_INDEX_CACHE.get(shard_of(card_id))
    if names is None:
        names = {}
        try:
            with os.scandir(folder) as entries:
                for ent in entries:
                    if ent.is_file():
                        names[Path(ent.name).stem] = ent.name
        except OSError:
            names = {}
        _COVER_INDEX_CACHE[shard_of(card_id)] = names
    name = names.get(str(card_id))
    return (folder / name).relative_to(ROOT).as_posix() if name else ""


def _load(path, default):
    try:
        obj = json.loads(Path(path).read_text(encoding="utf-8"))
        return obj
    except Exception:
        return default


def load_web():
    items = _load(WEB, [])
    return items if isinstance(items, list) else []


def save_web(items):
    with SAVE_LOCK:
        WEB.write_text(json.dumps(items, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")


def _json_url(url, referer=""):
    # R7-C-N01：入口拦非法 scheme/netloc 与私网/回环目标；关闭自动跟随，手动逐跳校验；
    # 正文分块读取 20MB 封顶，不全量 r.json() 入内存。
    if not _valid_url(url):
        return None
    headers = {"User-Agent": UA, "Referer": referer or url}
    headers.update(site_auth.headers_for(url))
    for attempt in range(2):
        r = None
        try:
            current = url
            for hop in range(MAX_REDIRECT_HOPS):
                r = requests.get(current, headers=headers, timeout=20, stream=True,
                                 allow_redirects=False)
                if r.status_code in (301, 302, 303, 307, 308):
                    loc = r.headers.get("Location") or ""
                    r.close()
                    if not loc:
                        r = None
                        break
                    nxt = urljoin(current, loc)
                    if not _valid_url(nxt):
                        r = None
                        break
                    current = nxt
                    continue
                break
            if r is None:
                time.sleep(0.6 * (attempt + 1))
                continue
            if r.status_code >= 400:
                r.close()
                time.sleep(0.6 * (attempt + 1))
                continue
            chunks, size = [], 0
            over = False
            for chunk in r.iter_content(chunk_size=65536):
                if not chunk:
                    continue
                size += len(chunk)
                if size > MAX_JSON_BYTES:
                    over = True
                    break
                chunks.append(chunk)
            r.close()
            if over:
                time.sleep(0.6 * (attempt + 1))
                continue
            raw = b"".join(chunks)
            if not raw:
                return None
            return json.loads(raw.decode("utf-8", errors="replace"))
        except Exception:
            try:
                if r is not None:
                    r.close()
            except Exception:
                pass
            time.sleep(0.6 * (attempt + 1))
    return None


def _date_ts(value):
    value = _clean(value)
    if not value:
        return int(time.time())
    for fmt in ("%Y-%m-%d %H:%M:%S", "%Y-%m-%d", "%Y/%m/%d"):
        try:
            return int(time.mktime(time.strptime(value[:len(fmt) + 4], fmt)))
        except Exception as e:
            log("date-parse: %r" % e)
    return int(time.time())


def _summary(text, limit=260):
    s = _clean(text)
    if len(s) <= limit:
        return s
    cut = s[:limit]
    for mark in ("。", "！", "？", ".", "!", "?"):
        pos = cut.rfind(mark)
        if pos >= limit * 0.55:
            return cut[:pos + 1]
    return cut + "…"


def _section_texts(soup, names):
    """按 h2 标题切分正文；只取标题后到下一个 h2/h3 的文本。"""
    wanted = set(names)
    out = {}
    for h in soup.find_all(["h2", "h3"]):
        title = _clean(h.get_text(" ", strip=True))
        if title not in wanted:
            continue
        buf = []
        node = h.find_next_sibling()
        while node is not None and getattr(node, "name", "") not in ("h2", "h3"):
            text = _clean(node.get_text("\n", strip=True))
            if text:
                buf.append(text)
            node = node.find_next_sibling()
        if buf:
            out[title] = "\n".join(buf)
    return out


def _make_html(title, sections):
    # 前端 iframe 会剥掉 <style>，所以全部用内联样式，保证设定/世界书分区可读。
    body_style = ("margin:0;padding:22px;background:#fffdf8;color:#2f2a24;"
                  "font:15px/1.85 -apple-system,BlinkMacSystemFont,'PingFang SC','Microsoft YaHei',sans-serif;")
    h1_style = "font-size:22px;margin:0 0 16px;font-weight:600;line-height:1.4;"
    h2_style = ("font-size:16px;margin:22px 0 8px;color:#8b6b32;"
                "border-left:3px solid #c9a45c;padding-left:8px;line-height:1.5;")
    p_style = "margin:0 0 10px;white-space:pre-wrap;word-break:break-word;"
    parts = ["<!DOCTYPE html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">",
             "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
             "</head><body style=\"%s\">" % body_style,
             "<h1 style=\"%s\">%s</h1>" % (h1_style, html.escape(_clean(title)))]
    for name, text in sections:
        text = _clean(text)
        if not text:
            continue
        parts.append("<h2 style=\"%s\">%s</h2>" % (h2_style, html.escape(name)))
        for para in re.split(r"\n+", text):
            para = para.strip()
            if para:
                parts.append("<p style=\"%s\">%s</p>" % (p_style, html.escape(para)))
    parts.append("</body></html>")
    return "".join(parts)


def _record(prefix, key, name, source, source_url, **kw):
    cid = _card_id(prefix, key)
    rec = {
        "id": cid,
        "shard": shard_of(cid),
        "name": _clean(name) or "未命名角色卡",
        "author": _clean(kw.get("author")),
        "summary": _summary(kw.get("summary") or kw.get("description") or ""),
        "tags": list(kw.get("tags") or [])[:12],
        "created": int(kw.get("created") or time.time()),
        "coverRemote": str(kw.get("coverRemote") or ""),
        "source": source,
        "sourceUrl": source_url,
        "sourceType": "api" if source == "chat.xstavern.com" else "html",
        "description": _clean(kw.get("description") or ""),
        "rating": kw.get("rating"),
        "players": int(kw.get("players") or 0),
    }
    return rec


def _upsert(web, rec):
    for old in web:
        if old.get("id") == rec.get("id"):
            # 发现阶段保留已经下载好的封面和详情。
            for k, v in rec.items():
                if v and not old.get(k):
                    old[k] = v
            return False
    web.append(rec)
    return True


def _discover_xstavern(base, max_items=0):
    recs = []
    page, total = 1, 1
    while page <= total and page <= 400:
        api = ("https://chat.xstavern.com/api/marketplace.php?action=list&page=%d"
               "&limit=60&origin=original&sort=popular&nsfw=" % page) + NSFW_PARAM
        data = _json_url(api, "https://chat.xstavern.com/discover")
        if not isinstance(data, dict) or not data.get("success"):
            break
        total = int(data.get("total_pages") or data.get("pages") or total)
        cards = data.get("cards") or []
        if not cards:
            break
        for c in cards:
            if not isinstance(c, dict) or not c.get("slug"):
                continue
            slug = str(c["slug"])
            desc = _clean(c.get("description") or "")
            recs.append(_record(
                "xstavern", slug, c.get("name"), "chat.xstavern.com",
                "https://chat.xstavern.com/market/" + slug,
                author=c.get("author"), description=desc, summary=c.get("summary") or desc,
                tags=c.get("tags"), created=_date_ts(c.get("created_at")),
                coverRemote=c.get("preview_url") or c.get("preview_anim_url"),
                rating=c.get("avg_rating"), players=c.get("download_count"),
            ))
            if max_items and len(recs) >= max_items:
                return recs
        page += 1
        time.sleep(0.25)
    return recs


def _discover_taverncard(base, max_items=0):
    recs = []
    sitemap = "https://www.taverncard.com/sitemap/1"
    text, _ = nw.fetch_html(sitemap)
    if not text:
        return recs
    seen = set()
    for loc in re.findall(r"<loc>(.*?)</loc>", text, re.S):
        loc = html.unescape(loc.strip())
        if "/zh/character/" not in loc:
            continue
        m = re.search(r"/zh/character/([^/]+)(?:/([^/?#]+))?", loc)
        if not m:
            continue
        uid = m.group(1)
        if uid in seen:
            continue
        seen.add(uid)
        name = (m.group(2) or uid).replace("-", " ")
        recs.append(_record(
            "taverncard", uid, name, "taverncard.com", loc,
            summary="TavernCard 中文角色卡", tags=[], created=int(time.time()),
        ))
        if max_items and len(recs) >= max_items:
            break
    return recs


def _discover_foreverse(base, max_items=0):
    page, _ = nw.fetch_html("https://foreverse.cn/zh/cards")
    recs, seen = [], set()
    if not page:
        return recs
    soup = BeautifulSoup(page, "html.parser")
    for a in soup.find_all("a", href=True):
        href = a.get("href") or ""
        if not href.startswith("/zh/cards/"):
            continue
        if "/tag/" in href or href.rstrip("/") == "/zh/cards":
            continue
        url = urljoin("https://foreverse.cn", href)
        if url in seen:
            continue
        seen.add(url)
        name = _clean(a.get_text(" ", strip=True)) or href.rstrip("/").split("/")[-1]
        recs.append(_record(
            "foreverse", url.rsplit("/", 1)[-1], name, "foreverse.cn", url,
            summary="Foreverse 精选角色卡",
        ))
        if max_items and len(recs) >= max_items:
            break
    return recs


def _discover_tuniang(base, max_items=0):
    page, _ = nw.fetch_html("https://tuniang.app/cards/")
    recs, seen = [], set()
    if not page:
        return recs
    soup = BeautifulSoup(page, "html.parser")
    for a in soup.find_all("a", href=True):
        href = a.get("href") or ""
        if not re.search(r"/cards/[^/]+\.json$", href):
            continue
        url = urljoin("https://tuniang.app", href)
        if url in seen:
            continue
        seen.add(url)
        slug = href.rsplit("/", 1)[-1][:-5]
        # 发现阶段只收集链接，避免个别 JSON 慢请求拖住整个入口；
        # 真实名称、设定、世界书在 details 阶段读取同一份 JSON 后回写。
        recs.append(_record(
            "tuniang", slug, slug, "tuniang.app", url,
            author="兔娘", summary="兔娘角色卡",
            coverRemote=urljoin("https://tuniang.app", "/cards/%s.png" % slug),
        ))
        if max_items and len(recs) >= max_items:
            break
    return recs


_CARD_DETAIL_RE = re.compile(
    r"/(?:cards?|characters?|roles?|roleplay|chara|persona|gpt|bots?)/[\w.-]+", re.I)
_CARD_SKIP_RE = re.compile(
    r"(?:/tag/|/tags/|/category/|/categories/|/author/|/artist/|/actor/"
    r"|/search/|/playlist/|/ranking/|/top/|/index/|/list/|/genre/|/series/"
    r"|/collection/|/upload/|/login|/register|/page/\d+)", re.I)
_COVER_SKIP_RE = re.compile(
    r"logo|avatar|icon|sprite|loading|placeholder|default|blank|noimage|nopic|banner|ad-", re.I)


def _discover_generic(base, max_items=0):
    """硬编码适配器之外的通用 HTML 列表发现：按详情链接特征收卡片，详情字段由 details 阶段兜底。"""
    recs, seen = [], set()
    page, _ = nw.fetch_html(base)
    if not page:
        return recs
    soup = BeautifulSoup(page, "html.parser")
    host = host_of(base)
    for a in soup.find_all("a", href=True):
        href = a.get("href") or ""
        if href.startswith("#") or href.startswith("javascript:"):
            continue
        url = urljoin(base, href)
        if host_of(url) != host:
            continue
        if not _CARD_DETAIL_RE.search(url) or _CARD_SKIP_RE.search(url):
            continue
        if url in seen:
            continue
        slug = url.rstrip("/").rsplit("/", 1)[-1]
        if not slug or slug in ("", "."):
            continue
        seen.add(url)
        name = _clean(a.get_text(" ", strip=True)) or slug.replace("-", " ").replace("_", " ")
        cover = ""
        img = a.find("img")
        if img is not None:
            src = img.get("data-src") or img.get("data-original") or img.get("src") or ""
            if src and not src.startswith("data:") and not _COVER_SKIP_RE.search(src):
                cover = urljoin(base, src)
        recs.append(_record(
            "generic", slug, name, host, url,
            summary="通用站点角色卡", coverRemote=cover))
        if max_items and len(recs) >= max_items:
            break
    return recs


def discover_site(base, max_items=0):
    base = site_base(base)
    host = host_of(base)
    if host.endswith("xstavern.com"):
        recs = _discover_xstavern(base, max_items)
    elif host.endswith("taverncard.com"):
        recs = _discover_taverncard(base, max_items)
    elif host.endswith("foreverse.cn"):
        recs = _discover_foreverse(base, max_items)
    elif host.endswith("tuniang.app"):
        recs = _discover_tuniang(base, max_items)
    else:
        recs = _discover_generic(base, max_items)
        if not recs:
            log("unsupported card site: " + base)
    web = load_web()
    added = merged = 0
    for rec in recs:
        if _upsert(web, rec):
            added += 1
        else:
            merged += 1
    save_web(web)
    _write_progress("progress-cards.json", "index", len(recs), len(recs), pages_done=1, pages_total=1)
    log("card-web index %s: %d found, %d added, %d merged" % (host, len(recs), added, merged))
    return len(recs)


def _write_progress(name, stage, done, total, **kw):
    obj = {"stage": stage, "done": int(done), "total": int(total), "updated_at": int(time.time())}
    obj.update(kw)
    try:
        (DATA / name).write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    except Exception as e:
        log("progress-write: %r" % e)


def _parse_taverncard(rec, page, final_url):
    soup = BeautifulSoup(page, "html.parser")
    h1 = soup.find("h1")
    name = _clean(h1.get_text(" ", strip=True)) if h1 else _clean(rec.get("name"))
    author = ""
    for a in soup.find_all("a", href=True):
        if "/user/" in (a.get("href") or ""):
            t = _clean(a.get_text(" ", strip=True))
            t = re.sub(r"^(TA\s*)?(Created by|创建者)\s*", "", t, flags=re.I).strip()
            if t and t not in ("Created by", "创建者"):
                author = t
                break
    desc = nw._meta(soup, "og:description", "description") or ""
    tags = []
    for a in soup.find_all("a", href=True):
        if "/tags/" in (a.get("href") or "") or "/tag/" in (a.get("href") or ""):
            t = _clean(a.get_text(" ", strip=True))
            if t and t not in tags:
                tags.append(t)
    cover = ""
    for img in soup.find_all("img"):
        src = img.get("src") or img.get("data-src") or ""
        if "img.taverncard.com/cards/" in src:
            cover = src
            break
    if not cover:
        cover = nw._meta(soup, "og:image") or ""
    uid = ""
    m = re.search(r"/character/([^/]+)", rec.get("sourceUrl") or "")
    if m:
        uid = m.group(1)
    if uid and not cover:
        cover = "https://img.taverncard.com/cards/%s.webp" % uid
    sec = _section_texts(soup, ("简介", "开场白", "性格", "场景", "世界书", "世界小说", "世界观"))
    intro = sec.get("简介") or desc
    pre = "\n\n".join(x for x in (intro, sec.get("性格"), sec.get("场景")) if x)
    world = sec.get("世界书") or sec.get("世界观") or sec.get("世界小说") or ""
    opening = sec.get("开场白") or ""
    blocks = [("简介", intro), ("性格", sec.get("性格")), ("场景", sec.get("场景")),
              ("开场白", opening), ("世界书", world)]
    if sec.get("世界小说") and sec.get("世界小说") != world:
        blocks.append(("世界小说", sec.get("世界小说")))
    return {
        "name": name, "author": author or rec.get("author") or "TavernCard",
        "summary": _summary(intro), "tags": tags[:12], "coverRemote": cover,
        "description": _clean(intro), "pre": _clean(pre), "world": _clean(world),
        "opening": _clean(opening), "sections": blocks,
    }


def _parse_foreverse(rec, page, final_url):
    soup = BeautifulSoup(page, "html.parser")
    h1 = soup.find("h1")
    name = _clean(h1.get_text(" ", strip=True)) if h1 else _clean(rec.get("name"))
    desc = nw._meta(soup, "og:description", "description") or ""
    cover = nw._meta(soup, "og:image") or ""
    tags = []
    for a in soup.find_all("a", href=True):
        if "/zh/cards/tag/" in (a.get("href") or ""):
            t = _clean(a.get_text(" ", strip=True))
            if t and t not in tags:
                tags.append(t)
    sec = _section_texts(soup, ("简介", "开场白节选", "开场白", "设定", "世界书", "世界观"))
    opening = sec.get("开场白节选") or sec.get("开场白") or ""
    intro = sec.get("简介") or desc
    world = sec.get("世界书") or sec.get("世界观") or ""
    body = soup.get_text(" ", strip=True)
    m = re.search(r"世界书\s*(\d+)\s*条", body)
    world_count = int(m.group(1)) if m else 0
    if not world and world_count:
        world = "原页标注：世界书 %d 条（仅统计，未公开条目正文）" % world_count
    return {
        "name": name, "author": rec.get("author") or "Foreverse",
        "summary": _summary(intro), "tags": tags[:12], "coverRemote": cover,
        "description": _clean(intro), "pre": _clean(intro), "world": _clean(world),
        "opening": _clean(opening),
        "sections": [("简介", intro), ("开场白", opening), ("世界书", world)],
        "worldCount": world_count,
    }


def _parse_tuniang(rec, page, final_url):
    raw = _json_url(rec.get("sourceUrl") or "", "https://tuniang.app/cards/")
    data = (raw or {}).get("data") if isinstance(raw, dict) else {}
    data = data if isinstance(data, dict) else {}
    name = _clean(data.get("name")) or rec.get("name")
    desc = _clean(data.get("description"))
    personality = _clean(data.get("personality"))
    scenario = _clean(data.get("scenario"))
    opening = _clean(data.get("first_mes"))
    world = ""
    cb = data.get("character_book") or data.get("characterBook")
    if isinstance(cb, dict):
        entries = cb.get("entries") or []
        if isinstance(entries, list):
            parts = []
            for e in entries:
                if isinstance(e, dict):
                    key = _clean(e.get("keys") or e.get("name") or "")
                    content = _clean(e.get("content") or e.get("entry") or "")
                    if content:
                        parts.append(((key + "：") if key else "") + content)
            world = "\n".join(parts)
        elif isinstance(entries, str):
            world = _clean(entries)
    if not world:
        world = _clean(data.get("world_book") or data.get("worldBook") or "")
    tags = data.get("tags") or []
    if isinstance(tags, str):
        tags = [x.strip() for x in re.split(r"[,，、]", tags) if x.strip()]
    pre = "\n\n".join(x for x in (desc, personality, scenario) if x)
    alternate_greetings = _card_alt_greetings(data, opening)
    return {
        "name": name, "author": data.get("creator") or rec.get("author") or "兔娘",
        "summary": _summary(desc), "tags": list(tags)[:12], "coverRemote": rec.get("coverRemote"),
        "description": desc, "pre": pre, "world": world, "opening": opening,
        "alternateGreetings": alternate_greetings,
        "sections": [("简介", desc), ("性格", personality), ("场景", scenario),
                     ("开场白", opening), ("世界书", world)],
    }


def _book_text(cb):
    if isinstance(cb, str):
        return _clean(cb)
    if not isinstance(cb, dict):
        return ""
    entries = cb.get("entries") or []
    if isinstance(entries, list):
        parts = []
        for e in entries:
            if isinstance(e, dict):
                key = _clean(e.get("keys") or e.get("name") or "")
                content = _clean(e.get("content") or e.get("entry") or "")
                if content:
                    parts.append(((key + "：") if key else "") + content)
        return "\n".join(parts)
    if isinstance(entries, str):
        return _clean(entries)
    return _clean(cb.get("world_book") or cb.get("worldBook") or "")


def _xstavern_download(slug):
    """下载完整卡包；返回 (card, locked)。无凭证或失败时保持受限。"""
    url = ("https://chat.xstavern.com/api/marketplace.php?action=download&format=json&slug=%s&nsfw=" % slug) + NSFW_PARAM
    if not _valid_url(url):
        return {}, True
    headers = {"User-Agent": UA, "Referer": "https://chat.xstavern.com/discover"}
    headers.update(site_auth.headers_for(url))
    try:
        r = requests.get(url, headers=headers, timeout=20, stream=True, allow_redirects=False)
        raw = r.content
        r.close()
        if r.status_code in (401, 403, 404):
            return {}, True
        body = json.loads(raw.decode("utf-8", errors="replace"))
        if not isinstance(body, dict):
            return {}, True
        if body.get("success") is False:
            return {}, True
        card = body.get("card")
        if not isinstance(card, dict):
            card = body.get("data") or {}
        if isinstance(card, dict) and isinstance(card.get("data"), dict):
            card = card["data"]
        if not isinstance(card, dict) or not card:
            return {}, True
        return card, False
    except Exception:
        return {}, True


def _parse_xstavern(rec, page, final_url):
    slug = str(rec.get("sourceUrl") or "").rsplit("/", 1)[-1]
    detail = _json_url(
        ("https://chat.xstavern.com/api/marketplace.php?action=detail&slug=%s&nsfw=" % slug) + NSFW_PARAM,
        "https://chat.xstavern.com/discover",
    )
    public_card = (detail or {}).get("card") if isinstance(detail, dict) else {}
    public_card = public_card if isinstance(public_card, dict) else {}
    download_card, locked = _xstavern_download(slug)
    card = download_card if download_card else public_card
    desc = _clean(card.get("description") or rec.get("description") or rec.get("summary"))
    personality = _clean(card.get("personality"))
    scenario = _clean(card.get("scenario"))
    opening = _clean(card.get("first_mes"))
    world = _book_text(card.get("character_book") or card.get("characterBook"))
    if not world:
        world = _clean(card.get("world_book") or card.get("worldBook") or "")
    tags = card.get("tags") or public_card.get("tags") or rec.get("tags") or []
    rc = card.get("resource_counts") or public_card.get("resource_counts") or {}
    world_count = int((rc.get("worldbook") if isinstance(rc, dict) else 0) or 0)
    if not world_count and world:
        world_count = len(world.splitlines())
    reason = "完整卡包与世界书正文需要登录原站下载；公开页只有简介、标签和资源统计，暂不纳入本地书架。" if locked else ""
    alternate_greetings = _card_alt_greetings(card, opening) or _card_alt_greetings(public_card, opening)
    pre = "\n\n".join(x for x in (desc, personality, scenario) if x)
    sections = [("简介", desc)]
    if personality:
        sections.append(("性格", personality))
    if scenario:
        sections.append(("场景", scenario))
    if opening:
        sections.append(("开场白", opening))
    if world:
        sections.append(("世界书", world))
    if locked:
        sections.append(("访问说明", reason))
    return {
        "name": _clean(card.get("name")) or rec.get("name"),
        "author": _clean(card.get("author") or card.get("creator")) or rec.get("author") or "像素酒馆",
        "summary": _summary(desc), "tags": list(tags)[:12],
        "coverRemote": card.get("preview_url") or public_card.get("preview_url") or rec.get("coverRemote"),
        "description": desc, "pre": pre, "world": world, "opening": opening,
        "alternateGreetings": alternate_greetings,
        "sections": sections, "worldCount": world_count,
        "locked": locked, "lockReason": reason,
    }


def _fetch_detail(rec):
    host = str(rec.get("source") or "")
    page = None
    final = rec.get("sourceUrl") or ""
    if host == "chat.xstavern.com":
        parsed = _parse_xstavern(rec, "", final)
    else:
        page, final = nw.fetch_html(rec.get("sourceUrl") or "")
        if not page:
            return None
        if host == "tuniang.app":
            parsed = _parse_tuniang(rec, page, final)
        elif host == "foreverse.cn":
            parsed = _parse_foreverse(rec, page, final)
        else:
            parsed = _parse_taverncard(rec, page, final)
    parsed = parsed or {}
    # 站外解析未命中的字段，用样本选择器 / 通用启发式兜底（仅 HTML 详情页）。
    sample = {}
    if site_samples is not None and page:
        try:
            sample = site_samples.extract(page, final, "card") or {}
        except Exception:
            sample = {}
    cid = rec.get("id")
    name = parsed.get("name") or sample.get("title") or rec.get("name")
    pre = parsed.get("pre") or ""
    world = parsed.get("world") or ""
    opening = parsed.get("opening") or ""
    alternate_greetings = parsed.get("alternateGreetings") if isinstance(parsed.get("alternateGreetings"), list) else []
    description = parsed.get("description") or sample.get("description") or ""
    author = parsed.get("author") or sample.get("author") or ""
    cover_remote = parsed.get("coverRemote") or sample.get("cover") or rec.get("coverRemote") or ""
    raw_html = _make_html(name, parsed.get("sections") or [("简介", description)])
    detail = {
        "code": 100000,
        "msg": "ok",
        "data": {
            "apps": {
                "id": cid,
                "name": name,
                "description": description,
                "author": author,
                "source": rec.get("source"),
                "sourceUrl": rec.get("sourceUrl"),
                "coverRemote": cover_remote,
            },
            "model_config": {
                "opening_statement": opening,
                "pre_prompt": pre,
                "world_book": world,
                "alternate_greetings": list(alternate_greetings),
                "pre_length": len(pre),
                "world_book_length": len(world),
            },
            "tags": parsed.get("tags") or rec.get("tags") or [],
            "author": author,
            "descriptionRaw": raw_html,
            "sources": [{"site": rec.get("source"), "url": rec.get("sourceUrl")}],
        },
    }
    if parsed.get("locked"):
        detail["data"]["locked"] = True
        detail["data"]["lockReason"] = parsed.get("lockReason") or "内容需要登录原站获取，暂不纳入本地书架。"
    if parsed.get("worldCount"):
        detail["data"]["model_config"]["world_book_count"] = parsed["worldCount"]
    return detail


def _has_auth(url):
    return bool(site_auth and site_auth.headers_for(url))


def crawl_details(limit=0, max_workers=8):
    web = load_web()
    total = len(web)
    todo = []
    for x in web:
        if not x.get("id"):
            continue
        p = _detail_path(x["id"])
        if not p.exists():
            todo.append(x)
            continue
        # 已保存登录凭证后，需要复查之前被标为受限的像素酒馆卡包；无凭证时保留旧结果，避免重复请求。
        if x.get("source") == "chat.xstavern.com":
            detail = _load(p, {})
            data = detail.get("data") if isinstance(detail, dict) else {}
            if isinstance(data, dict) and data.get("locked") and _has_auth("https://" + str(x.get("source") or "") + "/"):
                todo.append(x)
    done = sum(1 for x in web if x.get("id") and _detail_path(x["id"]).exists())
    if limit:
        todo = todo[:limit]

    def job(rec):
        return rec, _fetch_detail(rec)

    if todo:
        with ThreadPoolExecutor(max_workers=max_workers) as pool:
            futures = [pool.submit(job, rec) for rec in todo]
            for fut in as_completed(futures):
                rec = None
                try:
                    rec, detail = fut.result()
                except Exception as e:
                    log("detail failed: %s" % e)
                    continue
                if not detail:
                    continue
                p = _detail_path(rec["id"])
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(json.dumps(detail, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
                # 把详情页解析出的真实名称/作者/封面回写到发现记录，封面阶段直接复用。
                app = (detail.get("data") or {}).get("apps") or {}
                if app.get("name"):
                    rec["name"] = _clean(app.get("name"))
                if app.get("author"):
                    rec["author"] = _clean(app.get("author"))
                if app.get("coverRemote"):
                    rec["coverRemote"] = app.get("coverRemote")
                if app.get("description"):
                    rec["summary"] = _summary(app.get("description"))
                done += 1
                if done % 20 == 0:
                    save_web(web)
                    _write_progress("progress-cards_details.json", "details", done, total)
        save_web(web)
    _write_progress("progress-cards_details.json", "details", done, total)
    log("card details finished %d/%d" % (done, total))
    return done


def _download_cover(url, dest, referer=""):
    if not url:
        return ""
    # R7-C-N01：入口拦非法 scheme/netloc 与私网/回环目标。
    if not _valid_url(url):
        return ""
    headers = {"User-Agent": UA, "Referer": referer or url}
    headers.update(site_auth.headers_for(url))
    r = None
    try:
        current = url
        # R7-C-N01：关闭自动跟随，逐跳校验重定向目标；越界/私网目标拒绝。
        for hop in range(MAX_REDIRECT_HOPS):
            r = requests.get(current, headers=headers, timeout=25, stream=True,
                             allow_redirects=False)
            if r.status_code in (301, 302, 303, 307, 308):
                loc = r.headers.get("Location") or ""
                r.close()
                if not loc:
                    return ""
                nxt = urljoin(current, loc)
                if not _valid_url(nxt):
                    return ""
                current = nxt
                continue
            break
        if r.status_code >= 400:
            r.close()
            return ""
        chunks, size = [], 0
        over = False
        for chunk in r.iter_content(chunk_size=65536):
            if not chunk:
                continue
            size += len(chunk)
            if size > MAX_COVER_BYTES:
                over = True
                break
            chunks.append(chunk)
        r.close()
        if over:
            return ""
        data = b"".join(chunks)
        if len(data) < 1200:
            return ""
        # R7-C-N01：落盘前文件头魔数识别；非图片字节不落盘，扩展名以魔数为准。
        ext = _image_magic_ext(data)
        if not ext:
            return ""
        if Image is not None:
            try:
                im = Image.open(io.BytesIO(data))
                if im.width < 60 or im.height < 60:
                    return ""
            except Exception:
                return ""
        dest = dest.with_suffix("." + ext)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        return dest.relative_to(ROOT).as_posix()
    except Exception:
        try:
            if r is not None:
                r.close()
        except Exception as e:
            log("response-close: %r" % e)
        return ""


def crawl_covers(limit=0, max_workers=10):
    web = load_web()
    # 详情解析结果可能比发现列表多出封面地址，先补回发现记录。
    for rec in web:
        if rec.get("coverRemote"):
            continue
        detail = _load(_detail_path(rec.get("id")), {})
        app = (detail.get("data") or {}).get("apps") or {}
        if app.get("coverRemote"):
            rec["coverRemote"] = app.get("coverRemote")
    # 去重后的上架索引才是最终展示集合；重复卡不重复下载封面。
    visible_ids = {str(x.get("id")) for x in _load(INDEX, []) if isinstance(x, dict) and x.get("id")}
    pool_items = [x for x in web if not visible_ids or str(x.get("id")) in visible_ids]
    total = sum(1 for x in pool_items if x.get("coverRemote"))
    done = sum(1 for x in pool_items if x.get("id") and _find_cover(x.get("id")))
    todo = [x for x in pool_items if x.get("coverRemote") and not _find_cover(x.get("id"))]
    if limit:
        todo = todo[:limit]

    def job(rec):
        cid = rec.get("id")
        return rec, _download_cover(rec.get("coverRemote"), COVERS / shard_of(cid) / cid,
                                    "https://" + str(rec.get("source") or "") + "/")

    if todo:
        with ThreadPoolExecutor(max_workers=max_workers) as pool:
            futures = [pool.submit(job, rec) for rec in todo]
            for fut in as_completed(futures):
                try:
                    rec, path = fut.result()
                except Exception:
                    continue
                if path:
                    rec["cover"] = path
                    _COVER_INDEX_CACHE.pop(shard_of(rec.get("id")), None)
                    done += 1
                    if done % 20 == 0:
                        save_web(web)
                        _write_progress("progress-cards_covers.json", "covers", done, total)
        save_web(web)
    _write_progress("progress-cards_covers.json", "covers", done, total)
    log("card covers finished %d/%d" % (done, total))
    return done


def _card_usable(data, model):
    if data.get("locked"):
        return False
    pre = str(model.get("pre_prompt") or "").strip()
    opening = str(model.get("opening_statement") or "").strip()
    world = str(model.get("world_book") or "").strip()
    return bool(pre or opening or world)


def build_index():
    web = load_web()
    merged = []
    by_name = {}
    locked_count = incomplete_count = 0
    for rec in web:
        p = _detail_path(rec.get("id"))
        if not p.exists():
            incomplete_count += 1
            continue
        detail = _load(p, {})
        data = detail.get("data") if isinstance(detail, dict) else {}
        data = data if isinstance(data, dict) else {}
        app = data.get("apps") if isinstance(data.get("apps"), dict) else {}
        model = data.get("model_config") if isinstance(data.get("model_config"), dict) else {}
        if data.get("locked"):
            locked_count += 1
            continue
        if not _card_usable(data, model):
            incomplete_count += 1
            continue
        name = _clean(app.get("name") or rec.get("name"))
        author = _clean(app.get("author") or rec.get("author"))
        key = (_norm(name), _norm(author))
        cover = _find_cover(rec.get("id")) or rec.get("cover") or ""
        item = {
            "id": rec.get("id"),
            "shard": shard_of(rec.get("id")),
            "name": name or "未命名角色卡",
            "author": author,
            "summary": _summary(app.get("description") or rec.get("summary") or ""),
            "tags": list(dict.fromkeys(list(rec.get("tags") or []) + list(data.get("tags") or [])))[:12],
            "type": 1,
            "appType": None,
            "mode": "chat",
            "category": rec.get("source") or "",
            "score": 0,
            "players": int(rec.get("players") or 0),
            "likes": 0,
            "rating": rec.get("rating"),
            "created": int(rec.get("created") or time.time()),
            "preLength": len(str(model.get("pre_prompt") or "")),
            "worldBookLength": len(str(model.get("world_book") or "")),
            "isPublic": True,
            "ageRating": None,
            "coverRemote": rec.get("coverRemote") or app.get("coverRemote") or "",
            "coverTiny": "",
            "cover": cover,
            "rankings": [],
            "hasDetail": True,
            "hasRaw": True,
            "richKind": "descriptionRaw",
            "source": rec.get("source"),
            "sourceUrl": rec.get("sourceUrl"),
            "sources": [{"site": rec.get("source"), "url": rec.get("sourceUrl")}],
            "locked": False,
        }
        if key in by_name:
            old = by_name[key]
            old["sources"] = (old.get("sources") or []) + item["sources"]
            # 同名同作者时保留内容更完整、封面更全的一条。
            if (not old.get("cover") and item.get("cover")) or item["preLength"] > old.get("preLength", 0):
                item["sources"] = old["sources"]
                by_name[key] = item
                try:
                    merged[merged.index(old)] = item
                except ValueError:
                    pass
            continue
        by_name[key] = item
        merged.append(item)
    INDEX.write_text(json.dumps(merged, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    _write_progress("progress-cards.json", "index", len(web), len(web), pages_done=1, pages_total=1)
    log("cards-index built: %d unique cards; locked=%d incomplete=%d" % (len(merged), locked_count, incomplete_count))
    return len(merged)


if __name__ == "__main__":
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("stage", choices=["cards-index", "cards-details", "cards-covers", "build"])
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--base", default="")
    args = ap.parse_args()
    if args.stage == "cards-index":
        print(discover_site(args.base or "https://chat.xstavern.com/discover", args.limit))
    elif args.stage == "cards-details":
        print(crawl_details(args.limit))
    elif args.stage == "cards-covers":
        print(crawl_covers(args.limit))
    else:
        print(build_index())
