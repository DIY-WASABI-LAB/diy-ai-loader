#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""通用 HTML 影视/剧集/动画站抓取器。

与小说抓取器同样的思路：优先识别常见影视 CMS（MacCMS、普通详情页、
单页卡片、A 站列表），其余页面用卡片启发式兜底。只归档公开页面上的
标题、简介、分类、演职员、封面和来源链接，不下载视频文件。

数据：
  data/movies-web.json                 发现结果（按标题+年份去重）
  data/movies-index.json               上架索引
  movies/<shard>/<movie_id>.json       详情 {"movie": {...}}
  covers/movies/<shard>/<movie_id>.*   本地封面
"""
from __future__ import annotations

import hashlib
import html as _html
import ipaddress
import json
import os
import re
import socket
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from urllib.parse import urljoin, urlsplit, urlparse, parse_qs, quote

import os as _os, sys as _sys
_sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "_vendor"))
import requests
from bs4 import BeautifulSoup

import novel_web as nw
import site_auth

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402

try:
    import site_samples
except Exception:  # pragma: no cover
    site_samples = None
try:
    from PIL import Image
except Exception:  # pragma: no cover
    Image = None

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
MOVIES = ROOT / "movies"
COVERS = ROOT / "covers" / "movies"
WEB_INDEX = DATA / "movies-web.json"
INDEX = DATA / "movies-index.json"
PAGES = DATA / "movie-pages"


def _paths(kind: str = "movies") -> dict:
    """按目标类别返回详情目录 / 封面目录 / 发现索引 / 上架索引 / 进度前缀。"""
    short = kind == "short"
    return {
        "detail_root": ROOT / ("shorts" if short else "movies"),
        "cover_root": ROOT / "covers" / ("shorts" if short else "movies"),
        "web_index": DATA / ("shorts-web.json" if short else "movies-web.json"),
        "index": DATA / ("shorts-index.json" if short else "movies-index.json"),
        "progress": "progress-shorts" if short else "progress-movies",
    }


for d in (DATA, MOVIES, COVERS, PAGES):
    d.mkdir(parents=True, exist_ok=True)

# 网站根地址不一定是内容入口；这里只对已知站点做入口修正。
BASE_OVERRIDES = {
    "lzs.ysj3.autos": "https://lzs.ysj3.autos/cn/home/web/",
    "www.acfun.cn": "https://www.acfun.cn/v/list106/index.htm",
}

UA = nw.UA
# R6-C-N07：封面单图封顶（沿用原 12MB 口径）；逐跳主机/私网校验与文件头魔数识别。
MAX_COVER_BYTES = 12 * 1024 * 1024
MAX_REDIRECT_HOPS = 5


def _ip_blocked(host):
    # 与 crawl.py _ip_blocked 同口径；movie_web 不直接 import crawl（循环导入链），本地镜像。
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


def _valid_cover_url(url):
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
    # 对齐 crawl.py / serve.py N7 魔数识别；识别不出返回空串。
    if raw[:3] == b"\xff\xd8\xff":
        return "jpg"
    if raw[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if raw[:4] == b"GIF8":
        return "gif"
    if raw[:4] == b"RIFF" and raw[8:12] == b"WEBP":
        return "webp"
    return ""
SKIP_COVER = re.compile(r"(logo|blank|default|placeholder|avatar|icon|sprite|loading|noimage|nopic)", re.I)
ITEM_PATH_RE = re.compile(
    r"^.*?/index\.php/vod/(?:detail|info|play)/id/\d+(?:/sid/\d+)?(?:/nid/\d+)?(?:\.html?)?$|"
    r"^/vod/(?:detail|info|play)/id/\d+(?:/sid/\d+)?(?:/nid/\d+)?(?:\.html?)?$|"
    r"^/(?:d|detail|movie|film|watch|voddetail)/[^/]+?(?:\.html?)?$|"
    r"^/v/ac\d+$",
    re.I,
)
LIST_PATH_RE = re.compile(
    r"(?:/vod/type/|/vodshow/|/vodlist/|/classify|/category|/categories|/type/|"
    r"/ys/|/list|/page/|/tag/|/tags?/|/top|/rank|/new|/today|/hot|/movie/|/film/|"
    r"/v/list|/index_\d+\.html?$)", re.I,
)


def log(msg):
    print(msg, flush=True)


def canonical(url):
    return nw.canonical(url)


def host_of(url):
    return nw.host_of(url)


def site_base(base):
    host = host_of(base)
    return BASE_OVERRIDES.get(host, (base or "").rstrip("/"))


def _abs(base, href):
    return nw._abs(base, href)


def _normalize_cover_url(src, page_url=""):
    src = str(src or "").strip()
    if not src or src.startswith("data:"):
        return ""
    if src.startswith("/img.php?url=") or "?url=" in src:
        try:
            qs = parse_qs(urlparse(src).query)
            if qs.get("url"):
                src = qs["url"][0]
        except Exception:
            pass
    return _abs(page_url, src)


def _txt(node):
    return nw._txt(node)


def _clean_desc_noise(text):
    """去掉部分站点为反爬插入的拼音/表情括注，保留中文人名括注。"""
    def repl(m):
        inner = m.group(1)
        if re.fullmatch(r"[A-Za-zÀ-ÿ\u0100-\u024F\s'’·.\-]+", inner):
            return ""
        if any(ord(ch) >= 0x1F000 for ch in inner):
            return ""
        return m.group(0)
    return re.sub(r"[\(\（]([^()（）]{1,8})[\)\）]", repl, str(text or ""))


def _clean_title(t):
    t = _txt(t)
    t = _html.unescape(t)
    t = t.strip().strip("\"'“”")
    had_play = bool(re.match(r"^(?:在线播放|立即播放|播放)\s*", t))
    t = re.sub(r"^(?:在线播放|立即播放|播放)\s*", "", t)
    t = re.sub(r"\s*(?:在线播放|免费播放|高清完整版)\s*$", "", t)
    if had_play:
        t = re.sub(r"\s*第\s*\d+\s*[集话期]\s*$", "", t)
    t = re.sub(r"\s*new\s*$", "", t, flags=re.I)
    t = re.sub(r"\s*[-_|｜]\s*(?:在线观看|免费观看|高清|完整版|全集|西瓜卡通|韩剧影院|AcFun|A站).*$", "", t, flags=re.I)
    for left, right in (("《", "》"), ("【", "】"), ("「", "」"), ("（", "）"), ("(", ")")):
        if t.startswith(left) and t.endswith(right) and t.count(left) == 1 and t.count(right) == 1 \
                and len(t) > len(left) + len(right):
            t = t[len(left):-len(right)]
    t = re.sub(r"\s+", " ", t).strip()
    return t[:180]


def _norm_title(t):
    t = _html.unescape(str(t or "")).lower()
    t = re.sub(r"(高清|超清|蓝光|4k|1080p|720p|国语|粤语|日语|中字|未删减|完整版|全集|正片|电影版)", "", t, flags=re.I)
    t = re.sub(r"[《》「」“”\"'`·•,，.。!！?？:：;；/\\|_\-—()（）\[\]【】\s]+", "", t)
    return t.strip()


def _year(text):
    m = re.search(r"(?:年份|上映|首播|发行)\s*[:：]?\s*((?:19|20)\d{2})", str(text or ""))
    if not m:
        m = re.search(r"\b((?:19|20)\d{2})\b", str(text or ""))
    return m.group(1) if m else ""


def _movie_id(url):
    raw = str(url or "").strip()
    # 单页站点的条目地址是“页面 + 标题锚点”，锚点参与 id，不能被 canonical 丢掉。
    u = raw if "#" in raw else canonical(raw)
    return "mov-%s-%s" % (nw._host_slug(host_of(u)), hashlib.sha1(u.encode("utf-8")).hexdigest()[:10])


def shard_of(mid):
    return hashlib.sha1(str(mid).encode("utf-8")).hexdigest()[:2]


def _load(path, default):
    try:
        obj = json.loads(Path(path).read_text(encoding="utf-8"))
        return obj
    except Exception:
        return default


def load_web(kind: str = "movies"):
    web_index = _paths(kind)["web_index"]
    obj = _load(web_index, [])
    if isinstance(obj, dict):
        obj = obj.get("movies") or obj.get("items") or []
    return [x for x in obj if isinstance(x, dict)] if isinstance(obj, list) else []


def save_web(items, kind: str = "movies"):
    web_index = _paths(kind)["web_index"]
    tmp = web_index.with_name(web_index.name + ".%d.tmp" % os.getpid())
    tmp.write_text(json.dumps(items, ensure_ascii=False, indent=1), encoding="utf-8")
    os.replace(tmp, web_index)


def _item_url(url):
    try:
        path = urlsplit(url).path
    except Exception:
        return False
    return bool(ITEM_PATH_RE.match(path))


def _list_url(url, start_host):
    if host_of(url) != start_host:
        return False
    path = urlsplit(url).path or "/"
    if path in ("", "/"):
        return True
    if _item_url(url):
        return False
    if LIST_PATH_RE.search(path):
        return True
    return False


def _near_card(a):
    cls0 = " ".join(a.get("class") or []) if hasattr(a, "get") else ""
    if re.search(r"(^|\s)(slide|cover|poster)(\s|$)", cls0, re.I):
        return a
    cur = a
    for _ in range(5):
        parent = cur.parent
        if parent is None:
            return cur
        cls = " ".join(parent.get("class") or []) if hasattr(parent, "get") else ""
        if re.search(r"(swiper-slide|module-item|public-list-box|video-card|list-content-item|poster-item|"
                     r"movie-item|film-item|item-box|index-hot-item|^box$|card)", cls, re.I):
            return parent
        if parent.name in ("article", "li"):
            return parent
        txt = _txt(parent)
        if len(txt) > 1200:
            return cur
        cur = parent
    return a


def _first(node, selectors):
    for sel in selectors:
        try:
            n = node.select_one(sel)
        except Exception:
            n = None
        if n:
            v = _txt(n)
            if v:
                return v
    return ""


def _card_cover(node, page_url=""):
    for attr in ("data-poster", "data-cover", "data-src"):
        src = node.get(attr) if hasattr(node, "get") else ""
        if src and not src.startswith("data:") and not SKIP_COVER.search(src):
            return _normalize_cover_url(src, page_url)
    for im in node.find_all(["img", "amp-img"]):
        src = im.get("data-src") or im.get("data-original") or im.get("src") or im.get("data-poster") or ""
        if src and not src.startswith("data:") and not SKIP_COVER.search(src):
            return _normalize_cover_url(src, page_url)
    return ""


def _card_desc(node):
    t = _first(node, [".desc", ".text-truncate", ".description", ".intro", ".summary", "p"])
    return t[:500]


def _card_category(node):
    tags = []
    for n in node.select(".tag, .tags span, .vtitle, .type, .category"):
        v = _txt(n)
        if v and len(v) <= 20 and v not in tags:
            tags.append(v)
    return " / ".join(tags[:3])


def _extract_cards(soup, page_url):
    groups = {}
    for a in soup.find_all("a", href=True):
        href = _abs(page_url, a.get("href"))
        if not href or not _item_url(href):
            continue
        groups.setdefault(href, []).append(a)

    out = []
    for href, anchors in groups.items():
        best = None
        best_score = -1
        for a in anchors:
            img = a.find("img")
            t = _txt(a.get("title") or "") or _txt(img.get("alt") if img else "")
            if not t:
                t = _first(a.parent, [".name", ".title", "h3", "h4"]) or _txt(a)
            t = _clean_title(t)
            generic = (not t or len(t) < 2 or
                       re.fullmatch(r"(正片|预告|详情|播放|立即播放|更新至.*|第?\s*\d+\s*[集话期]|HD|全集|"
                                    r"[\d.\s:：万]+)", t))
            score = (0 if generic else 100) + min(len(t), 60)
            if a.get("title"):
                score += 40
            if img and (img.get("src") or img.get("data-src")):
                score += 10
            if score > best_score:
                best, best_score = a, score
        if best is None:
            continue
        img = best.find("img")
        title = (_txt(best.get("title") or "") or _txt(img.get("alt") if img else "") or
                 _first(best.parent, [".name", ".title", "h3", "h4"]) or _txt(best))
        title = _clean_title(title)
        if not title or len(title) < 2:
            continue
        card = _near_card(best)
        cover = _card_cover(card, page_url)
        out.append({
            "url": href,
            "title": title,
            "cover": cover,
            "description": _card_desc(card),
            "category": _card_category(card),
        })
    seen = {x["url"] for x in out}

    # 单页型站点（如 hmansp）没有详情链接，用 article 卡片直接入库。
    for art in soup.find_all(["article", "li"]):
        links = [x for x in art.find_all("a", href=True) if _item_url(_abs(page_url, x.get("href")))]
        if links:
            continue
        title = _first(art, ["h2", "h3", "b", ".title", ".name", ".hero-txt h2"])
        title = _clean_title(title)
        if not title or len(title) < 2 or len(title) > 100:
            continue
        cover = _card_cover(art, page_url)
        if not cover:
            continue
        # 没有稳定详情链接时用标题锚点；去重键仍是标题+年份。
        url = canonical(page_url) + "#" + hashlib.sha1(title.encode("utf-8")).hexdigest()[:10]
        if url in seen:
            continue
        seen.add(url)
        out.append({
            "url": url,
            "title": title,
            "cover": cover,
            "description": _card_desc(art),
            "category": _card_category(art),
        })
    return out


BAD_CATEGORY_RE = re.compile(r"^(?:更新至|全集|完结|已完结|正片|HD|第\s*\d|全\s*\d|连载|预告)", re.I)


def _movie_record_category(cat):
    cat = str(cat or "").strip()
    if not cat:
        return "影视"
    parts = [p.strip() for p in re.split(r"[/、,，\s]+", cat) if p.strip()]
    if any(p in ("动画", "动漫", "动态漫", "国漫", "日漫") for p in parts):
        return "动画"
    for p in parts:
        if p and not BAD_CATEGORY_RE.search(p) and p not in ("海外", "国产", "中国", "日本", "韩国", "欧美"):
            return p[:20]
    return "影视"


def _record(cand):
    title = _clean_title(cand.get("title") or "")
    year = _year(title)
    mid = _movie_id(cand.get("url") or title)
    raw_cat = str(cand.get("category") or "").strip()
    return {
        "id": mid,
        "shard": shard_of(mid),
        "title": title,
        "year": year,
        "category": _movie_record_category(raw_cat),
        "episodeInfo": raw_cat if BAD_CATEGORY_RE.search(raw_cat) else "",
        "description": cand.get("description") or "",
        "coverRemote": cand.get("cover") or "",
        "cover": "",
        "source": host_of(cand.get("url") or ""),
        "sourceUrl": cand.get("url") or "",
        "sourceType": "html",
        "sources": [{"site": host_of(cand.get("url") or ""), "url": cand.get("url") or "",
                     "title": title, "fetchedAt": int(time.time())}],
        "updated": int(time.time()),
    }


def _find_dup(rec, items):
    u = rec.get("sourceUrl")
    for it in items:
        if it.get("sourceUrl") == u or it.get("id") == rec.get("id"):
            return it
    key = _norm_title(rec.get("title")) + "|" + str(rec.get("year") or "")
    for it in items:
        if _norm_title(it.get("title")) + "|" + str(it.get("year") or "") == key:
            return it
    return None


def _merge(old, rec):
    for k in ("title", "year", "category", "description", "coverRemote"):
        if (not old.get(k) or (k == "category" and old.get(k) == "影视")) and rec.get(k):
            old[k] = rec[k]
    old["updated"] = int(time.time())
    srcs = old.setdefault("sources", [])
    u = rec.get("sourceUrl")
    if u and not any(x.get("url") == u for x in srcs if isinstance(x, dict)):
        srcs.append({"site": rec.get("source") or host_of(u), "url": u,
                     "title": rec.get("title") or old.get("title") or "",
                     "fetchedAt": int(time.time())})


def _add(items, cand):
    rec = _record(cand)
    if not rec["title"]:
        return False
    old = _find_dup(rec, items)
    if old:
        _merge(old, rec)
        return False
    items.append(rec)
    return True


def _page_is_blocked(html_text):
    low = (html_text or "")[:4000].lower()
    return ("checking..." in low or "web server is returning" in low or
            "cf-chl" in low or "just a moment" in low or len(html_text or "") < 300)


def _movie_detail_url(url):
    """播放页转换到信息详情页；MacCMS 播放页旁边常是推荐轮播，封面不可信。"""
    if not url:
        return ""
    m = re.search(r"/(?:index\.php/)?vod/play/id/(\d+)", url)
    if not m:
        return url
    return re.sub(r"/(index\.php/)?vod/play/id/\d+(?:/sid/\d+)?(?:/nid/\d+)?(?:\.html?)?$",
                  lambda mm: "/index.php/vod/detail/id/%s.html" % m.group(1), url)


POSTER_SELECTORS = (
    ".detail-pic img", ".vod-poster img", ".module-item-pic img", ".video-cover img",
    ".poster img", ".detail-cover img", "[class*='poster'] img", "[class*='cover'] img",
)
BAD_COVER_ANCESTORS = re.compile(
    r"(img-list|xihuan|recommend|relation|similar|hot|rank|aside|footer|header|nav|comment|sidebar)",
    re.I,
)


def _best_detail_cover(soup, page_url, fallback=""):
    body_html = str(soup)
    for sel in POSTER_SELECTORS:
        for im in soup.select(sel):
            src = im.get("data-src") or im.get("data-original") or im.get("src") or ""
            if src and not src.startswith("data:") and not SKIP_COVER.search(src):
                return _normalize_cover_url(src, page_url)
    # AcFun SSR 数据里的 coverUrl / coverCdnUrls 才是视频封面；onImageError 里的静态图是兜底头像。
    m = re.search(r'"coverUrl"\s*:\s*"([^"]+)"', body_html)
    if m:
        return m.group(1).replace("\\/", "/")
    m = re.search(r'"coverCdnUrls"\s*:\[\{\s*"url"\s*:\s*"([^"]+)"', body_html)
    if m:
        return m.group(1).replace("\\/", "/")
    m = re.search(r"https?://[^\"'\s]+?/cover_[^\"'\s]+?\.(?:png|jpg|jpeg|webp)", body_html, re.I)
    if m and "4229a15d1a703b38a41aade7b02a828f" not in m.group(0):
        return m.group(0)
    og = nw._meta(soup, "og:image", "twitter:image")
    if og and not SKIP_COVER.search(og):
        return og
    for im in soup.find_all(["img", "amp-img"]):
        src = im.get("data-src") or im.get("data-original") or im.get("src") or ""
        if not src or src.startswith("data:") or SKIP_COVER.search(src):
            continue
        bad = False
        cur = im
        for _ in range(6):
            cur = cur.parent
            if cur is None:
                break
            cls = " ".join(cur.get("class") or []) if hasattr(cur, "get") else ""
            cid = str(cur.get("id") or "") if hasattr(cur, "get") else ""
            if BAD_COVER_ANCESTORS.search(cls + " " + cid):
                bad = True
                break
        if not bad:
            return _normalize_cover_url(src, page_url)
    return _normalize_cover_url(fallback, page_url)


def _player_aaaa(html_text: str) -> dict:
    m = re.search(r"player_aaaa\s*=\s*\{", html_text or "", re.I)
    if not m:
        return {}
    start = m.end() - 1
    depth = 0
    in_str = False
    esc = False
    for j in range(start, len(html_text)):
        c = html_text[j]
        if in_str:
            if esc:
                esc = False
            elif c == "\\":
                esc = True
            elif c == '"':
                in_str = False
        else:
            if c == '"':
                in_str = True
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    try:
                        return json.loads(html_text[start:j + 1])
                    except Exception:
                        return {}
    return {}


def _direct_media_urls(html_text: str, page_url: str) -> list:
    found = []
    clean_html = (html_text or "").replace("\\/", "/")
    obj = _player_aaaa(clean_html)
    # url_next 是下一集地址，不能当作当前集的备用源。
    value = obj.get("url")
    if isinstance(value, str) and re.match(r"^https?://", value):
        found.append(value.replace("\\/", "/"))
    for node in BeautifulSoup(clean_html, "lxml").select("iframe[src], video[src], source[src]"):
        src = node.get("src") or ""
        if re.search(r"\.(mp4|m3u8)(?:\?|$)", src, re.I):
            found.append(_abs(page_url, src))
    for raw in re.findall(r'https?://[^"\'\\ ]+\.(?:mp4|m3u8)(?:\?[^"\'\\ ]*)?', clean_html, re.I):
        found.append(raw.replace("\\/", "/"))
    result, seen = [], set()
    for item in found:
        item = (item or "").strip()
        if not item or item in seen:
            continue
        seen.add(item)
        result.append(item)
    return result


_XGCT_API_CACHE: dict[str, list[str]] = {}


def _xgct_resolve_url(url: str) -> list:
    """xgcartoon 先经 chapter_id 换 pframe，再用 vid 拼出 HLS 播放清单。"""
    parsed = urlparse(str(url or ""))
    q = parse_qs(parsed.query)
    pframe = ""
    vid = ""
    if "page_direct" in parsed.path:
        chapter_id = (q.get("chapter_id") or [""])[0]
        if not chapter_id:
            return []
        if chapter_id in _XGCT_API_CACHE:
            return list(_XGCT_API_CACHE[chapter_id])
        api = "https://cn.xgcartoon.com/user/amp/content_pframe_url?chapter_id=" + quote(chapter_id) + "&level=middle&expires=3600"
        headers = {"User-Agent": UA, "Referer": "https://cn.xgcartoon.com/"}
        headers.update(site_auth.headers_for(api))
        try:
            resp = requests.get(api, headers=headers, timeout=8)
            obj = resp.json() if resp.headers.get("Content-Type", "").startswith("application/json") else {}
        except Exception:
            obj = {}
        pframe = str(obj.get("data") or "")
        vid = (parse_qs(urlparse(pframe).query).get("vid") or [""])[0] if pframe else ""
    elif "pframe" in parsed.path:
        pframe = url
        vid = (q.get("vid") or [""])[0]
    else:
        return []
    result = []
    if vid:
        result.append(f"https://xgct-video.bzcdn.net/{vid}/playlist.m3u8")
    if pframe:
        result.append(pframe)
    if "page_direct" in parsed.path:
        _XGCT_API_CACHE[chapter_id] = result
    return result


def _episode_from_url(url: str, title: str, site: str, kind: str = "web") -> dict:
    key = hashlib.sha1(url.encode("utf-8")).hexdigest()[:12]
    if kind == "direct" and not re.search(r"\.(mp4|m3u8|webm|m4v|mov)(?:\?|$)", url, re.I):
        kind = "web"
    return {
        "id": "ep-" + key,
        "title": str(title or "网页来源")[:120],
        "kind": kind,
        "url": url,
        "site": site,
        "sourceUrl": url,
    }


def _is_play_page_url(url: str) -> bool:
    return bool(re.search(
        r"/vod/play/id/|/play/id/|/v/ac\d+|/p/[^/?#]+\.html|/user/page_direct|/pframe/player|/video/[^/?#]+\.html",
        str(url or "")))


def _resolve_site_direct(url: str, html_text: str, page_url: str) -> list:
    direct = _direct_media_urls(html_text, page_url)
    if "xgcartoon.com" in url:
        direct = _xgct_resolve_url(url) or direct
    return direct


def expand_web_episodes(meta: dict, fetch: bool = True) -> None:
    """播放页若是常见 CMS，进一步解析出 m3u8/mp4 直链；解析失败保留网页选集。"""
    episodes = meta.get("episodes") or []
    if not isinstance(episodes, list):
        meta["episodes"] = []
        return
    expanded = []
    seen = set()
    pending = []
    for ep in episodes:
        if not isinstance(ep, dict):
            continue
        url = str(ep.get("url") or ep.get("sourceUrl") or "").strip()
        if not re.match(r"^https?://", url):
            continue
        kind = str(ep.get("kind") or "web")
        title = str(ep.get("title") or "网页来源")
        site = str(ep.get("site") or host_of(meta.get("sourceUrl") or url))
        pending.append({"ep": ep, "url": url, "kind": kind, "title": title, "site": site, "direct": []})
    xgct_urls = [x["url"] for x in pending if fetch and x["kind"] != "direct" and "xgcartoon.com" in x["url"]]
    future_map = {}
    if xgct_urls:
        with ThreadPoolExecutor(max_workers=8) as executor:
            for url in dict.fromkeys(xgct_urls):
                future_map[executor.submit(_xgct_resolve_url, url)] = url
            for future in as_completed(future_map):
                url = future_map[future]
                direct = future.result(timeout=10)
                for x in pending:
                    if x["url"] == url:
                        x["direct"] = direct
    for x in pending:
        url = x["url"]
        if x["kind"] != "direct" and fetch and not x["direct"] and _is_play_page_url(url) and "xgcartoon.com" not in url:
            html_text, _final = nw.fetch_html(url, tries=1)
            if html_text:
                x["direct"] = _resolve_site_direct(url, html_text, url)
        direct = x["direct"]
        if direct:
            first = direct[0]
            new_ep = _episode_from_url(first, x["title"], x["site"], "direct")
            if new_ep["id"] not in seen:
                seen.add(new_ep["id"])
                expanded.append(new_ep)
            for extra in direct[1:]:
                extra_ep = _episode_from_url(extra, f"{x['title']} · 备用源", x["site"], "direct")
                if extra_ep["id"] not in seen:
                    seen.add(extra_ep["id"])
                    expanded.append(extra_ep)
        else:
            old_ep = _episode_from_url(url, x["title"], x["site"], x["kind"])
            if old_ep["id"] not in seen:
                seen.add(old_ep["id"])
                expanded.append(old_ep)
    meta["episodes"] = expanded


def parse_detail(html_text, page_url, fallback=None):
    soup = BeautifulSoup(html_text, "lxml")
    fallback = fallback or {}
    sample = {}
    if site_samples is not None:
        try:
            sample = site_samples.extract(html_text, page_url, "movie") or {}
        except Exception:
            sample = {}
    title = ""
    for h in soup.find_all("h1"):
        title = _clean_title(h.get_text(" ", strip=True))
        if title and not re.search(r"(首页|排行榜|分类|登录|注册)", title):
            break
    if not title:
        title = _clean_title(nw._meta(soup, "og:title", "twitter:title") or
                             (soup.title.get_text(" ", strip=True) if soup.title else ""))
    if sample.get("title"):
        title = _clean_title(sample["title"])
    title = title or fallback.get("title") or "未命名影视"

    text = _txt(soup.body or soup)
    desc = ""
    for sel in (".module-info-introduction", ".module-info-item-content", ".video-info-detail",
                ".detail-desc", ".desc", ".description", ".intro", ".summary", "#desc"):
        try:
            n = soup.select_one(sel)
        except Exception:
            n = None
        if n:
            desc = _txt(n)
            if len(desc) >= 20:
                break
    if len(desc) < 20:
        desc = nw._meta(soup, "og:description", "description") or fallback.get("description") or ""
    if sample.get("description"):
        desc = re.sub(r"^(?:简介|剧情简介|剧情介绍)\s*[:：]?\s*", "", sample["description"])
    desc = re.sub(r"^《?[^》]{1,80}》?\s*(讲述的是|剧情简介|简介|剧情)\s*[:：]?\s*", "", desc)
    desc = re.sub(r"^《[^》]*》.{0,140}?(?:剧情简介|简介)\s*[:：]\s*", "", desc)
    desc = re.sub(r"^由[^。]{0,60}创作，属[^。]{0,60}。\s*", "", desc)
    desc = re.sub(r"\s*(免费高清.*|尽在.*|韩剧影院.*|西瓜卡通.*|AcFun.*|A站.*)$", "", desc)
    desc = desc.strip()[:1200]
    desc = _clean_desc_noise(desc)

    cover = _best_detail_cover(soup, page_url, fallback.get("coverRemote") or "")

    def label(name):
        # 优先读 li 的“标签：值”结构，避免把相邻字段一起吞掉。
        names = [x.strip() for x in name.split("|") if x.strip()]
        for li in soup.find_all("li"):
            t = _txt(li)
            for nm in names:
                if t.startswith(nm + "：") or t.startswith(nm + ":"):
                    return t.split("：", 1)[1].strip() if "：" in t else t.split(":", 1)[1].strip()
        m = re.search(r"(?:" + name + r")\s*[:：]\s*([^\n|/<>]{1,80}?)(?=\s*(?:主演|导演|年代|地区|语言|状态|更新|类型|分类|$))", text)
        return m.group(1).strip() if m else ""

    year = (label("年代|年份|上映|首播") or "")
    if not re.fullmatch(r"(?:19|20)\d{2}", year):
        year = _year(text) or fallback.get("year") or ""
    category = label("类型|分类|类别") or fallback.get("category") or ""
    if not category or category == "影视":
        tags = []
        for n in soup.select(".tag, .tags span, .category"):
            v = _txt(n)
            if v and 1 < len(v) <= 12 and v not in tags:
                tags.append(v)
        if tags:
            category = " / ".join(tags[:4])
    category = category or "影视"
    region = label("地区|国家|产地")
    actors = label("主演|演员")
    director = label("导演|監督")
    if not director:
        info = soup.select_one(".info, .author")
        if info:
            director = _txt(info)[:80]
    episode = label("状态|更新")
    if not episode:
        m = re.search(r"(更新至\s*第?\s*\d+\s*[集话期]|全\s*\d+\s*[集话期]|第\s*\d+\s*季|HD|正片|完结)", text)
        if m:
            episode = m.group(1)
    score = ""
    m = re.search(r"(?:评分|豆瓣)\s*[:：]?\s*(\d+(?:\.\d+)?)", text)
    if m:
        score = m.group(1)

    episodes = []
    seen_episode = set()
    def _add_episode(href, title, direct=False):
        href = _abs(page_url, href)
        if not re.match(r"^https?://", href):
            return
        key = hashlib.sha1((href + "|" + title).encode("utf-8")).hexdigest()[:12]
        if key in seen_episode:
            return
        seen_episode.add(key)
        episodes.append({
            "id": "ep-" + key,
            "title": str(title or "网页来源")[:120],
            "kind": "direct" if direct else "web",
            "url": href,
            "site": host_of(page_url),
            "sourceUrl": href,
        })
    for a in soup.select("a[href]"):
        href = a.get("href") or ""
        if re.search(r"/vod/play/id/|/play/id/|/v/ac\d+|/p/[^/?#]+\.html|/user/page_direct|/video/[^/?#]+\.html", href):
            _add_episode(href, _txt(a))
    for node in soup.select("iframe[src], video source, video"):
        src = node.get("src") or ""
        if re.search(r"\.(mp4|m3u8)(?:\?|$)", src, re.I):
            _add_episode(src, "播放源", direct=True)
    for direct_url in _direct_media_urls(html_text, page_url):
        _add_episode(direct_url, "播放源", direct=True)
    expand_web_episodes(meta := {
        "sourceUrl": page_url,
        "episodes": episodes,
    })
    episodes = meta["episodes"]

    return {
        "id": fallback.get("id") or _movie_id(page_url),
        "shard": fallback.get("shard") or shard_of(_movie_id(page_url)),
        "title": title,
        "year": str(year)[:8],
        "category": _movie_record_category(category),
        "region": region[:40],
        "actors": actors[:160],
        "director": director[:80],
        "description": desc,
        "episodeInfo": episode[:40],
        "score": score,
        "coverRemote": cover,
        "cover": fallback.get("cover") or "",
        "source": host_of(page_url),
        "sourceUrl": page_url,
        "sourceType": "html",
        "episodes": episodes,
    }


def discover_site(base, max_pages=30, max_items=400, kind: str = "movies"):
    base = site_base(base)
    start = canonical(base)
    host = host_of(start)
    items = load_web(kind)
    queue, visited = [start], set()
    pages = 0
    added = merged = 0
    while queue and pages < max_pages:
        url = queue.pop(0)
        if not url or url in visited or host_of(url) != host:
            continue
        visited.add(url)
        html_text, final_url = nw.fetch_html(url, tries=2)
        pages += 1
        if html_text and _page_is_blocked(html_text):
            rendered = nw.render_html(url)
            if rendered and not _page_is_blocked(rendered):
                html_text, final_url = rendered, final_url or url
        if not html_text:
            continue
        soup = BeautifulSoup(html_text, "lxml")
        cards = _extract_cards(soup, final_url or url)
        for cand in cards:
            before = len(items)
            if _add(items, cand):
                added += 1
            elif len(items) == before:
                merged += 1
            if max_items and len(items) >= max_items:
                break
        for a in soup.find_all("a", href=True):
            nxt = _abs(final_url or url, a.get("href"))
            if nxt and nxt not in visited and _list_url(nxt, host):
                queue.append(nxt)
        save_web(items, kind)
        try:
            (DATA / (_paths(kind)["progress"] + ".json")).write_text(json.dumps({
                "stage": "index", "total": len(items), "pages_done": pages,
                "pages_total": max(pages, pages + len(queue)), "updated_at": int(time.time()),
            }, ensure_ascii=False), encoding="utf-8")
        except Exception as e:
            log("%s: %r" % (_paths(kind)["progress"], e))
        log("movie-web index: page %d cards=%d added=%d merged=%d queue=%d"
            % (pages, len(cards), added, merged, len(queue)))
        if max_items and len(items) >= max_items:
            break
    save_web(items, kind)
    log("movie-web index done: pages=%d movies=%d added=%d merged=%d"
        % (pages, len(items), added, merged))
    return len(items)


def _detail_path(mid, kind: str = "movies"):
    return _paths(kind)["detail_root"] / shard_of(mid) / f"{mid}.json"


COVER_EXTS = ("jpg", "jpeg", "png", "gif", "webp", "avif")


def _cover_files(mid, kind: str = "movies"):
    if not mid:
        return []
    folder = _paths(kind)["cover_root"] / shard_of(mid)
    if not folder.exists():
        return []
    return [folder / f"{mid}.{ext}" for ext in COVER_EXTS if (folder / f"{mid}.{ext}").exists()]


def _has_local_cover(mid, kind: str = "movies"):
    return bool(_cover_files(mid, kind))


def _load_detail(mid, kind: str = "movies"):
    p = _detail_path(mid, kind)
    if not p.exists():
        return None, p
    try:
        obj = json.loads(p.read_text(encoding="utf-8"))
        return (obj.get("movie") or {}), p
    except Exception:
        return None, p


def _movie_usable(rec, detail, require_cover=True, kind: str = "movies"):
    if not isinstance(detail, dict):
        return False
    title = str(detail.get("title") or rec.get("title") or "").strip()
    source = str(detail.get("sourceUrl") or rec.get("sourceUrl") or "").strip()
    if not title or not source:
        return False
    if require_cover and not _has_local_cover(rec.get("id"), kind):
        return False
    return True


def crawl_details(limit=0, kind: str = "movies"):
    items = load_web(kind)
    todo = [x for x in items if x.get("id") and not _detail_path(x["id"], kind).exists()]
    if limit:
        todo = todo[:limit]
    done = 0
    for n, rec in enumerate(todo, 1):
        url = rec.get("sourceUrl") or ""
        if "#" in url or not re.match(r"^https?://", url):
            meta = dict(rec)
        else:
            detail_url = _movie_detail_url(url)
            html_text, final_url = nw.fetch_html(detail_url or url, tries=2)
            if not html_text:
                continue
            if _page_is_blocked(html_text):
                rendered = nw.render_html(detail_url or url)
                if rendered:
                    html_text, final_url = rendered, detail_url or url
            meta = parse_detail(html_text, final_url or detail_url or url, rec)
        dest = _detail_path(meta["id"], kind)
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_name(dest.name + ".%d.tmp" % os.getpid())
        tmp.write_text(json.dumps({"movie": meta}, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, dest)
        # 回填索引
        for x in items:
            if x.get("id") == meta.get("id"):
                for k in ("title", "year", "category", "region", "actors", "director",
                          "description", "episodeInfo", "score", "coverRemote"):
                    if meta.get(k):
                        x[k] = meta[k]
                x["updated"] = int(time.time())
                break
        done += 1
        if n % 10 == 0:
            try:
                (DATA / (_paths(kind)["progress"] + "_details.json")).write_text(json.dumps({
                    "stage": "details", "total": len(todo), "done": n,
                    "updated_at": int(time.time()),
                }, ensure_ascii=False), encoding="utf-8")
            except Exception as e:
                log("progress-details: %r" % e)
    save_web(items, kind)
    log("movie details finished +%d/%d" % (done, len(todo)))
    return done


def _download_cover(url, dest_base, referer=""):
    if not url:
        return ""
    if url.startswith("/") and referer.startswith("http"):
        url = urljoin(referer, url)
    # R6-C-N07：入口拦非法 scheme/netloc 与私网/回环目标。
    if not _valid_cover_url(url):
        return ""
    host = (urlsplit(url).netloc or "").lower()
    ref = referer or ""
    if host.endswith("hdslb.com"):
        ref = "https://www.bilibili.com/"
    elif host.endswith("iqiyipic.com"):
        ref = "https://www.iqiyi.com/"
    elif host.endswith("xgcartoon.com"):
        ref = "https://cn.xgcartoon.com/"
    elif not ref:
        ref = "https://" + host + "/"
    headers = {"User-Agent": UA, "Referer": ref,
               "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8"}
    headers.update(site_auth.headers_for(url))
    r = None
    try:
        current = url
        # R6-C-N07：关闭自动跟随，逐跳校验重定向目标；越界/私网目标拒绝。
        for hop in range(MAX_REDIRECT_HOPS):
            r = requests.get(current, headers=headers, timeout=20, stream=True,
                             allow_redirects=False)
            if r.status_code in (301, 302, 303, 307, 308):
                loc = r.headers.get("Location") or ""
                r.close()
                if not loc:
                    return ""
                nxt = urljoin(current, loc)
                if not _valid_cover_url(nxt):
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
        if len(data) < 1500:
            return ""
        # R6-C-N07：落盘前文件头魔数识别；非图片字节不落盘，扩展名以魔数为准。
        ext = _image_magic_ext(data)
        if not ext:
            return ""
        from PIL import Image
        import io
        im = Image.open(io.BytesIO(data))
        if im.width < 80 or im.height < 80:
            return ""
        dest = dest_base.with_suffix("." + ext)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        return str(dest.relative_to(ROOT)).replace("\\", "/")
    except Exception:
        try:
            if r is not None:
                r.close()
        except Exception as e:
            log("response-close: %r" % e)
        return ""


def crawl_covers(limit=0, kind: str = "movies"):
    items = load_web(kind)
    todo = [x for x in items if x.get("coverRemote") and not x.get("cover")]
    if limit:
        todo = todo[:limit]
    done = 0

    def job(rec):
        mid = rec.get("id") or _movie_id(rec.get("sourceUrl") or "")
        referer = rec.get("sourceUrl") or ""
        path = _download_cover(rec.get("coverRemote"), _paths(kind)["cover_root"] / shard_of(mid) / mid, referer)
        return rec, path

    # 封面图分散在几十个图床，串行时一个超时就会拖住整批；并发抓取并逐张落盘。
    with ThreadPoolExecutor(max_workers=10) as pool:
        futures = [pool.submit(job, rec) for rec in todo]
        for i, fut in enumerate(as_completed(futures), 1):
            try:
                rec, path = fut.result()
            except Exception:
                continue
            if path:
                rec["cover"] = path
                rec["updated"] = int(time.time())
                done += 1
                save_web(items, kind)
            if i % 20 == 0:
                try:
                    (DATA / (_paths(kind)["progress"] + "_covers.json")).write_text(json.dumps({
                        "stage": "covers", "total": len(todo), "done": i, "saved": done,
                        "updated_at": int(time.time()),
                    }, ensure_ascii=False), encoding="utf-8")
                except Exception as e:
                    log("progress-covers: %r" % e)
    save_web(items, kind)
    log("movie details finished +%d/%d" % (done, len(todo)))
    return done


def build_index(require_cover=False, kind: str = "movies"):
    raw = load_web(kind)
    items, incomplete = [], 0
    for rec in raw:
        mid = rec.get("id")
        if not mid:
            incomplete += 1
            continue
        detail, _p = _load_detail(mid, kind)
        if not _movie_usable(rec, detail, require_cover=require_cover, kind=kind):
            incomplete += 1
            continue
        if isinstance(detail, dict):
            for k, v in detail.items():
                if v not in (None, "", []):
                    rec[k] = v
        rec["shard"] = rec.get("shard") or shard_of(mid)
        rec["category"] = _movie_record_category(rec.get("category"))
        if rec.get("description"):
            rec["description"] = _clean_desc_noise(rec["description"])
        rec.setdefault("sourceType", "html")
        items.append(rec)
    # 标题+年份去重，保留多来源。
    out, seen = [], {}
    for rec in sorted(items, key=lambda x: int(x.get("updated") or 0), reverse=True):
        key = _norm_title(rec.get("title")) + "|" + str(rec.get("year") or "")
        if key in seen:
            old = seen[key]
            for k in ("description", "coverRemote", "cover", "region", "actors", "director"):
                if not old.get(k) and rec.get(k):
                    old[k] = rec[k]
            for s in rec.get("sources") or []:
                if isinstance(s, dict) and not any(x.get("url") == s.get("url") for x in old.setdefault("sources", [])):
                    old["sources"].append(s)
            continue
        seen[key] = rec
        out.append(rec)
    index_path = _paths(kind)["index"]
    tmp = index_path.with_name(index_path.name + ".%d.tmp" % os.getpid())
    tmp.write_text(json.dumps(out, ensure_ascii=False, indent=1), encoding="utf-8")
    os.replace(tmp, index_path)
    log("movies-index built: %d unique movies" % len(out))
    return len(out)


def prune_movie_records(purge_orphans=True, require_cover=False, kind: str = "movies"):
    """移除没有本地详情等源文件的空条目；孤立文件先移入备份目录。"""
    items = load_web(kind)
    valid, invalid = [], []
    for rec in items:
        detail, _p = _load_detail(rec.get("id"), kind)
        if _movie_usable(rec, detail, require_cover=require_cover, kind=kind):
            valid.append(rec)
        else:
            invalid.append(rec)

    keep = {x.get("id") for x in valid if x.get("id")}
    backup = DATA / ("shorts-prune-backup" if kind == "short" else "movies-prune-backup") / time.strftime("%Y%m%d-%H%M%S")
    moved = 0

    def move(p):
        nonlocal moved
        if not p or not p.exists():
            return
        rel = p.relative_to(ROOT)
        dest = backup / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        os.replace(p, dest)
        moved += 1

    for rec in invalid:
        mid = rec.get("id")
        if not mid:
            continue
        move(_detail_path(mid, kind))
        for cover in _cover_files(mid, kind):
            move(cover)

    if purge_orphans:
        for base in (_paths(kind)["detail_root"], _paths(kind)["cover_root"]):
            if not base.exists():
                continue
            for p in base.rglob("*"):
                if p.is_file() and p.stem not in keep:
                    move(p)

    save_web(valid, kind=kind)
    build_index(require_cover=require_cover, kind=kind)
    log("movies pruned: kept=%d removed=%d moved_files=%d" % (len(valid), len(invalid), moved))
    return {"kept": len(valid), "removed": len(invalid), "moved_files": moved}
