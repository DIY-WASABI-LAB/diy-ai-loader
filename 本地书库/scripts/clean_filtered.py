#!/usr/bin/env python3
"""Delete only genuinely empty/short novels and character cards hidden by default.

Safe rules:
- Novels: only delete when the index word count is under 1000 AND the actual
  chapter text (read from local JSON) is under 1000 characters. Books with more
  than 10 chapters are treated as real content and preserved, because some index
  records have words=0 despite having a full novel.
- Apps: delete index entries with hasRaw=false (the default "只看有正文" filter),
  but preserve custom cards and cards with user overrides.

Default is a dry run. Pass --apply to actually delete files and rewrite indexes.
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
APPS = ROOT / "apps"
BOOKS = ROOT / "books"
COVERS_APPS = ROOT / "covers" / "apps"
COVERS_BOOKS = ROOT / "covers" / "books"
ASSETS_APPS = ROOT / "assets" / "apps"
CHAPTER_IMAGES = ROOT / "images" / "chapters"
MIN_WORDS = 1000
MAX_CHAPTERS_TO_READ = 10
IMAGE_RE = re.compile(r"!\[[^\]]*\]\(\s*(https?://[^)\s]+)\s*\)")

# N8：路径拼接前的 id 白名单字符校验；非法值返回 None，调用方跳过，不拼删除/清理路径。
_SAFE_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")


def safe_id(value):
    v = str(value or "").strip()
    if not v or v in (".", "..") or "/" in v or "\\" in v or ".." in v:
        return None
    if not _SAFE_ID_RE.match(v):
        return None
    return v


def read_json(path, default):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except Exception:
        return default


def atomic_json(path, obj):
    path = Path(path)
    tmp = path.with_name(path.name + ".cleanup-tmp")
    tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    os.replace(tmp, path)


def shard_of(item):
    return str(item.get("shard") or hashlib.sha1(str(item.get("id")).encode("utf-8")).hexdigest()[:2])


def word_count(book):
    try:
        return int(float(str(book.get("words") or 0).replace(",", "").strip()))
    except Exception:
        return 0


def payload_of(obj):
    return obj.get("data") if isinstance(obj, dict) and isinstance(obj.get("data"), dict) else obj


def book_actual_chars(book, force=False):
    """Return (chars, urls, chapter_count) for small books, or None if not inspected."""
    bid = safe_id(book.get("id"))
    if bid is None:
        return 0, set(), 0
    shard = shard_of(book)
    detail = BOOKS / shard / (bid + ".json")
    if not detail.is_file():
        return 0, set(), 0
    raw = read_json(detail, {})
    payload = payload_of(raw)
    chapters = payload.get("chapters") if isinstance(payload, dict) else []
    chapters = chapters if isinstance(chapters, list) else []
    if len(chapters) > MAX_CHAPTERS_TO_READ and not force:
        return None
    total = 0
    urls = set()
    cdir = BOOKS / shard / bid / "chapters"
    for ch in chapters:
        if not isinstance(ch, dict) or not ch.get("id"):
            continue
        cid = safe_id(ch.get("id"))
        if cid is None:
            continue
        cp = cdir / (cid + ".json")
        try:
            c = read_json(cp, {})
            cp_payload = payload_of(c)
            content = ""
            if isinstance(cp_payload, dict):
                content = str((cp_payload.get("chapter") or {}).get("content") or "")
            total += len(content)
            urls.update(IMAGE_RE.findall(content))
        except Exception:
            pass
    return total, urls, len(chapters)


def path_size(path):
    if path.is_file():
        try:
            return path.stat().st_size
        except OSError:
            return 0
    if not path.is_dir():
        return 0
    total = 0
    for base, dirs, names in os.walk(path):
        for name in names:
            try:
                p = Path(base) / name
                if p.is_file():
                    total += p.stat().st_size
            except OSError:
                pass
    return total


def cover_paths(kind, shard, item_id):
    base = COVERS_APPS if kind == "app" else COVERS_BOOKS
    return [base / shard / (item_id + "." + ext) for ext in ("gif", "webp", "png", "jpg", "jpeg", "avif")]


def remove_path(path, errors):
    try:
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists():
            path.unlink()
    except Exception as exc:
        errors.append({"path": str(path), "error": "%s: %s" % (type(exc).__name__, exc)})


def image_cache_paths(urls):
    out = []
    for url in urls:
        digest = hashlib.sha256(url.encode("utf-8")).hexdigest()
        folder = CHAPTER_IMAGES / digest[:2]
        if folder.is_dir():
            out.extend(folder.glob(digest + ".*"))
    return out


def find_deletions():
    apps = read_json(DATA / "apps-index.json", [])
    books = read_json(DATA / "books-index.json", [])
    apps = apps if isinstance(apps, list) else []
    books = books if isinstance(books, list) else []
    overrides = read_json(DATA / "overrides.json", {})
    override_apps = set((overrides.get("apps") or {}).keys()) if isinstance(overrides, dict) else set()
    override_books = set((overrides.get("books") or {}).keys()) if isinstance(overrides, dict) else set()

    app_del = []
    for a in apps:
        if not isinstance(a, dict) or not a.get("id"):
            continue
        if safe_id(a.get("id")) is None:
            continue
        if a.get("hasRaw") is not False:
            continue
        if a.get("custom") or str(a["id"]) in override_apps:
            continue
        app_del.append(a)

    book_del = []
    for b in books:
        if not isinstance(b, dict) or not b.get("id"):
            continue
        if safe_id(b.get("id")) is None:
            continue
        if str(b["id"]) in override_books:
            continue
        words = word_count(b)
        if words >= MIN_WORDS:
            continue
        # Index counts are often 0 when the source omitted the field. For positive
        # but small counts, inspect even long chapter lists (there are only a few).
        actual = book_actual_chars(b, force=0 < words < MIN_WORDS)
        if actual is None:
            continue
        chars, urls, chapters = actual
        if chars >= MIN_WORDS:
            continue
        book_del.append({"book": b, "chars": chars, "chapters": chapters, "urls": urls})
    return apps, books, app_del, book_del


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--apply", action="store_true", help="actually delete files and rewrite indexes")
    args = parser.parse_args()
    started = time.time()
    apps, books, app_del, book_del = find_deletions()

    app_paths = []
    for a in app_del:
        aid = safe_id(a["id"])
        if aid is None:
            continue
        shard = shard_of(a)
        paths = [APPS / shard / (aid + ".json"), ASSETS_APPS / shard / aid]
        paths.extend(cover_paths("app", shard, aid))
        app_paths.append((a, paths))

    book_paths = []
    for rec in book_del:
        b = rec["book"]
        bid = safe_id(b["id"])
        if bid is None:
            continue
        shard = shard_of(b)
        paths = [BOOKS / shard / (bid + ".json"), BOOKS / shard / bid]
        paths.extend(cover_paths("book", shard, bid))
        book_paths.append((rec, paths))

    app_bytes = sum(path_size(p) for _, paths in app_paths for p in paths)
    book_bytes = sum(path_size(p) for _, paths in book_paths for p in paths)
    print(json.dumps({
        "mode": "apply" if args.apply else "dry-run",
        "apps": len(app_del),
        "appFilesEstimatedBytes": app_bytes,
        "books": len(book_del),
        "bookFilesEstimatedBytes": book_bytes,
        "bookExamples": [{"id": r["book"].get("id"), "title": r["book"].get("title"),
                           "words": r["book"].get("words"), "chars": r["chars"], "chapters": r["chapters"]}
                          for r in book_del[:10]],
        "elapsedSec": round(time.time() - started, 1),
    }, ensure_ascii=False, indent=2))

    if not args.apply:
        return

    stamp = time.strftime("%Y%m%d-%H%M%S")
    manifest_dir = DATA / "cleanup-manifests"
    manifest_dir.mkdir(parents=True, exist_ok=True)
    manifest = {
        "createdAt": int(time.time()),
        "rule": "books: actual local chapter text < %d chars; apps: hasRaw=false; custom/overrides preserved" % MIN_WORDS,
        "apps": [{"id": str(a["id"]), "name": a.get("name")} for a in app_del],
        "books": [{"id": str(r["book"]["id"]), "title": r["book"].get("title"),
                   "words": r["book"].get("words"), "actualChars": r["chars"],
                   "chapters": r["chapters"]} for r in book_del],
    }
    atomic_json(manifest_dir / ("cleanup-filtered-%s.json" % stamp), manifest)

    errors = []
    for _, paths in app_paths:
        for p in paths:
            if p.exists():
                remove_path(p, errors)
    for _, paths in book_paths:
        for p in paths:
            if p.exists():
                remove_path(p, errors)

    # B-20：回收被删小说对应的章节图缓存（本地 images/chapters 按 url 摘要落盘的副本）。
    for rec in book_del:
        for p in image_cache_paths(rec.get("urls") or []):
            remove_path(p, errors)

    removed_apps = {str(a["id"]) for a in app_del}
    removed_books = {str(r["book"]["id"]) for r in book_del}

    atomic_json(DATA / "apps-index.json", [a for a in apps if str(a.get("id")) not in removed_apps])
    remaining_books = []
    for b in books:
        if str(b.get("id")) in removed_books:
            continue
        # A positive but suspiciously small index count that survived because its
        # local text is complete is treated as "unknown" so the UI shows it.
        if 0 < word_count(b) < MIN_WORDS:
            b = dict(b)
            b["words"] = 0
        remaining_books.append(b)
    atomic_json(DATA / "books-index.json", remaining_books)

    # Remove no-raw bookkeeping; deleted ids can no longer be reported.
    no_raw_path = DATA / "apps-no-raw.json"
    if no_raw_path.exists():
        atomic_json(no_raw_path, {"count": 0, "ids": [], "updatedAt": int(time.time())})

    # Clean section membership and author app lists so counts don't point at deleted cards.
    section_path = DATA / "section-groups.json"
    section_obj = read_json(section_path, None)
    if isinstance(section_obj, dict):
        groups = section_obj.get("groups")
        if isinstance(groups, list):
            for g in groups:
                if isinstance(g, dict) and isinstance(g.get("appIds"), list):
                    g["appIds"] = [x for x in g["appIds"] if str(x) not in removed_apps]
                    g["count"] = len(g["appIds"])
        atomic_json(section_path, section_obj)

    authors_path = DATA / "authors-index.json"
    authors_obj = read_json(authors_path, None)
    if isinstance(authors_obj, dict) and isinstance(authors_obj.get("authors"), list):
        for author in authors_obj["authors"]:
            if not isinstance(author, dict):
                continue
            if isinstance(author.get("apps"), list):
                author["apps"] = [x for x in author["apps"] if str(x) not in removed_apps]
                author["appCount"] = len(author["apps"])
        atomic_json(authors_path, authors_obj)

    read_path = DATA / "read-books.json"
    read_obj = read_json(read_path, None)
    if isinstance(read_obj, dict) and isinstance(read_obj.get("items"), list):
        read_obj["items"] = [x for x in read_obj["items"] if str(x.get("id")) not in removed_books]
        atomic_json(read_path, read_obj)
    elif isinstance(read_obj, list):
        atomic_json(read_path, [x for x in read_obj if str(x.get("id")) not in removed_books])

    # B-07：同步清理聊天会话里对已删卡片/小说的悬挂引用（顶层 appId 与嵌套 card.appId）。
    sessions_path = DATA / "chat-sessions.json"
    sessions = read_json(sessions_path, None)
    dead_ids = removed_apps | removed_books

    def _collect_refs(obj, refs):
        if not isinstance(obj, dict):
            return
        # R2-B-19：覆盖顶层与嵌套卡片的 appId/bookId（含 card.bookId 这一遗漏面）。
        for k in ("appId", "bookId"):
            v = obj.get(k)
            if v:
                refs.add(str(v))
        card = obj.get("card")
        if isinstance(card, dict):
            for k in ("appId", "bookId"):
                v = card.get(k)
                if v:
                    refs.add(str(v))

    def _session_dead(rec):
        if not isinstance(rec, dict):
            return False
        refs = set()
        _collect_refs(rec, refs)
        # 消息内嵌套卡片/消息级引用一并复查。
        for m in rec.get("messages") or []:
            if isinstance(m, dict):
                _collect_refs(m, refs)
        refs.discard("")
        return bool(refs & dead_ids)

    if isinstance(sessions, list):
        atomic_json(sessions_path, [x for x in sessions if not _session_dead(x)])
    elif isinstance(sessions, dict) and isinstance(sessions.get("sessions"), list):
        sessions["sessions"] = [x for x in sessions["sessions"] if not _session_dead(x)]
        atomic_json(sessions_path, sessions)

    print(json.dumps({
        "applied": True,
        "removedApps": len(removed_apps),
        "removedBooks": len(removed_books),
        "remainingApps": len(apps) - len(removed_apps),
        "remainingBooks": len(books) - len(removed_books),
        "errors": errors[:20],
        "errorCount": len(errors),
        "manifest": str(manifest_dir / ("cleanup-filtered-%s.json" % stamp)),
        "elapsedSec": round(time.time() - started, 1),
    }, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
