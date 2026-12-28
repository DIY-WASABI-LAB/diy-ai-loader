#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""样本学习式站点选择器。

用户提供一个详情页网址和页面上能看到的样本文字（书名/作者/简介/章节标题/正文，
角色卡、影视同理），模块在页面 DOM 中定位对应元素，生成尽量短、可复用的 CSS
选择器并按域名保存。后续同站点抓取优先使用这些样本选择器，通用启发式作为兜底。
"""
from __future__ import annotations

import html as _html
import ipaddress
import json
import os
import re
import socket
import sys
import threading
import time
import uuid
from pathlib import Path
from urllib.parse import urljoin, urlsplit, urlparse

import os as _os, sys as _sys
_sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "_vendor"))
import requests
from bs4 import BeautifulSoup, Tag

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
SAMPLE_FILE = DATA / "site-samples.json"

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
TIMEOUT = 35
RETRIES = 3
# R6-C-N02：单响应体封顶（对齐 N5 20MB 口径）；锚点/记录/落盘 JSON 大小收口。
MAX_BODY_BYTES = 20 * 1024 * 1024
MAX_ANCHOR_LEN = 2000
MAX_ANCHORS = 6
MAX_MATCH_TEXT_LEN = 120
MAX_SELECTOR_LEN = 400
MAX_RECORD_JSON = 256 * 1024
MAX_URL_LEN = 500
MAX_REDIRECT_HOPS = 5

KINDS = ("novel", "card", "movie", "short")
KIND_LABELS = {"novel": "小说", "card": "角色卡", "movie": "影视", "short": "短视频"}

ANCHOR_FIELDS = {
    "novel": [
        ("title", "书名"),
        ("author", "作者"),
        ("description", "简介片段"),
        ("chapter", "章节标题片段"),
        ("content", "正文片段"),
    ],
    "card": [
        ("title", "角色名"),
        ("description", "设定/世界书片段"),
    ],
    "movie": [
        ("title", "影片名"),
        ("description", "简介片段"),
    ],
    "short": [
        ("title", "短视频名"),
        ("description", "简介片段"),
    ],
}

SKIP_TAGS = {"script", "style", "nav", "button", "select", "textarea", "option",
             "label", "svg", "video", "audio", "noscript", "iframe", "header", "footer"}
_thread_local = threading.local()


def _session():
    s = getattr(_thread_local, "s", None)
    if s is None:
        s = requests.Session()
        s.headers.update({"User-Agent": UA, "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"})
        _thread_local.s = s
    return s


def host_of(url: str) -> str:
    try:
        return urlsplit(url or "").netloc.lower()
    except Exception:
        return ""


def _ip_blocked(host: str) -> bool:
    # R6-C-N02：与 crawl.py _ip_blocked 同口径（回环/私网/链路本地/组播/保留/未指定拒绝）。
    # 注：因 crawl → movie_web → site_samples 存在循环导入链，未直接 import crawl，判定逻辑本地镜像。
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


def _valid_sample_url(url: str) -> bool:
    # R6-C-N02：严格校验 scheme 与 netloc；拒绝 http:///path、无主机/空主机及私网回环目标。
    if not url or len(url) > MAX_URL_LEN:
        return False
    try:
        pu = urlparse(url)
    except Exception:
        return False
    if pu.scheme not in ("http", "https"):
        return False
    if not pu.netloc or not pu.hostname:
        return False
    if pu.hostname.strip() == "":
        return False
    return not _ip_blocked(pu.hostname)


def _abs(base: str, href: str) -> str:
    try:
        return urljoin(base, _html.unescape(str(href or "").strip()))
    except Exception:
        return ""


def _txt(node) -> str:
    if node is None:
        return ""
    if hasattr(node, "get_text"):
        s = node.get_text(" ", strip=True)
    else:
        s = str(node or "")
    s = _html.unescape(s)
    return re.sub(r"\s+", " ", s).strip()


def _norm(s: str) -> str:
    s = _html.unescape(str(s or "")).lower()
    return re.sub(r"[\s《》「」“”\"'`·•,，.。!！?？:：;；/\\|_\-—()（）\[\]【】<>]+", "", s)


def _decode(raw: bytes, encoding: str = "") -> str:
    head = raw[:4096].decode("ascii", "ignore").lower()
    m = re.search(r'charset\s*=\s*["\']?([\w-]+)', head)
    enc = m.group(1) if m else encoding or ""
    if enc and enc.lower() in ("gbk", "gb2312"):
        enc = "gb18030"
    if enc:
        try:
            return raw.decode(enc, errors="replace")
        except LookupError:
            pass
    for fallback in ("utf-8", "gb18030"):
        try:
            return raw.decode(fallback)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace")


# 最近一次抓取失败的原因（HTTP 状态 / 域名解析 / 超时 等），供 learn() 拼出可读错误文案。
FETCH_REASON = {}


def _short_reason(raw: str) -> str:
    """把 requests 的长报错压成一句可展示的原因。"""
    t = str(raw or "")
    low = t.lower()
    if ("nodename nor servname" in low or "name or service not known" in low
            or "getaddrinfo" in low or "nameresolution" in low or "nameresol" in low):
        return "域名无法解析"
    if "timed out" in low or "timeout" in low:
        return "连接超时"
    if "certificate" in low or "ssl" in low:
        return "证书或 TLS 校验失败"
    if "connection refused" in low:
        return "对方拒绝连接"
    if "max retries exceeded" in low or "connection aborted" in low or "connectionreset" in low:
        return "连接失败"
    if low.startswith("http 429"):
        return "站点限流（HTTP 429），请隔几分钟再试"
    if low.startswith("http "):
        return t[:40]
    if low.startswith("redirect") or low.startswith("body too large"):
        return t[:40]
    return t[:60]


def fetch_html(url: str, timeout: int = TIMEOUT, tries: int = RETRIES):
    FETCH_REASON.pop("last", None)
    if not url:
        FETCH_REASON["last"] = "网址为空"
        return None, url
    # R6-C-N02：入口先拦非法 scheme/netloc 与私网/回环目标。
    if not _valid_sample_url(url):
        print("site-samples fetch blocked: invalid/private target", flush=True)
        return None, url
    last = None
    for i in range(max(1, tries)):
        r = None
        try:
            current = url
            # R6-C-N02：关闭自动跟随，逐跳校验重定向目标；越界/私网目标拒绝。
            for hop in range(MAX_REDIRECT_HOPS):
                r = _session().get(current, timeout=timeout, stream=True,
                                   allow_redirects=False)
                if r.status_code in (301, 302, 303, 307, 308):
                    loc = r.headers.get("Location") or ""
                    r.close()
                    if not loc:
                        last = "redirect missing location"
                        r = None
                        break
                    nxt = urljoin(current, loc)
                    if not _valid_sample_url(nxt):
                        last = "redirect blocked"
                        r = None
                        break
                    current = nxt
                    continue
                break
            if r is None:
                time.sleep(0.7 * (i + 1))
                continue
            if r.status_code >= 400:
                last = "HTTP %s" % r.status_code
                if r.status_code == 429:
                    # 被站点限流：按 Retry-After 退避（上限 20s），否则 0.7*n 的重试间隔对 429 没意义。
                    wait_s = 0
                    try:
                        wait_s = int(str(r.headers.get("Retry-After") or "0").strip() or 0)
                    except Exception:
                        wait_s = 0
                    last = "HTTP 429" + ("（需等 %ds）" % wait_s if wait_s else "")
                    r.close()
                    time.sleep(min(max(wait_s, 3), 20))
                    continue
                r.close()
                if r.status_code in (401, 403, 404):
                    break
            else:
                chunks, size = [], 0
                over = False
                for chunk in r.iter_content(chunk_size=65536):
                    if not chunk:
                        continue
                    size += len(chunk)
                    if size > MAX_BODY_BYTES:
                        over = True
                        break
                    chunks.append(chunk)
                final = r.url
                header_encoding = r.encoding or ""
                r.close()
                if over:
                    last = "body too large"
                    continue
                if chunks:
                    return _decode(b"".join(chunks), header_encoding), final
        except Exception as e:
            last = "%s: %s" % (type(e).__name__, str(e)[:120])
            try:
                if r is not None:
                    r.close()
            except Exception as e:
                libroot.warn("response-close", e)
        time.sleep(0.7 * (i + 1))
    if last:
        FETCH_REASON["last"] = _short_reason(last)
        print("site-samples fetch failed %s (%s)" % (url, last), flush=True)
    else:
        FETCH_REASON["last"] = "页面无内容"
    return None, url


def load_schema() -> dict:
    try:
        obj = json.loads(SAMPLE_FILE.read_text(encoding="utf-8"))
    except Exception:
        obj = {}
    if not isinstance(obj, dict):
        obj = {}
    obj.setdefault("version", 1)
    obj.setdefault("sites", {})
    return obj


def save_schema(schema: dict) -> None:
    SAMPLE_FILE.parent.mkdir(parents=True, exist_ok=True)
    schema.setdefault("version", 1)
    schema.setdefault("sites", {})
    schema["updatedAt"] = int(time.time())
    payload = json.dumps(schema, ensure_ascii=False, indent=1)
    # R6-C-N03（对齐 N4 原子写）：tmp 名 pid+线程号+随机后缀；写/替换失败清理残留 tmp。
    tmp = SAMPLE_FILE.with_name(
        SAMPLE_FILE.name + ".%d.%d.%s.tmp" % (
            os.getpid(), threading.get_ident(), uuid.uuid4().hex[:8]))
    try:
        tmp.write_text(payload, encoding="utf-8")
        os.replace(tmp, SAMPLE_FILE)
    except Exception:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise


def get_schema(url: str) -> dict:
    host = host_of(url)
    if not host:
        return {}
    return load_schema().get("sites", {}).get(host, {})


def _escape_class(cls: str) -> str:
    return re.sub(r"[^a-zA-Z0-9_-]", r"\\\g<0>", cls)


def _unique(soup: BeautifulSoup, sel: str) -> bool:
    try:
        return len(soup.select(sel)) == 1
    except Exception:
        return False


def _selector_for(soup: BeautifulSoup, node: Tag) -> str:
    if not isinstance(node, Tag):
        return ""
    node_id = node.get("id")
    if node_id and _unique(soup, "#" + node_id):
        return "#" + node_id
    classes = [c for c in (node.get("class") or []) if c and not re.search(r"[\u4e00-\u9fff]", c)]
    if classes:
        sel = node.name + "".join("." + _escape_class(c) for c in classes)
        if _unique(soup, sel):
            return sel
    parts = []
    cur = node
    while isinstance(cur, Tag) and cur.name not in ("[document]", "html", "body"):
        piece = cur.name
        siblings = [x for x in cur.parent.find_all(cur.name, recursive=False) if isinstance(x, Tag)]
        if len(siblings) > 1:
            piece += ":nth-of-type(%d)" % (siblings.index(cur) + 1)
        parts.append(piece)
        cur = cur.parent
    return " > ".join(reversed(parts))


def _node_score(node: Tag, anchor: str, mode: str) -> int:
    nt = _txt(node)
    na = _norm(anchor)
    nn = _norm(nt)
    if not na or not nn:
        return 0
    if node.name in SKIP_TAGS:
        return 0
    score = 0
    if nn == na:
        score += 1000
    elif na in nn:
        score += 520
    elif nn in na:
        score += 420
    else:
        overlap = len(set(na) & set(nn)) / max(1, len(na))
        if overlap < 0.55:
            return 0
        score += int(120 * overlap)
    if mode == "title":
        score += 120 if len(nt) <= 60 else -120
    elif mode == "author":
        score += 120 if len(nt) <= 40 else -120
    elif mode == "content":
        if len(nt) > len(anchor) and len(nt) < 6000:
            score += 100
        if len(nt) > 12000:
            score -= 300
    else:
        score += 60 if len(nt) <= 200 else -40
    return score


def _find_node(soup: BeautifulSoup, anchor: str, mode: str = "text"):
    best = None
    best_score = 0
    for node in soup.find_all(["h1", "h2", "h3", "h4", "h5", "h6", "div", "p", "li", "td",
                               "span", "article", "section", "a", "strong", "b", "em",
                               "dt", "blockquote", "figcaption", "time", "label"]):
        score = _node_score(node, anchor, mode)
        if score > best_score:
            best, best_score = node, score
    return best if best_score >= 80 else None


def _find_link(soup: BeautifulSoup, anchor: str):
    best = None
    best_score = 0
    for a in soup.find_all("a", href=True):
        score = _node_score(a, anchor, "chapter")
        if score > best_score:
            best, best_score = a, score
    if best is not None:
        return best
    node = _find_node(soup, anchor, "chapter")
    if node is None:
        return None
    return node.find_parent("a")


def _content_container(node: Tag, anchor: str) -> Tag:
    """正文样本可能命中某一段；向上找包含多段、长度合理的正文容器。"""
    best = node
    cur = node
    for _ in range(5):
        parent = cur.parent
        if not isinstance(parent, Tag) or parent.name in ("body", "html", "[document]"):
            break
        children = parent.find_all(["p", "li", "div", "section", "article"])
        ptxt = _txt(parent)
        if len(ptxt) > len(anchor) and len(children) >= 2 and len(ptxt) < 8000:
            best = parent
        cur = parent
    return best


def _list_selector(soup: BeautifulSoup, link: Tag) -> tuple[str, str]:
    parent = link.parent
    for _ in range(4):
        if parent is None:
            break
        if parent.name in ("ul", "ol", "div", "section", "article", "td"):
            links = parent.find_all("a", href=True)
            if len(links) >= 2:
                container = _selector_for(soup, parent)
                if container:
                    return "", container
        parent = parent.parent
    direct = _selector_for(soup, link)
    return direct, ""


def derive_selectors(soup: BeautifulSoup, anchors: dict) -> tuple[dict, dict]:
    selectors: dict[str, str] = {}
    found: dict[str, bool] = {}
    match_text: dict[str, str] = {}

    simple = {"title": "title", "author": "author", "description": "description", "content": "content"}
    for field, mode in simple.items():
        anchor = str(anchors.get(field) or "").strip()
        if not anchor:
            continue
        node = _find_node(soup, anchor, mode)
        if node is not None:
            if field == "content":
                node = _content_container(node, anchor)
            sel = _selector_for(soup, node)
            if sel:
                selectors[field + "Selector"] = sel
            found[field] = True
            match_text[field] = _txt(node)[:120]
        else:
            found[field] = False

    chapter_anchor = str(anchors.get("chapter") or "").strip()
    if chapter_anchor:
        link = _find_link(soup, chapter_anchor)
        if link is not None:
            link_sel, container_sel = _list_selector(soup, link)
            if link_sel:
                selectors["chapterLinkSelector"] = link_sel
            if container_sel:
                selectors["chapterContainerSelector"] = container_sel
            found["chapter"] = True
            match_text["chapter"] = _txt(link)[:120]
        else:
            found["chapter"] = False

    cover_sel = _derive_cover_selector(soup)
    if cover_sel:
        selectors["coverSelector"] = cover_sel
    return selectors, {"found": found, "matchText": match_text}


def _derive_cover_selector(soup: BeautifulSoup) -> str:
    """在详情页定位主图，生成可复用的封面选择器；定位不到返回空串。"""
    best_img, best_score = None, 0
    for img in soup.find_all("img"):
        src = img.get("data-src") or img.get("data-original") or img.get("src") or ""
        if not src or src.startswith("data:") or _COVER_SKIP.search(src):
            continue
        cls = " ".join(img.get("class") or [])
        parent = img.find_parent(["div", "li", "article", "a", "figure", "p"])
        pcls = " ".join(parent.get("class") or []) if parent else ""
        score = 0
        if re.search(r"(cover|poster|thumb|pic|img|book|avatar|card|media)", cls + " " + pcls, re.I):
            score += 5
        if re.search(r"(cover|thumb|/img|/image/|poster|book)", src, re.I):
            score += 1
        if score > best_score:
            best_img, best_score = img, score
    if best_img is None:
        return ""
    sel = _selector_for(soup, best_img)
    if sel:
        return sel
    parent = best_img.find_parent(["div", "li", "article", "figure"])
    if isinstance(parent, Tag):
        return _selector_for(soup, parent)
    return ""


def _render_fallback(url: str, final_url: str, reason: str):
    """无头渲染兜底：返回 (html, final_url, 是否成功)。失败不抛，只记录。"""
    try:
        import novel_web  # 复用本机 Chrome 无头渲染兜底 JS 壳页
    except Exception as exc:
        _note_learn_fail(url, "", "无头渲染不可用", "%s: %s" % (type(exc).__name__, exc))
        return "", final_url, False
    try:
        rendered = novel_web.render_html(url)
    except Exception as exc:
        _note_learn_fail(url, "", "无头渲染失败", "%s: %s" % (type(exc).__name__, str(exc)[:160]))
        return "", final_url, False
    if not rendered:
        _note_learn_fail(url, "", "无头渲染无输出", reason or "")
        return "", final_url, False
    return rendered, (final_url or url), True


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


def _note_learn_fail(url: str, kind: str, stage: str, detail: str = ""):
    """把样本定位失败（含目标网址）落到 logs/site-samples.log，便于事后复盘。"""
    try:
        logdir = ROOT / "logs"
        logdir.mkdir(parents=True, exist_ok=True)
        log_path = logdir / "site-samples.log"
        _rotate_log_file(log_path)
        with log_path.open("a", encoding="utf-8", errors="replace") as fh:
            fh.write("[%s] %s kind=%s %s %s\n" % (
                time.strftime("%Y-%m-%d %H:%M:%S"), stage, kind or "-",
                str(url)[:300], (str(detail)[:200] if detail else "")))
    except Exception as e:
        libroot.warn("sample-log-write", e)


def learn(kind: str, url: str, anchors: dict, html_text: str = "", final_url: str = "") -> dict:
    kind = str(kind or "").strip().lower()
    if kind not in KINDS:
        raise ValueError("类型必须是 novel、card、movie 或 short")
    url = str(url or "").strip()
    # R6-C-N02：严格校验 scheme/netloc/主机；拒绝 http:///path 这类仅前缀匹配可过的畸形 URL，
    # 以及回环/私网/链路本地目标。
    if not _valid_sample_url(url):
        raise ValueError("网址必须是合法的公网 http(s) 地址")
    clean_anchors = {}
    for field, _label in ANCHOR_FIELDS[kind]:
        val = str(anchors.get(field) or "").strip()
        if val:
            # R6-C-N02：单条锚点限长、锚点总数封顶，脏长文不进样本 JSON。
            clean_anchors[field] = val[:MAX_ANCHOR_LEN]
    clean_anchors = dict(list(clean_anchors.items())[:MAX_ANCHORS])
    if not clean_anchors.get("title"):
        raise ValueError("请填写标题/名称样本")
    if len(clean_anchors) < 2:
        raise ValueError("至少再填一个正文、简介或章节样本")

    reason = ""
    if not html_text:
        html_text, final_url = fetch_html(url)
        reason = FETCH_REASON.get("last") or ""
    rendered_used = False
    if not html_text:
        html_text, final_url, rendered_used = _render_fallback(url, final_url, reason)
    if not html_text:
        _note_learn_fail(url, kind, "页面读取失败", reason)
        raise ValueError("页面读取失败，无法学习样本" + ("（%s）" % reason if reason else ""))
    soup = BeautifulSoup(html_text, "lxml")
    selectors, match_info = derive_selectors(soup, clean_anchors)
    if not selectors and not rendered_used:
        # 静态 HTML 里没有样本，多半是 JS 壳页：再渲染一次后重新定位。
        rendered_html, rendered_final, used = _render_fallback(url, final_url, "样本未命中，转无头渲染")
        if rendered_html and used:
            html_text = rendered_html
            final_url = rendered_final or final_url
            soup = BeautifulSoup(html_text, "lxml")
            selectors, match_info = derive_selectors(soup, clean_anchors)
    if not selectors:
        _note_learn_fail(url, kind, "样本未定位", "已尝试无头渲染")
        raise ValueError("没有在页面上定位到样本，请检查样本文字是否复制自当前页面")

    host = host_of(final_url or url)
    if not host:
        raise ValueError("无法从网址解析站点域名")
    # R6-C-N02：选择器/命中片段长度收口，避免超长选择器写穿样本 JSON。
    selectors = {k: str(v)[:MAX_SELECTOR_LEN] for k, v in selectors.items()}
    match_text = {k: str(v)[:MAX_MATCH_TEXT_LEN]
                  for k, v in (match_info.get("matchText") or {}).items()}
    record = {
        "kind": kind,
        "url": (final_url or url)[:MAX_URL_LEN],
        "anchors": clean_anchors,
        "selectors": selectors,
        "found": match_info["found"],
        "matchText": match_text,
        "updatedAt": int(time.time()),
    }
    # R6-C-N02：落盘前记录 JSON 大小封顶，超限拒绝写入。
    if len(json.dumps(record, ensure_ascii=False)) > MAX_RECORD_JSON:
        raise ValueError("样本记录过长，请缩短锚点后重试")
    schema = load_schema()
    schema["sites"][host] = record
    save_schema(schema)
    return record


def _select_text(soup: BeautifulSoup, selectors: dict, field: str) -> str:
    sel = selectors.get(field + "Selector")
    if not sel:
        return ""
    try:
        node = soup.select_one(sel)
    except Exception:
        return ""
    return _txt(node) if node else ""


# ---- 通用启发式兜底：站点未学习样本时，按常见 meta / 标签 / class 信号定位字段 ----

_TITLE_NOISE = re.compile(r"(首页|排行榜|分类|登录|注册|最新|热门|全部|漫画|小说|影视|视频)")
_COVER_SKIP = re.compile(r"(logo|blank|default|placeholder|avatar|icon|sprite|loading|noimage|nopic|nophoto|banner|ad-)", re.I)
_CHAPTER_HREF = re.compile(
    r"(/read/|/book/|/chapter/|/novel/|/vod/|/play/|/video/|/episode/|/movie/|/film/|"
    r"/v/ac\d+|/d/[^/]+?\.html|index\.php/vod/|/p/[^/?#]+\.html|/user/page_direct)", re.I)
_CHAPTER_TEXT = re.compile(r"第\s*\d+\s*[章话集回卷节部]|^\s*\d{1,4}\s*[-、.．:：]|^\s*第?\s*[0-9０-９]+\s*[话集]")


def _meta(soup: BeautifulSoup, *names: str) -> str:
    for tag in soup.find_all("meta"):
        key = (tag.get("property") or tag.get("name") or tag.get("itemprop") or "").lower()
        if key in [n.lower() for n in names]:
            val = tag.get("content") or tag.get("value") or ""
            if val.strip():
                return _html.unescape(val.strip())
    return ""


def _generic_title(soup: BeautifulSoup) -> str:
    for h in soup.find_all(["h1", "h2"]):
        t = _txt(h)
        if t and not _TITLE_NOISE.fullmatch(t):
            return t
    og = _meta(soup, "og:title", "twitter:title", "title")
    if og:
        return og
    if soup.title and _txt(soup.title):
        return _txt(soup.title)
    for sel in ("[class*=title]:not([class*=subtitle])", "[itemprop=name]", "[class*=Title]"):
        try:
            n = soup.select_one(sel)
        except Exception:
            n = None
        if n and _txt(n):
            return _txt(n)
    return ""


def _generic_author(soup: BeautifulSoup) -> str:
    au = _meta(soup, "author", "article:author", "twitter:creator", "name")
    if au:
        return au
    for a in soup.find_all(["a", "span", "div", "p"]):
        t = _txt(a)
        if re.match(r"^(作者|著|编|绘|主播)\s*[:：]\s*", t):
            return re.sub(r"^(作者|著|编|绘|主播)\s*[:：]\s*", "", t).strip()[:60]
    return ""


def _generic_desc(soup: BeautifulSoup) -> str:
    og = _meta(soup, "og:description", "description", "twitter:description", "summary")
    if og:
        return og[:1200]
    for sel in ("[class*=intro]", "[class*=desc]", "[class*=summary]", "[class*=brief]",
                "[class*=content]", "article p", ".content p"):
        try:
            nodes = soup.select(sel)
        except Exception:
            nodes = []
        for n in nodes[:3]:
            t = _txt(n)
            if len(t) >= 20:
                return t[:1200]
    return ""


def _generic_cover(soup: BeautifulSoup, url: str) -> str:
    for prop in ("og:image", "twitter:image", "og:image:url", "meta:image"):
        u = _meta(soup, prop)
        if u:
            return _abs(url, u)
    best = ""
    for img in soup.find_all("img"):
        src = img.get("data-src") or img.get("data-original") or img.get("src") or ""
        if not src or src.startswith("data:"):
            continue
        if _COVER_SKIP.search(src):
            continue
        cls = " ".join(img.get("class") or [])
        parent = img.find_parent(["div", "li", "article", "a", "figure", "p"])
        pcls = " ".join(parent.get("class") or []) if parent else ""
        if re.search(r"(cover|poster|thumb|pic|img|book|avatar|card)", cls + " " + pcls, re.I):
            return _abs(url, src)
        best = best or src
    return _abs(url, best) if best else ""


def _generic_chapters(soup: BeautifulSoup, url: str) -> list[dict]:
    out, seen = [], set()
    for a in soup.find_all("a", href=True):
        href = a.get("href") or ""
        if not href or href.startswith("javascript:"):
            continue
        text = _txt(a)
        if not text or len(text) > 120:
            continue
        if not (_CHAPTER_HREF.search(href) or _CHAPTER_TEXT.search(text)):
            continue
        full = _abs(url, href)
        if not full or full in seen:
            continue
        seen.add(full)
        out.append({"title": text[:180], "url": full})
    return out


def _generic_extract(soup: BeautifulSoup, url: str, kind: str) -> dict:
    return {
        "title": _generic_title(soup),
        "author": _generic_author(soup),
        "description": _generic_desc(soup),
        "cover": _generic_cover(soup, url),
        "chapters": _generic_chapters(soup, url),
    }


def extract(html_text: str, url: str, kind: str = "") -> dict:
    schema = get_schema(url)
    selectors = (schema or {}).get("selectors") or {}
    soup = BeautifulSoup(html_text, "lxml")
    generic = _generic_extract(soup, url, kind)

    result = {
        "kind": (schema or {}).get("kind") or kind or "",
        "title": _select_text(soup, selectors, "title"),
        "author": _select_text(soup, selectors, "author"),
        "description": _select_text(soup, selectors, "description"),
        "content": _select_text(soup, selectors, "content"),
        "cover": _select_text(soup, selectors, "cover"),
        "chapters": [],
    }
    chapter_sel = selectors.get("chapterLinkSelector")
    container_sel = selectors.get("chapterContainerSelector")
    if chapter_sel or container_sel:
        nodes = []
        if chapter_sel:
            try:
                nodes = soup.select(chapter_sel)
            except Exception:
                nodes = []
        elif container_sel:
            try:
                nodes = soup.select(container_sel + " a")
            except Exception:
                nodes = []
        seen = set()
        for a in nodes:
            if not isinstance(a, Tag):
                continue
            href = a.get("href") or ""
            if not href or href.startswith("javascript:"):
                continue
            href = _abs(url, href)
            if href in seen:
                continue
            seen.add(href)
            result["chapters"].append({"title": _txt(a)[:180], "url": href})

    # 样本选择器未命中的字段，回落到通用启发式兜底；章节同理。
    for field in ("title", "author", "description", "cover"):
        if not result.get(field):
            result[field] = generic.get(field) or ""
    if not result["chapters"]:
        result["chapters"] = generic["chapters"]
    return result


def delete_schema(url: str) -> bool:
    host = host_of(url)
    if not host:
        return False
    schema = load_schema()
    existed = host in schema.get("sites", {})
    schema.get("sites", {}).pop(host, None)
    save_schema(schema)
    return existed
