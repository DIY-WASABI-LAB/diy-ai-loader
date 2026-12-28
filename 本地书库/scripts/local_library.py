"""本地书库：本地视频、电子书、角色卡的批量导入与启动重扫。

模块只做本地文件归档、索引和详情落盘；Web 抓取仍走原有爬虫链路。
"""

from __future__ import annotations

from contextlib import nullcontext
import hashlib
import html
import json
import os
import re
import shutil
import subprocess
import time
import sys
import zipfile
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

try:
    import fitz  # PyMuPDF
except Exception:  # pragma: no cover - 可选解析器
    fitz = None


def _no_window_kwargs() -> Dict[str, Any]:
    """Windows：子进程不弹出控制台黑框（CREATE_NO_WINDOW + STARTF_USESHOWWINDOW/SW_HIDE）。"""
    if os.name != "nt":
        return {}
    kw: Dict[str, Any] = {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0)}
    si = subprocess.STARTUPINFO()
    si.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    si.wShowWindow = 0  # SW_HIDE
    kw["startupinfo"] = si
    return kw


sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402

try:
    import card_formats
except Exception:  # pragma: no cover - 归一化模块缺失时回落旧链路
    card_formats = None

try:
    import image_card_codec as codec
except Exception:  # pragma: no cover - 编解码模块缺失时回落纯文本/JSON 链路
    codec = None

try:
    from writelock import index_write_lock
except Exception:  # pragma: no cover - 锁模块缺失时回落无锁路径
    index_write_lock = None
ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
FILES_DIR = ROOT / "local-files"
ARCHIVE_DIR = FILES_DIR / "archive"
DEFAULT_IMPORT_DIR = FILES_DIR / "imported"
CONFIG = DATA / "local-folders.json"

try:  # 默认库既是落地目录也是归档来源，缺了就建出来，避免路径判定失效
    DEFAULT_IMPORT_DIR.mkdir(parents=True, exist_ok=True)
except OSError:
    pass

CARD_EXTS = {".json", ".png", ".webp", ".jpg", ".jpeg", ".html", ".htm"}
BOOK_EXTS = {".txt", ".epub", ".pdf", ".mobi", ".azw3"}
VIDEO_EXTS = {".mp4", ".mkv", ".webm", ".avi", ".mov", ".m4v", ".ts", ".flv", ".wmv"}
VIDEO_COVER_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".bmp", ".gif"}
# 同目录同名外挂字幕：movie.zh.srt / movie.en.vtt / movie.srt 等。
SUBTITLE_EXTS = {".vtt", ".srt", ".ass", ".ssa"}
ALL_EXTS = CARD_EXTS | BOOK_EXTS | VIDEO_EXTS

KIND_LABELS = {"cards": "角色卡", "books": "电子书", "movies": "影视", "shorts": "短视频"}
INDEX_FILES = {
    "cards": DATA / "local-cards.json",
    "books": DATA / "local-books.json",
    "movies": DATA / "local-movies.json",
    "shorts": DATA / "local-shorts.json",
}
DETAIL_DIRS = {"cards": ROOT / "apps", "books": ROOT / "books", "movies": ROOT / "movies", "shorts": ROOT / "shorts"}
COVER_DIRS = {"cards": ROOT / "covers" / "apps"}

TEXT_DECODE_ORDER = ("utf-8", "utf-8-sig", "gb18030", "gbk", "big5", "latin-1")
CHAPTER_RE = re.compile(r"^\s*第\s*[0-9一二三四五六七八九十百千零〇]+\s*章[^\n]*", re.M)


def _now() -> int:
    return int(time.time())


def _read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def _write_json(path: Path, obj: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    # 原子写：同目录临时文件 + flush/fsync + os.replace，避免写到一半损坏原 JSON。
    with tmp.open("w", encoding="utf-8", newline="") as fh:
        fh.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")))
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def _sha1(text: str) -> str:
    return hashlib.sha1(text.encode("utf-8", errors="ignore")).hexdigest()


def _safe_rel(path: Path) -> str:
    return path.relative_to(ROOT).as_posix()


def _resolve_folder(raw: str) -> Optional[Path]:
    raw = str(raw or "").strip().strip('"')
    if not raw or raw.startswith(("http://", "https://", "data:")):
        return None
    p = Path(raw)
    if not p.is_absolute():
        p = ROOT / p
    try:
        p = p.resolve()
    except OSError:
        return None
    if not p.exists() or not p.is_dir():
        return None
    return p


def load_config() -> Dict[str, List[str]]:
    obj = _read_json(CONFIG, {"folders": []})
    if not isinstance(obj, dict):
        obj = {"folders": []}
    folders = obj.get("folders")
    if not isinstance(folders, list):
        folders = []
    folders = [str(x) for x in folders if str(x).strip()]
    if not folders:
        folders = [str(DEFAULT_IMPORT_DIR)]
    return {"folders": folders}


def save_config(folders: Iterable[str]) -> Dict[str, List[str]]:
    clean: List[str] = []
    for raw in folders:
        p = _resolve_folder(raw)
        if p and str(p) not in clean:
            clean.append(str(p))
    if not clean:
        clean = [str(DEFAULT_IMPORT_DIR)]
    _write_json(CONFIG, {"folders": clean, "updatedAt": _now()})
    return {"folders": clean}


def _is_default_folder(raw: str) -> bool:
    """按路径字符串判断是不是默认书库；目录不存在时也要认得出。"""
    s = str(raw or "").strip().strip('"')
    if not s:
        return False
    q = Path(s)
    if not q.is_absolute():
        q = ROOT / q
    try:
        return os.path.normcase(os.path.normpath(str(q))) == os.path.normcase(os.path.normpath(str(DEFAULT_IMPORT_DIR)))
    except (OSError, ValueError):
        return False


def add_folder(raw: str) -> Dict[str, List[str]]:
    p = _resolve_folder(raw)
    if not p:
        raise ValueError("文件夹不存在或不是本地目录")
    cfg = load_config()
    folders = cfg["folders"]
    if str(p) not in folders:
        folders.append(str(p))
    return save_config(folders)


def remove_folder(raw: str) -> Dict[str, List[str]]:
    p = _resolve_folder(raw)
    # 默认书库是本地书架的落地目录，装进来的文件都归档在这里，不允许移除。
    if _is_default_folder(raw) or (p is not None and os.path.normcase(str(p)) == os.path.normcase(str(DEFAULT_IMPORT_DIR))):
        raise ValueError("默认书库不能移除")
    cfg = load_config()
    folders = [x for x in cfg["folders"] if p is None or Path(x).resolve() != p]
    if not folders:
        folders = [str(DEFAULT_IMPORT_DIR)]
    return save_config(folders)


def pick_folder_dialog() -> Dict[str, str]:
    """弹出本机文件夹选择框；取消时返回空路径。"""
    ps_command = r'''
Add-Type -AssemblyName System.Windows.Forms
$dialog = New-Object System.Windows.Forms.FolderBrowserDialog
$dialog.Description = "选择本地导入文件夹"
if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $dialog.SelectedPath }
'''
    try:
        completed = subprocess.run(
            ["powershell.exe", "-NoProfile", "-STA", "-Command", ps_command],
            capture_output=True,
            text=True,
            timeout=300,
            check=False,
            **_no_window_kwargs(),
        )
        folder = str(completed.stdout or "").strip()
        return {"folder": folder}
    except Exception as exc:
        return {"folder": "", "error": f"文件夹选择框启动失败：{exc}"}


def _iter_files(folders: Iterable[str]) -> Iterable[Path]:
    seen = set()
    for raw in folders:
        p = _resolve_folder(raw)
        if not p:
            continue
        try:
            for f in p.rglob("*"):
                if not f.is_file() or f in seen:
                    continue
                if f.suffix.lower() not in ALL_EXTS:
                    continue
                # 避免把已归档目录重新扫进索引。
                try:
                    if ARCHIVE_DIR in f.parents:
                        continue
                except OSError:
                    pass
                seen.add(f)
                yield f
        except OSError:
            continue


def _read_text(path: Path) -> str:
    data = path.read_bytes()
    for enc in TEXT_DECODE_ORDER:
        try:
            return data.decode(enc)
        except Exception:
            continue
    return data.decode("utf-8", errors="ignore")


def _strip_html(text: str) -> str:
    text = re.sub(r"<script[\s\S]*?</script>", " ", text, flags=re.I)
    text = re.sub(r"<style[\s\S]*?</style>", " ", text, flags=re.I)
    text = re.sub(r"<[^>]+>", "\n", text)
    return html.unescape(text)


def _meta_text(obj: Any, *keys: str) -> str:
    for key in keys:
        if isinstance(obj, dict) and obj.get(key) not in (None, "", []):
            return str(obj[key])
    return ""


def _split_chapters(text: str) -> List[Dict[str, Any]]:
    if not text.strip():
        return []
    matches = list(CHAPTER_RE.finditer(text))
    if len(matches) < 2:
        return [{"id": "ch-local-0001", "title": "正文", "content": text.strip(), "index": 1}]
    chapters: List[Dict[str, Any]] = []
    for i, m in enumerate(matches):
        start = m.start()
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        title = m.group(0).strip()
        content = text[start:end].strip()
        chapters.append({
            "id": f"ch-local-{i + 1:04d}",
            "title": title,
            "content": content,
            "index": i + 1,
        })
    return chapters


def _parse_epub(path: Path) -> Tuple[Dict[str, str], List[Dict[str, Any]]]:
    meta: Dict[str, str] = {"title": path.stem, "author": ""}
    texts: List[str] = []
    try:
        with zipfile.ZipFile(path) as zf:
            names = [n for n in zf.namelist() if n.lower().endswith((".xhtml", ".html", ".htm"))]
            for name in names[:200]:
                raw = zf.read(name)
                texts.append(_strip_html(raw.decode("utf-8", errors="ignore")))
            opf_names = [n for n in zf.namelist() if n.lower().endswith(".opf")]
            if opf_names:
                opf = zf.read(opf_names[0]).decode("utf-8", errors="ignore")
                mt = re.search(r"<dc:title[^>]*>(.*?)</dc:title>", opf, re.I | re.S)
                ma = re.search(r"<dc:creator[^>]*>(.*?)</dc:creator>", opf, re.I | re.S)
                if mt:
                    meta["title"] = html.unescape(re.sub(r"<[^>]+>", "", mt.group(1))).strip() or path.stem
                if ma:
                    meta["author"] = html.unescape(re.sub(r"<[^>]+>", "", ma.group(1))).strip()
    except Exception:
        pass
    return meta, _split_chapters("\n".join(texts)[:300000])


def _parse_pdf(path: Path) -> Tuple[Dict[str, str], List[Dict[str, Any]]]:
    meta = {"title": path.stem, "author": ""}
    text = ""
    if fitz is not None:
        try:
            doc = fitz.open(path)
            meta["title"] = str(doc.metadata.get("title") or "").strip() or path.stem
            meta["author"] = str(doc.metadata.get("author") or "").strip()
            for page in doc[:80]:
                text += page.get_text("text")
            doc.close()
        except Exception:
            text = ""
    return meta, _split_chapters(text[:300000])


def _parse_book_file(path: Path) -> Tuple[Dict[str, str], List[Dict[str, Any]]]:
    ext = path.suffix.lower()
    if ext == ".epub":
        return _parse_epub(path)
    if ext == ".pdf":
        return _parse_pdf(path)
    if ext == ".txt":
        text = _read_text(path)
        return {"title": path.stem, "author": ""}, _split_chapters(text[:300000])
    return {"title": path.stem, "author": ""}, [{
        "id": "ch-local-0001",
        "title": "正文（格式暂未展开）",
        "content": f"本地电子书：{path.name}。当前服务可归档该文件，暂不直接解析 {ext} 正文。",
        "index": 1,
    }]


def _png_chara(path: Path) -> Dict[str, Any]:
    """旧链路回落：委托主解析器取原始内嵌对象。

    口径与 card_formats 主解析对齐（chara/ccv3/diyai、tEXt/iTXt、压缩解压），
    不再保留一份只认 tEXt chara 的分叉实现；解析失败返回空 dict，不删原文件。
    """
    if card_formats is None:
        return {}
    try:
        return card_formats.extract_embedded_object(path.read_bytes(), filename=path.name)
    except Exception:
        return {}


def _normalize_card(obj: Dict[str, Any]) -> Dict[str, Any]:
    data = obj.get("data") if isinstance(obj.get("data"), dict) else {}
    apps = obj.get("apps") or data.get("apps") or obj.get("app") or data.get("app") or obj
    model = obj.get("model_config") or data.get("model_config") or obj.get("model_config") or {}
    if not isinstance(apps, dict):
        apps = {}
    if not isinstance(model, dict):
        model = {}

    name = _meta_text(apps, "name", "title") or _meta_text(obj, "name", "title")
    author = _meta_text(apps, "author") or _meta_text(model, "author") or _meta_text(obj, "author")
    summary = _meta_text(apps, "summary") or _meta_text(apps, "description")
    description = _meta_text(apps, "descriptionRaw", "description_raw", "description") or _meta_text(obj, "description")
    opening = _meta_text(model, "opening_statement", "opening") or _meta_text(obj, "first_mes")
    if card_formats is not None:
        alternate_greetings = card_formats.find_alternate_greetings(model, apps, data, obj, primary=opening)
    else:
        alternate_greetings = []
    pre_prompt = _meta_text(model, "pre_prompt", "system") or _meta_text(obj, "personality") or _meta_text(obj, "system")
    world_book = _meta_text(model, "world_book") or _meta_text(obj, "character_book") or _meta_text(obj, "scenario")
    tags = apps.get("tags") or obj.get("tags") or []
    if isinstance(tags, str):
        tags = [x.strip() for x in re.split(r"[,，、;；\s]+", tags) if x.strip()]
    if not isinstance(tags, list):
        tags = []

    return {
        "apps": {
            "id": "",
            "name": name or "未命名角色卡",
            "author": author,
            "summary": summary,
            "description": description,
            "descriptionRaw": description,
            "tags": tags,
            "type": 1,
        },
        "model_config": {
            "pre_prompt": pre_prompt,
            "opening_statement": opening,
            "world_book": world_book,
            "alternate_greetings": alternate_greetings,
        },
        "tags": tags,
        "author": {"name": author},
    }


def _archive_copy(src: Path, kind: str, card_id: str) -> Path:
    shard = card_id[:2]
    dest_dir = ARCHIVE_DIR / kind / shard
    dest_dir.mkdir(parents=True, exist_ok=True)
    dest = dest_dir / f"{card_id}{src.suffix.lower()}"
    if src.resolve() != dest.resolve():
        shutil.copy2(src, dest)
    return dest


def _archive_video_cover(src: Path, kind: str, item_id: str) -> str:
    """归档视频同目录同名封面图；返回本地相对路径，无封面时返回空串。"""
    shard = _sha1(item_id)[:2]
    for ext in VIDEO_COVER_EXTS:
        cand = src.with_name(src.stem + ext)
        if cand.is_file():
            cover_dir = ROOT / "covers" / kind / shard
            cover_dir.mkdir(parents=True, exist_ok=True)
            dest = cover_dir / f"{item_id}{ext}"
            shutil.copy2(cand, dest)
            return _safe_rel(dest)
    return ""


def _archive_video_subtitles(src: Path, kind: str, item_id: str) -> List[str]:
    """把视频同目录（以及同目录的 subs/subtitles 子目录）里的同名外挂字幕
    复制到本地归档。保留语言后缀，如 movie.zh.srt -> <item_id>.zh.srt。
    不写索引字段：播放时按归档目录中的同名文件即时发现。
    """
    copied: List[str] = []
    if not src.parent.is_dir():
        return copied
    base_stem = src.stem.lower()
    dest_dir = ARCHIVE_DIR / kind / item_id[:2]
    dirs = [src.parent]
    for name in ("subs", "subtitles"):
        extra = src.parent / name
        if extra.is_dir():
            dirs.append(extra)
    for folder in dirs:
        try:
            candidates = list(folder.iterdir())
        except OSError:
            continue
        for cand in candidates:
            if not cand.is_file() or cand.suffix.lower() not in SUBTITLE_EXTS:
                continue
            stem_lower = cand.stem.lower()
            if stem_lower == base_stem:
                suffix = ""
            elif stem_lower.startswith(base_stem + "."):
                suffix = cand.stem[len(src.stem):]
            else:
                continue
            dest_dir.mkdir(parents=True, exist_ok=True)
            dest = dest_dir / f"{item_id}{suffix}{cand.suffix.lower()}"
            try:
                if cand.resolve() != dest.resolve():
                    shutil.copy2(cand, dest)
                copied.append(_safe_rel(dest))
            except OSError:
                continue
    return copied


def _write_detail(kind: str, card_id: str, payload: Dict[str, Any]) -> None:
    detail_dir = DETAIL_DIRS[kind] / card_id[:2]
    detail_dir.mkdir(parents=True, exist_ok=True)
    _write_json(detail_dir / f"{card_id}.json", payload)


def _cover_for_image(card_id: str, src: Path) -> str:
    """封面按真实解码格式落盘；不把 WebP/JPEG 字节命名为 .png。

    先经 codec 核验可解码并判定格式；核验失败回落 PNG 原样复制，保证不丢封面。
    """
    cover_dir = COVER_DIRS["cards"] / card_id[:2]
    cover_dir.mkdir(parents=True, exist_ok=True)
    if codec is not None:
        try:
            data, ext = codec.prepare_cover(src.read_bytes())
            dest = cover_dir / f"{card_id}.{ext}"
            dest.write_bytes(data)
            return _safe_rel(dest)
        except Exception:
            pass
    dest = cover_dir / f"{card_id}.png"
    shutil.copy2(src, dest)
    return _safe_rel(dest)


def _legacy_card_from_normalized(n: Dict[str, Any]) -> Dict[str, Any]:
    """归一化模型 → 旧 schema（apps / model_config）兼容视图；详情落盘仍用旧结构。"""
    ch = n.get("character", {})
    starter = n.get("interactiveStarter") or {}
    desc_html = starter.get("html") if starter.get("mode") == "html" else ""
    alternate_greetings = ch.get("alternateGreetings") if isinstance(ch.get("alternateGreetings"), list) else []
    return {
        "apps": {
            "id": "",
            "name": n.get("name") or "未命名角色卡",
            "author": "本地",
            "summary": n.get("summary") or "",
            "description": n.get("summary") or "",
            "descriptionRaw": desc_html,
            "tags": n.get("tags") or [],
            "cover": n.get("cover") or "",
            "type": 1,
        },
        "model_config": {
            "pre_prompt": ch.get("prompt") or "",
            "opening_statement": ch.get("opening") or "",
            "world_book": ch.get("worldbook") or "",
            "alternate_greetings": list(alternate_greetings),
        },
        "tags": n.get("tags") or [],
        "author": {"name": "本地"},
        "normalized": n,
    }


def _import_card_file(src: Path, existing: Dict[str, Any]) -> Dict[str, Any]:
    ext = src.suffix.lower()
    normalized: Optional[Dict[str, Any]] = None
    parse_warning = ""
    if card_formats is not None:
        try:
            normalized = card_formats.parse_card_file(src)
        except card_formats.CardFormatError as exc:
            parse_warning = str(exc)
        except Exception as exc:  # 解析异常不删原文件，回落旧链路
            parse_warning = f"卡片解析异常：{exc}"

    if normalized is None:
        # 旧链路回落：未知格式仍归档，记录可读错误，不删除原文件。
        if ext == ".json":
            raw = _read_json(src, {})
            card = _normalize_card(raw if isinstance(raw, dict) else {})
        else:
            card = _normalize_card(_png_chara(src) or {"name": src.stem})
        source_format = "legacy"
        caps = {"canRunLocally": False, "hasPrompt": False, "hasWorldbook": False,
                "hasInteractiveStarter": False, "needsPrompt": True,
                "warning": "格式未识别，需补提示词"}
    else:
        card = _legacy_card_from_normalized(normalized)
        source_format = normalized.get("sourceFormat") or "generic_json"
        caps = normalized.get("capabilities") or {}

    apps = card["apps"]
    model = card["model_config"]
    name = apps.get("name") or src.stem
    source_hash = _sha1(str(src.resolve()))
    card_id = existing.get("id") or f"local-card-{source_hash[:18]}"
    shard = card_id[:2]
    archive = _archive_copy(src, "cards", card_id)

    cover = ""
    if ext in (".png", ".webp", ".jpg", ".jpeg"):
        cover = _cover_for_image(card_id, src)
    elif apps.get("cover"):
        cover = apps["cover"]

    description_raw = apps.get("descriptionRaw") or ""
    opening = model.get("opening_statement") or ""
    world_book = model.get("world_book") or ""
    pre_prompt = model.get("pre_prompt") or ""

    detail_payload = {
        "code": 0,
        "msg": "ok",
        "data": {
            "apps": apps,
            "model_config": model,
            "tags": card["tags"],
            "author": card["author"],
        },
        "card": normalized,
    }
    _write_detail("cards", card_id, detail_payload)

    # 索引记录只留摘要、类型、大小、能力 flags、封面；完整正文 / rawJson / starter HTML
    # 不进列表响应，详情由 /api/app/<id>/detail 按 id 二次加载。
    record = {
        "id": card_id,
        "shard": shard,
        "name": name,
        "author": apps.get("author") or "本地",
        "summary": apps.get("summary") or "",
        "tags": card["tags"],
        "type": 1,
        "mode": "chat",
        "category": "本地角色卡",
        "cover": cover,
        "coverRemote": "",
        "source": "本地",
        "sourceType": "local-file",
        "sourceUrl": _safe_rel(archive),
        "localPath": _safe_rel(archive),
        "sourcePath": str(src),
        "hasDetail": True,
        "hasRaw": bool(description_raw or opening or pre_prompt or world_book),
        "richKind": "descriptionRaw" if description_raw else "",
        "localImport": True,
        "sourceFormat": source_format,
        "capabilities": caps,
        "preLength": len(pre_prompt),
        "worldBookLength": len(world_book),
        "openingLength": len(opening),
        "hasStarter": bool(caps.get("hasInteractiveStarter")),
        "needsPrompt": bool(caps.get("needsPrompt")),
        "warning": caps.get("warning") or parse_warning,
        "parseWarning": parse_warning,
        "created": existing.get("created") or _now(),
        "updated": _now(),
    }
    return record


def _upsert_card_index(record: Dict[str, Any]) -> None:
    """按 id 覆盖写卡片索引：同内容重复上传不产生重复记录。"""
    idx_path = INDEX_FILES["cards"]
    items = _read_json(idx_path, [])
    if not isinstance(items, list):
        items = []
    items = [x for x in items if isinstance(x, dict) and str(x.get("id")) != str(record.get("id"))]
    items.append(record)
    _write_json(idx_path, items)


def card_ids_snapshot() -> set:
    """254：当前本地角色卡索引（local-cards.json）里的 id 快照。

    手机端经 P2P 导入角色卡前先取快照：导入后返回的 id 已在快照里说明同内容卡已存在
    （import_card_bytes 按内容哈希路径生成固定 id 覆盖写，不产生重复记录）。
    """
    try:
        items = _read_json(INDEX_FILES["cards"], [])
    except Exception:  # noqa: BLE001 - 快照失败不影响导入本身
        return set()
    if not isinstance(items, list):
        return set()
    return {str(x.get("id")) for x in items if isinstance(x, dict) and x.get("id")}


def import_card_bytes(data: bytes, filename: str = "") -> Dict[str, Any]:
    """直传图片/JSON 角色卡字节入库。

    流程：内容哈希落地 ``local-files/imported`` -> 复用归档/分片/详情/封面/索引 ->
    索引 upsert。无元数据图片在直传场景抛 ``ValueError``（可读 400），不伪装成已解析角色卡；
    扫描场景仍走 ``_import_card_file``，解析失败回落旧链路且不崩。
    """
    if card_formats is None:
        raise ValueError("卡片解析模块不可用")
    if not data:
        raise ValueError("上传内容为空")
    # 预检：必须能解析出角色卡元数据（坏图 / 非角色图片在此被拒绝）。
    try:
        card_formats.parse_card_bytes(data, filename=filename)
    except card_formats.CardFormatError as exc:
        raise ValueError("图片中未解析到角色卡元数据：%s" % exc)
    except Exception as exc:  # noqa: BLE001 - 其它异常统一转可读 400
        raise ValueError("卡片解析失败：%s" % type(exc).__name__)

    ext = Path(filename).suffix.lower()
    if not ext and codec is not None:
        kind = codec.detect_kind(data)
        ext = {"png": ".png", "webp": ".webp", "jpeg": ".jpg"}.get(kind, "")
    digest = codec.content_sha256(data) if codec else _sha1(data)
    src = DEFAULT_IMPORT_DIR / f"{digest[:18]}{ext}"
    if not src.exists():
        src.write_bytes(data)

    record = _import_card_file(src, {})
    if index_write_lock is not None:
        with index_write_lock(DATA):
            _upsert_card_index(record)
    else:
        _upsert_card_index(record)
    return record


def _tag_list(v: Any) -> List[str]:
    if isinstance(v, list):
        return [str(x).strip() for x in v if str(x).strip()]
    if isinstance(v, str):
        return [x.strip() for x in re.split(r"[,，、;；\s]+", v) if x.strip()]
    return []


def _deep_copy_json(value: Any) -> Any:
    """JSON 往返深拷贝，避免落库对象与入参互相串改。"""
    return json.loads(json.dumps(value, ensure_ascii=False))


def _extract_mod_payload(payload: Dict[str, Any]) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    """从保存负载中提取 mod 对象。

    兼容两种形态：
    - 完整 schemaVersion:2：``{app,type,schemaVersion,mods:[mod]}``，取 ``mods[0]``；
    - 旧扁平表单：顶层直接给 name/prompt/worldbook/starter 等，mod 为空字典。

    返回 ``(mod_dict, 顶层额外字段 dict)``；mod 为深拷贝，调用方可安全叠加新 id。
    """
    mod: Dict[str, Any] = {}
    extra: Dict[str, Any] = {}
    mods = payload.get("mods")
    if isinstance(mods, list) and mods and isinstance(mods[0], dict):
        mod = _deep_copy_json(mods[0])
        for k, v in payload.items():
            if k != "mods":
                extra[k] = v
    elif isinstance(payload.get("mod"), dict):
        mod = _deep_copy_json(payload["mod"])
        for k, v in payload.items():
            if k != "mod":
                extra[k] = v
    else:
        extra = {k: v for k, v in payload.items() if k not in (
            "name", "author", "summary", "tags", "prompt", "worldbook", "opening", "starter")}
    return mod, extra


def create_card_from_payload(payload: Dict[str, Any]) -> Dict[str, Any]:
    """由可视化制作器落库一张本地角色卡。

    - 始终生成新记录（新 id / 新归档文件），不覆盖任何第三方卡原文件；
    - 复用分片归档、详情落盘、列表裁剪口径；完整正文 / starter HTML 不进索引；
    - 持久化口径（20261217 修）：接收完整标准 DIY-AI ``schemaVersion:2`` card/mods JSON，
      不再按逐字段白名单重建丢字段；mod 内 ``rp / dynamic / regex_replaces / worldbook``
      结构化条目与 ``interactiveStarter.config`` 原样进归档，详情归一化与 raw-json 可核验。
    - 世界书双形态：入参为结构化数组时保留数组（mods[0].worldbook），同时派生纯文本
      （character.worldbook）；入参为纯文本时两边都保留文本。
    """
    if not isinstance(payload, dict):
        raise ValueError("表单数据必须是对象")

    mod, extra = _extract_mod_payload(payload)

    def _pick(*keys: str) -> Any:
        for k in keys:
            v = payload.get(k)
            if v is not None and v != "":
                return v
            if k in mod and mod[k] is not None:
                return mod[k]
        return None

    name = str(_pick("name") or "").strip()
    if not name:
        raise ValueError("角色卡名称不能为空")
    author = str(_pick("author") or "本地制作").strip() or "本地制作"
    summary = str(_pick("summary") or "").strip()
    tags = _tag_list(_pick("tags") or [])
    prompt = str(_pick("prompt") or "")
    opening = str(_pick("opening") or "")

    # 世界书双形态：结构化数组原样保留；纯文本保留为字符串。
    wb_in = payload.get("worldbook")
    if wb_in is None:
        wb_in = mod.get("worldbook")
    if isinstance(wb_in, list):
        worldbook: Any = [dict(e) if isinstance(e, dict) else e for e in wb_in]
    else:
        worldbook = str(wb_in or "")

    rp_raw = mod.get("rp") if isinstance(mod.get("rp"), dict) else {}
    ch_raw = mod.get("character") if isinstance(mod.get("character"), dict) else {}
    alt_keys = ("alternate_greetings", "alternateGreetings", "greetings")
    if card_formats is not None:
        alternate_greetings = card_formats.find_alternate_greetings(ch_raw, rp_raw, mod, payload, primary=opening)
    else:
        alternate_greetings = []
    alt_mentioned = bool(alternate_greetings) or any(
        k in _src for _src in (ch_raw, rp_raw, mod, payload) for k in alt_keys)
    rp = dict(rp_raw)
    if alt_mentioned:
        rp["alternateGreetings"] = list(alternate_greetings)
    dynamic = mod.get("dynamic") if isinstance(mod.get("dynamic"), dict) else {"enabled": False, "stages": []}
    regex_replaces = mod.get("regex_replaces") if isinstance(mod.get("regex_replaces"), list) else []

    # 以 mod.interactiveStarter 为底、顶层 starter 镜像覆盖：外层未知键（编辑器模式/视图状态等）
    # 与 config 内未知键均保留；镜像只回填 enabled/title/html/url/mode/config。
    starter_base = mod.get("interactiveStarter") if isinstance(mod.get("interactiveStarter"), dict) else {}
    starter_mirror = payload.get("starter") if isinstance(payload.get("starter"), dict) else {}
    starter_raw = dict(starter_base)
    starter_raw.update(starter_mirror)
    starter_html = str(starter_raw.get("html") or "")
    starter_enabled = bool(starter_raw.get("enabled", bool(starter_html)))
    starter_obj: Optional[Dict[str, Any]] = None
    if starter_html:
        # 保留整个 starter 对象：外层未知键与 config 内未知键（customCss/customHtml/customJs/
        # sourceHtml/customHead/structureHtml 等）不被固定白名单裁剪。
        starter_obj = dict(starter_raw)
        starter_obj["enabled"] = starter_enabled
        starter_obj["title"] = str(starter_raw.get("title") or name)
        starter_obj["html"] = starter_html
        starter_obj["url"] = str(starter_raw.get("url") or "")
        starter_obj["mode"] = str(starter_raw.get("mode") or "html")
        cfg = starter_raw.get("config")
        if isinstance(cfg, dict):
            starter_obj["config"] = dict(cfg)
        else:
            starter_obj.pop("config", None)

    has_prompt = bool(prompt.strip())
    has_wb = bool(str(worldbook).strip())
    has_starter = bool(starter_enabled and starter_html)
    capabilities = {
        "canRunLocally": has_prompt or has_wb,
        "hasPrompt": has_prompt,
        "hasWorldbook": has_wb,
        "hasInteractiveStarter": has_starter,
        "needsPrompt": not (has_prompt or has_wb),
        "warning": "仅开局展示/需补提示词" if not (has_prompt or has_wb) else "",
    }

    source_hash = _sha1(name + "|" + str(_now()) + "|" + os.urandom(4).hex())
    card_id = f"local-card-{source_hash[:18]}"
    shard = card_id[:2]

    archive_dir = ARCHIVE_DIR / "cards" / shard
    archive_dir.mkdir(parents=True, exist_ok=True)
    archive = archive_dir / f"{card_id}.json"

    # 组装完整 schemaVersion:2 mod：已知键按口径叠加，mod 自带的其它额外键原样保留。
    mod_out: Dict[str, Any] = {
        "id": card_id,
        "name": name,
        "layer": str(mod.get("layer") or "prompt"),
        "mode": str(mod.get("mode") or "roleplay"),
        "image": str(mod.get("image") or mod.get("cover") or ""),
        "prompt": prompt,
        "worldbook": worldbook,
        "opening": opening,
        "content": str(mod.get("content") or rp.get("persona") or ""),
        "rp": rp,
        "dynamic": dynamic,
        "regex_replaces": regex_replaces,
        "interactiveStarter": starter_obj,
        "summary": summary,
        "tags": tags,
    }
    for k, v in mod.items():
        if k not in mod_out:
            mod_out[k] = v
    if alt_mentioned:
        character_out = dict(ch_raw)
        character_out["alternateGreetings"] = list(alternate_greetings)
        mod_out["character"] = character_out

    # 归档原始 DIY-AI schema，供 raw-json / 导出重导入使用。
    raw_schema: Dict[str, Any] = {
        "app": "DIY-AI",
        "type": "mods",
        "schemaVersion": 2,
        "exportedAt": _now(),
        "mods": [mod_out],
    }
    for k, v in extra.items():
        raw_schema.setdefault(k, v)
    # 顶层 starter 镜像位回填完整 starter 对象（含外层未知键与 config 未知键），
    # 避免归一化提取器优先读到薄镜像而裁剪 codeMode/viewport 等编辑器字段。
    if "starter" in extra:
        raw_schema["starter"] = starter_obj
    _write_json(archive, raw_schema)

    # 归一化：复用 card_formats 既有 diyai 归一化（character 文本 / mods 保留 / starter 提取 / rawJson）。
    normalized: Optional[Dict[str, Any]] = None
    if card_formats is not None:
        try:
            normalized = card_formats.normalize_dict(raw_schema)
        except Exception:  # noqa: BLE001 归一化异常回落手搭模型，不删归档
            normalized = None
    if normalized is None:
        wb_text = worldbook if isinstance(worldbook, str) else ""
        normalized = {
            "id": card_id,
            "name": name,
            "summary": summary,
            "tags": tags,
            "cover": mod_out["image"],
            "sourceFormat": "diyai",
            "character": {
                "prompt": prompt,
                "worldbook": wb_text,
                "opening": opening,
                "greeting": opening,
                "alternateGreetings": list(alternate_greetings),
                "systemPrompt": "",
                "scenario": "",
                "personality": str(rp.get("persona") or ""),
                "exampleDialogues": "",
                "postHistoryInstructions": "",
            },
            "mods": [mod_out],
            "interactiveStarter": starter_obj,
            "capabilities": capabilities,
            "rawJson": raw_schema,
            "warnings": [],
        }
    else:
        normalized["id"] = card_id
        # 旧扁平表单口径：详情视图的 prompt/worldbook/opening 保持入参原文，
        # 避免归一化折行改动既有测试契约；mods/rawJson 仍带完整结构化字段。
        ch = normalized.setdefault("character", {})
        ch["prompt"] = prompt
        ch["opening"] = opening
        ch["alternateGreetings"] = list(alternate_greetings)
        ch["worldbook"] = worldbook if isinstance(worldbook, str) else (
            card_formats._mod_worldbook_text(worldbook) if card_formats else "")

    worldbook_text = worldbook if isinstance(worldbook, str) else (
        card_formats._mod_worldbook_text(worldbook) if card_formats else "")
    cover = mod_out["image"]

    detail_payload = {
        "code": 0,
        "msg": "ok",
        "data": {
            "apps": {
                "id": card_id,
                "name": name,
                "author": author,
                "summary": summary,
                "description": summary,
                "descriptionRaw": starter_html,
                "tags": tags,
                "cover": cover,
                "type": 1,
            },
            "model_config": {
                "pre_prompt": prompt,
                "opening_statement": opening,
                "world_book": worldbook_text,
                "alternate_greetings": list(alternate_greetings),
            },
            "tags": tags,
            "author": {"name": author},
        },
        "card": normalized,
    }
    def _persist_card():
        _write_detail("cards", card_id, detail_payload)
        idx_path = INDEX_FILES["cards"]
        items = _read_json(idx_path, [])
        if not isinstance(items, list):
            items = []
        items = [x for x in items if isinstance(x, dict) and str(x.get("id")) != card_id]
        items.append(record)
        _write_json(idx_path, items)

    record: Dict[str, Any] = {
        "id": card_id,
        "shard": shard,
        "name": name,
        "author": author,
        "summary": summary,
        "tags": tags,
        "type": 1,
        "mode": "chat",
        "category": "本地角色卡",
        "cover": cover,
        "coverRemote": "",
        "source": "本地",
        "sourceType": "local-file",
        "sourceUrl": _safe_rel(archive),
        "localPath": _safe_rel(archive),
        "sourcePath": str(archive),
        "hasDetail": True,
        "hasRaw": bool(prompt or opening or worldbook_text or starter_html),
        "richKind": "descriptionRaw" if starter_html else "",
        "localImport": True,
        "sourceFormat": "diyai",
        "capabilities": capabilities,
        "preLength": len(prompt),
        "worldBookLength": len(worldbook_text),
        "openingLength": len(opening),
        "hasStarter": has_starter,
        "needsPrompt": capabilities["needsPrompt"],
        "warning": capabilities["warning"],
        "parseWarning": "",
        "created": _now(),
        "updated": _now(),
    }

    if index_write_lock is not None:
        with index_write_lock(DATA):
            _persist_card()
    else:
        _persist_card()
    return record


def _import_book_file(src: Path, existing: Dict[str, Any]) -> Dict[str, Any]:
    meta, chapters = _parse_book_file(src)
    title = meta.get("title") or src.stem
    source_hash = _sha1(str(src.resolve()))
    book_id = existing.get("id") or f"local-book-{source_hash[:18]}"
    shard = book_id[:2]
    archive = _archive_copy(src, "books", book_id)

    word_count = 0
    detail_dir = ROOT / "books" / shard / book_id
    chapter_dir = detail_dir / "chapters"
    chapter_dir.mkdir(parents=True, exist_ok=True)
    for ch in chapters:
        content = str(ch.get("content") or "")
        word_count += len(content)
        _write_json(chapter_dir / f"{ch['id']}.json", {
            "chapter": {
                "id": ch["id"],
                "title": ch.get("title") or "正文",
                "content": content,
                "num_words": len(content),
                "url": "",
                "index": ch.get("index", 1),
            }
        })

    latest = chapters[-1] if chapters else {"id": "", "title": "正文"}
    detail_payload = {
        "book": {
            "id": book_id,
            "title": title,
            "author": meta.get("author") or "本地",
            "description": f"本地电子书：{src.name}",
            "category": "本地电子书",
            "status": "本地",
            "num_words": word_count,
            "cover": "",
            "source": "本地",
            "sourceUrl": _safe_rel(archive),
            "sourceType": "local-file",
            "latestChapter": latest.get("title", ""),
            "latestChapterId": latest.get("id", ""),
        },
        "chapters": [{k: v for k, v in ch.items() if k != "content"} for ch in chapters],
    }
    _write_detail("books", book_id, detail_payload)

    return {
        "id": book_id,
        "shard": shard,
        "title": title,
        "author": meta.get("author") or "本地",
        "description": f"本地电子书：{src.name}",
        "category": "本地电子书",
        "words": word_count,
        "clicks": 0,
        "marks": 0,
        "latestChapter": latest.get("title", ""),
        "latestChapterId": latest.get("id", ""),
        "status": "本地",
        "created": existing.get("created") or _now(),
        "updated": _now(),
        "cover": "",
        "source": "本地",
        "sourceType": "local-file",
        "sourceUrl": _safe_rel(archive),
        "localPath": _safe_rel(archive),
        "sourcePath": str(src),
        "chapters": len(chapters),
        "localImport": True,
    }


def _import_movie_file(src: Path, existing: Dict[str, Any], kind: str = "movies") -> Dict[str, Any]:
    source_hash = _sha1(str(src.resolve()))
    kind_label = "短视频" if kind == "shorts" else "视频"
    item_id = existing.get("id") or f"local-{kind[:-1] if kind == 'shorts' else 'movie'}-{source_hash[:18]}"
    shard = item_id[:2]
    archive = _archive_copy(src, kind, item_id)
    cover_rel = _archive_video_cover(src, kind, item_id)
    _archive_video_subtitles(src, kind, item_id)
    size_mb = src.stat().st_size / (1024 * 1024)
    title = src.stem
    description = f"本地{kind_label}文件：{src.name}（{size_mb:.1f} MB）。"
    category = f"本地{kind_label}"
    detail_payload = {
        "movie": {
            "id": item_id,
            "title": title,
            "year": "",
            "region": "",
            "category": category,
            "episodeInfo": "本地文件",
            "description": description,
            "cover": cover_rel,
            "source": "本地",
            "sourceType": "local-file",
            "sourceUrl": _safe_rel(archive),
            "localPath": _safe_rel(archive),
            "kind": kind,
        }
    }
    _write_detail(kind, item_id, detail_payload)

    return {
        "id": item_id,
        "shard": shard,
        "title": title,
        "year": "",
        "region": "",
        "category": category,
        "episodeInfo": "本地文件",
        "description": description,
        "cover": cover_rel,
        "source": "本地",
        "sourceType": "local-file",
        "sourceUrl": _safe_rel(archive),
        "localPath": _safe_rel(archive),
        "sourcePath": str(src),
        "size": src.stat().st_size,
        "localImport": True,
        "kind": kind,
        "created": existing.get("created") or _now(),
        "updated": _now(),
    }


def _video_kind(src: Path) -> str:
    parts = [p.lower() for p in src.parts]
    return "shorts" if any(("short" in p) or ("短视频" in p) for p in parts) else "movies"


def _kind_for_ext(ext: str, src: Optional[Path] = None) -> str:
    if ext in CARD_EXTS:
        return "cards"
    if ext in BOOK_EXTS:
        return "books"
    if ext in VIDEO_EXTS:
        return _video_kind(src) if src else "movies"
    return ""


def scan(kind: Optional[str] = None, folders: Optional[List[str]] = None) -> Dict[str, Any]:
    cfg = load_config()
    target_folders = folders or cfg["folders"]
    target_kinds = [kind] if kind in KIND_LABELS else ["cards", "books", "movies", "shorts"]
    results: Dict[str, List[Dict[str, Any]]] = {k: [] for k in target_kinds}
    counts = {"cards": 0, "books": 0, "movies": 0, "shorts": 0, "skipped": 0, "missing": 0}

    existing_by_kind: Dict[str, Dict[str, Dict[str, Any]]] = {}
    for k, path in INDEX_FILES.items():
        existing_list = _read_json(path, [])
        existing_by_kind[k] = {str(x.get("id")): x for x in existing_list if isinstance(x, dict) and x.get("id")}

    current_sources: Dict[str, set] = {k: set() for k in target_kinds}
    for src in _iter_files(target_folders):
        ext = src.suffix.lower()
        item_kind = _kind_for_ext(ext, src)
        if item_kind not in target_kinds:
            counts["skipped"] += 1
            continue
        try:
            existing = existing_by_kind[item_kind].get(
                next((str(x.get("id")) for x in existing_by_kind[item_kind].values()
                      if str(x.get("sourcePath") or "") == str(src)), "")
            ) or {}
            if item_kind == "cards":
                record = _import_card_file(src, existing)
            elif item_kind == "books":
                record = _import_book_file(src, existing)
            else:
                record = _import_movie_file(src, existing, item_kind)
            results[item_kind].append(record)
            current_sources[item_kind].add(str(src))
            counts[item_kind] += 1
        except Exception:
            counts["skipped"] += 1

    for k in target_kinds:
        kept = []
        for rec in existing_by_kind[k].values():
            src_path = str(rec.get("sourcePath") or "")
            if src_path and src_path not in current_sources[k]:
                # 原始来源已移除；若归档仍在，保留条目以便历史打开，否则不再上架。
                archive = ROOT / str(rec.get("localPath") or "")
                if archive.exists():
                    kept.append(rec)
                else:
                    counts["missing"] += 1
            else:
                kept.append(rec)
        merged: Dict[str, Dict[str, Any]] = {str(x["id"]): x for x in kept}
        for rec in results[k]:
            merged[str(rec["id"])] = rec
        _write_json(INDEX_FILES[k], list(merged.values()))

    return {"ok": True, "counts": counts, "folders": target_folders}


def _trim_card_record(rec: Dict[str, Any]) -> Dict[str, Any]:
    """列表记录裁剪：完整正文 / rawJson / starter HTML 不进索引响应，详情按 id 二次加载。"""
    if not isinstance(rec, dict):
        return rec
    out = dict(rec)
    for k in ("descriptionRaw", "description_raw", "rawDescription", "raw_description",
              "rawJson", "prePrompt", "worldBook", "opening", "builtInCss", "bgImage",
              "bgMobile", "interactiveStarter", "starter"):
        out.pop(k, None)
    if isinstance(out.get("summary"), str) and card_formats is not None:
        out["summary"] = card_formats._summary(out["summary"])
    return out


def load_local(kind: str) -> List[Dict[str, Any]]:
    if kind not in INDEX_FILES:
        return []
    data = _read_json(INDEX_FILES[kind], [])
    if not isinstance(data, list):
        return []
    if kind == "cards":
        return [_trim_card_record(x) for x in data if isinstance(x, dict)]
    return data


def local_file_record(kind: str, item_id: str) -> Optional[Dict[str, Any]]:
    for rec in load_local(kind):
        if str(rec.get("id")) == str(item_id):
            return rec
    return None


def cover_record_path(item_id: str) -> Optional[str]:
    """返回卡片索引记录中登记的封面相对路径（未做路径安全校验）。

    供服务端封面回退查找：本地卡片封面按 ``id[:2]`` 分片落在
    ``covers/apps/<shard>/<id>.<ext>``，与旧 sha1(id) 分片查找口径不同，
    不能只按哈希分片扫描。调用方负责 confinement 与扩展名白名单校验。
    """
    rec = local_file_record("cards", str(item_id or ""))
    if not rec:
        return None
    cover = str(rec.get("cover") or "").strip()
    return cover or None


def update_video_archive(
    kind: str,
    item_id: str,
    local_rel: str,
    size: int,
    optimization: Optional[Dict[str, Any]] = None,
) -> Optional[Dict[str, Any]]:
    """更新本地导入视频的归档路径/大小/优化结论（索引与详情同写）。"""
    if kind not in ("movies", "shorts"):
        raise ValueError("bad video kind")
    item_id = str(item_id or "").strip()
    rel = str(local_rel or "").replace("\\", "/").lstrip("/")
    if not item_id or not rel.startswith("local-files/"):
        raise ValueError("invalid local video path")
    try:
        candidate = (ROOT / rel).resolve()
        candidate.relative_to(ROOT.resolve())
        if not candidate.is_file():
            raise ValueError("local video file missing")
    except ValueError:
        raise
    except OSError as exc:
        raise ValueError("invalid local video path") from exc
    lock = index_write_lock(DATA) if index_write_lock is not None else nullcontext()
    with lock:
        items = _read_json(INDEX_FILES[kind], [])
        if not isinstance(items, list):
            items = []
        found = None
        for rec in items:
            if isinstance(rec, dict) and str(rec.get("id")) == item_id:
                rec["localPath"] = rel
                rec["sourceUrl"] = rel
                rec["size"] = int(size)
                if optimization is not None:
                    rec["optimization"] = optimization
                rec["updated"] = _now()
                found = rec
                break
        if found is None:
            raise ValueError("local video item not found")
        _write_json(INDEX_FILES[kind], items)
        for shard in {str(found.get("shard") or ""), item_id[:2]}:
            if not shard:
                continue
            detail_path = DETAIL_DIRS[kind] / shard / f"{item_id}.json"
            detail = _read_json(detail_path, None)
            if not isinstance(detail, dict) or not isinstance(detail.get("movie"), dict):
                continue
            movie = detail["movie"]
            movie["localPath"] = rel
            movie["sourceUrl"] = rel
            movie["size"] = int(size)
            if optimization is not None:
                movie["optimization"] = optimization
            _write_json(detail_path, detail)
        return found


def resolve_local_file(rel_or_record: Any) -> Optional[Path]:
    if isinstance(rel_or_record, dict):
        rel = str(rel_or_record.get("localPath") or rel_or_record.get("sourceUrl") or "")
    else:
        rel = str(rel_or_record or "")
    if not rel or rel.startswith(("http://", "https://", "data:")):
        return None
    rel = rel.replace("\\", "/").lstrip("/")
    parts = [p for p in rel.split("/") if p not in ("", ".")]
    if parts and parts[0] == "local-files":
        parts = parts[1:]
    if any(p == ".." for p in parts):
        return None
    base = ROOT / "local-files"
    try:
        resolved = (base / Path(*parts)).resolve()
        if resolved != base and not str(resolved).startswith(str(base) + os.sep):
            return None
        return resolved if resolved.exists() else None
    except OSError:
        return None


def remove_item(kind: str, item_id: str, delete_archive: bool = True) -> Dict[str, Any]:
    """从本地导入索引移除一条记录，并删除书库内的归档副本。

    不删除用户导入目录里的原始文件：那是用户自己的资料，只有归档副本
    属于本地书库。重新扫描原目录会再次导入，这是本地导入的预期行为。
    """
    if kind not in INDEX_FILES:
        raise ValueError("bad local kind")
    item_id = str(item_id or "").strip()
    if not item_id:
        return {"removed": False, "archiveDeleted": False}
    # 索引写回必须读原始索引（非 load_local 裁剪后记录），避免把大字段从索引里抹掉。
    raw_items = _read_json(INDEX_FILES[kind], [])
    if not isinstance(raw_items, list):
        raw_items = []
    rec = next((x for x in raw_items if isinstance(x, dict) and str(x.get("id")) == item_id), None)
    if rec is None:
        return {"removed": False, "archiveDeleted": False}
    kept = [x for x in raw_items if not (isinstance(x, dict) and str(x.get("id")) == item_id)]

    def _do_remove():
        _write_json(INDEX_FILES[kind], kept)
        # 详情残留清理：按记录分片与 id 前缀分片候选删除详情文件，不留孤儿详情。
        for sh in {str(rec.get("shard") or ""), item_id[:2]}:
            if not sh:
                continue
            dp = DETAIL_DIRS[kind] / sh / f"{item_id}.json"
            try:
                if dp.is_file():
                    dp.unlink()
            except OSError:
                pass

    if index_write_lock is not None:
        with index_write_lock(DATA):
            _do_remove()
    else:
        _do_remove()
    archive_deleted = False
    if delete_archive:
        target = resolve_local_file(rec)
        try:
            archive_root = ARCHIVE_DIR.resolve()
            if target is not None:
                resolved = target.resolve()
                if resolved == archive_root or str(resolved).startswith(str(archive_root) + os.sep):
                    resolved.unlink()
                    archive_deleted = True
        except OSError:
            archive_deleted = False
    return {"removed": True, "archiveDeleted": archive_deleted}


def remove_items(kind: str, item_ids, delete_archive: bool = True) -> Dict[str, Any]:
    """批量版 remove_item：一次读写索引，清理详情孤儿 JSON，并逐条删归档副本。"""
    if kind not in INDEX_FILES:
        raise ValueError("bad local kind")
    dead = {str(x) for x in (item_ids or []) if str(x)}
    if not dead:
        return {"removed": 0, "archiveDeleted": 0}
    # 与 remove_item 一致：索引写回必须读原始索引，不能用 load_local 裁剪后的记录覆盖大字段。
    items = _read_json(INDEX_FILES[kind], [])
    if not isinstance(items, list):
        items = []
    kept = [x for x in items if str(x.get("id")) not in dead]
    removed = len(items) - len(kept)
    if not removed:
        return {"removed": 0, "archiveDeleted": 0}
    _write_json(INDEX_FILES[kind], kept)
    archive_deleted = 0
    archive_root = ARCHIVE_DIR.resolve() if delete_archive else None
    for rec in items:
        rid = str(rec.get("id"))
        if rid not in dead:
            continue
        # 详情残留清理：按记录分片与 id 前缀分片候选删除，不留孤儿详情（对齐 remove_item）。
        for sh in {str(rec.get("shard") or ""), rid[:2]}:
            if not sh:
                continue
            dp = DETAIL_DIRS[kind] / sh / f"{rid}.json"
            try:
                if dp.is_file():
                    dp.unlink()
            except OSError:
                pass
        if archive_root is None:
            continue
        target = resolve_local_file(rec)
        try:
            if target is not None:
                resolved = target.resolve()
                if resolved == archive_root or str(resolved).startswith(str(archive_root) + os.sep):
                    resolved.unlink()
                    archive_deleted += 1
        except OSError:
            pass
    return {"removed": removed, "archiveDeleted": archive_deleted}


def payload() -> Dict[str, Any]:
    counts = {k: len(load_local(k)) for k in INDEX_FILES}
    folders = load_config()["folders"]
    default = str(DEFAULT_IMPORT_DIR)
    extra = [f for f in folders if os.path.normcase(os.path.normpath(f)) != os.path.normcase(os.path.normpath(default))]
    return {
        "ok": True,
        "folders": folders,
        "defaultFolder": default,
        # 默认书库是内部落地目录，不算用户“已配置”的目录；单独给出外部目录数，避免新机显示“已配置 1 个”。
        "configuredFolders": extra,
        "usingDefaultOnly": not extra,
        "counts": counts,
        "extensions": {
            "cards": sorted(CARD_EXTS),
            "books": sorted(BOOK_EXTS),
            "movies": sorted(VIDEO_EXTS),
            "shorts": sorted(VIDEO_EXTS),
        },
    }
