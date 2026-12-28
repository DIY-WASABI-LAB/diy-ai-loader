import base64
import csv
import hashlib
import http.server
import io
import ipaddress
import json
import os
import queue
import random
import re
import shutil
import signal
import socket
import socketserver
import sqlite3
import sys
import threading
import time
import traceback
import uuid
import zipfile
from datetime import datetime
from pathlib import Path
from typing import Any, Dict, List, Optional
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, unquote, urljoin, urlparse, urlencode
from urllib.request import (HTTPRedirectHandler, Request, build_opener, urlopen)

# B-27 / B-077 / 契约 §7：根目录不硬编码任何盘符真库路径。优先级：命令行 --root
# > LIB_ROOT > OFFLINE_LIB_ROOT > ini（相对 ini 所在目录解析）> 脚本上级目录。
# 解析统一复用 libroot，避免多份实现再次漂移；ini 读取异常记 WARN 后显式回落默认根。
sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402
import netguard  # noqa: E402  SSRF 私网/回环/链路本地公共判定
import video_optimizer  # noqa: E402  视频无损优化、分辨率策略与版权信息记录
import video_subtitles  # noqa: E402  本地外挂字幕发现与 WebVTT 转换
import video_upscale  # noqa: E402  AI 超分播放（临时缓存，独立于无损优化）


ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
OVERRIDES = DATA / "overrides.json"
CUSTOM = DATA / "custom-apps.json"
CARDS_INDEX = DATA / "cards-index.json"
READ_BOOKS = DATA / "read-books.json"
PLAY_HISTORY = DATA / "play-history.json"
TAXONOMY = DATA / "taxonomy.json"
CHAT_SESSIONS = DATA / "chat-sessions.json"
LOGS = ROOT / "logs"
READ_LOCK = threading.Lock()
PROV_LOCK = threading.Lock()


class _CrossProcessWriteLock:
    """进程内 RLock + 跨进程文件锁组合（B3-174）。

    进程内重入由 RLock 保证；跨进程（serve / crawl / daily_update 同时写同一 JSON）
    通过 DATA/locks/write.lock 的排他文件锁互斥，避免读-改-提交丢更新。
    POSIX 用 fcntl.flock，Windows 用 msvcrt.locking；两侧字节范围/解锁口径一致。
    """

    def __init__(self, lock_file: Path):
        self._rlock = threading.RLock()
        self._file = lock_file
        self._fd: Optional[int] = None

    def _acquire_file(self):
        self._file.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(str(self._file), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(fd, msvcrt.LK_LOCK, 1)
            else:
                import fcntl
                fcntl.flock(fd, fcntl.LOCK_EX)
        except Exception:
            os.close(fd)
            raise
        self._fd = fd

    def _release_file(self):
        if self._fd is None:
            return
        try:
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(self._fd, msvcrt.LK_UNLCK, 1)
            else:
                import fcntl
                fcntl.flock(self._fd, fcntl.LOCK_UN)
        finally:
            os.close(self._fd)
            self._fd = None

    def acquire(self):
        self._rlock.acquire()
        try:
            self._acquire_file()
        except Exception:
            self._rlock.release()
            raise

    def release(self):
        try:
            self._release_file()
        finally:
            self._rlock.release()

    def __enter__(self):
        self.acquire()
        return self

    def __exit__(self, *exc):
        self.release()


# B-04：自定义卡 / 服务商 / 覆写 / 爬虫配置四类持久化共用同一把写锁，读-改-提交在锁内完成，避免并发覆盖丢更新。
WRITE_LOCK = _CrossProcessWriteLock(DATA / "locks" / "write.lock")
APPS = ROOT / "apps"
COVERS_APPS = ROOT / "covers" / "apps"
DETAIL_ROOTS = {
    "cards": APPS,
    "books": ROOT / "books",
    "movies": ROOT / "movies",
    "shorts": ROOT / "shorts",
}
LOCAL_FILES_ROOT = ROOT / "local-files"
CARD_ARCHIVE = LOCAL_FILES_ROOT / "archive" / "cards"
# 视频版权登记与操作审计：独立于索引/覆写，避免旧条目没有 rights 字段时被误当作已授权。
MEDIA_RIGHTS = DATA / "media-rights.json"
VIDEO_RIGHTS_AUDIT = DATA / "video-rights-audit.jsonl"
# 端口不再写死：命令行 --port > 环境变量 OFFLINE_LIB_PORT > 离线库设置.ini 的 端口 > 默认 8765
# （改一个数字就能换端口，方便整套软件随包分发；服务只监听 127.0.0.1，主机不做成可配置）
DEFAULT_PORT = 8765
PORT_INI = ROOT / "离线库设置.ini"
PORT_ENV = "OFFLINE_LIB_PORT"
HOST = "127.0.0.1"
PORT = DEFAULT_PORT  # 由 resolve_port() 覆盖；保留模块级名字，兼容老脚本 import serve.PORT

# ── 体限常量单一来源（契约 RC-02 / B-016 / B-061）─────────────────────────────
# 以下数值只允许在本处定义一次；其余分支一律引用本块常量，禁止再散落 64MB/23MB/32MB/65536 等硬编码。
#   MAX_REQUEST_BODY  请求体上限 16 MiB（图片角色卡直传对齐；最小端手机可承受）
#   MAX_PROXY_BODY    代理上游单响应体上限 20 MiB，超限中止，不全量入内存
#   MAX_BODY          服务端重组/落盘总上限 32 MiB（容纳 16 MiB 请求 + 封装开销）
#   REASSEMBLY_LIMIT  分片重组上限 32 MiB，超限即报错，不截断
#   TRANSFER_CHUNK    双向统一分片大小 16 KiB
_MIB = 1024 * 1024
_KIB = 1024
MAX_REQUEST_BODY = 16 * _MIB
MAX_CARD_IMPORT_BYTES = 16 * _MIB
MAX_PROXY_BODY = 20 * _MIB
MAX_BODY = 32 * _MIB
REASSEMBLY_LIMIT = 32 * _MIB
TRANSFER_CHUNK = 16 * _KIB
# 备份导入：压缩包整体上限 200 MiB；成员文件按危险扩展名拒绝（媒体/文档放行）。
MAX_BULK_IMPORT_BYTES = 200 * _MIB
_BULK_IMPORT_DENY_EXT = {
    ".py", ".pyc", ".cs", ".exe", ".dll", ".sys", ".ps1", ".bat", ".cmd",
    ".com", ".scr", ".msi", ".psm1", ".vbs", ".js", ".jse", ".url", ".lnk",
    ".pem", ".key", ".p12", ".pfx", ".crt", ".cer", ".keyring", ".keystore",
    ".jks", ".p7b", ".der", ".reg", ".inf",
}
# 代理媒体响应头白名单：仅转发续传/缓存相关；Set-Cookie/Refresh/Location 等一律不转发。
_PROXY_MEDIA_HEADERS = ("Accept-Ranges", "ETag", "Last-Modified", "Content-Range", "Content-Length")
_PROXY_HEADER_FORBIDDEN = {"set-cookie", "refresh", "location", "www-authenticate", "proxy-authenticate"}

# ── 模型接入统一入口（本机装载器「模型4 · API转发」聚合代理，OpenAI 兼容）────────
# 书库不再内置任何写死的本机槽位服务商；模型清单与对话全部经此入口转发。
# 地址优先级：DIYAI_HUB_BASE_URL（仅联调显式覆盖）> 装载器运行状态中的 hubPort > 默认回环 1237。
# 装载器启动书库时可用 DIYAI_LOADER_STATE 指定状态文件；日志/异常不记上游 Key。
HUB_DEFAULT_PORT = 1237
HUB_DEFAULT_BASE_URL = "http://127.0.0.1:%d" % HUB_DEFAULT_PORT
HUB_STATE_PATH = Path(
    os.environ.get("DIYAI_LOADER_STATE", "").strip()
    or (Path(__file__).resolve().parents[2] / "运行状态.json")
)
_HUB_PORT_CACHE = {"mtime_ns": None, "port": HUB_DEFAULT_PORT, "checked_at": 0.0}
_HUB_PORT_CACHE_TTL = 2.0
HUB_MODELS_PATH = "/v1/models?scope=all"
HUB_CHAT_PATH = "/v1/chat/completions"
HUB_IMAGE_PATH = "/v1/images/generations"
HUB_SPEECH_PATH = "/v1/audio/speech"
HUB_TIMEOUT_MODELS = 5
HUB_TIMEOUT_CHAT = 60
HUB_SSE_CHUNK = 1024
# P0-PREHEAT：启动预热双阈值（毫秒）。
# MIN_MS 为启动遮罩最短展示/防闪烁窗口；READY 也展示到该窗口结束。
# BLOCK_MS 为前端启动页最长等待策略；后端主线程/HTTP accept 不在此等待大索引解析。
_PREHEAT_MIN_MS = max(0, int(os.environ.get("DIYAI_LIB_PREHEAT_MIN_MS", "5000") or 0))
_PREHEAT_BLOCK_MS = max(0, int(os.environ.get("DIYAI_LIB_PREHEAT_BLOCK_MS", "5000") or 0))
# 模型路由（text/image/video/tts 选择）持久化到 data/model-routes.json；目录已存在则复用。
ROUTES_FILE = DATA / "model-routes.json"
ROUTE_KEYS = ("text", "image", "video", "tts")

# B-006 / RC-5：MIME 表单一来源（服务端本地文件 / 章节图 / 封面三处复用，不再各抄一份）。
_MIME_TYPES = {
    "mp4": "video/mp4", "mkv": "video/x-matroska", "webm": "video/webm",
    "avi": "video/x-msvideo", "mov": "video/quicktime", "m4v": "video/x-m4v",
    "ts": "video/mp2t", "flv": "video/x-flv", "wmv": "video/x-ms-wmv",
    "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac",
    "opus": "audio/ogg", "flac": "audio/flac", "wav": "audio/wav", "ogg": "audio/ogg",
    "txt": "text/plain; charset=utf-8", "epub": "application/epub+zip",
    "pdf": "application/pdf", "mobi": "application/x-mobipocket-ebook",
    "azw3": "application/x-mobi8-ebook", "json": "application/json; charset=utf-8",
    "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
    "webp": "image/webp", "avif": "image/avif", "svg": "image/svg+xml",
    "bmp": "image/bmp", "gif": "image/gif", "ico": "image/x-icon",
    "bin": "application/octet-stream",
}
_PROXY_MANIFEST_TTL = 300
_PROXY_HOST_TTL = 1800
_PROXY_CACHE_MAX = 200
_PROXY_CACHE = {}
_PROXY_HOST_CACHE = {}
_PROXY_LOCK = threading.RLock()
# R2-B-11：聊天会话写入上限，防止超大 JSON 写穿 chat-sessions.json。
MAX_CHAT_MESSAGES = 500
MAX_CHAT_MSG_TEXT = 20000
MAX_CHAT_ALTS = 20
MIN_BOOK_WORDS = 1000
MIN_SEARCH_TAG_COUNT = 1000
CHAPTER_IMAGES = ROOT / "images" / "chapters"
MAX_CHAPTER_IMAGE = 24 * 1024 * 1024
# R2-B-24：两端 id 白名单字符集/长度口径统一（爬虫侧 1–120，服务侧放宽到同一口径，避免已落盘长 id 在保存/删除/封面查找时被拒）。
SAFE_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")


def _safe_app_id(app_id: str) -> bool:
    """id 白名单校验：拒 `.` 开头、`..` 路径段与越界字符，防止详情/归档路径穿越。"""
    if not isinstance(app_id, str) or not SAFE_ID_RE.match(app_id):
        return False
    if app_id.startswith(".") or ".." in app_id:
        return False
    return True


def _sort_num(v, default=0.0):
    """R2-B-08：排序/聚合数值容错；非数值脏串回落默认值，不再强转抛 ValueError 致整页 400。"""
    try:
        return float(str(v if v is not None else "").replace(",", "").strip())
    except (TypeError, ValueError):
        return default


def _safe_ts(v, now):
    """N11：会话/备选消息时间戳兜底；脏串/非正数回落 now，不再抛 ValueError 致整条会话保存失败。"""
    try:
        n = int(v)
        return n if n > 0 else now
    except (TypeError, ValueError):
        return now


def _safe_local_cover(raw):
    """N9：本地封面相对路径规范化并断言落在 covers/ 目录内；穿越/越界/远端协议一律丢弃。

    入库口径保持相对 ROOT（与 decode_cover 落盘返回一致，如 covers/apps/xx/id.jpg）。
    """
    v = str(raw or "").replace("\\", "/").strip()
    if not v or v.startswith(("data:", "http://", "https://")):
        return ""
    v = v.lstrip("/")
    parts = [p for p in v.split("/") if p not in ("", ".")]
    # 兼容入库口径：既有值为相对 ROOT 的 covers/apps/xx/id.jpg，解析前先去掉前导 covers/。
    if parts and parts[0] == "covers":
        parts = parts[1:]
    if any(p == ".." for p in parts):
        return ""
    try:
        base = (ROOT / "covers").resolve()
        resolved = (base / Path(*parts)).resolve() if parts else base
        if resolved != base and not str(resolved).startswith(str(base) + os.sep):
            return ""
        rel = resolved.relative_to(base).as_posix()
        if rel in ("", "."):
            return ""
        return "covers/" + rel
    except OSError:
        return ""

try:
    from crawler_manager import (CrawlerManager, load_config as load_crawler_config,
                                 save_config as save_crawler_config, clean_url as clean_crawler_url,
                                 clean_entry_url as clean_crawler_entry_url,
                                 STAGE_LABELS as CRAWLER_STAGE_LABELS, ALL_STAGES as CRAWLER_STAGES)
    CRAWLER = CrawlerManager()
except Exception as _crawler_init_error:
    CRAWLER = None
    load_crawler_config = save_crawler_config = clean_crawler_url = clean_crawler_entry_url = None
    CRAWLER_STAGE_LABELS, CRAWLER_STAGES = {}, set()
    print("爬虫控制器初始化失败：", _crawler_init_error)

try:
    import site_samples
except Exception as _site_sample_error:
    site_samples = None
    print("样本定位模块初始化失败：", _site_sample_error)

try:
    import crawler_prompt
except Exception as _crawler_prompt_error:
    crawler_prompt = None
    print("爬取提示词模块初始化失败：", _crawler_prompt_error)

try:
    import site_auth
except Exception as _site_auth_error:
    site_auth = None
    print("站点凭证模块初始化失败：", _site_auth_error)

try:
    import local_library
except Exception as _local_library_error:
    local_library = None
    print("本地书库模块初始化失败：", _local_library_error)

try:
    import card_formats
except Exception as _card_formats_error:
    card_formats = None
    print("卡片格式归一化模块初始化失败：", _card_formats_error)

try:
    import library_search
except Exception as _library_search_error:
    library_search = None
    print("SQLite 检索模块初始化失败，将沿用内存过滤：", _library_search_error)

try:
    import worldbook_store
except Exception as _worldbook_store_error:
    worldbook_store = None
    print("独立世界书库模块初始化失败：", _worldbook_store_error)

try:
    import library_agent
except Exception as _library_agent_error:
    library_agent = None
    print("书库 Agent 模块初始化失败：", _library_agent_error)

_LIBRARY_AGENT = None


def _agent_default_model():
    """书库 Agent 默认对话模型：复用现有文本路由持久化选择。"""
    try:
        routes = _load_routes()
        model = routes.get("text", {}).get("model") if isinstance(routes, dict) else ""
        return str(model or "").strip()
    except Exception:
        return ""


def _agent_hub_chat(model, messages, max_tokens=None, temperature=None):
    """把书库 Agent 的非流式对话委托给现有 hub 聚合入口；不记录请求/密钥。

    成功返回去思考块后的正文；任何连不上/格式异常都转成 library_agent.HubUnavailable，
    由 Agent 层给出中文降级提示。
    """
    if library_agent is None:
        raise RuntimeError("library_agent unavailable")
    if not model or not isinstance(messages, list) or not messages:
        raise library_agent.HubUnavailable("未选择可用模型")
    upstream = {"model": model, "messages": messages, "stream": False}
    if max_tokens is not None:
        try:
            upstream["max_tokens"] = int(max_tokens)
        except (TypeError, ValueError):
            pass
    if temperature is not None:
        try:
            upstream["temperature"] = float(temperature)
        except (TypeError, ValueError):
            pass
    try:
        data = _hub_request(HUB_CHAT_PATH, upstream, "POST", HUB_TIMEOUT_CHAT)
    except HubUnreachableError as exc:
        reason = _hub_reason(exc)
        raise library_agent.HubUnavailable(reason[:240]) from exc
    except Exception as exc:  # noqa: BLE001 - 上游异常统一降级，不向上泄漏细节
        raise library_agent.HubUnavailable(type(exc).__name__) from exc
    if not isinstance(data, dict):
        raise library_agent.HubUnavailable("上游返回格式不正确")
    choices = data.get("choices")
    if not isinstance(choices, list) or not choices:
        err = data.get("error")
        if isinstance(err, dict):
            msg = str(err.get("message") or "").strip()
            raise library_agent.HubUnavailable((msg or "上游未返回候选内容")[:240])
        raise library_agent.HubUnavailable("上游未返回候选内容")
    first = choices[0] if isinstance(choices[0], dict) else {}
    message = first.get("message") if isinstance(first.get("message"), dict) else {}
    message = dict(message)
    _strip_message(message)
    content = message.get("content")
    if isinstance(content, list):
        # OpenAI 兼容多段 content：只拼接文本段，忽略非文本对象。
        parts = []
        for part in content:
            if isinstance(part, dict) and isinstance(part.get("text"), str):
                parts.append(part["text"])
            elif isinstance(part, str):
                parts.append(part)
        content = "".join(parts)
    if not isinstance(content, str):
        content = "" if content is None else str(content)
    return content.strip()


def get_library_agent():
    """惰性构造书库 Agent 单例；复用 WRITE_LOCK，状态落在 ROOT/data/library-agent。"""
    global _LIBRARY_AGENT
    if library_agent is None:
        return None
    if _LIBRARY_AGENT is None:
        _LIBRARY_AGENT = library_agent.LibraryAgent(
            root=ROOT,
            hub_chat=_agent_hub_chat,
            lock=WRITE_LOCK,
            default_model_fn=_agent_default_model,
        )
    return _LIBRARY_AGENT


def _valid_port(v):
    try:
        n = int(str(v).strip())
    except Exception:
        return 0
    return n if 1 <= n <= 65535 else 0


def read_ini_port(path=PORT_INI):
    """从 ini 里读 端口=xxxx（无小节、允许 # 或 ; 注释），读不到返回 0。"""
    try:
        text = Path(path).read_text(encoding="utf-8-sig")
    except Exception:
        return 0
    for line in text.splitlines():
        s = line.strip()
        if not s or s[0] in "#;" or s.startswith("["):
            continue
        if "=" not in s:
            continue
        k, v = s.split("=", 1)
        if k.strip().lower() in ("端口", "port"):
            n = _valid_port(v)
            if n:
                return n
    return 0


def resolve_port(argv=None):
    """返回 (端口, 来源说明)。优先级：--port > 环境变量 > ini > 默认值。"""
    argv = list(sys.argv[1:] if argv is None else argv)
    for i, a in enumerate(argv):
        s = str(a)
        if s == "--port" and i + 1 < len(argv):
            n = _valid_port(argv[i + 1])
            if n:
                return n, "命令行 --port"
        elif s.startswith("--port="):
            n = _valid_port(s.split("=", 1)[1])
            if n:
                return n, "命令行 --port"
    n = _valid_port(os.environ.get(PORT_ENV, ""))
    if n:
        return n, "环境变量 " + PORT_ENV
    n = read_ini_port()
    if n:
        return n, str(PORT_INI)
    return DEFAULT_PORT, "默认值"


# B-003 / RC-6：索引状态登记（ok / missing / corrupt），健康检查接口据此区分「库里真空」与「索引损坏」。
_INDEX_STATUS = {}


def read_json_file(path, default):
    p = Path(path)
    try:
        if not p.exists():
            _INDEX_STATUS[str(p)] = {"state": "missing", "size": 0}
            return default
        raw = p.read_text(encoding="utf-8-sig")
        obj = json.loads(raw)
        _INDEX_STATUS[str(p)] = {"state": "ok", "size": p.stat().st_size}
        return obj
    except (OSError, UnicodeDecodeError, ValueError) as exc:
        size = p.stat().st_size if p.exists() else 0
        _INDEX_STATUS[str(p)] = {"state": "corrupt", "size": size, "error": type(exc).__name__}
        return default


def write_json_file(path, obj):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    # B-19：临时文件名带 pid/线程号/随机后缀，避免多线程同写一份 JSON 时固定 .tmp 互相踩踏。
    # R2-B-20：写临时文件或 replace 失败时清理残留 tmp，避免半截文件留在目录里。
    tmp = path.with_name(path.name + ".%d.%d.%s.tmp" % (os.getpid(), threading.get_ident(), uuid.uuid4().hex[:8]))
    try:
        # 原子写：同目录临时文件 + flush/fsync + os.replace，避免写到一半损坏原 JSON。
        with tmp.open("w", encoding="utf-8", newline="") as fh:
            fh.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")))
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except Exception:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise


BUILTIN_ENTRY_TABS = [
    {"key": "recommended", "label": "推荐"},
    {"key": "sections", "label": "分区"},
    {"key": "simple_chat", "label": "纯聊"},
    {"key": "recently_published", "label": "最近发布"},
    {"key": "daily_rank", "label": "日榜"},
    {"key": "weekly_rank", "label": "周榜"},
    {"key": "monthly_rank", "label": "月榜"},
    {"key": "overall_rank", "label": "总榜"},
    {"key": "author", "label": "作者榜"},
    {"key": "customization", "label": "自定义"},
    {"key": "tool", "label": "工具"},
    {"key": "activity", "label": "活动"},
]
BUILTIN_ENTRY_LABELS = {x["key"]: x["label"] for x in BUILTIN_ENTRY_TABS}


def _taxonomy_kind_obj(obj, kind):
    out = obj.get(kind) if isinstance(obj, dict) else None
    if not isinstance(out, dict):
        out = {}
    for field in ("categories", "tags"):
        vals = out.get(field)
        if not isinstance(vals, list):
            vals = []
        clean = []
        for v in vals:
            s = str(v or "").strip()
            if s and s not in clean:
                clean.append(s)
        out[field] = clean
    return out


def _clean_entry_tabs(raw):
    out = []
    seen = set()
    if not isinstance(raw, list):
        return [dict(x) for x in BUILTIN_ENTRY_TABS]
    for v in raw:
        if not isinstance(v, dict):
            continue
        key = str(v.get("key") or "").strip()
        if key not in BUILTIN_ENTRY_LABELS or key in seen:
            continue
        label = str(v.get("label") or BUILTIN_ENTRY_LABELS[key]).strip() or BUILTIN_ENTRY_LABELS[key]
        out.append({
            "key": key,
            "label": label[:80],
            "hidden": bool(v.get("hidden", False)),
        })
        seen.add(key)
    return out


def taxonomy_default():
    obj = {"version": 1, "autoGenerate": True, "entryTabs": [], "kinds": {}}
    for kind in ("cards", "books", "videos"):
        obj["kinds"][kind] = {"categories": [], "tags": []}
    return obj


def read_taxonomy():
    obj = read_json_file(TAXONOMY, None)
    if not isinstance(obj, dict):
        obj = {}
    out = taxonomy_default()
    out["autoGenerate"] = bool(obj.get("autoGenerate", True))
    if "entryTabs" in obj:
        out["entryTabs"] = _clean_entry_tabs(obj.get("entryTabs"))
    else:
        out["entryTabs"] = [dict(x) for x in BUILTIN_ENTRY_TABS]
    kinds = obj.get("kinds") if isinstance(obj.get("kinds"), dict) else {}
    for kind in ("cards", "books", "videos"):
        out["kinds"][kind] = _taxonomy_kind_obj(kinds, kind)
    return out


def save_taxonomy(obj):
    if not isinstance(obj, dict):
        raise ValueError("taxonomy must be object")
    clean = taxonomy_default()
    clean["autoGenerate"] = bool(obj.get("autoGenerate", True))
    clean["entryTabs"] = _clean_entry_tabs(obj.get("entryTabs", BUILTIN_ENTRY_TABS))
    kinds = obj.get("kinds") if isinstance(obj.get("kinds"), dict) else {}
    for kind in ("cards", "books", "videos"):
        clean["kinds"][kind] = _taxonomy_kind_obj(kinds, kind)
    with WRITE_LOCK:
        write_json_file(TAXONOMY, clean)
    return clean


def _title_fragments(title):
    title = str(title or "").strip()
    if not title:
        return []
    title = title[:80]
    parts = re.split(r"[\s,，、:：/\\|·\-_（）()《》【\[\].!?！?]+", title)
    frags = []
    for part in parts:
        part = part.strip()
        if len(part) >= 2:
            frags.append(part)
        if re.search(r"[一-龥]", part):
            for n in (2, 3, 4):
                if len(part) >= n:
                    frags.append(part[:n])
    seen = []
    for f in frags:
        if f and f not in seen:
            seen.append(f)
    return seen


def generate_auto_taxonomy():
    """按现有名称/标签做相关性候选标签；总量超过 1000 时只保留与名称重叠的候选。"""
    tax = read_taxonomy()
    def _raw_indexes(names):
        out = []
        for name in names:
            out.extend(read_json_file(DATA / name, []))
        return out
    buckets = {
        "cards": _raw_indexes(["apps-index.json", "cards-index.json", "custom-apps.json", "local-cards.json"]),
        "books": _raw_indexes(["books-index.json", "local-books.json"]),
        "videos": _raw_indexes(["movies-index.json", "shorts-index.json", "local-movies.json", "local-shorts.json"]),
    }
    for kind, records in buckets.items():
        existing = set(tax["kinds"][kind]["tags"])
        name_tokens = []
        tag_tokens = []
        for r in records:
            if not isinstance(r, dict):
                continue
            name_tokens.extend(_title_fragments(r.get("name") or r.get("title")))
            tags = r.get("tags")
            if isinstance(tags, list):
                tag_tokens.extend(str(x).strip() for x in tags if str(x).strip())
            elif isinstance(tags, str):
                tag_tokens.extend(x.strip() for x in re.split(r"[,，、\s]+", tags) if x.strip())
        suggested = []
        suggested_seen = set()
        for token in tag_tokens + name_tokens:
            token = token.strip()
            if token and token not in existing and token not in suggested_seen:
                suggested_seen.add(token)
                suggested.append(token)
        if len(suggested) > 1000:
            name_set = set(name_tokens)
            suggested = [x for x in suggested if x in name_set]
        keep = max(0, 1000 - len(existing))
        tax["kinds"][kind]["tags"] = list(existing) + suggested[:keep]
    return tax


def read_overrides():
    obj = read_json_file(OVERRIDES, {})
    if not isinstance(obj, dict):
        obj = {}
    obj.setdefault("version", 1)
    obj.setdefault("apps", {})
    obj.setdefault("books", {})
    obj.setdefault("movies", {})
    obj.setdefault("shorts", {})
    return obj


def write_overrides(obj):
    write_json_file(OVERRIDES, obj)


# ---------------------------------------------------------------------------
# 视频版权登记、授权门与审计
# ---------------------------------------------------------------------------
_VIDEO_AUDIT_LOCK = threading.Lock()


def _video_config():
    return video_optimizer.load_config(ROOT)


def _read_media_rights_doc():
    obj = read_json_file(MEDIA_RIGHTS, {})
    if not isinstance(obj, dict):
        obj = {}
    if not isinstance(obj.get("items"), dict):
        obj["items"] = {}
    for kind in ("movies", "shorts"):
        if not isinstance(obj["items"].get(kind), dict):
            obj["items"][kind] = {}
    obj.setdefault("version", 1)
    return obj


def _write_media_rights_doc(obj):
    write_json_file(MEDIA_RIGHTS, obj)


def _media_rights_for(kind, item_id):
    if kind not in ("movies", "shorts"):
        return {}
    doc = _read_media_rights_doc()
    raw = (doc.get("items") or {}).get(kind, {}).get(str(item_id))
    return raw if isinstance(raw, dict) else {}


def _video_audit(event, **payload):
    """追加版权/优化审计；不写密钥，不写上游完整 URL。

    返回是否写成功。审计是架构层的记录能力，不因写入失败阻止或取消用户的
    播放、下载、优化、归档等个人操作；失败会落本地日志。
    """
    try:
        entry = {"ts": int(time.time()), "event": str(event or "")}
        for key, value in payload.items():
            if value is not None:
                entry[key] = value
        line = json.dumps(entry, ensure_ascii=False, separators=(",", ":")) + "\n"
        with _VIDEO_AUDIT_LOCK:
            VIDEO_RIGHTS_AUDIT.parent.mkdir(parents=True, exist_ok=True)
            with open(VIDEO_RIGHTS_AUDIT, "a", encoding="utf-8") as fh:
                fh.write(line)
        return True
    except Exception:
        # 审计失败要能反馈给调用方，同时自身不抛异常拖垮主流程；错误落本地日志。
        _log_server_error(RuntimeError("video audit append failed"), tag="video-audit")
        return False


def _media_has_local_file(item, kind=None, item_id=None) -> bool:
    if not isinstance(item, dict):
        return False
    local_files = item.get("localFiles")
    has_metadata = bool(item.get("localPath") or item.get("localImport") or (isinstance(local_files, list) and len(local_files) > 0))
    if not has_metadata:
        return False
    if kind and item_id:
        # “已有本地文件”必须真的在盘上；仅有 localPath 字段但文件已丢失时，
        # 不能凭元数据获得个人使用免确认去覆盖/重新抓取。
        try:
            if local_library:
                record = local_library.local_file_record(kind, str(item_id))
                if record and local_library.resolve_local_file(record):
                    return True
        except Exception:
            pass
        try:
            if resolve_media_local_file(kind, str(item_id)):
                return True
        except Exception:
            pass
        return False
    return True


def _media_rights_gates(normalized, cfg, personal_local=False):
    commercial = bool(cfg.get("commercialUse", True))
    gates = {}
    for use in ("store", "optimize", "download"):
        gate = video_optimizer.rights_gate(
            normalized, use, commercial=commercial,
            personal_local=bool(personal_local and cfg.get("personalUseLocal", True)),
        )
        gates[use] = {"allowed": bool(gate.get("allowed")), "code": gate.get("code"), "message": gate.get("message")}
    return gates


def _media_rights_view(item, kind, cfg=None):
    if not isinstance(item, dict) or not item.get("id"):
        return item
    cfg = cfg or _video_config()
    raw = _media_rights_for(kind, item["id"])
    normalized = video_optimizer.normalize_rights(raw, commercial=bool(cfg.get("commercialUse", True)))
    personal_local = bool(cfg.get("personalUseLocal", True) and _media_has_local_file(item, kind, item.get("id")))
    personal_exempt = personal_local and normalized.get("status") == "unknown"
    item["rights"] = normalized
    item["personalLocalUse"] = personal_exempt
    if personal_exempt:
        item["rightsLabel"] = "本地个人使用（免确认）"
    elif normalized.get("status") == "unknown":
        item["rightsLabel"] = "未登记（可选）"
    else:
        item["rightsLabel"] = normalized.get("statusLabel") or "未登记（可选）"
    item["rightsGate"] = _media_rights_gates(normalized, cfg, personal_local=personal_local)
    return item


def _subtitle_video_path(kind, item_id, episode_id=""):
    if kind not in ("movies", "shorts"):
        return None
    record = local_library.local_file_record(kind, item_id) if local_library else None
    if record:
        path = local_library.resolve_local_file(record)
        if path:
            return path
    return resolve_media_local_file(kind, item_id, episode_id)


def _subtitle_ffmpeg_path():
    cfg = _video_config()
    tools = video_optimizer.discover_tools(ROOT, cfg)
    return tools.get("ffmpeg") if tools.get("available") else None


def _subtitle_sidecars(video_path: Path, ffmpeg: Optional[str]):
    supported = []
    for side in video_subtitles.discover_sidecars(video_path):
        fmt = str(side.get("format") or "").lower()
        if fmt in ("ass", "ssa") and not ffmpeg:
            continue
        supported.append(side)
    return supported


def _subtitle_track_url(kind: str, item_id: str, episode_id: str, track_id: str) -> str:
    return "/api/video-subtitle?" + urlencode({
        "kind": kind, "id": item_id, "ep": episode_id, "track": track_id,
    })


def list_video_subtitles(kind: str, item_id: str, episode_id: str = "") -> dict:
    """列出本地播放文件可用的字幕轨：同名外挂 + FFmpeg 可读的内嵌文本字幕。

    不返回本机绝对路径；字幕内容只通过受保护的 /api/video-subtitle 按需获取。
    """
    video_path = _subtitle_video_path(kind, item_id, episode_id)
    if not video_path:
        return {"ok": False, "error": "local video not found"}
    ffmpeg = _subtitle_ffmpeg_path()
    tracks = []
    sidecars = _subtitle_sidecars(video_path, ffmpeg)
    for index, side in enumerate(sidecars):
        tracks.append({
            "id": f"side:{index}",
            "label": side.get("label") or "默认字幕",
            "language": side.get("language") or "und",
            "source": "sidecar",
            "sourceLabel": side.get("sourceLabel") or "同目录",
            "format": side.get("format") or "",
            "detail": side["path"].name,
            "url": _subtitle_track_url(kind, item_id, episode_id, f"side:{index}"),
        })
    embedded = video_optimizer.list_subtitle_streams(video_path, ROOT, timeout=120)
    for index, stream in enumerate(embedded):
        stream_index = stream.get("streamIndex")
        if stream_index is None:
            continue
        language = str(stream.get("language") or "").strip()
        language_code = video_subtitles.normalize_language(language) if language else "und"
        fallback = f"内嵌字幕 {index + 1}"
        label = str(stream.get("title") or "").strip() or video_subtitles.language_label(language_code, fallback=fallback)
        tracks.append({
            "id": f"embed:{int(stream_index)}",
            "label": label,
            "language": language_code,
            "source": "embedded",
            "sourceLabel": "内嵌",
            "format": str(stream.get("codec") or ""),
            "detail": f"流 #{int(stream_index)}",
            "url": _subtitle_track_url(kind, item_id, episode_id, f"embed:{int(stream_index)}"),
        })
    return {
        "ok": True,
        "tracks": tracks,
        "ffmpegAvailable": bool(ffmpeg),
        "sidecarCount": len(sidecars),
        "embeddedCount": len(embedded),
    }


def _subtitle_track_bytes(kind: str, item_id: str, episode_id: str, track_id: str) -> Optional[bytes]:
    video_path = _subtitle_video_path(kind, item_id, episode_id)
    if not video_path:
        return None
    ffmpeg = _subtitle_ffmpeg_path()
    track_id = str(track_id or "")
    if track_id.startswith("side:"):
        try:
            index = int(track_id.split(":", 1)[1])
        except (TypeError, ValueError):
            return None
        sidecars = _subtitle_sidecars(video_path, ffmpeg)
        if index < 0 or index >= len(sidecars):
            return None
        side = sidecars[index]
        return video_subtitles.vtt_bytes_from_sidecar(
            side["path"], side.get("format") or "", ffmpeg=ffmpeg, timeout=120,
        )
    if track_id.startswith("embed:"):
        try:
            stream_index = int(track_id.split(":", 1)[1])
        except (TypeError, ValueError):
            return None
        return video_optimizer.extract_subtitle_vtt(video_path, stream_index, ROOT, timeout=180)
    return None


def _save_media_rights(kind, ids, raw_rights):
    if kind not in ("movies", "shorts"):
        raise ValueError("kind must be movies/shorts")
    clean_ids = []
    for value in ids or []:
        item_id = str(value or "").strip()
        if not item_id or not SAFE_ID_RE.match(item_id):
            raise ValueError("invalid media id")
        if item_id not in clean_ids:
            clean_ids.append(item_id)
    if not clean_ids:
        raise ValueError("at least one media id is required")
    cfg = _video_config()
    commercial = bool(cfg.get("commercialUse", True))
    normalized = video_optimizer.validate_rights_input(raw_rights, commercial=commercial)
    now = int(time.time())
    stored = {
        "status": normalized["status"],
        "basis": normalized["basis"],
        "license": normalized["license"],
        "licenseUrl": normalized["licenseUrl"],
        "copyrightHolder": normalized["copyrightHolder"],
        "territory": normalized["territory"],
        "validUntil": normalized["validUntil"],
        "notes": normalized["notes"],
        "allowedUses": normalized["allowedUses"],
        "confirmedAt": now,
    }
    _video_audit(
        "rights_save_requested", kind=kind, ids=clean_ids,
        status=stored["status"], allowedUses=stored["allowedUses"],
    )
    doc = _read_media_rights_doc()
    with WRITE_LOCK:
        doc = _read_media_rights_doc()
        group = doc["items"].setdefault(kind, {})
        for item_id in clean_ids:
            group[item_id] = dict(stored)
        doc["updatedAt"] = now
        _write_media_rights_doc(doc)
    _invalidate_admin_caches(kind)
    for item_id in clean_ids:
        _video_audit(
            "rights_saved",
            kind=kind, id=item_id, status=stored["status"],
            allowedUses=stored["allowedUses"], license=stored["license"],
        )
    view = video_optimizer.normalize_rights(stored, commercial=commercial)
    gates = {}
    for use in ("store", "optimize", "download"):
        gate = video_optimizer.rights_gate(view, use, commercial=commercial)
        gates[use] = {"allowed": bool(gate.get("allowed")), "code": gate.get("code"), "message": gate.get("message")}
    return {"rights": view, "rightsGate": gates, "ids": clean_ids}


def _optimization_public(result):
    """只保留可回给前端的优化结论，不暴露本机绝对路径。"""
    keep = (
        "ok", "status", "code", "message", "verified", "mode", "beforeBytes", "afterBytes",
        "savedBytes", "savedRatio", "method", "container", "playable",
    )
    return {key: result.get(key) for key in keep if result.get(key) is not None}


# ---------------------------------------------------------------------------
# FFmpeg 后台任务：不阻塞请求、可查进度、可取消、限并发
# ---------------------------------------------------------------------------
_VIDEO_JOB_LOCK = threading.RLock()
_VIDEO_JOBS = {}
_VIDEO_JOB_QUEUE = queue.Queue()
_VIDEO_JOB_WORKERS = []
_VIDEO_JOB_MAX_HISTORY = 50
_VIDEO_JOB_TEMP_CLEANED = False


def _video_job_public(job):
    if not isinstance(job, dict):
        return None
    out = {key: value for key, value in job.items() if not str(key).startswith("_")}
    return out


def _video_job_trim_locked():
    finished = [
        (job.get("finishedAt") or 0, job_id)
        for job_id, job in _VIDEO_JOBS.items()
        if job.get("status") in ("done", "failed", "cancelled") and (job.get("finishedAt") or 0)
    ]
    if len(_VIDEO_JOBS) <= _VIDEO_JOB_MAX_HISTORY:
        return
    finished.sort()
    for _ts, job_id in finished[: max(0, len(_VIDEO_JOBS) - _VIDEO_JOB_MAX_HISTORY)]:
        _VIDEO_JOBS.pop(job_id, None)


def _video_cleanup_orphan_temps():
    global _VIDEO_JOB_TEMP_CLEANED
    if _VIDEO_JOB_TEMP_CLEANED:
        return
    _VIDEO_JOB_TEMP_CLEANED = True
    try:
        cutoff = time.time() - 24 * 3600
        base = LOCAL_FILES_ROOT / "archive"
        if not base.is_dir():
            return
        for candidate in base.rglob(".*.opt.*.tmp*"):
            try:
                if candidate.is_file() and candidate.stat().st_mtime < cutoff:
                    candidate.unlink()
            except OSError:
                pass
    except Exception:
        pass


def _ensure_video_job_workers(cfg):
    global _VIDEO_JOB_WORKERS
    limit = max(1, min(4, int((cfg or {}).get("maxConcurrentJobs") or 1)))
    with _VIDEO_JOB_LOCK:
        active = [t for t in _VIDEO_JOB_WORKERS if t.is_alive()]
        _VIDEO_JOB_WORKERS = active
        while len(_VIDEO_JOB_WORKERS) < limit:
            worker = threading.Thread(target=_video_job_worker, name="dsh-video-job", daemon=True)
            worker.start()
            _VIDEO_JOB_WORKERS.append(worker)
    _video_cleanup_orphan_temps()


# ---------------------------------------------------------------------------
# AI 超分播放：独立于无损优化；复用 _VIDEO_JOBS 队列/进度/取消/并发
# ---------------------------------------------------------------------------
_UPSCALE_JOB_ACTION = "ai-upscale"


def _upscale_source(kind: str, item_id: str, episode_id: str = ""):
    """解析 AI 超分源文件：本地书库单文件优先，其次在线归档条目的 localFiles。"""
    if kind not in ("movies", "shorts"):
        return None
    iid = str(item_id or "").strip()
    ep = str(episode_id or "").strip()
    if not iid or not SAFE_ID_RE.match(iid):
        return None
    rec = local_library.local_file_record(kind, iid) if local_library else None
    if rec:
        path = local_library.resolve_local_file(rec)
        if path:
            return {"path": path, "owner": "local-library", "episodeId": "", "episodeKey": "main"}
    pool = movies_all() if kind == "movies" else shorts_all()
    item = next((x for x in pool if isinstance(x, dict) and str(x.get("id")) == iid), None)
    if not isinstance(item, dict):
        return None
    local_files = item.get("localFiles") if isinstance(item.get("localFiles"), list) else []
    if local_files:
        chosen = None
        if ep:
            chosen = next((r for r in local_files
                           if isinstance(r, dict) and str(r.get("episodeId") or "") == ep), None)
        if chosen is None and len(local_files) == 1 and isinstance(local_files[0], dict):
            chosen = local_files[0]
        if chosen is None:
            return None
        ep_id = str(chosen.get("episodeId") or "")
        path = resolve_media_local_file(kind, iid, ep_id)
        if not path:
            return None
        return {"path": path, "owner": "media-index",
                "episodeId": (ep_id if ep_id not in ("", "main") else ""),
                "episodeKey": ep_id or "main"}
    path = resolve_media_local_file(kind, iid, ep)
    if not path:
        return None
    ep_id = ep if ep and ep not in ("ep-local", "main") else ""
    return {"path": path, "owner": "media-index", "episodeId": ep_id, "episodeKey": ep_id or "main"}


def _upscale_display_size(width, height):
    try:
        w = int(float(width or 0))
        h = int(float(height or 0))
    except (TypeError, ValueError):
        w = h = 0
    return max(0, min(16384, w)), max(0, min(16384, h))


def _upscale_probe_and_plan(source, width, height):
    probe = video_upscale.probe_source(ROOT, source["path"])
    dw, dh = _upscale_display_size(width, height)
    plan = video_upscale.plan_target(probe.get("width"), probe.get("height"), dw, dh)
    return probe, plan


def _upscale_target_public(plan):
    keys = ("needed", "tier", "tierLabel", "shortEdge", "targetWidth", "targetHeight",
            "displayWidth", "displayHeight", "requiredShort", "reason")
    return {k: plan.get(k) for k in keys}


def _upscale_cache_public(entry, kind: str, item_id: str):
    if not isinstance(entry, dict):
        return {"hit": False}
    q = urlencode({
        "kind": kind, "id": item_id,
        "epk": entry.get("episodeKey") or "main",
        "tier": entry.get("tier") or "",
        "v": entry.get("createdAt") or 0,
    })
    return {
        "hit": True,
        "tier": entry.get("tier"),
        "tierLabel": entry.get("tierLabel"),
        "targetWidth": entry.get("targetWidth"),
        "targetHeight": entry.get("targetHeight"),
        "createdAt": entry.get("createdAt"),
        "expiresAt": entry.get("expiresAt"),
        "size": entry.get("size"),
        "url": "/api/video-upscale/file?" + q,
    }


def _upscale_job_public(job):
    if not isinstance(job, dict):
        return None
    keys = ("id", "kind", "action", "origin", "mode", "ids", "total", "completed",
            "progress", "phase", "status", "message", "cancelRequested", "createdAt",
            "startedAt", "finishedAt", "episode", "tier", "tierLabel", "targetWidth",
            "targetHeight")
    out = {k: job.get(k) for k in keys}
    if isinstance(job.get("items"), list):
        out["items"] = [
            {"id": it.get("id"), "ok": it.get("ok"), "status": it.get("status"),
             "error": it.get("error"), "summary": it.get("summary") if isinstance(it.get("summary"), dict) else {}}
            for it in job["items"] if isinstance(it, dict)
        ]
    return out


def _latest_upscale_job(kind, item_id, episode_id="", tier="", target_width=0,
                        target_height=0, active_only=False):
    with _VIDEO_JOB_LOCK:
        jobs = [job for job in _VIDEO_JOBS.values()
                if isinstance(job, dict) and job.get("action") == _UPSCALE_JOB_ACTION]
    matches = []
    for job in jobs:
        if job.get("kind") != kind:
            continue
        if item_id not in [str(x) for x in (job.get("ids") or [])]:
            continue
        if str(job.get("episode") or "") != str(episode_id or ""):
            continue
        if tier and str(job.get("tier") or "") != str(tier):
            continue
        if target_width and int(job.get("targetWidth") or 0) != int(target_width):
            continue
        if target_height and int(job.get("targetHeight") or 0) != int(target_height):
            continue
        if active_only and job.get("status") not in ("queued", "running", "cancelling"):
            continue
        matches.append(job)
    matches.sort(key=lambda j: j.get("createdAt") or 0, reverse=True)
    return _upscale_job_public(matches[0]) if matches else None


def _upscale_result_public(result):
    if not isinstance(result, dict):
        return {}
    keys = ("ok", "status", "code", "message", "tier", "tierLabel", "targetWidth",
            "targetHeight", "preWidth", "preHeight", "frames", "createdAt", "expiresAt",
            "size", "outputRel", "episodeKey", "episodeId", "modelName")
    return {k: result.get(k) for k in keys if result.get(k) is not None}


def _video_upscale_view(kind: str, item_id: str, episode_id: str = "", width=0, height=0) -> dict:
    try:
        video_upscale.cleanup_expired(ROOT)
    except Exception:
        pass
    model = video_upscale.model_status(ROOT)
    view = {
        "kind": kind, "id": item_id, "episode": str(episode_id or ""), "model": model,
        "source": {"available": False, "reason": ""},
        "target": _upscale_target_public(video_upscale.plan_target(0, 0, 0, 0)),
        "cache": {"hit": False}, "job": None,
    }
    source = _upscale_source(kind, item_id, episode_id)
    if not source:
        view["source"]["reason"] = "该条目没有本地视频文件（AI 超分仅支持本地视频）"
        return view
    view["episode"] = source["episodeId"]
    try:
        probe, plan = _upscale_probe_and_plan(source, width, height)
    except Exception as exc:
        view["source"]["reason"] = str(exc)[:200]
        return view
    view["source"] = {
        "available": True,
        "width": probe.get("width"), "height": probe.get("height"),
        "duration": probe.get("duration"), "fps": probe.get("fps"),
        "episode": source["episodeId"], "episodeKey": video_upscale.episode_slug(source["episodeId"]),
        "owner": source["owner"], "reason": "",
    }
    view["target"] = _upscale_target_public(plan)
    if plan.get("needed"):
        entry = video_upscale.cached_entry(ROOT, item_id, source["episodeId"], plan, source["path"])
        view["cache"] = _upscale_cache_public(entry, kind, item_id)
    view["job"] = _latest_upscale_job(
        kind, item_id, source["episodeId"], tier=plan.get("tier") or "",
        target_width=plan.get("targetWidth") or 0, target_height=plan.get("targetHeight") or 0,
    )
    return view


def _start_video_upscale(kind: str, item_id: str, episode_id: str = "", width=0, height=0) -> dict:
    source = _upscale_source(kind, item_id, episode_id)
    if not source:
        raise ValueError("该条目没有本地视频文件，无法发起 AI 超分")
    probe, plan = _upscale_probe_and_plan(source, width, height)
    model = video_upscale.model_status(ROOT)
    base = {
        "needed": bool(plan.get("needed")),
        "target": _upscale_target_public(plan),
        "source": {"width": probe.get("width"), "height": probe.get("height"),
                   "episode": source["episodeId"], "episodeKey": video_upscale.episode_slug(source["episodeId"])},
        "model": model, "cacheHit": False, "cache": {"hit": False}, "job": None,
    }
    if not plan.get("needed"):
        base["message"] = plan.get("reason") or "源分辨率已满足当前显示"
        return base
    entry = video_upscale.cached_entry(ROOT, item_id, source["episodeId"], plan, source["path"])
    if entry:
        base.update({"cacheHit": True, "cache": _upscale_cache_public(entry, kind, item_id)})
        return base
    if not model.get("available"):
        raise ValueError(model.get("reason") or "AI 超分不可用")
    tier = plan.get("tier") or ""
    active = _latest_upscale_job(kind, item_id, source["episodeId"], tier=tier,
                                 target_width=plan.get("targetWidth") or 0,
                                 target_height=plan.get("targetHeight") or 0, active_only=True)
    if active:
        base["job"] = active
        return base
    job = enqueue_video_job(
        kind, [item_id], action=_UPSCALE_JOB_ACTION, origin="player", mode=_UPSCALE_JOB_ACTION,
        episode=source["episodeId"], target_width=plan.get("targetWidth") or 0,
        target_height=plan.get("targetHeight") or 0, tier=tier,
        tier_label=plan.get("tierLabel") or "", display_width=plan.get("displayWidth") or 0,
        display_height=plan.get("displayHeight") or 0,
    )
    base["job"] = _upscale_job_public(job)
    return base


def upscale_media_item(kind: str, item_id: str, *, episode: str = "", target_width=0,
                       target_height=0, cancel_event=None, progress=None) -> dict:
    """对当前分集执行后台 AI 超分（target_width/height 为播放区物理尺寸）。"""
    source = _upscale_source(kind, item_id, episode)
    if not source:
        return {"ok": False, "status": "failed", "code": "NO_LOCAL_FILE",
                "message": "没有本地视频文件可超分"}
    try:
        probe = video_upscale.probe_source(ROOT, source["path"])
    except Exception as exc:
        return {"ok": False, "status": "failed", "code": "PROBE_FAILED", "message": str(exc)[:200]}
    plan = video_upscale.plan_target(probe.get("width"), probe.get("height"), target_width, target_height)
    if not plan.get("needed"):
        return {"ok": True, "status": "native", "code": "NATIVE_SUFFICIENT",
                "message": plan.get("reason") or "源分辨率已满足当前显示",
                "tier": plan.get("tier") or "", "tierLabel": plan.get("tierLabel") or ""}
    status = video_upscale.model_status(ROOT)
    if not status.get("available"):
        return {"ok": False, "status": "failed", "code": "UPSCALE_UNAVAILABLE",
                "message": status.get("reason") or "AI 超分不可用"}
    if cancel_event is not None and cancel_event.is_set():
        raise video_optimizer.OptimizationCancelled("job cancelled")
    return video_upscale.upscale_file(
        ROOT, source["path"], item_id, source["episodeId"], probe, plan,
        cancel_event=cancel_event, progress=progress,
    )


def enqueue_video_job(kind: str, ids, action: str = "optimize", origin: str = "manual",
                      mode: str = "lossless", episode: str = "", target_width=0,
                      target_height=0, tier: str = "", tier_label: str = "",
                      display_width=0, display_height=0) -> dict:
    if kind not in ("movies", "shorts"):
        raise ValueError("kind must be movies/shorts")
    clean_ids = []
    for raw in ids or []:
        iid = str(raw or "").strip()
        if not iid or not SAFE_ID_RE.match(iid):
            raise ValueError("invalid media id")
        if iid not in clean_ids:
            clean_ids.append(iid)
    if not clean_ids:
        raise ValueError("ids must be non-empty")
    action_name = str(action or "optimize").strip()
    if action_name == _UPSCALE_JOB_ACTION:
        mode = _UPSCALE_JOB_ACTION
    else:
        mode = str(mode or "lossless").strip().lower()
        if mode not in ("lossless", "max-lossless"):
            raise ValueError("mode must be lossless or max-lossless")
    cfg = _video_config()
    if not video_optimizer.tool_status(ROOT).get("available"):
        if action_name == _UPSCALE_JOB_ACTION:
            raise ValueError("本机缺少可用 FFmpeg/UCRT，AI 超分不可用")
        raise ValueError("本机缺少可用 FFmpeg/UCRT，视频优化不可用")
    now = int(time.time())
    job_id = "vjob-" + uuid.uuid4().hex[:12]
    job = {
        "id": job_id,
        "kind": kind,
        "action": action_name,
        "origin": str(origin or "manual"),
        "mode": mode,
        "ids": clean_ids,
        "total": len(clean_ids),
        "completed": 0,
        "progress": 0,
        "phase": "排队",
        "status": "queued",
        "message": "已加入后台队列",
        "cancelRequested": False,
        "createdAt": now,
        "startedAt": None,
        "finishedAt": None,
        "items": [],
    }
    if action_name == _UPSCALE_JOB_ACTION:
        job.update({
            "episode": str(episode or ""),
            "tier": str(tier or ""),
            "tierLabel": str(tier_label or ""),
            "targetWidth": int(target_width or 0),
            "targetHeight": int(target_height or 0),
            "displayWidth": int(display_width or 0),
            "displayHeight": int(display_height or 0),
        })
    with _VIDEO_JOB_LOCK:
        _VIDEO_JOBS[job_id] = job
        _video_job_trim_locked()
    _ensure_video_job_workers(cfg)
    _VIDEO_JOB_QUEUE.put(job_id)
    return _video_job_public(job)


def get_video_job(job_id: str) -> Optional[dict]:
    with _VIDEO_JOB_LOCK:
        job = _VIDEO_JOBS.get(str(job_id or ""))
        return _video_job_public(job) if job else None


def list_video_jobs(limit: int = 20) -> list:
    with _VIDEO_JOB_LOCK:
        jobs = [_video_job_public(job) for job in _VIDEO_JOBS.values()]
    jobs.sort(key=lambda item: item.get("createdAt") or 0, reverse=True)
    return jobs[:max(1, min(100, int(limit or 20)))]


def cancel_video_job(job_id: str) -> Optional[dict]:
    with _VIDEO_JOB_LOCK:
        job = _VIDEO_JOBS.get(str(job_id or ""))
        if not job:
            return None
        job["cancelRequested"] = True
        event = job.get("_cancel")
        if event is not None:
            event.set()
        if job.get("status") == "queued":
            job["status"] = "cancelled"
            job["finishedAt"] = int(time.time())
            job["message"] = "已在排队阶段取消"
            job["phase"] = "已取消"
        elif job.get("status") == "running":
            job["status"] = "cancelling"
            job["phase"] = "正在取消"
            job["message"] = "已请求取消，等待 FFmpeg 结束"
        return _video_job_public(job)


def _video_job_worker():
    while True:
        job_id = _VIDEO_JOB_QUEUE.get()
        job = None
        event = None
        try:
            with _VIDEO_JOB_LOCK:
                job = _VIDEO_JOBS.get(job_id)
                if not job:
                    continue
                if job.get("cancelRequested"):
                    job["status"] = "cancelled"
                    job["finishedAt"] = int(time.time())
                    job["message"] = "已取消"
                    job["phase"] = "已取消"
                    continue
                event = threading.Event()
                job["_cancel"] = event
                job["status"] = "running"
                job["startedAt"] = int(time.time())
                job["phase"] = "准备"
                job["message"] = "后台任务运行中"
            kind = job["kind"]
            ids = list(job["ids"])
            total = max(1, len(ids))
            for index, iid in enumerate(ids):
                if event.is_set():
                    raise video_optimizer.OptimizationCancelled("job cancelled")
                with _VIDEO_JOB_LOCK:
                    job["phase"] = f"处理 {iid}"
                    job["message"] = "处理中"
                def on_progress(fraction, phase, index=index, total=total):
                    with _VIDEO_JOB_LOCK:
                        job["progress"] = round(max(0.0, min(100.0, (index + max(0.0, min(1.0, float(fraction)))) / total * 100.0)), 1)
                        job["phase"] = str(phase or job.get("phase") or "")
                try:
                    if job.get("action") == _UPSCALE_JOB_ACTION:
                        result = upscale_media_item(
                            kind, iid, episode=job.get("episode") or "",
                            target_width=job.get("displayWidth") or job.get("targetWidth") or 0,
                            target_height=job.get("displayHeight") or job.get("targetHeight") or 0,
                            cancel_event=event, progress=on_progress,
                        )
                        entry = {
                            "id": iid,
                            "ok": bool(result.get("ok")),
                            "status": result.get("status") or ("done" if result.get("ok") else "failed"),
                            "summary": _upscale_result_public(result),
                            "items": [],
                        }
                        if not result.get("ok"):
                            entry["error"] = str(result.get("message") or result.get("code") or "AI 超分失败")[:300]
                    else:
                        result = optimize_media_item(
                            kind, iid, mode=job.get("mode") or "lossless",
                            cancel_event=event, progress=on_progress,
                        )
                        entry = {
                            "id": iid,
                            "ok": bool(result.get("ok")),
                            "status": "done",
                            "summary": result.get("summary") or {},
                            "items": result.get("items") or [],
                        }
                except video_optimizer.OptimizationCancelled:
                    raise
                except Exception as exc:
                    entry = {"id": iid, "ok": False, "status": "failed", "error": str(exc)[:300]}
                with _VIDEO_JOB_LOCK:
                    job["items"].append(entry)
                    job["completed"] = index + 1
                    job["progress"] = round((index + 1) / total * 100.0, 1)
            with _VIDEO_JOB_LOCK:
                failed = [item for item in job["items"] if not item.get("ok")]
                job["status"] = "done" if len(failed) < len(job["items"]) else "failed"
                job["message"] = "已完成" if job["status"] == "done" else "全部条目处理失败"
                job["phase"] = "完成" if job["status"] == "done" else "失败"
                job["finishedAt"] = int(time.time())
        except video_optimizer.OptimizationCancelled:
            with _VIDEO_JOB_LOCK:
                if job:
                    job["status"] = "cancelled"
                    job["message"] = "已取消，原文件保留"
                    job["phase"] = "已取消"
                    job["finishedAt"] = int(time.time())
        except Exception as exc:
            _log_server_error(exc, tag="video-job")
            with _VIDEO_JOB_LOCK:
                if job:
                    job["status"] = "failed"
                    job["message"] = "后台任务异常：" + type(exc).__name__
                    job["phase"] = "失败"
                    job["finishedAt"] = int(time.time())
        finally:
            with _VIDEO_JOB_LOCK:
                if job:
                    job.pop("_cancel", None)
            try:
                _VIDEO_JOB_QUEUE.task_done()
            except Exception:
                pass


def read_custom():
    obj = read_json_file(CUSTOM, [])
    return obj if isinstance(obj, list) else []


def write_custom(items):
    write_json_file(CUSTOM, items)


def _coerce_submitted(payload, key, fallback):
    """提交字段存在（含 None/显式空串）按提交值；字段缺失才回落 fallback。

    口径：旧 admin 表单根本不提交该字段时绝不能清空；显式提交空串视为用户清空，
    不强制回退成旧值。
    """
    if isinstance(payload, dict) and key in payload:
        v = payload[key]
        return "" if v is None else v
    return fallback


def _load_existing_detail(app_id, existing_shard):
    """按既有记录分片 / sha1 分片 / id 前缀分片候选顺序查找既有详情文件。

    返回 {"obj": dict|None, "path": Path, "shard": str}；找不到时返回默认分片路径。
    """
    if not _safe_app_id(app_id):
        return {"obj": None, "path": APPS / shard_of(app_id) / f"{app_id}.json", "shard": ""}
    candidates = {existing_shard, shard_of(app_id), app_id[:2]}
    candidates.discard("")
    for _sh in candidates:
        _p = APPS / _sh / f"{app_id}.json"
        if _p.exists():
            try:
                obj = json.loads(_p.read_text(encoding="utf-8"))
                if isinstance(obj, dict):
                    return {"obj": obj, "path": _p, "shard": _sh}
            except Exception:
                obj = None
    return {"obj": None, "path": APPS / (existing_shard or shard_of(app_id)) / f"{app_id}.json",
            "shard": existing_shard or shard_of(app_id)}


# ---------------- #154 模型服务商配置 ----------------
class _StrictRedirectHandler(HTTPRedirectHandler):
    """B-13：跟踪重定向时逐跳校验主机，禁止跳到白名单外的站点。"""

    def __init__(self, host_check):
        self._host_check = host_check

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        host = (urlparse(str(newurl)).hostname or "").lower().rstrip(".")
        if not self._host_check(host):
            raise URLError("redirect to non-allowed host: " + host)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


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


def _log_server_error(exc, tag="server", concise=False):
    # R6-C-N04/N05：未预期异常细节（可能含本地路径/上游目标）落本地 logs/，不回吐前端。
    try:
        LOGS.mkdir(parents=True, exist_ok=True)
        log_path = LOGS / "server-error.log"
        _rotate_log_file(log_path)
        tb = traceback.format_exc()
        if concise:
            # 20261224：远端封面非图片/超时属于可预期失败，只记一行，避免完整堆栈刷满日志。
            entry = "[%s] %s %s: %s\n" % (
                time.strftime("%Y-%m-%d %H:%M:%S"), tag,
                type(exc).__name__, str(exc)[:400])
        else:
            if not tb.strip() or tb.strip().endswith("NoneType: None"):
                tb = "(no active traceback)\n"
            entry = "[%s] %s %s: %s\n%s\n" % (
                time.strftime("%Y-%m-%d %H:%M:%S"), tag,
                type(exc).__name__, str(exc)[:400], tb)
        # 20261215 修复：单条上限 16KB（按字节截断），避免异常堆栈撑爆日志盘。
        data = entry.encode("utf-8", errors="replace")
        if len(data) > 16384:
            data = data[:16384]
        with log_path.open("a", encoding="utf-8", errors="replace") as lf:
            lf.write(data.decode("utf-8", errors="replace"))
    except Exception as e:
        sys.stderr.write("[server-error-fallback] %s: %r\n" % (tag, e))


# ---------------- 模型装载器聚合入口（hub）----------------
# 模型清单与对话统一转发到本机装载器「模型4 · API转发」；失败一律给明确中文错误，
# 不静默返回空列表；日志/异常/响应体不记录上游 Key。

class HubUnreachableError(RuntimeError):
    """装载器聚合入口连不上、非 200 或返回不可用；对外按 502 + 中文原因处理。"""


def _hub_reason(exc):
    reason = getattr(exc, "reason", None)
    if reason is not None:
        return str(reason)
    return str(exc) or type(exc).__name__


def _valid_hub_port(value):
    try:
        port = int(value)
    except (TypeError, ValueError):
        return None
    return port if 1 <= port <= 65535 else None


def _hub_port_from_state():
    """从装载器原子写出的运行状态读取槽位4端口；文件缺失、半截或脏值均返回 None。"""
    try:
        payload = json.loads(HUB_STATE_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None

    port = _valid_hub_port(payload.get("hubPort"))
    if port:
        return port

    slots = payload.get("slots")
    if isinstance(slots, list):
        for slot in slots:
            if not isinstance(slot, dict):
                continue
            if slot.get("idx") == 4 or str(slot.get("kind") or "") == "apihub":
                port = _valid_hub_port(slot.get("port"))
                if port:
                    return port
    return None


def _hub_base_url(force_refresh=False):
    """返回当前 Hub 回环根地址；显式联调环境变量最高优先，否则按状态文件短缓存刷新。"""
    explicit = os.environ.get("DIYAI_HUB_BASE_URL", "").strip().rstrip("/")
    if explicit:
        return explicit

    cache = _HUB_PORT_CACHE
    now = time.monotonic()
    try:
        mtime_ns = HUB_STATE_PATH.stat().st_mtime_ns
    except OSError:
        mtime_ns = None

    expired = force_refresh or now - float(cache.get("checked_at") or 0.0) >= _HUB_PORT_CACHE_TTL
    changed = mtime_ns != cache.get("mtime_ns")
    if expired or changed:
        port = _hub_port_from_state()
        if port:
            cache["port"] = port
        cache["mtime_ns"] = mtime_ns
        cache["checked_at"] = now

    port = _valid_hub_port(cache.get("port")) or HUB_DEFAULT_PORT
    return "http://127.0.0.1:%d" % port


def _hub_request(path, body, method, timeout):
    """向 hub 发一次标准库 urllib 请求，返回解析后的 JSON；失败抛 HubUnreachableError。"""
    url = _hub_base_url() + path
    headers = {"Accept": "application/json"}
    data = None
    if body is not None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = Request(url, data=data, headers=headers, method=method)
    try:
        with urlopen(req, timeout=timeout) as resp:
            status = getattr(resp, "status", 200) or 200
            chunks, size = [], 0
            while True:
                chunk = resp.read(TRANSFER_CHUNK)
                if not chunk:
                    break
                size += len(chunk)
                if size > MAX_PROXY_BODY:
                    raise HubUnreachableError("上游响应体超过上限，已中止")
                chunks.append(chunk)
        raw = b"".join(chunks)
    except HubUnreachableError:
        raise
    except (URLError, HTTPError, OSError, TimeoutError, socket.timeout) as exc:
        raise HubUnreachableError(_hub_reason(exc)) from exc
    if status < 200 or status >= 300:
        raise HubUnreachableError("上游返回状态码 %d" % status)
    try:
        return json.loads(raw.decode("utf-8") or "null")
    except Exception as exc:
        raise HubUnreachableError("上游返回内容不是合法 JSON：%s" % _hub_reason(exc)) from exc


_HUB_KIND_LABELS = {"llm": "大模型", "tts": "语音", "image": "图像", "video": "视频"}


def _hub_group_kind(owned_by, kind):
    # 语音/图像/视频各自成组（前端不与对话模型混排）；llm 与 api 接入同属对话组。
    if kind in ("tts", "image", "video"):
        return kind
    return "chat"


def _hub_group_label(owned_by, kind, slot, gkind):
    if owned_by == "apihub":
        base = "API 接入（槽位4）"
        if gkind == "chat":
            return base
        return base + " · " + _HUB_KIND_LABELS.get(kind, kind or "其他")
    label = _HUB_KIND_LABELS.get(kind, kind or "其他")
    if slot:
        return "本机槽位%s · %s" % (slot, label)
    return "本机 · %s" % label


def _hub_groups(payload):
    """把 hub 的 data 数组按「归属 + 类型」分组：先所有 chat 组，再其它；组内保持上游顺序。

    语音/图像/视频各自成组，前端不与对话模型混排；同一归属下若混有不同类型，
    非对话类型单独成组，避免污染对话组。
    """
    if not isinstance(payload, dict):
        raise HubUnreachableError("上游模型清单格式不正确（不是对象）")
    arr = payload.get("data")
    if not isinstance(arr, list):
        raise HubUnreachableError("上游模型清单缺少 data 数组")
    groups, order = {}, []
    for m in arr:
        if not isinstance(m, dict):
            continue
        mid = str(m.get("id") or "").strip()
        if not mid:
            continue
        owned = str(m.get("owned_by") or "").strip()
        kind = str(m.get("kind") or "llm").strip()
        name = str(m.get("name") or mid).strip() or mid
        gkind = _hub_group_kind(owned, kind)
        if owned == "apihub":
            slot = ""
            gkey = "api" if gkind == "chat" else "api-" + kind
        elif owned.startswith("local-"):
            slot = owned.split("-", 1)[1]
            gkey = owned if gkind == "chat" else owned + "-" + kind
        else:
            gkey, slot = owned or "local", owned
        if gkey not in groups:
            groups[gkey] = {
                "key": gkey,
                "label": _hub_group_label(owned, kind, slot, gkind),
                # groupKind 是前端约定字段（对话/语音/图像/视频分组用）；kind 保留给老调用方，两个值一致
                "groupKind": gkind,
                "kind": gkind,
                "items": [],
            }
            order.append(gkey)
        groups[gkey]["items"].append({
            "id": mid,
            "name": name,
            "type": m.get("type"),
            "source": m.get("source"),
            "slot": m.get("slot"),
        })
    chat = [groups[k] for k in order if groups[k]["kind"] == "chat"]
    other = [groups[k] for k in order if groups[k]["kind"] != "chat"]
    return chat + other


# ---------------- 模型路由持久化与可用性判定 ----------------

def _routes_default():
    return {k: {"model": "", "available": False, "reason": "未设置"} for k in ROUTE_KEYS}


def _load_routes():
    base = _routes_default()
    try:
        if ROUTES_FILE.is_file():
            raw = json.loads(ROUTES_FILE.read_text(encoding="utf-8") or "{}")
            if isinstance(raw, dict):
                for k in ROUTE_KEYS:
                    v = raw.get(k)
                    if isinstance(v, str):
                        base[k]["model"] = v
                    elif isinstance(v, dict) and isinstance(v.get("model"), str):
                        base[k]["model"] = v["model"]
    except Exception:
        pass
    return base


def _save_routes(routes):
    ROUTES_FILE.parent.mkdir(parents=True, exist_ok=True)
    out = {k: routes[k]["model"] for k in ROUTE_KEYS}
    # 20261216（第九轮复检）：改走 write_json_file 原子写（tmp + os.replace）+ WRITE_LOCK，
    # 与同目录其它 JSON 一致，避免并发保存或异常断电写出半截 model-routes.json。
    with WRITE_LOCK:
        write_json_file(ROUTES_FILE, out)


def _hub_list_models():
    """拉取 hub 当前模型清单；返回 (models, error)。失败 error 给中文原因，models 为 None。"""
    try:
        payload = _hub_request(HUB_MODELS_PATH, None, "GET", HUB_TIMEOUT_MODELS)
    except HubUnreachableError as exc:
        return None, _hub_reason(exc)
    arr = payload.get("data") if isinstance(payload, dict) else None
    if not isinstance(arr, list):
        return None, "上游模型清单格式不正确（缺少 data 数组）"
    return arr, ""


def _route_availability(model, models):
    """判定模型 id 当前是否可路由，返回 (available, reason)。

    models 为 hub data 数组；None 表示装载器连不上。清单存在即视为可路由
    （hub 只列 phase=run 的本地槽位与已启用线上配置，停槽后该条会消失）。
    """
    if not model:
        return False, "未设置"
    if models is None:
        return False, "装载器未启动（%s 连不上）" % _hub_base_url()
    for m in models:
        if isinstance(m, dict) and str(m.get("id") or "") == model:
            return True, ""
    if re.match(r"^local\d+:", model):
        return False, "槽位未运行"
    return False, "模型不在装载器清单里"


def _build_route_view(routes, models):
    view = {}
    for k in ROUTE_KEYS:
        model = routes[k]["model"]
        ok, reason = _route_availability(model, models)
        view[k] = {"model": model, "available": ok, "reason": reason}
    return view


_THINK_OPEN_TAGS = ("<thought>", "<thinking>", "<reasoning>")
_THINK_CLOSE_TAGS = ("</thought>", "</thinking>", "</reasoning>")


class _ThinkingStripper:
    """跨帧有状态剥离器：去掉 <thought>/<thinking>/<reasoning> 整块。

    开标签或闭合标签被切到相邻帧时，先暂存尾部；闭合标签出现后再整段丢弃，
    避免把思考内容的半截文字混进正文。
    """

    def __init__(self):
        self._hold = ""
        self._in_thought = False

    @staticmethod
    def _partial_open_suffix(text):
        # text 末尾可能是某个开标签的前缀；返回该前缀长度，没有则 -1。
        for tag in _THINK_OPEN_TAGS:
            for ln in range(1, len(tag)):
                if text.endswith(tag[:ln]):
                    return len(text) - ln
        return -1

    def feed(self, text):
        buf = self._hold + str(text or "")
        self._hold = ""
        out = []
        i, n = 0, len(buf)
        while i < n:
            if self._in_thought:
                close_idx, close_tag = -1, ""
                for tag in _THINK_CLOSE_TAGS:
                    j = buf.find(tag, i)
                    if j >= 0 and (close_idx < 0 or j < close_idx):
                        close_idx, close_tag = j, tag
                if close_idx < 0:
                    self._hold = buf[i:]
                    break
                i = close_idx + len(close_tag)
                self._in_thought = False
            else:
                open_idx, open_tag = -1, ""
                for tag in _THINK_OPEN_TAGS:
                    j = buf.find(tag, i)
                    if j >= 0 and (open_idx < 0 or j < open_idx):
                        open_idx, open_tag = j, tag
                if open_idx < 0:
                    tail = buf[i:]
                    cut = self._partial_open_suffix(tail)
                    if cut >= 0:
                        out.append(tail[:cut])
                        self._hold = tail[cut:]
                    else:
                        out.append(tail)
                    break
                out.append(buf[i:open_idx])
                i = open_idx + len(open_tag)
                self._in_thought = True
        return "".join(out)


def _strip_message(message):
    # 非流式：删 message 上的思考字段，并对正文剥思考块（双保险，hub 已剥过一次）。
    if not isinstance(message, dict):
        return message
    for k in ("reasoning_content", "reasoning", "thinking"):
        message.pop(k, None)
    content = message.get("content")
    if isinstance(content, str):
        message["content"] = _ThinkingStripper().feed(content)
    return message


def _strip_delta(delta, stripper):
    # 流式：删 delta 上的思考字段；content 增量走跨帧有状态剥离器。
    if not isinstance(delta, dict):
        return delta
    for k in ("reasoning_content", "reasoning", "thinking"):
        delta.pop(k, None)
    content = delta.get("content")
    if isinstance(content, str):
        delta["content"] = stripper.feed(content)
    return delta


# ---------------- #153 聊天会话落盘 ----------------
def read_chat_sessions():
    obj = read_json_file(CHAT_SESSIONS, [])
    return obj if isinstance(obj, list) else []


OPENING_PLACEHOLDERS = ("选择一段开场白", "選擇一段开场白", "Choose an opening line", "オープニングを選択")


def _clean_card(c):
    # #156 角色卡上下文：只保留白名单字段；descriptionRaw/description_raw/
    # rawDescription/raw_description/description/summary/desc 等网页正文类字段一律丢弃。
    # questions 为原站建议提问（快捷首条），按字符串白名单收敛后保留。
    # opening 命中占位词表时按空处理，避免占位开场白落库。
    if not isinstance(c, dict):
        return None
    raw_qs = c.get("questions")
    if not isinstance(raw_qs, list):
        raw_qs = []
    questions = [str(x).strip() for x in raw_qs if str(x).strip()][:6]
    opening = str(c.get("opening") or "").strip()
    if opening in OPENING_PLACEHOLDERS:
        opening = ""
    card = {
        "appId": str(c.get("appId") or ""),
        "cardName": str(c.get("cardName") or ""),
        "prePrompt": str(c.get("prePrompt") or ""),
        "worldBook": str(c.get("worldBook") or ""),
        "opening": opening,
        "questions": questions,
    }
    if not any(card.values()):
        return None
    return card


def save_chat_session(obj):
    if not isinstance(obj, dict):
        raise ValueError("body must be object")
    now = int(time.time())
    with PROV_LOCK:
        records = read_chat_sessions()
        sid = str(obj.get("id") or "").strip()
        if sid:
            rec = next((x for x in records if isinstance(x, dict) and str(x.get("id")) == sid), None)
        else:
            rec = None
            sid = "s" + uuid.uuid4().hex[:12]
        if rec is None:
            rec = {"id": sid, "createdAt": now}
            records.append(rec)
        for key in ("appId", "title", "preview", "providerId", "model"):
            if key in obj:
                rec[key] = str(obj.get(key) or "")
        # #179 聊天页模型参数（对齐手机端）：温度/Top-P/Top-K/存在惩罚/频率惩罚/最大长度/附加系统提示词
        param_keys = ("temperature", "top_p", "top_k", "presence_penalty",
                      "frequency_penalty", "max_tokens", "systemPrompt")
        raw_params = obj.get("params")
        if isinstance(raw_params, dict):
            params = {}
            for pk in param_keys:
                pv = raw_params.get(pk)
                if pk == "systemPrompt":
                    params[pk] = str(pv or "")
                elif pv is not None and str(pv).strip() != "":
                    try:
                        params[pk] = float(pv) if "." in str(pv) else int(pv)
                    except (TypeError, ValueError):
                        params[pk] = pv
            rec["params"] = params
        msgs = obj.get("messages")
        if isinstance(msgs, list):
            clean = []
            # R2-B-11：消息条数封顶；单条文本与备选回复列表分别截断/限长，脏长文不进会话 JSON。
            for m in msgs[:MAX_CHAT_MESSAGES]:
                if isinstance(m, dict):
                    entry = {
                        "role": str(m.get("role") or "user"),
                        "text": str(m.get("text") or "")[:MAX_CHAT_MSG_TEXT],
                        "kind": str(m.get("kind") or ""),
                        "ts": _safe_ts(m.get("ts"), now),
                    }
                    # #178 消息树/重发/多版本所需的元数据：稳定 id、父节点、备选回复列表与当前版本下标
                    if m.get("id"):
                        entry["id"] = str(m.get("id"))
                    if m.get("parentId"):
                        entry["parentId"] = str(m.get("parentId"))
                    if isinstance(m.get("alts"), list) and m["alts"]:
                        entry["alts"] = [
                            {
                                "id": str(a.get("id") or ""),
                                "text": str(a.get("text") or "")[:MAX_CHAT_MSG_TEXT],
                                "ts": _safe_ts(a.get("ts"), now),
                            }
                            for a in m["alts"][:MAX_CHAT_ALTS] if isinstance(a, dict)
                        ]
                    if m.get("altIdx") is not None:
                        try:
                            entry["altIdx"] = int(m.get("altIdx"))
                        except (TypeError, ValueError):
                            entry["altIdx"] = 0
                    clean.append(entry)
            rec["messages"] = clean
        if "card" in obj:
            cleaned = _clean_card(obj.get("card"))
            if cleaned is None:
                rec.pop("card", None)
            else:
                rec["card"] = cleaned
        rec["updatedAt"] = now
        write_json_file(CHAT_SESSIONS, records)
    return rec


def delete_chat_session(sid):
    sid = str(sid or "").strip()
    if not sid:
        raise ValueError("id is required")
    with PROV_LOCK:
        records = [x for x in read_chat_sessions() if str(x.get("id")) != sid]
        write_json_file(CHAT_SESSIONS, records)


def shard_of(i):
    return hashlib.sha1(str(i).encode("utf-8")).hexdigest()[:2]


def split_terms(v):
    if isinstance(v, list):
        return [str(x).strip() for x in v if str(x).strip()]
    return [x.strip() for x in re.split(r"[,，、;；\s]+", str(v or "")) if x.strip()]


def _image_magic_ext(raw: bytes) -> str:
    """R2-B-10：按文件头魔数识别真实图片格式；识别不出返回空串。"""
    if raw[:3] == b"\xff\xd8\xff":
        return "jpg"
    if raw[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if raw[:4] == b"GIF8":
        return "gif"
    if raw[:4] == b"RIFF" and raw[8:12] == b"WEBP":
        return "webp"
    return ""


def decode_cover(data_url, app_id):
    if not data_url:
        return ""
    m = re.match(r"^data:(image/(?:png|jpeg|jpg|webp));base64,(.+)$", str(data_url), re.I | re.S)
    if not m:
        return ""
    b64 = m.group(2)
    # R2-B-10：解码前先按字符长度预截断，超长直接拒绝，避免超大 b64 撑爆解码内存。
    if len(b64) > 16 * 1024 * 1024:
        raise ValueError("cover too large")
    try:
        raw = base64.b64decode(b64)
    except Exception:
        raise ValueError("cover not decodable")
    if len(raw) > 12 * 1024 * 1024:
        raise ValueError("cover too large")
    # R2-B-10：校验图片魔数，非图片字节不落盘、不回吐。
    ext = _image_magic_ext(raw)
    if not ext:
        raise ValueError("cover is not a recognized image")
    dest = COVERS_APPS / shard_of(app_id) / f"{app_id}.{ext}"
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(raw)
    return dest.relative_to(ROOT).as_posix()


# B2-P1-002：旧后台扁平字段 → rp 字段映射（rp 键: (app camel 键, model_config snake 键)）
_LEGACY_RP_FLAT_MAP = {
    "ais": (("ais",), ("ais",)),
    "aisDraft": (("aisDraft",), ("ais_draft",)),
    "aiCount": (("aiCount",), ("ai_count",)),
    "extraAiCount": (("extraAiCount",), ("extra_ai_count",)),
    "groupAiEnabled": (("groupAiEnabled",), ("group_ai_enabled",)),
    "voiceName": (("voiceName",), ("voice_name",)),
    "voiceData": (("voiceData",), ("voice_data",)),
    "narratorOn": (("narratorOn", "narrator"), ("narrator_on",)),
    "statusOn": (("statusOn", "status"), ("status_on",)),
}


def _merge_legacy_card_rp(card_in, app_in, detail_in, model_in, name):
    """把旧后台扁平槽位/语音字段归一化合并进 card.mods[0].rp。

    优先级：显式提交的 detail.card.mods[0].rp > 既有详情 rp；扁平 app/model 字段
    仅在提交携带该键时覆盖（缺失/None 保留既有 rp，显式空值按提交值）。
    不破坏既有 mod 的 prompt/worldbook 等其它字段。
    """
    card = dict(card_in) if isinstance(card_in, dict) else {}
    mods = card.get("mods") if isinstance(card.get("mods"), list) else []

    submitted_card = detail_in.get("card") if isinstance(detail_in.get("card"), dict) else None
    base_rp = None
    structured_rp_provided = False
    if isinstance(submitted_card, dict):
        smods = submitted_card.get("mods") if isinstance(submitted_card.get("mods"), list) else []
        if smods and isinstance(smods[0].get("rp"), dict):
            base_rp = dict(smods[0]["rp"])
            structured_rp_provided = True
    if base_rp is None:
        if mods and isinstance(mods[0].get("rp"), dict):
            base_rp = dict(mods[0]["rp"])
    rp = dict(base_rp or {})

    # 显式结构化 rp 优先：不再用扁平 app/model 字段覆盖其键。
    if structured_rp_provided:
        if card_formats is not None:
            rp = card_formats.normalize_rp_ais(rp)
        if mods:
            mods[0] = dict(mods[0])
            mods[0]["rp"] = rp
        else:
            mods = [{"id": "", "name": name, "rp": rp}]
        card["mods"] = mods
        return card

    for rp_key, (camel_keys, snake_keys) in _LEGACY_RP_FLAT_MAP.items():
        value = None
        found = False
        for k in camel_keys:
            if k in app_in:
                value = app_in[k]
                found = True
                break
        if not found:
            for k in snake_keys:
                if k in model_in:
                    value = model_in[k]
                    found = True
                    break
        if found:
            rp[rp_key] = "" if value is None else value

    if card_formats is not None:
        rp = card_formats.normalize_rp_ais(rp)

    if mods:
        mods[0] = dict(mods[0])
        mods[0]["rp"] = rp
    else:
        mods = [{"id": "", "name": name, "rp": rp}]
    card["mods"] = mods
    return card


def save_custom(payload):
    app_in = payload.get("app") or {}
    detail_in = payload.get("detail") or {}
    if not isinstance(app_in, dict) or not isinstance(detail_in, dict):
        raise ValueError("app/detail must be objects")
    name = str(app_in.get("name") or "").strip()
    if not name:
        raise ValueError("name is required")

    app_id = str(app_in.get("id") or ("local-" + uuid.uuid4().hex[:16]))
    if not _safe_app_id(app_id):
        raise ValueError("bad id")

    # R2-B-09 / B 继承：既有索引记录与既有详情在同一把写锁内读取，
    # “读既有详情 → 合并提交值 → 写详情 + 写索引”全程不被并发旧快照覆盖。
    with WRITE_LOCK:
        existing_app = next((x for x in read_custom() if isinstance(x, dict) and str(x.get("id")) == app_id), None)
        existing_shard = str(existing_app.get("shard")) if isinstance(existing_app, dict) and existing_app.get("shard") else ""
        existing = _load_existing_detail(app_id, existing_shard)
        existing_detail = existing["obj"]
        detail_path = existing["path"]
        app_shard = existing["shard"] or existing_shard or shard_of(app_id)

        ed_app = (existing_detail.get("apps") or {}) if isinstance(existing_detail, dict) else {}
        ed_model = (existing_detail.get("model_config") or {}) if isinstance(existing_detail, dict) else {}

        created = app_in.get("created")
        try:
            created = int(created)
        except Exception:
            created = int(time.time())
        if created <= 0:
            created = int(time.time())

        # 封面解码放在写锁内：解码失败/异常不留下锁外孤儿封面。
        cover_path = ""
        if payload.get("coverData"):
            cover_path = decode_cover(payload.get("coverData"), app_id)
        elif app_in.get("cover"):
            raw_cover = str(app_in.get("cover")).replace("\\", "/")
            # B-25：本地 cover 字段只存本地相对路径；远端 URL 归入 coverRemote，避免后台拼出破损 src。
            if re.match(r"^https?:", raw_cover, re.I):
                if not str(app_in.get("coverRemote") or ""):
                    app_in["coverRemote"] = raw_cover
            else:
                # N9：本地相对路径先规范化并断言在 covers/ 目录内；越界路径丢弃，不落库。
                cover_path = _safe_local_cover(raw_cover)

        tags = split_terms(app_in.get("tags"))
        search_terms = split_terms(app_in.get("searchTerms"))

        detail_app_in = detail_in.get("apps") if isinstance(detail_in.get("apps"), dict) else {}
        model_in = detail_in.get("model_config") if isinstance(detail_in.get("model_config"), dict) else {}

        def _model_field(camel, snake):
            # 继承链：扁平提交 app_in.camel > detail_in.model_config.snake > 既有详情.model_config.snake
            if camel in app_in:
                return "" if app_in[camel] is None else str(app_in[camel])
            if snake in model_in:
                return "" if model_in[snake] is None else str(model_in[snake])
            return str(ed_model.get(snake) or "")

        # 以既有 model_config 为底，保留 admin/creator 未提交的扩展字段（如结构化 worldbook）。
        model = dict(ed_model) if isinstance(ed_model, dict) else {}
        model.update({
            "pre_prompt": _model_field("prePrompt", "pre_prompt"),
            "world_book": _model_field("worldBook", "world_book"),
            "built_in_css": _model_field("builtInCss", "built_in_css"),
            "bg_image": _model_field("bgImage", "bg_image"),
            "bg_mobile": _model_field("bgMobile", "bg_mobile"),
            "opening": _model_field("opening", "opening"),
        })
        for _mk, _mv in model_in.items():
            if _mk not in model:
                model[_mk] = _mv
        model["opening_statement"] = _coerce_submitted(
            model_in, "opening_statement", ed_model.get("opening_statement") or model["opening"])
        # 备选开场白：显式提交（含空数组清空）优先；未提交时继承既有归一化 card / model_config。
        _sub_card = detail_in.get("card") if isinstance(detail_in.get("card"), dict) else {}
        _sub_mods = _sub_card.get("mods") if isinstance(_sub_card.get("mods"), list) else []
        _sub_rp = _sub_mods[0].get("rp") if _sub_mods and isinstance(_sub_mods[0], dict) and isinstance(_sub_mods[0].get("rp"), dict) else {}
        _sub_char = _sub_card.get("character") if isinstance(_sub_card.get("character"), dict) else {}
        _ex_card = existing_detail.get("card") if isinstance(existing_detail, dict) and isinstance(existing_detail.get("card"), dict) else {}
        _ex_mods = _ex_card.get("mods") if isinstance(_ex_card.get("mods"), list) else []
        _ex_rp = _ex_mods[0].get("rp") if _ex_mods and isinstance(_ex_mods[0], dict) and isinstance(_ex_mods[0].get("rp"), dict) else {}
        _ex_char = _ex_card.get("character") if isinstance(_ex_card.get("character"), dict) else {}
        _alt_keys = ("alternate_greetings", "alternateGreetings", "greetings")
        _alt_found = False
        _alt_value = None
        for _src in (_sub_char, _sub_rp, _sub_card, model_in, app_in):
            if not isinstance(_src, dict):
                continue
            for _k in _alt_keys:
                if _k in _src and _src.get(_k) is not None:
                    _alt_found, _alt_value = True, _src.get(_k)
                    break
            if _alt_found:
                break
        if _alt_found:
            _alts = card_formats.normalize_alternate_greetings(_alt_value, model["opening_statement"]) if card_formats is not None else []
        else:
            _alts = card_formats.find_alternate_greetings(
                _ex_char, _ex_rp, _ex_card, ed_model, primary=model["opening_statement"]) if card_formats is not None else []
        model["alternate_greetings"] = list(_alts or [])
        # snake 镜像键保留（旧编辑器/rawJson 兼容）
        for _k in ("ais", "ai_count", "chat_ai", "group_ai_enabled", "ais_draft", "extra_ai_count",
                   "voice_name", "voice_data", "narrator", "narrator_on", "status_on", "status", "dyn", "dynamic"):
            if _k in model_in:
                model[_k] = model_in[_k]

        # description / descriptionRaw 继承链：app_in > detail_in.apps > 既有详情.apps > 既有详情顶层
        description = _coerce_submitted(app_in, "description", None)
        if description is None:
            description = _coerce_submitted(detail_app_in, "description", None)
        if description is None:
            description = str(ed_app.get("description") or "")
        description_raw = _coerce_submitted(app_in, "descriptionRaw", None)
        if description_raw is None:
            description_raw = _coerce_submitted(detail_app_in, "descriptionRaw", None)
        if description_raw is None:
            description_raw = str(ed_app.get("descriptionRaw") or "")
            if isinstance(existing_detail, dict):
                description_raw = str(existing_detail.get("descriptionRaw") or description_raw)

        app = {
            "id": app_id,
            "shard": app_shard,
            "name": name[:200],
            "author": str(app_in.get("author") or "")[:120],
            "summary": str(app_in.get("summary") or "")[:2000],
            "tags": tags,
            "searchTerms": " ".join(search_terms),
            "type": int(_sort_num(app_in.get("type"), 1)),
            "category": str(app_in.get("category") or ""),
            "score": _sort_num(app_in.get("score")),
            "players": int(_sort_num(app_in.get("players"))),
            "likes": int(_sort_num(app_in.get("likes"))),
            "rating": _sort_num(app_in.get("rating")),
            "created": created,
            "preLength": int(_sort_num(app_in.get("preLength"))),
            "worldBookLength": int(_sort_num(app_in.get("worldBookLength"))),
            "isPublic": True,
            "ageRating": app_in.get("ageRating") or 0,
            "coverRemote": str(app_in.get("coverRemote") or ""),
            "coverTiny": "",
            "cover": cover_path,
            "custom": True,
            "hidden": bool(app_in.get("hidden")),
            "note": str(app_in.get("note") or "")[:4000],
            "description": description,
            "descriptionRaw": description_raw,
            "opening": model["opening"],
            "prePrompt": model["pre_prompt"],
            "worldBook": model["world_book"],
            "builtInCss": model["built_in_css"],
            "bgImage": model["bg_image"],
            "bgMobile": model["bg_mobile"],
        }

        for _k in ("ais", "aiCount", "chatAi", "groupAiEnabled", "aisDraft", "extraAiCount",
                   "interactiveStarter", "starter",
                   "voiceName", "voiceData", "narrator", "narratorOn", "statusOn", "status", "dyn", "dynamic"):
            if _k in app_in:
                app[_k] = app_in[_k]

        # 以既有详情为底合并提交内容，保留未在 admin/creator 表单里出现的未知顶层字段。
        detail = dict(existing_detail) if isinstance(existing_detail, dict) else {}
        detail.update(dict(detail_in))
        detail_app = dict(detail.get("apps") or {})
        detail_app.update({
            "id": app_id,
            "name": app["name"],
            "account_name": app["author"],
            "author": app["author"],
            "summary": app["summary"],
            "description": description,
            "descriptionRaw": description_raw,
            "tags": tags,
            "type": app["type"],
            "created_at": created,
            "is_public": True,
        })
        for _k in ("ais", "aiCount", "chatAi", "groupAiEnabled", "aisDraft", "extraAiCount",
                   "interactiveStarter", "starter",
                   "voiceName", "voiceData", "narrator", "narratorOn", "statusOn", "status", "dyn", "dynamic"):
            if _k in app_in:
                detail_app[_k] = app_in[_k]
        detail["apps"] = detail_app
        detail["model_config"] = model
        detail["tags"] = tags
        detail["author"] = detail.get("author") or {"name": app["author"]}

        # card 块继承：payload 显式携带 card（dict）以入参为准；否则从既有详情继承
        # mods/character/rawJson，避免旧 admin 表单只回传扁平字段时裁掉制作器开局器与原始数据。
        if isinstance(detail.get("card"), dict):
            detail["card"] = detail["card"]
        elif isinstance(existing_detail, dict) and isinstance(existing_detail.get("card"), dict):
            detail["card"] = dict(existing_detail["card"])

        for _k in ("interactiveStarter", "starter"):
            if _k not in detail and isinstance(existing_detail, dict) and isinstance(existing_detail.get(_k), dict):
                detail[_k] = dict(existing_detail[_k])

        # B2-P1-002：扁平槽位/语音字段并入 card.mods[0].rp（复用归一化闭合计数）
        detail["card"] = _merge_legacy_card_rp(
            detail.get("card"), app_in, detail_in, model_in, name)
        _card_alt = dict(detail.get("card") or {})
        _char_alt = dict(_card_alt.get("character") or {}) if isinstance(_card_alt.get("character"), dict) else {}
        _char_alt["alternateGreetings"] = list(_alts or [])
        _card_alt["character"] = _char_alt
        _mods_alt = _card_alt.get("mods") if isinstance(_card_alt.get("mods"), list) else []
        if _mods_alt and isinstance(_mods_alt[0], dict):
            _m0 = dict(_mods_alt[0])
            _rp0 = dict(_m0.get("rp") or {}) if isinstance(_m0.get("rp"), dict) else {}
            _rp0["alternateGreetings"] = list(_alts or [])
            _m0["rp"] = _rp0
            _mods_alt = [ _m0 ] + list(_mods_alt[1:])
            _card_alt["mods"] = _mods_alt
        detail["card"] = _card_alt

        # admin 结构化世界书（detail.model_config.worldbook 或 detail.worldbook 数组）：
        # 归一化后同步写入 detail.card.mods[0].worldbook、detail.worldbook 与 model_config.worldbook，
        # 与 creator 的 mod.worldbook 口径一致；未提交时不覆盖既有结构化数组（旧纯文本卡保持原样）。
        _sub_wb = None
        if isinstance(model_in.get("worldbook"), list):
            _sub_wb = model_in.get("worldbook")
        elif isinstance(detail_in.get("worldbook"), list):
            _sub_wb = detail_in.get("worldbook")
        elif isinstance(app_in.get("worldbook"), list):
            _sub_wb = app_in.get("worldbook")
        if _sub_wb is not None:
            if worldbook_store is not None:
                _wb_entries = worldbook_store.normalize_entries(_sub_wb)
            elif card_formats is not None:
                _wb_entries = card_formats._mod_worldbook_entries(_sub_wb) if hasattr(card_formats, "_mod_worldbook_entries") else list(_sub_wb)
            else:
                _wb_entries = list(_sub_wb)
            detail["worldbook"] = _wb_entries
            if isinstance(detail.get("model_config"), dict):
                detail["model_config"]["worldbook"] = _wb_entries
            _card_wb = dict(detail.get("card") or {})
            _mods_wb = _card_wb.get("mods") if isinstance(_card_wb.get("mods"), list) else []
            if _mods_wb and isinstance(_mods_wb[0], dict):
                _m0_wb = dict(_mods_wb[0])
                _m0_wb["worldbook"] = _wb_entries
                _card_wb["mods"] = [_m0_wb] + list(_mods_wb[1:])
            else:
                _card_wb["mods"] = [{
                    "id": "", "name": name, "layer": "prompt", "mode": "roleplay",
                    "rp": {}, "worldbook": _wb_entries,
                }]
            detail["card"] = _card_wb
        elif isinstance(detail.get("model_config"), dict):
            # 未提交结构化数组时继承既有结构化世界书（旧纯文本卡没有该字段则保持原样）。
            _ex_wb = None
            if isinstance(ed_model.get("worldbook"), list):
                _ex_wb = ed_model.get("worldbook")
            elif isinstance(existing_detail, dict) and isinstance(existing_detail.get("worldbook"), list):
                _ex_wb = existing_detail.get("worldbook")
            else:
                _ex_mods_wb = ((_ex_card.get("mods") or [{}])[0] if _ex_card.get("mods") else {})
                if isinstance(_ex_mods_wb, dict) and isinstance(_ex_mods_wb.get("worldbook"), list):
                    _ex_wb = _ex_mods_wb.get("worldbook")
            if _ex_wb is not None:
                detail["model_config"]["worldbook"] = _ex_wb

        if description_raw:
            detail["descriptionRaw"] = description_raw
        app["preLength"] = len(model["pre_prompt"]) or int(_sort_num(app_in.get("preLength")))
        app["worldBookLength"] = len(model["world_book"]) or int(_sort_num(app_in.get("worldBookLength")))

        write_json_file(detail_path, detail)
        items = [x for x in read_custom() if isinstance(x, dict) and x.get("id") != app_id]
        items.insert(0, app)
        write_custom(items)
    return app


def _remove_from_json_list(path, item_id):
    """从 JSON 数组文件里按 id 删除条目；文件不存在或不是数组时不动。"""
    items = read_json_file(path, [])
    if not isinstance(items, list):
        return 0
    kept = [x for x in items if not (isinstance(x, dict) and str(x.get("id")) == item_id)]
    if len(kept) == len(items):
        return 0
    write_json_file(path, kept)
    return len(items) - len(kept)


def _remove_many_from_json_list(path, item_ids):
    """按 id 集合批量删除数组条目；只重写一次文件。"""
    dead = {str(x) for x in (item_ids or [])}
    if not dead:
        return 0
    items = read_json_file(path, [])
    if not isinstance(items, list):
        return 0
    kept = [x for x in items if not (isinstance(x, dict) and str(x.get("id")) in dead)]
    if len(kept) == len(items):
        return 0
    write_json_file(path, kept)
    return len(items) - len(kept)


_PAGE_CACHE_SPEC = {"apps": ("apps-pages", "apps"), "books": ("book-pages", "books")}


def _scrub_cached_pages(kind, item_id):
    """把条目从抓取页缓存里删掉，避免“重建索引”时从旧页面把它复活。"""
    spec = _PAGE_CACHE_SPEC.get(kind)
    if not spec:
        return 0
    root = DATA / spec[0]
    key = spec[1]
    if not root.is_dir():
        return 0
    changed = 0
    for p in sorted(root.rglob("page-*.json")):
        obj = read_json_file(p, None)
        if not isinstance(obj, dict):
            continue
        rows = obj.get(key)
        if not isinstance(rows, list):
            continue
        kept = [x for x in rows if not (isinstance(x, dict) and str(x.get("id")) == item_id)]
        if len(kept) == len(rows):
            continue
        obj[key] = kept
        write_json_file(p, obj)
        changed += 1
    return changed


def _scrub_section_groups(item_id):
    """删除角色卡后同步移出分区成员，避免分区数量继续算着已删除的卡。"""
    path = DATA / "section-groups.json"
    obj = read_json_file(path, None)
    if obj is None:
        return 0
    groups = obj.get("groups") if isinstance(obj, dict) else obj
    if not isinstance(groups, list):
        return 0
    changed = 0
    for g in groups:
        if not isinstance(g, dict):
            continue
        ids = g.get("appIds")
        if not isinstance(ids, list):
            continue
        kept = [x for x in ids if str(x) != item_id]
        if len(kept) != len(ids):
            g["appIds"] = kept
            g["count"] = len(kept)
            changed += 1
    if changed:
        write_json_file(path, obj)
    return changed


def _remove_local_record(kind, item_id):
    """本地导入条目：清索引和书库归档副本，不碰用户导入目录里的原文件。"""
    if local_library is None:
        return False
    try:
        return bool(local_library.remove_item(kind, item_id).get("removed"))
    except Exception:
        return False


def _remove_play_history(kind, item_id):
    """清掉“正在播放/继续阅读”记录，避免删除后还留一条打不开的入口。"""
    hist = _play_history_obj()
    bucket = hist.get(kind)
    if isinstance(bucket, dict) and item_id in bucket:
        bucket.pop(item_id, None)
        write_json_file(PLAY_HISTORY, hist)
        return True
    return False


def _remove_local_records(kind, item_ids):
    if local_library is None:
        return 0
    try:
        return int(local_library.remove_items(kind, item_ids).get("removed") or 0)
    except Exception:
        return 0


def delete_custom(app_id, delete_files=True):
    app_id = str(app_id or "").strip()
    if not SAFE_ID_RE.match(app_id):
        raise ValueError("bad id")
    # B-09：连带清理详情 JSON 与封面文件，避免磁盘残留孤儿被扫描脚本复活。
    sh = shard_of(app_id)
    orphan_paths = [APPS / sh / f"{app_id}.json"]
    orphan_paths.extend(COVERS_APPS / sh / f"{app_id}.{ext}" for ext in
                        ("gif", "webp", "png", "jpg", "jpeg", "avif"))
    with WRITE_LOCK:
        items = [x for x in read_custom() if isinstance(x, dict) and x.get("id") != app_id]
        write_custom(items)
        # 同一个 id 理论上不会同时在归档索引里，但删除必须覆盖所有来源，不能只删自建列表。
        _remove_from_json_list(DATA / "apps-index.json", app_id)
        _remove_from_json_list(CARDS_INDEX, app_id)
    _remove_local_record("cards", app_id)
    _remove_play_history("cards", app_id)
    _scrub_cached_pages("apps", app_id)
    _scrub_section_groups(app_id)
    if delete_files:
        for p in orphan_paths:
            try:
                if p.is_file():
                    p.unlink()
            except OSError:
                pass
    return True


_MEDIA_INDEX = {
    "movies": DATA / "movies-index.json",
    "shorts": DATA / "shorts-index.json",
}
_MEDIA_DETAIL_ROOT = {"movies": ROOT / "movies", "shorts": ROOT / "shorts"}
_MEDIA_COVER_ROOT = {"movies": ROOT / "covers" / "movies", "shorts": ROOT / "covers" / "shorts"}
_MEDIA_EXTS = ("gif", "webp", "png", "jpg", "jpeg", "avif")


def _is_custom_app(app_id):
    app_id = str(app_id or "")
    return any(isinstance(c, dict) and str(c.get("id")) == app_id for c in read_custom())


def delete_media(kind, item_id, delete_files=True):
    """从影视/短视频索引移除条目；delete_files=True 时连带清理详情、封面、覆写与发现索引。"""
    if kind not in ("movies", "shorts"):
        raise ValueError("bad media kind")
    item_id = str(item_id or "").strip()
    if not SAFE_ID_RE.match(item_id):
        raise ValueError("bad media id")
    idx_path = _MEDIA_INDEX[kind]
    with WRITE_LOCK:
        existing = read_json_file(idx_path, [])
        if not isinstance(existing, list):
            existing = []
        target = next((x for x in existing if isinstance(x, dict) and str(x.get("id")) == item_id), None)
        remaining = [x for x in existing if not (isinstance(x, dict) and str(x.get("id")) == item_id)]
        write_json_file(idx_path, remaining)
        # 发现索引是 build-index 的输入；只删上架索引的话，点一次“重建索引”就会把它复活。
        web_path = DATA / ("movies-web.json" if kind == "movies" else "shorts-web.json")
        _remove_from_json_list(web_path, item_id)
        ov = read_overrides()
        # 只清当前类型的覆写；同一个 id 在影视/短视频两边都有时不能误删另一边的设置。
        if item_id in (ov.get(kind) or {}):
            ov[kind].pop(item_id, None)
            write_overrides(ov)
        # 连带清掉播放历史 / 正在播放记录，避免失效条目残留进书架与“正在播放”。
        hist = _play_history_obj()
        if hist.get(kind) and item_id in hist[kind]:
            hist[kind].pop(item_id, None)
            write_json_file(PLAY_HISTORY, hist)
    _remove_local_record(kind, item_id)
    if delete_files:
        shards = {str(target.get("shard") or "") if isinstance(target, dict) else "", shard_of(item_id)}
        for shard in [s for s in shards if s]:
            orphans = [_MEDIA_DETAIL_ROOT[kind] / shard / f"{item_id}.json"]
            orphans.extend(_MEDIA_COVER_ROOT[kind] / shard / f"{item_id}.{ext}" for ext in _MEDIA_EXTS)
            for p in orphans:
                try:
                    if p.is_file():
                        p.unlink()
                except OSError:
                    pass
    return True


_BOOKS_DETAIL_ROOT = ROOT / "books"
_BOOKS_COVER_ROOT = ROOT / "covers" / "books"


def delete_archived(kind, item_id, delete_files=True):
    """归档角色卡 / 小说：索引、详情、封面、覆写、页缓存一次清干净。

    删除就是删除，不留 hidden 占位——索引里不再有这一条，重新抓取才会回来。
    同一 id 可能同时出现在归档索引和站外角色卡索引里，两个都要删；否则
    前台按 cards-index 重新合并后，卡还会出现。
    """
    if kind not in ("apps", "books"):
        raise ValueError("bad archived kind")
    item_id = str(item_id or "").strip()
    if not SAFE_ID_RE.match(item_id):
        raise ValueError("bad archived id")
    idx_path = DATA / ("apps-index.json" if kind == "apps" else "books-index.json")
    detail_root = APPS if kind == "apps" else _BOOKS_DETAIL_ROOT
    cover_root = COVERS_APPS if kind == "apps" else _BOOKS_COVER_ROOT
    with WRITE_LOCK:
        existing = read_json_file(idx_path, [])
        if not isinstance(existing, list):
            existing = []
        target = next((x for x in existing
                       if isinstance(x, dict) and str(x.get("id")) == item_id), None)
        remaining = [x for x in existing
                     if not (isinstance(x, dict) and str(x.get("id")) == item_id)]
        write_json_file(idx_path, remaining)
        if kind == "apps":
            _remove_from_json_list(CARDS_INDEX, item_id)
            # 自建卡列表是第三个来源；删除归档卡时顺手清掉同名残留。
            original_customs = read_custom()
            customs = [x for x in original_customs
                       if not (isinstance(x, dict) and str(x.get("id")) == item_id)]
            if len(customs) != len(original_customs):
                write_custom(customs)
        ov = read_overrides()
        if item_id in (ov.get(kind) or {}):
            ov[kind].pop(item_id, None)
            write_overrides(ov)
    _remove_local_record("cards" if kind == "apps" else "books", item_id)
    _remove_play_history("cards" if kind == "apps" else "books", item_id)
    if delete_files:
        shards = {str(target.get("shard") or "") if isinstance(target, dict) else "", shard_of(item_id)}
        for shard in [s for s in shards if s]:
            detail = detail_root / shard / f"{item_id}.json"
            try:
                if detail.is_file():
                    detail.unlink()
            except OSError:
                pass
            # 小说章节放在 books/<shard>/<id>/chapters，整目录一起删
            chapter_dir = detail.parent / item_id
            if chapter_dir.is_dir():
                import shutil
                try:
                    shutil.rmtree(chapter_dir)
                except OSError:
                    pass
            for ext in _MEDIA_EXTS:
                cover = cover_root / shard / f"{item_id}.{ext}"
                try:
                    if cover.is_file():
                        cover.unlink()
                except OSError:
                    pass
    _scrub_cached_pages(kind, item_id)
    if kind == "apps":
        _scrub_section_groups(item_id)
    else:
        # 已读记录也要清，否则“已读小说”会留一条永远打不开的书。
        records = _read_book_records()
        kept = [x for x in records if str(x.get("id")) != item_id]
        if len(kept) != len(records):
            write_json_file(READ_BOOKS, kept)
    return True


def _media_invalid_items(kind):
    """返回影视/短视频中没有任何可用来源的失效条目。

    本地条目：归档本地文件缺失即判失效；远程条目：无可用选集且无网页兜底地址即判失效。
    """
    if kind not in ("movies", "shorts"):
        return []
    all_items = movies_all() if kind == "movies" else shorts_all()
    invalid = []
    for item in all_items:
        if not isinstance(item, dict) or not item.get("id"):
            continue
        is_local = bool(item.get("localImport") or item.get("localPath"))
        if is_local:
            rec = None
            if local_library:
                rec = local_library.local_file_record(kind, str(item.get("id")))
                f = local_library.resolve_local_file(rec or item)
            if not f:
                invalid.append(item)
            continue
        eps = movie_episodes(dict(item))
        fallback = str(item.get("fallbackUrl") or item.get("sourceUrl") or "")
        if not eps and not fallback:
            invalid.append(item)
    return invalid


def cleanup_invalid_media(kind, delete_files=True):
    """批量扫除失效影视/短视频条目，返回清除数量与清单。"""
    if kind not in ("movies", "shorts"):
        raise ValueError("bad media kind")
    removed = []
    for item in _media_invalid_items(kind):
        iid = str(item.get("id"))
        delete_media(kind, iid, delete_files)
        removed.append({"id": iid, "title": str(item.get("title") or "")})
    _invalidate_admin_caches(kind)
    return {"ok": True, "count": len(removed), "items": removed}


# ---------------------------------------------------------------------------
# 失效链接检测：对影视/短视频的分集直链做真实网络校验，可“只扫描”或“一键清理”。
# 判定口径（保守，避免误删）：
#   404 / 410 / 域名解析失败 / 连接被拒 / 超时 → 该直链算失效；
#   403 / 451 / 5xx 等“被拦但影片可能还在”     → 算未知，条目保留；
#   一条目的全部直链都确认失效，才算整条失效、值得清理。
# ---------------------------------------------------------------------------
PURGE_LOG = DATA / "purge-links-status.json"
_PURGE_LOCK = threading.Lock()
_PURGE_JOB = {
    "running": False, "cancel": False, "kind": "", "apply": False,
    "phase": "idle", "total": 0, "scanned": 0, "alive": 0, "dead": 0,
    "removed": 0, "probed": 0, "startedAt": 0, "finishedAt": 0,
    "message": "", "error": "", "samples": [], "aborted": False,
}
_PURGE_UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
             "(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36")


def purge_job_status():
    with _PURGE_LOCK:
        return dict(_PURGE_JOB)


def _purge_update(**kw):
    with _PURGE_LOCK:
        _PURGE_JOB.update(kw)


def _purge_probe(url, timeout=6.0):
    """探测单个直链：ok / dead / unknown。"""
    u = str(url or "").strip()
    if not u.lower().startswith(("http://", "https://")):
        return "unknown"
    # SSRF：回环/链路本地/私网/保留地址不作出站探测（私网段可经 DIYAI_LIB_PRIVATE_ALLOW 放行）。
    blocked, _reason = netguard.url_blocked(u)
    if blocked:
        return "unknown"
    try:
        req = Request(u, headers={"User-Agent": _PURGE_UA, "Accept": "*/*",
                                  "Range": "bytes=0-2047"})
        with urlopen(req, timeout=timeout) as resp:
            code = int(getattr(resp, "status", 200) or 200)
            return "ok" if code < 400 else "unknown"
    except HTTPError as e:
        code = int(getattr(e, "code", 0) or 0)
        if code in (400, 404, 410, 501):
            return "dead"
        return "unknown"
    except (URLError, socket.timeout, TimeoutError, OSError):
        return "dead"
    except Exception:
        return "unknown"


def _purge_item_urls(item):
    urls, seen = [], set()
    try:
        eps = movie_episodes(dict(item))
    except Exception:
        eps = []
    for ep in eps:
        if not isinstance(ep, dict) or str(ep.get("kind") or "") != "direct":
            continue
        u = str(ep.get("url") or "").strip()
        if not u.lower().startswith(("http://", "https://")) or u in seen:
            continue
        seen.add(u)
        urls.append(u)
    return urls


def _purge_check_item(item, timeout, max_probe):
    """→ (verdict, probed)；verdict 取 alive / dead / skip。"""
    urls = _purge_item_urls(item)
    if not urls:
        return ("skip", 0)
    probed = 0
    for u in urls[:max(1, int(max_probe))]:
        v = _purge_probe(u, timeout)
        if v == "dead":
            v = _purge_probe(u, timeout)   # 失效直链复测一次，滤掉瞬时抖动
        probed += 1
        if v == "ok":
            return ("alive", probed)
        if v == "unknown":
            return ("alive", probed)
    return ("dead", probed)


def _purge_apply(kind, dead_ids, delete_files=True):
    """一次性把失效条目从索引移除：先备份索引，再清覆写 / 播放记录 / 详情封面。"""
    dead = {str(x) for x in dead_ids}
    if not dead:
        return 0
    idx_path = _MEDIA_INDEX[kind]
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    backup_dir = DATA / ("purge-backup-%s-%s" % (kind, stamp))
    try:
        backup_dir.mkdir(parents=True, exist_ok=True)
    except OSError:
        pass
    removed_n = 0
    with WRITE_LOCK:
        existing = read_json_file(idx_path, [])
        if not isinstance(existing, list):
            existing = []
        try:
            write_json_file(backup_dir / "index.json", existing)
        except Exception as e:
            _log_server_error(e, "backup-index")
        keep = [x for x in existing if not (isinstance(x, dict) and str(x.get("id")) in dead)]
        removed_n = len(existing) - len(keep)
        write_json_file(idx_path, keep)
        ov = read_overrides()
        touched = False
        for grp in ("movies", "shorts"):
            grp_ov = ov.get(grp)
            if isinstance(grp_ov, dict):
                for i in list(grp_ov.keys()):
                    if i in dead:
                        grp_ov.pop(i, None)
                        touched = True
        if touched:
            write_overrides(ov)
        hist = _play_history_obj()
        if isinstance(hist.get(kind), dict):
            h = hist[kind]
            for i in list(h.keys()):
                if i in dead:
                    h.pop(i, None)
            write_json_file(PLAY_HISTORY, hist)
    try:
        write_json_file(backup_dir / "removed-ids.json",
                        {"kind": kind, "at": int(time.time()), "ids": sorted(dead)})
    except Exception as e:
        _log_server_error(e, "removed-ids")
    # 发现索引不是上架索引，但同样是 build-index 的输入；不一起清，重建会复活。
    web_path = DATA / ("movies-web.json" if kind == "movies" else "shorts-web.json")
    _remove_many_from_json_list(web_path, dead)
    # 本地导入的影视/短视频也在同一张书架里；只删上架索引会让它们继续显示。
    _remove_local_records(kind, dead)
    if delete_files:
        for iid in dead:
            shard = shard_of(iid)
            paths = [_MEDIA_DETAIL_ROOT[kind] / shard / ("%s.json" % iid)]
            paths.extend(_MEDIA_COVER_ROOT[kind] / shard / ("%s.%s" % (iid, ext)) for ext in _MEDIA_EXTS)
            for p in paths:
                try:
                    if p.is_file():
                        p.unlink()
                except OSError:
                    pass
    _invalidate_admin_caches(kind)
    try:
        _MEDIA_AGG_CACHE.pop(kind, None)
    except Exception as e:
        _log_server_error(e, "agg-cache-pop")
    return removed_n


def _purge_dump():
    try:
        write_json_file(PURGE_LOG, purge_job_status())
    except Exception as e:
        _log_server_error(e, "purge-log")


def _purge_run(kinds, apply, timeout, concurrency, max_probe, limit, max_dead_ratio, delete_files):
    from concurrent.futures import ThreadPoolExecutor, as_completed
    try:
        total_removed = 0
        for kind in kinds:
            if purge_job_status().get("cancel"):
                break
            items = movies_all() if kind == "movies" else shorts_all()
            items = [x for x in items if isinstance(x, dict) and x.get("id")]
            if int(limit) > 0:
                items = items[:int(limit)]
            _purge_update(kind=kind, phase="scanning", total=len(items), scanned=0,
                          alive=0, dead=0, probed=0, samples=[],
                          message="正在检测%s（共 %d 条）" % ("影视" if kind == "movies" else "短视频", len(items)))
            _purge_dump()
            dead_items, dead_ids = [], []
            scanned = alive = probed = 0
            with ThreadPoolExecutor(max_workers=max(1, min(64, int(concurrency)))) as pool:
                fut_map = {pool.submit(_purge_check_item, it, timeout, max_probe): it for it in items}
                for fut in as_completed(fut_map):
                    if purge_job_status().get("cancel"):
                        try:
                            pool.shutdown(wait=False, cancel_futures=True)
                        except Exception as e:
                            _log_server_error(e, "pool-shutdown")
                        break
                    it = fut_map[fut]
                    try:
                        verdict, n = fut.result()
                    except Exception:
                        verdict, n = ("alive", 0)
                    scanned += 1
                    probed += n
                    if verdict == "dead":
                        dead_items.append(it)
                        dead_ids.append(str(it.get("id")))
                    elif verdict == "alive":
                        alive += 1
                    if scanned % 25 == 0:
                        _purge_update(scanned=scanned, alive=alive, dead=len(dead_ids), probed=probed)
                        _purge_dump()
            _purge_update(scanned=scanned, alive=alive, dead=len(dead_ids), probed=probed,
                          samples=[str((x.get("title") or x.get("id"))) for x in dead_items[:20]])
            if purge_job_status().get("cancel"):
                break
            ratio = (len(dead_ids) / scanned) if scanned else 0.0
            if apply and dead_ids:
                if ratio > float(max_dead_ratio):
                    _purge_update(phase="aborted", aborted=True,
                                  message="失效比例 %.1f%% 超过安全阈值 %.0f%%，已中止删除，请先用“只扫描”核对"
                                          % (ratio * 100, float(max_dead_ratio) * 100))
                    _purge_dump()
                    return
                _purge_update(phase="removing",
                              message="正在移除 %s 的 %d 条失效条目" % (
                                  "影视" if kind == "movies" else "短视频", len(dead_ids)))
                _purge_dump()
                total_removed += _purge_apply(kind, dead_ids, delete_files)
                _purge_update(removed=total_removed)
                _purge_dump()
            if purge_job_status().get("cancel"):
                break
        cancelled = purge_job_status().get("cancel")
        _purge_update(running=False, cancel=False,
                      phase="cancelled" if cancelled else "done",
                      finishedAt=int(time.time()),
                      message=("已停止（已移除 %d 条）" % total_removed) if cancelled
                      else ("完成：检测 %d 条，命中失效 %d 条，已移除 %d 条"
                            % (purge_job_status().get("scanned") or 0,
                               purge_job_status().get("dead") or 0, total_removed)))
        _purge_dump()
    except Exception as e:
        _purge_update(running=False, phase="error", error=str(e), finishedAt=int(time.time()),
                      message="出错：%s" % e)
        _purge_dump()


def purge_start(kind="both", apply=False, timeout=6.0, concurrency=32, max_probe=4,
                limit=0, max_dead_ratio=0.5, delete_files=True):
    if kind not in ("movies", "shorts", "both"):
        raise ValueError("kind must be movies/shorts/both")
    kinds = ["movies", "shorts"] if kind == "both" else [kind]
    with _PURGE_LOCK:
        if _PURGE_JOB.get("running"):
            return {"ok": False, "error": "已有检测任务在跑"}
        _PURGE_JOB.update(running=True, cancel=False, kind=kinds[0], apply=bool(apply),
                          phase="starting", total=0, scanned=0, alive=0, dead=0, removed=0,
                          probed=0, message="准备中", error="", samples=[], aborted=False,
                          startedAt=int(time.time()), finishedAt=0)
    t = threading.Thread(target=_purge_run,
                         args=(kinds, bool(apply), float(timeout), int(concurrency), int(max_probe),
                               int(limit), float(max_dead_ratio), bool(delete_files)),
                         daemon=True)
    t.start()
    return {"ok": True, "status": purge_job_status()}


def purge_stop():
    with _PURGE_LOCK:
        _PURGE_JOB["cancel"] = True
    return {"ok": True, "status": purge_job_status()}


# ---------------------------------------------------------------------------
# 线上条目离线归档：把选中的影视/短视频直链分集、封面下载到本地，保留原链接。
# ---------------------------------------------------------------------------
_VIDEO_ARCHIVE_ROOT = LOCAL_FILES_ROOT / "archive" / "media"
_VIDEO_MAX_BYTES = 2 * 1024 * 1024 * 1024  # 单集 2GB 封顶
VIDEO_FILE_EXTS = {".mp4", ".mkv", ".webm", ".avi", ".mov", ".m4v", ".ts", ".flv", ".wmv"}


def _video_archive_dir(kind: str, item_id: str) -> Path:
    d = _VIDEO_ARCHIVE_ROOT / kind / shard_of(item_id)
    d.mkdir(parents=True, exist_ok=True)
    return d


def _video_ext_from_url(url: str) -> str:
    u = urlparse(str(url or "")).path.lower()
    for ext in VIDEO_FILE_EXTS:
        if u.endswith(ext):
            return ext
    return ""


def _download_to_file(url: str, dest: Path, referer: str = "") -> int:
    """流式下载远端视频到本地归档；主机白名单与代理一致，超限抛错。返回字节数。"""
    if not _movie_proxy_url_allowed(url):
        raise RuntimeError("host blocked")
    host = urlparse(url).hostname or ""
    headers = {
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        "Accept": "*/*",
        "Referer": referer or ("https://" + host + "/"),
    }
    if site_auth is not None:
        headers.update(site_auth.headers_for(url))
    req = Request(url, headers=headers, method="GET")
    opener = build_opener(_StrictRedirectHandler(_movie_host_allowed))
    resp = opener.open(req, timeout=30)
    total = 0
    tmp = dest.with_name(dest.name + ".part")
    try:
        with open(tmp, "wb") as fh:
            while True:
                chunk = resp.read(1024 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                if total > _VIDEO_MAX_BYTES:
                    raise RuntimeError("video too large")
                fh.write(chunk)
        tmp.replace(dest)
    finally:
        resp.close()
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass
    return total


def _is_hls_url(url: str) -> bool:
    return urlparse(str(url or "")).path.lower().endswith(".m3u8")


def _http_get_bytes(url: str, referer: str = "", timeout: int = 30) -> bytes:
    """服务端归档用：按影视来源白名单抓取字节，复用站点凭证与逐跳重定向校验。"""
    if not _movie_proxy_url_allowed(url):
        raise RuntimeError("host blocked")
    host = urlparse(url).hostname or ""
    headers = {
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        "Accept": "*/*",
        "Referer": referer or ("https://" + host + "/"),
    }
    if site_auth is not None:
        headers.update(site_auth.headers_for(url))
    req = Request(url, headers=headers, method="GET")
    opener = build_opener(_StrictRedirectHandler(_movie_host_allowed))
    resp = opener.open(req, timeout=timeout)
    try:
        chunks, total = [], 0
        while True:
            chunk = resp.read(1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_PROXY_BODY:
                raise RuntimeError("body too large")
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        resp.close()


def _parse_hls_playlist(text: str, base_url: str):
    """解析 HLS 清单：返回 (segments, variant_url, encrypted)。

    主清单按最高分辨率/码率选择变体，而不是取最后一个；媒体清单返回分片。
    """
    parsed = video_optimizer.parse_hls_playlist(text, base_url)
    variant = parsed.get("variant") or {}
    return parsed.get("segments") or [], str(variant.get("url") or ""), bool(parsed.get("encrypted"))


def _download_hls(manifest_url: str, dest: Path, referer: str = "") -> int:
    """下载 HLS 清单并顺序合并分片为本地文件；返回总字节数。加密清单暂不支持，直接抛错。"""
    text = _http_get_bytes(manifest_url, referer).decode("utf-8", errors="replace")
    segments, variant, encrypted = _parse_hls_playlist(text, manifest_url)
    if variant:
        text = _http_get_bytes(variant, referer).decode("utf-8", errors="replace")
        segments, _variant2, encrypted2 = _parse_hls_playlist(text, variant)
        encrypted = encrypted or encrypted2
    if encrypted:
        raise RuntimeError("encrypted HLS not supported")
    if not segments:
        raise RuntimeError("no segments in playlist")

    tmp_dest = dest.with_name(dest.name + ".part")
    total = 0
    try:
        with open(tmp_dest, "wb") as out:
            for seg in segments:
                data = _http_get_bytes(seg, referer or manifest_url)
                total += len(data)
                if total > _VIDEO_MAX_BYTES:
                    raise RuntimeError("video too large")
                out.write(data)
        tmp_dest.replace(dest)
        return total
    finally:
        if tmp_dest.exists():
            try:
                tmp_dest.unlink()
            except OSError:
                pass


def _archive_media_cover(kind: str, item_id: str, item: dict) -> str:
    """把远端封面归档到本地封面目录；返回本地相对路径，无可下载封面时返回已有本地路径或空串。"""
    local = str(item.get("cover") or "")
    if local and not re.match(r"^https?:", local):
        if (ROOT / local).exists():
            return local
    remote = str(item.get("coverRemote") or "")
    if not re.match(r"^https?:", remote):
        return local
    res = open_cover_proxy(remote, str(item.get("sourceUrl") or remote))
    data = res["data"]
    ext = _image_ext(res["ctype"], data).lstrip(".") or "jpg"
    dest = _MEDIA_COVER_ROOT[kind] / shard_of(item_id) / f"{item_id}.{ext}"
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    return dest.relative_to(ROOT).as_posix()


def resolve_media_local_file(kind: str, item_id: str, episode_id: str = "") -> Optional[Path]:
    """解析影视/短视频本地归档文件：优先本地书库记录，回退线上条目叠加的本地字段。"""
    if kind not in ("movies", "shorts"):
        return None
    if local_library is not None:
        record = local_library.local_file_record(kind, item_id)
        if record:
            p = local_library.resolve_local_file(record)
            if p:
                return p
    pool = movies_all() if kind == "movies" else shorts_all()
    item = next((x for x in pool if str(x.get("id")) == str(item_id)), None)
    if not isinstance(item, dict):
        return None

    def _resolve(rel: str) -> Optional[Path]:
        rel = str(rel or "").strip()
        if not rel or rel.startswith(("http://", "https://", "data:")):
            return None
        rel = rel.replace("\\", "/").lstrip("/")
        parts = [p for p in rel.split("/") if p not in ("", ".")]
        if any(p == ".." for p in parts):
            return None
        try:
            # 归档路径有两种历史写法：带 local-files/ 前缀（相对库根）和不带前缀（相对 local-files）。
            # 必须先按带前缀走 ROOT，否则会拼成 local-files/local-files/... 造成在线归档“文件找不到”。
            bases = [ROOT.resolve()] if rel.startswith("local-files/") else [ROOT.resolve(), LOCAL_FILES_ROOT.resolve()]
            for base in bases:
                resolved = base.joinpath(*parts).resolve()
                resolved.relative_to(base)  # B-003：realpath 后必须仍在归档根内，挡符号链接出库
                if resolved.exists() and resolved.is_file():
                    return resolved
        except (OSError, ValueError):
            return None
        return None

    local_files = item.get("localFiles")
    if isinstance(local_files, list) and episode_id:
        for rec in local_files:
            if isinstance(rec, dict) and str(rec.get("episodeId") or "") == str(episode_id):
                p = _resolve(str(rec.get("localPath") or ""))
                if p:
                    return p
    return _resolve(str(item.get("localPath") or item.get("sourceUrl") or ""))


def archive_media_to_local(kind: str, item_id: str) -> dict:
    """归档单条线上影视/短视频：下载封面与全部可解析直链分集，保留原链接。

    下载阶段只落原文件，不在这里执行 FFmpeg；无损重封装由 archive_media_batch 在
    响应后提交后台任务，避免阻塞请求。按用户口径，版权信息仅作记录，内容级不拦截。
    """
    if kind not in ("movies", "shorts"):
        raise ValueError("bad kind")
    pool = movies_all() if kind == "movies" else shorts_all()
    item = next((x for x in pool if str(x.get("id")) == str(item_id)), None)
    if not item:
        raise ValueError("item not found")
    iid = str(item["id"])
    cfg = _video_config()
    rights = _media_rights_for(kind, iid)
    personal_local = bool(cfg.get("personalUseLocal", True) and _media_has_local_file(item, kind, iid))
    store_gate = video_optimizer.rights_gate(
        rights, "store", commercial=bool(cfg.get("commercialUse", True)),
        personal_local=personal_local,
    )
    result = {"id": iid, "title": str(item.get("title") or ""),
              "episodes": 0, "cover": False, "skipped": [], "reason": "",
              "rights": video_optimizer.rights_badge(rights, commercial=bool(cfg.get("commercialUse", True))),
              "personalLocalUse": bool(store_gate.get("personalLocalUse")),
              "downloaded": False}
    _video_audit(
        "archive_started", kind=kind, id=iid,
        gateCode=store_gate.get("code"), personalLocalUse=bool(store_gate.get("personalLocalUse")),
    )

    # 封面归档（失败不阻断视频下载）
    try:
        cover_rel = _archive_media_cover(kind, iid, item)
        if cover_rel:
            item["cover"] = cover_rel
            result["cover"] = True
    except Exception as e:
        _log_server_error(e, "cover-archive")

    episodes = movie_episodes(dict(item))
    direct = [e for e in episodes
              if e.get("kind") == "direct" and re.match(r"^https?:", str(e.get("url") or ""))]
    local_files = []
    for idx, ep in enumerate(direct):
        url = str(ep["url"])
        referer = str(item.get("sourceUrl") or url)
        try:
            if _is_hls_url(url):
                dest = _video_archive_dir(kind, iid) / f"{iid}-{idx + 1}.ts"
                _download_hls(url, dest, referer)
            else:
                ext = _video_ext_from_url(url)
                if not ext:
                    result["skipped"].append(str(ep.get("title") or url))
                    continue
                dest = _video_archive_dir(kind, iid) / f"{iid}-{idx + 1}{ext}"
                _download_to_file(url, dest, referer)
            rel = dest.relative_to(ROOT).as_posix()
            local_files.append({
                "episodeId": ep.get("id"), "title": ep.get("title"),
                "localPath": rel, "size": dest.stat().st_size,
            })
            result["downloaded"] = True
        except Exception as exc:
            detail = str(exc)[:180] if isinstance(exc, ValueError) else type(exc).__name__
            result["skipped"].append(f"{ep.get('title')}:{detail}")

    if local_files:
        item["localImport"] = True
        item["localPath"] = local_files[0]["localPath"]
        item["localFiles"] = local_files
        result["episodes"] = len(local_files)
    else:
        result["reason"] = "no-direct"

    # 写回线上索引：仅叠加归档字段，原 sourceUrl/sources/episodes/coverRemote 保留不动。
    # 20261215 修复：读-改-写并入写锁，避免与并发标签/自动保存互相覆盖；缓存失效不持锁。
    idx_path = _MEDIA_INDEX[kind]
    with WRITE_LOCK:
        existing = read_json_file(idx_path, [])
        for rec in existing:
            if isinstance(rec, dict) and str(rec.get("id")) == iid:
                rec["cover"] = item.get("cover")
                if local_files:
                    rec["localImport"] = True
                    rec["localPath"] = item["localPath"]
                    rec["localFiles"] = item["localFiles"]
                break
        write_json_file(idx_path, existing)
    _invalidate_admin_caches(kind)
    _video_audit(
        "archive_saved", kind=kind, id=iid,
        rights=result["rights"].get("status"), allowedUses=result["rights"].get("allowedUses"),
        episodes=result["episodes"], gateCode=store_gate.get("code"),
        personalLocalUse=bool(store_gate.get("personalLocalUse")),
    )
    return result


def archive_media_batch(kind: str, ids: list) -> dict:
    """批量归档线上条目；逐条容错，返回成功/跳过清单。

    下载完成后，把所有已落盘且允许优化的条目合并成一个后台 FFmpeg 任务（不阻塞请求）。
    """
    out = []
    for raw in ids or []:
        iid = str(raw).strip()
        if not iid:
            continue
        try:
            out.append(archive_media_to_local(kind, iid))
        except Exception as exc:
            # 异常细节（可能含本地路径/上游目标）只落本地日志，不回吐前端；对外仅保留类型名。
            _log_server_error(exc, tag="archive-batch")
            if isinstance(exc, ValueError):
                # DRM 拒绝等是可读的技术原因，不能吞成通用“归档失败”。
                out.append({"id": iid, "title": "", "reason": type(exc).__name__, "error": str(exc)[:300]})
                _video_audit("archive_refused", kind=kind, id=iid, message=str(exc)[:300])
            else:
                out.append({"id": iid, "title": "", "reason": type(exc).__name__, "error": "归档失败"})
    ok = sum(1 for r in out if r.get("episodes") or r.get("cover"))
    job = None
    cfg = _video_config()
    optimize_ids = []
    for item in out:
        if not isinstance(item, dict) or not item.get("episodes"):
            continue
        rights = _media_rights_for(kind, str(item.get("id") or ""))
        personal_local = bool(cfg.get("personalUseLocal", True))
        gate = video_optimizer.rights_gate(
            rights, "optimize",
            commercial=bool(cfg.get("commercialUse", True)),
            personal_local=personal_local,
        )
        if gate.get("allowed"):
            optimize_ids.append(str(item["id"]))
        else:
            item["optimizationSkipped"] = gate.get("message") or "未允许优化"
    if optimize_ids:
        try:
            job = enqueue_video_job(kind, optimize_ids, action="optimize", origin="archive")
            for item in out:
                if isinstance(item, dict) and str(item.get("id") or "") in optimize_ids:
                    item["jobId"] = job["id"]
        except Exception as exc:
            for item in out:
                if isinstance(item, dict) and str(item.get("id") or "") in optimize_ids:
                    item["optimizationSkipped"] = str(exc)[:200]
            _log_server_error(exc, tag="archive-job")
    return {"ok": True, "count": ok, "items": out, "job": job}


def _media_local_targets(kind: str, item: dict, iid: str) -> list:
    """返回待优化的本地文件目标；本地导入记录与在线归档各有自己的索引承载。"""
    targets = []
    local_rec = local_library.local_file_record(kind, iid) if local_library else None
    if local_rec:
        p = local_library.resolve_local_file(local_rec)
        if p:
            targets.append({"owner": "local-library", "episodeId": "", "path": p, "rel": p.relative_to(ROOT).as_posix()})
        return targets
    local_files = item.get("localFiles")
    if isinstance(local_files, list):
        for rec in local_files:
            if not isinstance(rec, dict):
                continue
            p = resolve_media_local_file(kind, iid, str(rec.get("episodeId") or ""))
            if p:
                targets.append({"owner": "media-index", "episodeId": str(rec.get("episodeId") or ""),
                                "path": p, "rel": p.relative_to(ROOT).as_posix()})
    if not targets:
        p = resolve_media_local_file(kind, iid)
        if p:
            targets.append({"owner": "media-index", "episodeId": "", "path": p, "rel": p.relative_to(ROOT).as_posix()})
    return targets


def optimize_media_item(kind: str, item_id: str, *, mode: str = "lossless", cancel_event=None, progress=None, personal_local=None) -> dict:
    """对已落盘视频执行无损优化；默认流复制，max-lossless 仅处理未压缩源。"""
    mode = str(mode or "lossless").strip().lower()
    if mode not in ("lossless", "max-lossless"):
        raise ValueError("mode must be lossless or max-lossless")
    if kind not in ("movies", "shorts"):
        raise ValueError("kind must be movies/shorts")
    iid = str(item_id or "").strip()
    pool = movies_all() if kind == "movies" else shorts_all()
    item = next((x for x in pool if str(x.get("id")) == iid), None)
    if not item:
        raise ValueError("item not found")
    cfg = _video_config()
    rights = _media_rights_for(kind, iid)
    if personal_local is None:
        personal_local = bool(cfg.get("personalUseLocal", True) and _media_has_local_file(item, kind, iid))
    gate = video_optimizer.rights_gate(
        rights, "optimize", commercial=bool(cfg.get("commercialUse", True)),
        personal_local=personal_local,
    )
    _video_audit(
        "video_optimize_started", kind=kind, id=iid,
        gateCode=gate.get("code"), personalLocalUse=bool(gate.get("personalLocalUse")),
    )
    targets = _media_local_targets(kind, item, iid)
    if not targets:
        raise ValueError("该条目没有本地视频文件可优化")
    results = []
    summary = {"optimized": 0, "savedBytes": 0, "statuses": []}
    old_paths = []
    local_owner = targets[0]["owner"] == "local-library"
    commercial = bool(cfg.get("commercialUse", True))

    def item_progress(index: int, total: int):
        if progress is None:
            return None

        def _report(fraction, phase):
            progress((index + max(0.0, min(1.0, float(fraction)))) / max(1, total), phase)

        return _report

    if local_owner:
        target = targets[0]
        res = video_optimizer.optimize_file(
            target["path"], ROOT, rights, mode=mode,
            commercial=commercial, personal_local=personal_local,
            progress=item_progress(0, 1), cancel_event=cancel_event,
        )
        if res.get("status") == "cancelled":
            raise video_optimizer.OptimizationCancelled("job cancelled")
        public = _optimization_public(res)
        final = Path(res.get("target") or target["path"])
        if res.get("status") == "optimized" and final.is_file() and final != target["path"]:
            rel = final.relative_to(ROOT).as_posix()
            rec = local_library.update_video_archive(kind, iid, rel, final.stat().st_size, public)
            if rec is None:
                raise ValueError("local video update failed")
            old_paths.append(target["path"])
            final_rel = rel
        else:
            final_rel = target["rel"]
            # 未换文件时也记录一次优化结论，便于后台查看“已最优/未授权/缺 FFmpeg”。
            try:
                local_library.update_video_archive(kind, iid, target["rel"], target["path"].stat().st_size, public)
            except Exception:
                pass
        results.append({"episodeId": "", "optimization": public, "localPath": final_rel})
    else:
        # 在线归档索引：逐个分集优化，随后一次性读改写 localFiles。
        new_by_episode = {}
        total = len(targets)
        for index, target in enumerate(targets):
            if cancel_event is not None and cancel_event.is_set():
                raise video_optimizer.OptimizationCancelled("job cancelled")
            res = video_optimizer.optimize_file(
                target["path"], ROOT, rights, mode=mode,
                commercial=commercial, personal_local=personal_local,
                progress=item_progress(index, total), cancel_event=cancel_event,
            )
            if res.get("status") == "cancelled":
                raise video_optimizer.OptimizationCancelled("job cancelled")
            public = _optimization_public(res)
            final = Path(res.get("target") or target["path"])
            final_rel = target["rel"]
            if res.get("status") == "optimized" and final.is_file() and final != target["path"]:
                final_rel = final.relative_to(ROOT).as_posix()
                old_paths.append(target["path"])
            final_size = final.stat().st_size if final.is_file() else target["path"].stat().st_size
            new_by_episode[target["episodeId"]] = {"localPath": final_rel, "size": final_size, "optimization": public}
            results.append({"episodeId": target["episodeId"], "optimization": public, "localPath": final_rel})
        idx_path = _MEDIA_INDEX[kind]
        with WRITE_LOCK:
            existing = read_json_file(idx_path, [])
            for rec in existing:
                if not (isinstance(rec, dict) and str(rec.get("id")) == iid):
                    continue
                local_files = rec.get("localFiles")
                if not isinstance(local_files, list):
                    local_files = [{}]
                for lf in local_files:
                    if not isinstance(lf, dict):
                        continue
                    key = str(lf.get("episodeId") or "")
                    if key in new_by_episode:
                        lf.update(new_by_episode[key])
                if local_files and isinstance(local_files[0], dict):
                    rec["localPath"] = local_files[0].get("localPath") or rec.get("localPath") or ""
                opt_summary = {
                    "optimized": sum(1 for r in results if r["optimization"].get("status") == "optimized"),
                    "savedBytes": sum(int(r["optimization"].get("savedBytes") or 0) for r in results),
                    "statuses": [str(r["optimization"].get("status") or "") for r in results],
                }
                rec["videoOptimization"] = opt_summary
                break
            write_json_file(idx_path, existing)
        summary = {
            "optimized": sum(1 for r in results if r["optimization"].get("status") == "optimized"),
            "savedBytes": sum(int(r["optimization"].get("savedBytes") or 0) for r in results),
            "statuses": [str(r["optimization"].get("status") or "") for r in results],
        }
    summary["optimized"] = sum(1 for r in results if r["optimization"].get("status") == "optimized")
    summary["savedBytes"] = sum(int(r["optimization"].get("savedBytes") or 0) for r in results)
    summary["statuses"] = [str(r["optimization"].get("status") or "") for r in results]
    # 索引已更新后再清理旧容器文件，且确保旧路径仍在归档根内。
    final_paths = set()
    if local_owner:
        final_paths = {str((ROOT / results[0]["localPath"]).resolve())} if results else set()
    else:
        for r in results:
            final_paths.add(str((ROOT / r["localPath"]).resolve()))
    archive_root = (LOCAL_FILES_ROOT / "archive").resolve()
    for old in old_paths:
        try:
            resolved = old.resolve()
            if resolved == archive_root or str(resolved).startswith(str(archive_root) + os.sep):
                if str(resolved) not in final_paths and old.is_file():
                    old.unlink()
        except OSError:
            pass
    # 本地导入视频的旧文件位于 local-files/archive/movies|shorts，而不是在线归档的 media 子目录。
    _invalidate_admin_caches(kind)
    _video_audit(
        "video_optimized", kind=kind, id=iid, statuses=summary["statuses"],
        codes=[str((r.get("optimization") or {}).get("code") or "") for r in results],
        optimized=summary["optimized"], savedBytes=summary["savedBytes"],
        gateCode=gate.get("code"), personalLocalUse=bool(gate.get("personalLocalUse")),
    )
    return {
        "ok": True,
        "id": iid,
        "title": str(item.get("title") or ""),
        "items": results,
        "summary": summary,
    }


_ADMIN_KINDS = ("apps", "books", "movies", "shorts")


def _invalidate_admin_caches(kind):
    _META_CACHE["key"] = None
    # 删除/隐藏后书架统计立刻重算，否则页面还显示旧的封面、详情数
    try:
        _SHELF_AUDIT_CACHE["ts"] = 0
        _SHELF_AUDIT_CACHE["data"] = None
    except NameError:
        pass
    # 下载页的旧统计缓存和影视聚合缓存也要一起失效，不能等 60 秒自然过期。
    try:
        _STATUS_CACHE["ts"] = 0
        _STATUS_CACHE["data"] = None
    except NameError:
        pass
    try:
        _MEDIA_AGG_CACHE.pop(kind, None)
    except NameError:
        pass
    if kind == "apps":
        _APPS_CACHE["key"] = None
    elif kind == "books":
        _BOOKS_CACHE["key"] = None


def admin_batch(kind, ids, action, payload=None):
    """后台批量多选修改 / 删除四类内容。

    修改类（setCategory / addTag / removeTag / setHidden）写入覆写表；
    删除类一律物理删除：索引条目、详情 JSON、封面、覆写、页缓存和本地归档
    一起清掉，不再写 hidden 占位。
    """
    if kind not in _ADMIN_KINDS:
        raise ValueError("bad kind")
    ids = [str(i).strip() for i in (ids or []) if str(i).strip()]
    if not ids:
        raise ValueError("no ids")
    payload = payload or {}
    ov = read_overrides()
    group = ov.get(kind) or {}
    changed = 0

    if action == "delete":
        delete_files = bool(payload.get("deleteFiles", True))
        if kind == "apps":
            for i in ids:
                if SAFE_ID_RE.match(i) and _is_custom_app(i):
                    delete_custom(i, delete_files)
                    changed += 1
                elif SAFE_ID_RE.match(i):
                    # 归档卡也真删：索引条目、详情 JSON、封面、覆写全部清掉。
                    delete_archived("apps", i, delete_files)
                    changed += 1
        elif kind == "books":
            for i in ids:
                if SAFE_ID_RE.match(i):
                    delete_archived("books", i, delete_files)
                    changed += 1
        else:
            for i in ids:
                if SAFE_ID_RE.match(i):
                    delete_media(kind, i, delete_files)
                    changed += 1
        _invalidate_admin_caches(kind)
        return {"ok": True, "action": action, "count": changed}

    tags = _terms(payload.get("tags") or [])
    category = str(payload.get("category") or "").strip()
    for i in ids:
        if not SAFE_ID_RE.match(i):
            continue
        cur = dict(group.get(i) or {})
        if action == "setCategory":
            if category:
                cur["category"] = category
            else:
                cur.pop("category", None)
        elif action == "addTag":
            merged_tags = _terms(cur.get("tags") or []) + tags
            cur["tags"] = list(dict.fromkeys(merged_tags))
        elif action == "removeTag":
            cur["tags"] = [t for t in _terms(cur.get("tags") or []) if t not in tags]
        elif action == "setHidden":
            cur["hidden"] = bool(payload.get("hidden"))
        elif action == "setType" and kind == "apps":
            cur["type"] = int(payload.get("type") or 1)
        else:
            raise ValueError("bad action")
        group[i] = cur
        changed += 1
    ov[kind] = group
    with WRITE_LOCK:
        write_overrides(ov)
    _invalidate_admin_caches(kind)
    return {"ok": True, "action": action, "count": changed}


# ---------------------------------------------------------------------------
# 分页数据接口：主页不再下载 144MB 的 apps-index.json，每次只取当前一页。
# 这样任何单次响应都远小于 8MB，也不会把十几万张卡一次性塞进浏览器内存。
# B-001：进程内索引缓存 + mtime/size 戳失效 + 单飞加载；命中路径不重复全量解析，
# 失效后旧列表失去引用可被 GC 回收，不永久驻留不可释放。
# ---------------------------------------------------------------------------
_INDEX_LOCK = threading.RLock()
_APPS_CACHE = {"key": None, "items": None}
_BOOKS_CACHE = {"key": None, "items": None}
_META_CACHE = {"key": None, "data": None}
_APP_SEARCH_LOCK = threading.RLock()
_APP_SEARCH_STATE = {"key": None, "index": None, "path": None}
_SIMPLE_SEARCH_LOCK = threading.RLock()
_SIMPLE_SEARCH_STATES = {}


def _cached_load(holder, key, loader):
    """单飞缓存：锁内先比对戳，命中即返回；未命中由首个等待者加载，其余请求复用同一份结果。"""
    with _INDEX_LOCK:
        if holder["key"] == key and holder["items"] is not None:
            return holder["items"]
        items = loader()
        holder["key"] = key
        holder["items"] = items
        return items


# ---------------- P0-PREHEAT 启动预热 ----------------
_PREHEAT_LOCK = threading.Lock()
_PREHEAT_DONE = threading.Event()
# 20261217：优雅停止路径用取消事件中断尚未开始/可取消的预热步骤；线程句柄供停止时短暂 join。
_PREHEAT_CANCEL = threading.Event()
_PREHEAT_THREAD = None  # type: Optional[threading.Thread]
_PREHEAT = {
    "state": "idle",  # idle|warming|ready|degraded|failed
    "message": "",
    "startedAt": 0, "finishedAt": 0, "elapsedMs": 0,
    "background": False, "error": "",
    "minMs": _PREHEAT_MIN_MS, "blockMs": _PREHEAT_BLOCK_MS,
}


def preheat_status():
    with _PREHEAT_LOCK:
        return dict(_PREHEAT)


def _preheat_active():
    """预热未就绪（idle/warming）：请求线程不应全量解析大索引，只读 last-good 缓存或空骨架。"""
    return _PREHEAT["state"] in ("idle", "warming")


def _cached_media_items(kind: str):
    """影视/短视频 last-good 聚合缓存；无缓存返回空列表。"""
    cached = _MEDIA_AGG_CACHE.get(kind)
    return cached[1] if cached is not None else []


def _preheat_set(state, message="", error=""):
    with _PREHEAT_LOCK:
        now = int(time.time())
        if state in ("ready", "degraded", "failed") and not _PREHEAT["finishedAt"]:
            _PREHEAT["finishedAt"] = now
            _PREHEAT["elapsedMs"] = max(0, (now - _PREHEAT["startedAt"]) * 1000)
        _PREHEAT["state"] = state
        _PREHEAT["message"] = message
        _PREHEAT["error"] = error
        return dict(_PREHEAT)


def _preheat_warm():
    """后台单飞预热各索引与统计缓存；每步独立兜底，失败不抛出、不拖垮进程。

    20261217：每步之间检查取消事件——优雅停止时跳过尚未开始的预热步骤，不把大索引解析
    带到关闭流程里；正在执行的单步不可强打断，由其自身兜底返回后退出。
    """
    steps = [
        ("apps", apps_all),
        ("books", books_all),
        ("movies", movies_all),
        ("shorts", shorts_all),
        ("audit", lambda: _audit_shelf(force=True)),
        ("status", _download_status_compute),
    ]
    failed = []
    for label, fn in steps:
        if _PREHEAT_CANCEL.is_set():
            return failed
        try:
            fn()
        except Exception as e:  # noqa: BLE001 预热单步失败需降级继续
            failed.append(label)
            _log_server_error(e, "preheat:" + label)
    return failed


def _preheat_worker():
    try:
        failed = _preheat_warm()
        if failed:
            _preheat_set("degraded", "部分索引预热失败：" + "、".join(failed),
                         "、".join(failed))
        else:
            _preheat_set("ready", "本地书库预热完成")
    except Exception as e:  # noqa: BLE001 预热失败保留 last-good/空骨架
        _preheat_set("failed", "预热失败：" + type(e).__name__, str(e)[:200])
    finally:
        _PREHEAT_DONE.set()


def start_preheat(force=False):
    """后台单飞预热；完全不阻塞 HTTP accept。

    - 终态（ready/degraded/failed）或进行中（warming）不自动重启；强制重试必须显式 force=True。
    - BLOCK_MS/MIN_MS 仅作为前端启动页等待/展示策略，主线程不在此等待大索引解析。
    - 重复调用不叠加线程/任务代数：进行中或终态直接返回；force=True 才重置状态重跑。
    """
    global _PREHEAT_THREAD
    with _PREHEAT_LOCK:
        if not force and _PREHEAT["state"] in ("warming", "ready", "degraded", "failed"):
            return
        _PREHEAT_CANCEL.clear()
        _PREHEAT.update({
            "state": "warming", "message": "正在预热本地书库…",
            "startedAt": int(time.time()), "finishedAt": 0, "elapsedMs": 0,
            "background": True, "error": "",
        })
    _PREHEAT_THREAD = threading.Thread(target=_preheat_worker, name="lib-preheat", daemon=True)
    _PREHEAT_THREAD.start()


def _release_preheat():
    """优雅停止路径：取消尚未开始/可取消的预热步骤，短暂等待后台线程收尾，释放内存缓存。

    强制结束（taskkill /F、断电、会话被回收）走不到这里，依赖进程退出释放句柄与缓存；
    重启后进程内缓存为空，会重新走启动预热。
    """
    global _PREHEAT_THREAD
    try:
        _PREHEAT_CANCEL.set()
        t = _PREHEAT_THREAD
        if t is not None and t.is_alive():
            t.join(timeout=3.0)
    except Exception as e:  # noqa: BLE001 关闭路径不能二次抛错拖垮退出
        _log_server_error(e, "preheat-shutdown")
    _PREHEAT_THREAD = None
    # 释放进程内索引/统计缓存；文件句柄在 read_text 读取路径上已随读取关闭，这里只清内存引用。
    try:
        _APPS_CACHE["key"] = None; _APPS_CACHE["items"] = None
        _BOOKS_CACHE["key"] = None; _BOOKS_CACHE["items"] = None
        with _SEARCH_BUILD_LOCK:
            _search_index = _APP_SEARCH_STATE.get("index")
            if _search_index is not None:
                _search_index.close()
            _APP_SEARCH_STATE.update({
                "key": None, "index": None, "path": None, "job": None, "closed": True
            })
            for _state in _SIMPLE_SEARCH_STATES.values():
                _search_index = _state.get("index")
                if _search_index is not None:
                    _search_index.close()
                _state.update({
                    "key": None, "index": None, "path": None, "job": None, "closed": True
                })
            _SIMPLE_SEARCH_STATES.clear()
        _MEDIA_AGG_CACHE.clear()
        _META_CACHE["key"] = None; _META_CACHE["data"] = None
        _STATUS_CACHE["ts"] = 0; _STATUS_CACHE["data"] = None
        _SHELF_AUDIT_CACHE["ts"] = 0; _SHELF_AUDIT_CACHE["data"] = None
    except Exception as e:  # noqa: BLE001 缓存清理失败不阻断退出
        _log_server_error(e, "preheat-cache-release")


def _stamp(path):
    try:
        st = Path(path).stat()
        return [st.st_mtime_ns, st.st_size]
    except Exception:
        return [0, 0]


def _terms(v):
    if isinstance(v, list):
        return [str(x).strip() for x in v if str(x).strip()]
    return [x.strip() for x in re.split(r"[,，、;；\s]+", str(v or "")) if x.strip()]


def _apply_app_override(item, o):
    if not item or not o:
        return
    if o.get("displayName"):
        item["name"] = str(o["displayName"])
    if o.get("tags") is not None:
        item["tags"] = _terms(o["tags"])
    if o.get("searchTerms") is not None:
        item["searchTerms"] = " ".join(_terms(o["searchTerms"]))
    if o.get("summary") is not None:
        item["summary"] = str(o["summary"])
    if o.get("descriptionRaw") is not None:
        raw = str(o["descriptionRaw"])
        item["descriptionRaw"] = raw
        item["hasRaw"] = bool(raw.strip())
        if raw.strip():
            item["richKind"] = "descriptionRaw"
    if o.get("type") not in (None, ""):
        try:
            item["type"] = int(o["type"])
        except Exception as e:
            _log_server_error(e, "type-coerce")
    if o.get("category") not in (None, ""):
        item["category"] = str(o["category"])
    if o.get("hidden") is not None:
        item["hidden"] = bool(o["hidden"])


def _apply_book_override(item, o):
    if not item or not o:
        return
    if o.get("displayName"):
        item["title"] = str(o["displayName"])
    if o.get("tags") is not None:
        item["tags"] = _terms(o["tags"])
    if o.get("searchTerms") is not None:
        item["searchTerms"] = " ".join(_terms(o["searchTerms"]))
    if o.get("category"):
        item["category"] = str(o["category"])
    if o.get("hidden") is not None:
        item["hidden"] = bool(o["hidden"])


def _apply_media_override(item, o):
    if not item or not o:
        return
    if o.get("displayName"):
        item["title"] = str(o["displayName"])
    if o.get("tags") is not None:
        item["tags"] = _terms(o["tags"])
    if o.get("category") not in (None, ""):
        item["category"] = str(o["category"])
    if o.get("hidden") is not None:
        item["hidden"] = bool(o["hidden"])


def apps_all():
    local_cards = DATA / "local-cards.json"
    key = (
        tuple(_stamp(DATA / "apps-index.json")),
        tuple(_stamp(CARDS_INDEX)),
        tuple(_stamp(OVERRIDES)),
        tuple(_stamp(CUSTOM)),
        tuple(_stamp(local_cards)),
    )

    def _load():
        raw = read_json_file(DATA / "apps-index.json", [])
        items = raw if isinstance(raw, list) else []
        seen = {str(x.get("id")) for x in items if isinstance(x, dict) and x.get("id")}
        for c in read_json_file(CARDS_INDEX, []):
            if isinstance(c, dict) and c.get("id") and str(c["id"]) not in seen and not c.get("locked"):
                items.append(c)
                seen.add(str(c["id"]))
        for c in read_custom():
            if isinstance(c, dict) and c.get("id") and str(c["id"]) not in seen:
                items.append(c)
                seen.add(str(c["id"]))
        if local_library:
            for c in local_library.load_local("cards"):
                if isinstance(c, dict) and c.get("id") and str(c["id"]) not in seen:
                    items.append(c)
                    seen.add(str(c["id"]))
        ov = (read_overrides().get("apps") or {})
        for item in items:
            if isinstance(item, dict) and ov.get(str(item.get("id"))):
                _apply_app_override(item, ov[str(item.get("id"))])
        _META_CACHE["key"] = None
        return items

    return _cached_load(_APPS_CACHE, key, _load)


def _db_app_search_enabled():
    """SQLite 派生检索开关；默认开启，LIBRARY_DB_SEARCH=off 时立即回退旧路径。"""
    return str(os.environ.get("LIBRARY_DB_SEARCH", "on")).strip().lower() not in (
        "0", "off", "false", "no", "disabled",
    )


class SearchIndexBuilding(RuntimeError):
    """大条目派生库正在后台构建；调用方应使用旧 Python 查询路径而不是阻塞请求线程。"""


_SEARCH_BUILD_LOCK = threading.RLock()
_SEARCH_BUILD_COOLDOWN_SEC = 30.0


def _search_sync_max_items() -> int:
    try:
        return max(0, int(os.environ.get("LIBRARY_DB_SYNC_MAX_ITEMS", "5000")))
    except (TypeError, ValueError):
        return 5000


def _search_identity_digest(identity: str) -> str:
    return hashlib.sha1(str(identity).encode("utf-8", "replace")).hexdigest()[:16]


def _search_ready_path(kind: str, schema_version: int, identity: str) -> Path:
    digest = _search_identity_digest(identity)
    return DATA / "search" / f"{kind}-v{schema_version}-{digest}.sqlite3"


def _search_tmp_path(kind: str, schema_version: int, identity: str) -> Path:
    digest = _search_identity_digest(identity)
    return (
        DATA / "search" /
        f".{kind}-v{schema_version}-{digest}.build-{os.getpid()}-{threading.get_ident()}.sqlite3"
    )


def _search_meta_identity(index, meta_key: str):
    try:
        row = index.conn.execute(
            "SELECT value FROM schema_meta WHERE key=?", (meta_key,)
        ).fetchone()
        return row[0] if row else None
    except sqlite3.Error:
        return None


def _build_search_file(path: Path, index_kind: str, items, rebuilder, identity: str, meta_key: str):
    index = library_search.LibrarySearchIndex(str(path))
    try:
        rebuilder(index, items)
        index.conn.execute(
            """
            INSERT INTO schema_meta(key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value
            """,
            (meta_key, identity),
        )
        index.conn.commit()
        count_row = index.conn.execute(
            "SELECT COUNT(*) FROM item WHERE kind=?", (index_kind,)
        ).fetchone()
        count = int(count_row[0]) if count_row else -1
        if count != len(items):
            raise RuntimeError(f"search index count mismatch: {count} != {len(items)}")
    finally:
        index.close()


def _publish_ready_index(lock, state, *, identity, ready_path, new_index, old_index):
    with lock:
        if state.get("closed"):
            new_index.close()
            return None
        state.update({
            "key": identity,
            "index": new_index,
            "path": str(ready_path),
            "job": None,
        })
    if old_index is not None and old_index is not new_index:
        try:
            old_index.close()
        except sqlite3.Error:
            pass
    return new_index


def _get_or_build_search_index(
    *,
    lock,
    state,
    file_kind: str,
    index_kind: str,
    identity: str,
    items,
    rebuilder,
    meta_key: str,
):
    """返回已就绪索引；小数据同步建库，大数据后台建库并在未就绪时抛出 SearchIndexBuilding。

    就绪文件按身份哈希命名，发布时只切换内存指针；后台构建写独立临时文件，避免请求读到
    半写入 SQLite。构建未完成或失败冷却期由调用方回退旧 Python 查询。
    """
    if library_search is None:
        raise RuntimeError("library_search module unavailable")
    if not re.fullmatch(r"[a-z0-9_-]+", str(file_kind)):
        raise ValueError("invalid search index kind")

    schema_version = library_search.LibrarySearchIndex.SCHEMA_VERSION
    search_dir = DATA / "search"
    search_dir.mkdir(parents=True, exist_ok=True)
    ready_path = _search_ready_path(file_kind, schema_version, identity)

    with lock:
        state["closed"] = False
        if state.get("key") == identity and state.get("index") is not None:
            return state["index"]

        old_index = state.get("index")

        if ready_path.exists():
            candidate = None
            try:
                candidate = library_search.LibrarySearchIndex(str(ready_path))
                stored_identity = _search_meta_identity(candidate, meta_key)
                count_row = candidate.conn.execute(
                    "SELECT COUNT(*) FROM item WHERE kind=?", (index_kind,)
                ).fetchone()
                stored_count = int(count_row[0]) if count_row else -1
                if stored_identity == identity and stored_count == len(items):
                    return _publish_ready_index(
                        lock,
                        state,
                        identity=identity,
                        ready_path=ready_path,
                        new_index=candidate,
                        old_index=old_index,
                    )
            except (sqlite3.Error, OSError):
                if candidate is not None:
                    try:
                        candidate.close()
                    except sqlite3.Error:
                        pass

        job = state.get("job")
        if job and job.get("thread") is not None and job["thread"].is_alive():
            raise SearchIndexBuilding(f"{file_kind} search index is building")

        failed_at = float((job or {}).get("failed_at") or 0.0)
        if failed_at and time.time() - failed_at < _SEARCH_BUILD_COOLDOWN_SEC:
            raise SearchIndexBuilding(f"{file_kind} search index build in failure cooldown")

        if len(items) <= _search_sync_max_items():
            tmp_path = _search_tmp_path(file_kind, schema_version, identity)
            try:
                _build_search_file(
                    tmp_path, index_kind, items, rebuilder, identity, meta_key
                )
                os.replace(tmp_path, ready_path)
                new_index = library_search.LibrarySearchIndex(str(ready_path))
                return _publish_ready_index(
                    lock,
                    state,
                    identity=identity,
                    ready_path=ready_path,
                    new_index=new_index,
                    old_index=old_index,
                )
            except Exception:
                try:
                    if tmp_path.exists():
                        tmp_path.unlink()
                except OSError:
                    pass
                raise

        def worker():
            tmp_path = _search_tmp_path(file_kind, schema_version, identity)
            try:
                _build_search_file(
                    tmp_path, index_kind, items, rebuilder, identity, meta_key
                )
                os.replace(tmp_path, ready_path)
                new_index = library_search.LibrarySearchIndex(str(ready_path))
                _publish_ready_index(
                    lock,
                    state,
                    identity=identity,
                    ready_path=ready_path,
                    new_index=new_index,
                    old_index=old_index,
                )
            except Exception as e:  # noqa: BLE001 后台线程不能让进程崩溃；请求继续走旧路径
                _log_server_error(e, f"{file_kind}-db-background-build")
                try:
                    if tmp_path.exists():
                        tmp_path.unlink()
                except OSError:
                    pass
                with lock:
                    current = state.get("job")
                    if current and current.get("identity") == identity:
                        current["failed_at"] = time.time()
                        current["error"] = str(e)
                        current["thread"] = None

        thread = threading.Thread(
            target=worker,
            name=f"search-build-{file_kind}-{_search_identity_digest(identity)}",
            daemon=True,
        )
        state["job"] = {
            "identity": identity,
            "thread": thread,
            "started_at": time.time(),
            "failed_at": 0.0,
        }
        thread.start()
        raise SearchIndexBuilding(f"{file_kind} search index background build started")


def _app_search_identity(items):
    # apps_all 的 key 已包含 apps/cards/overrides/custom/local-cards 的 mtime+size；
    # 长度作为最后一道廉价校验，避免异常时间戳精度导致复用空/旧派生库。
    return repr((
        "apps-search-v1",
        library_search.LibrarySearchIndex.SCHEMA_VERSION if library_search else 0,
        _APPS_CACHE.get("key"),
        len(items) if isinstance(items, list) else -1,
    ))


def _get_app_search_index(items):
    """按 apps_all 缓存身份复用 SQLite 派生索引；大数据改由后台构建。"""
    identity = _app_search_identity(items)

    def rebuild(index, rows):
        index.replace_apps(rows)

    return _get_or_build_search_index(
        lock=_SEARCH_BUILD_LOCK,
        state=_APP_SEARCH_STATE,
        file_kind="apps",
        index_kind="app",
        identity=identity,
        items=items,
        rebuilder=rebuild,
        meta_key="apps_identity",
    )


def _apps_page_via_db(
    items,
    *,
    page,
    limit,
    q,
    tags,
    categories,
    typ,
    ranking,
    author,
    section_ids,
    hidden_only,
    edited_only,
    override_ids,
    hide_no_raw,
    sort,
    seed,
):
    index = _get_app_search_index(items)
    result = index.search_apps(
        q=q,
        tags=tags,
        categories=categories,
        author=author,
        typ=typ,
        ranking=ranking,
        section_ids=section_ids,
        hidden_only=hidden_only,
        edited_only=edited_only,
        edited_ids=override_ids,
        hide_no_raw=hide_no_raw,
        sort=sort,
        seed=seed,
        page=page,
        limit=limit,
    )
    if card_formats is not None:
        result["items"] = [card_formats.trim_list_item(a) for a in result["items"]]
    return result


def _get_simple_search_index(kind, items, identity, rebuilder):
    """书籍/影视/短视频派生库复用；每类一个身份哈希文件，大数据后台构建。"""
    state = _SIMPLE_SEARCH_STATES.setdefault(
        kind, {"key": None, "index": None, "path": None, "job": None}
    )
    return _get_or_build_search_index(
        lock=_SEARCH_BUILD_LOCK,
        state=state,
        file_kind=kind,
        index_kind=kind,
        identity=identity,
        items=items,
        rebuilder=rebuilder,
        meta_key="items_identity",
    )


def _books_page_via_db(
    visible,
    *,
    page,
    limit,
    q,
    categories,
    edited_only,
    override_ids,
    sort,
    seed,
):
    identity = repr((
        "books-search-v1",
        library_search.LibrarySearchIndex.SCHEMA_VERSION,
        _BOOKS_CACHE.get("key"),
        len(visible),
        MIN_BOOK_WORDS,
    ))

    def rebuild(index, items):
        index.replace_books(items)

    index = _get_simple_search_index("book", visible, identity, rebuild)
    # books_visible() 已完成 hidden 与短篇过滤；这里不能再按 hidden=0 过滤一次。
    return index.search_simple(
        "book",
        q=q,
        categories=categories,
        edited_only=edited_only,
        edited_ids=override_ids,
        hidden_mode="all",
        sort=sort,
        seed=seed,
        page=page,
        limit=limit,
    )


def _media_search_identity(kind, items):
    index_name = "movies-index.json" if kind == "movie" else "shorts-index.json"
    local_name = "local-movies.json" if kind == "movie" else "local-shorts.json"
    return repr((
        f"{kind}-search-v1",
        library_search.LibrarySearchIndex.SCHEMA_VERSION,
        tuple(_stamp(DATA / index_name)),
        tuple(_stamp(DATA / local_name)),
        tuple(_stamp(OVERRIDES)),
        len(items),
    ))


def _media_page_via_db(
    kind,
    all_items,
    *,
    page,
    limit,
    q,
    categories,
    sources,
    sort,
    seed,
):
    # episodes 只用于详情/播放，不参与列表检索；建索引前剔除，避免 20 万条目时库体积被分集放大。
    index_items = [
        {k: v for k, v in m.items() if k != "episodes"} if isinstance(m, dict) else m
        for m in all_items
    ]
    identity = _media_search_identity(kind, index_items)

    def rebuild(index, items):
        index.replace_media(kind, items)

    index = _get_simple_search_index(kind, index_items, identity, rebuild)
    return index.search_simple(
        kind,
        q=q,
        categories=categories,
        sources=sources,
        hidden_mode="all",
        sort=sort,
        seed=seed,
        page=page,
        limit=limit,
    )


_MEDIA_TITLE_PUNCT = re.compile(r"[\s（）()【】\[\]「」『』·,，。.．!！?？:：;；\-—_/\\|*~#]+")

def _media_title_key(title):
    text = re.sub(r"\s+", "", str(title or "")).lower()
    return _MEDIA_TITLE_PUNCT.sub("", text) or "未命名"

def _merge_media_groups(items, kind: str):
    """按归一化标题合并同名影视/短视频条目，把各自携带的分集与来源汇总到一部。

    同名但集数不同的记录合并后，播放页选集可互通切换；按集数标题与直链去重，
    不改动原始索引文件，只在聚合层输出。
    """
    groups, order = {}, []
    for m in items:
        if not isinstance(m, dict) or not m.get("id"):
            continue
        k = _media_title_key(m.get("title"))
        if k not in groups:
            groups[k] = []
            order.append(k)
        groups[k].append(m)
    merged = []
    for k in order:
        members = groups[k]
        if len(members) == 1:
            merged.append(members[0])
            continue
        members.sort(key=lambda m: (
            bool(m.get("cover")),
            len(m.get("episodes") or []),
            _sort_num(m.get("updated")),
        ), reverse=True)
        master = dict(members[0])
        _fill_fields = ("cover", "coverRemote", "year", "category", "region", "actors", "director", "description", "source", "sourceType")
        for other in members[1:]:
            for f in _fill_fields:
                if not master.get(f) and other.get(f):
                    master[f] = other.get(f)
        ep_seen, merged_eps, src_seen, merged_sources = set(), [], set(), []

        def _add_ep(ep):
            if not isinstance(ep, dict):
                return
            url = str(ep.get("url") or ep.get("sourceUrl") or "").strip()
            eid = str(ep.get("id") or ("ep-" + _episode_key(url)))
            dedup_key = url or eid
            if dedup_key in ep_seen:
                return
            ep_seen.add(dedup_key)
            merged_eps.append(ep)

        def _add_src(src):
            if not isinstance(src, dict):
                return
            url = str(src.get("url") or "").strip()
            key = str(src.get("site") or url)
            if not key or key in src_seen:
                return
            src_seen.add(key)
            merged_sources.append(src)

        for ep in (master.get("episodes") or []):
            _add_ep(ep)
        for src in (master.get("sources") or []):
            _add_src(src)
        for other in members[1:]:
            for ep in (other.get("episodes") or []):
                _add_ep(ep)
            for src in (other.get("sources") or []):
                _add_src(src)
        master["episodes"] = merged_eps
        if merged_sources:
            master["sources"] = merged_sources
        master["mergedFrom"] = [str(o.get("id")) for o in members[1:] if o.get("id")]
        merged.append(master)
    return merged


_MEDIA_AGG_CACHE = {}


def _cached_media_all(kind: str, loader):
    """按索引文件 + 覆写文件的 mtime/size 戳缓存聚合结果；单飞加载，命中不重读几十 MB 索引。"""
    idx = DATA / ("movies-index.json" if kind == "movies" else "shorts-index.json")
    key = (tuple(_stamp(idx)), tuple(_stamp(OVERRIDES)))
    with _INDEX_LOCK:
        hit = _MEDIA_AGG_CACHE.get(kind)
        if hit and hit[0] == key:
            return hit[1]
        items = loader()
        _MEDIA_AGG_CACHE[kind] = (key, items)
        return items


def movies_all():
    def _load():
        raw = read_json_file(DATA / "movies-index.json", [])
        items = raw if isinstance(raw, list) else []
        seen = {str(x.get("id")) for x in items if isinstance(x, dict) and x.get("id")}
        if local_library:
            for m in local_library.load_local("movies"):
                if isinstance(m, dict) and m.get("id") and str(m["id"]) not in seen:
                    items.append(m)
                    seen.add(str(m["id"]))
        merged = _merge_media_groups([x for x in items if isinstance(x, dict) and x.get("id")], "movies")
        ov = read_overrides().get("movies") or {}
        for m in merged:
            if isinstance(m, dict) and ov.get(str(m.get("id"))):
                _apply_media_override(m, ov[str(m.get("id"))])
        return merged
    return _cached_media_all("movies", _load)


def shorts_all():
    def _load():
        raw = read_json_file(DATA / "shorts-index.json", [])
        items = raw if isinstance(raw, list) else []
        seen = {str(x.get("id")) for x in items if isinstance(x, dict) and x.get("id")}
        if local_library:
            for s in local_library.load_local("shorts"):
                if isinstance(s, dict) and s.get("id") and str(s["id"]) not in seen:
                    items.append(s)
                    seen.add(str(s["id"]))
        merged = _merge_media_groups([x for x in items if isinstance(x, dict) and x.get("id")], "shorts")
        ov = read_overrides().get("shorts") or {}
        for s in merged:
            if isinstance(s, dict) and ov.get(str(s.get("id"))):
                _apply_media_override(s, ov[str(s.get("id"))])
        return merged
    return _cached_media_all("shorts", _load)


_IMPORT_ALIASES = {
    "title": ["标题", "名称", "片名", "作品名", "书名", "title"],
    "cover": ["封面", "封面图", "封面地址", "封面url", "cover", "coverurl"],
    "url": ["播放", "播放地址", "播放链接", "链接", "源", "播放源", "地址", "m3u8", "mp4", "episode", "url"],
    "episodeTitle": ["集数", "分集", "分集标题", "剧集标题", "章节", "episode", "episodetitle"],
    "category": ["分类", "类别", "类型", "category"],
    "source": ["来源", "来源站", "网站", "source"],
    "sourceUrl": ["原网页", "原地址", "来源链接", "sourceurl"],
}


def _pick_row(row: dict, field: str) -> str:
    aliases = _IMPORT_ALIASES[field]
    for key, value in row.items():
        if str(key or "").strip().lower() in aliases:
            if value not in (None, ""):
                return str(value).strip()
    return ""


def _rows_from_sheet(rows):
    header = []
    for raw in rows:
        if not header:
            header = [str(x or "").strip() for x in raw]
            continue
        yield {header[i]: raw[i] if i < len(raw) else "" for i in range(len(header))}


def parse_import_rows(raw: bytes, content_type: str, filename: str):
    name = str(filename or "").lower()
    if name.endswith(".xlsx") or name.endswith(".xlsm"):
        try:
            from openpyxl import load_workbook
            wb = load_workbook(io.BytesIO(raw), read_only=True, data_only=True)
            ws = wb.active
            return list(_rows_from_sheet(ws.iter_rows(values_only=True)))
        except Exception as exc:
            # 不回吐底层异常文本（可能含路径/上游信息）；对外仅保留类型名。
            raise ValueError("Excel 解析失败：" + type(exc).__name__)
    text = raw.decode("utf-8-sig", errors="ignore")
    if not text.strip():
        text = raw.decode("gb18030", errors="ignore")
    dialect = csv.excel_tab if "\t" in text.splitlines()[0:1][0] else csv.excel
    reader = csv.DictReader(io.StringIO(text), dialect=dialect)
    return list(reader)


def _media_import_id(kind: str, title: str, cover: str):
    digest = hashlib.sha1((kind + "|" + title + "|" + cover).encode("utf-8")).hexdigest()[:16]
    return "imp-" + digest


def import_media_rows(kind: str, rows: list):
    if kind not in ("movies", "shorts"):
        raise ValueError("仅支持影视或短视频导入")
    index_path = DATA / ("movies-index.json" if kind == "movies" else "shorts-index.json")
    existing = read_json_file(index_path, [])
    if not isinstance(existing, list):
        existing = []
    by_key = {}
    for item in existing:
        if isinstance(item, dict) and item.get("id"):
            by_key[str(item["id"])] = item
    groups = {}
    skipped = 0
    no_source = 0
    for row in rows:
        if not isinstance(row, dict):
            continue
        title = _pick_row(row, "title")
        url = _pick_row(row, "url")
        cover = _pick_row(row, "cover")
        if not title:
            skipped += 1
            continue
        key = _media_import_id(kind, title, cover)
        group = groups.setdefault(key, {
            "id": key,
            "title": title,
            "cover": cover,
            "category": _pick_row(row, "category") or ("短视频" if kind == "shorts" else "影视"),
            "source": _pick_row(row, "source") or "表格导入",
            "sourceUrl": _pick_row(row, "sourceUrl") or "",
            "episodes": [],
            "tags": [],
            "updated": int(time.time()),
        })
        if url:
            ep_title = _pick_row(row, "episodeTitle") or (f"第 {len(group['episodes']) + 1} 集" if len(group["episodes"]) else "正文")
            ep_kind = "direct" if _MEDIA_URL_RE.search(url) else "web"
            group["episodes"].append({
                "id": "ep-" + hashlib.sha1(url.encode("utf-8")).hexdigest()[:12],
                "title": ep_title[:120],
                "kind": ep_kind,
                "url": url,
                "site": group["source"],
                "sourceUrl": url,
            })
        else:
            no_source += 1
    if not groups:
        return {"ok": False, "error": "表格中没有可导入的有效条目", "skipped": skipped, "no_source": no_source}
    for item in groups.values():
        by_key[item["id"]] = item
    merged = list(by_key.values())
    with WRITE_LOCK:
        write_json_file(index_path, merged)
    return {"ok": True, "imported": len(groups), "merged": len(merged), "skipped": skipped, "no_source": no_source}


_BULK_KINDS = ("cards", "books", "movies", "shorts")
_BULK_TARGETS = {
    "cards": {
        "custom": CUSTOM,
        "local": DATA / "local-cards.json",
    },
    "books": {"local": DATA / "local-books.json"},
    "movies": {"local": DATA / "movies-index.json"},
    "shorts": {"local": DATA / "shorts-index.json"},
}


def _bulk_name(item: dict) -> str:
    for key in ("name", "title"):
        value = item.get(key)
        if value not in (None, ""):
            return str(value).strip()
    return ""


def _bulk_name_key(name: str) -> str:
    return re.sub(r"\s+", "", str(name or "")).lower()


def _bulk_clean_item(raw: dict) -> dict:
    item = dict(raw)
    item_id = str(item.get("id") or "").strip()
    if not item_id or not SAFE_ID_RE.match(item_id):
        digest = hashlib.sha1((_bulk_name(item) + "|" + uuid.uuid4().hex).encode("utf-8")).hexdigest()[:16]
        item["id"] = "bulk-" + digest
    now = int(time.time())
    item.setdefault("created", now)
    item.setdefault("updated", now)
    return item


def _bulk_target_bucket(item: dict) -> str:
    source_type = str(item.get("sourceType") or "")
    if source_type == "local-file" or item.get("localImport"):
        return "local"
    item_id = str(item.get("id") or "")
    if item.get("custom") or re.match(r"^local-(?!card-)", item_id):
        return "custom"
    return "local"


def bulk_export_payload():
    sources = {
        "cards": apps_all(),
        "books": books_all(),
        "movies": movies_all(),
        "shorts": shorts_all(),
    }
    items = {}
    counts = {}
    for kind in _BULK_KINDS:
        clean = []
        for raw in sources.get(kind) or []:
            if not isinstance(raw, dict):
                continue
            if not _bulk_name(raw):
                continue
            clean.append(raw)
        items[kind] = clean
        counts[kind] = len(clean)
    return {
        "format": "offline-library-backup",
        "version": 1,
        "exportedAt": int(time.time()),
        "counts": counts,
        "items": items,
    }


_BULK_SHARD_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")


def _bulk_valid_shard(shard: Any, item_id: str) -> Optional[str]:
    """分片标识白名单校验；非法值回退 id[:2]，仍非法返回 None。"""
    s = str(shard or "").strip()
    if _BULK_SHARD_RE.match(s):
        return s
    fallback = (item_id or "")[:2]
    if fallback and _BULK_SHARD_RE.match(fallback):
        return fallback
    return None


def _bulk_confined_root(root: Path, rel: str) -> Optional[Path]:
    """resolve 后断言目标仍在 root 内；拒绝穿越/绝对路径/越界（目标可尚未存在）。"""
    rel = str(rel or "").replace("\\", "/").lstrip("/")
    parts = [p for p in rel.split("/") if p not in ("", ".")]
    if not parts or any(p == ".." for p in parts):
        return None
    try:
        root_resolved = root.resolve()
        target = (root_resolved / Path(*parts)).resolve()
    except OSError:
        return None
    if target != root_resolved and not str(target).startswith(str(root_resolved) + os.sep):
        return None
    return target


def _bulk_detail_path(kind: str, item: dict) -> Optional[Path]:
    item_id = str(item.get("id") or "")
    root = DETAIL_ROOTS.get(kind)
    if not root or not item_id or not SAFE_ID_RE.match(item_id):
        return None
    shard = _bulk_valid_shard(item.get("shard"), item_id)
    if not shard:
        return None
    return _bulk_confined_root(root, f"{shard}/{item_id}.json")


def _bulk_probe_artifacts(kind: str, item: dict) -> dict:
    """探测详情/归档/封面在目标环境是否真实存在（JSON-only 导入不还原附件）。"""
    info = {"detailExists": False, "archiveExists": False, "coverExists": True,
            "obj": None, "archObj": None, "detailPath": None, "archivePath": None}
    item_id = str(item.get("id") or "")
    dp = _bulk_detail_path(kind, item)
    info["detailPath"] = str(dp) if dp else None
    if dp is not None and dp.is_file():
        info["detailExists"] = True
        try:
            info["obj"] = json.loads(dp.read_text(encoding="utf-8"))
        except Exception:
            info["obj"] = None
    arch_paths = []
    for rel in (item.get("localPath"), item.get("sourceUrl")):
        safe = _bulk_safe_path(rel, LOCAL_FILES_ROOT, strip_prefix="local-files")
        if safe is not None:
            arch_paths.append(safe)
    shard = _bulk_valid_shard(item.get("shard"), item_id)
    if item_id and SAFE_ID_RE.match(item_id) and shard:
        ap = _bulk_confined_root(CARD_ARCHIVE, f"{shard}/{item_id}.json")
        if ap is not None:
            arch_paths.append(ap)
    for ap in arch_paths:
        if ap.is_file():
            info["archiveExists"] = True
            info["archivePath"] = str(ap)
            try:
                info["archObj"] = json.loads(ap.read_text(encoding="utf-8"))
            except Exception:
                info["archObj"] = None
            break
    cover = str(item.get("cover") or "")
    if cover and not cover.startswith(("data:", "http://", "https://")):
        info["coverExists"] = _bulk_safe_path(cover, ROOT) is not None
    return info


def _bulk_card_from_obj(obj):
    """从详情信封或归档原始 schema 中取归一化 card 结构。"""
    if not isinstance(obj, dict):
        return {}
    if isinstance(obj.get("card"), dict):
        return obj["card"]
    if isinstance(obj.get("mods"), list):
        return obj
    return {}


def _bulk_correct_imported(kind: str, item: dict) -> list:
    """按真实存在性校正导入记录的悬空标志，返回缺失产物清单（detail/archive/cover）。"""
    miss = []
    probe = _bulk_probe_artifacts(kind, item)
    obj = probe["obj"] if isinstance(probe["obj"], dict) else probe["archObj"]
    card = _bulk_card_from_obj(obj)
    mods = card.get("mods") if isinstance(card.get("mods"), list) else []
    raw_present = bool(card.get("rawJson")) or bool(mods) or bool((card.get("character") or {}).get("prompt"))
    starter_present = bool(card.get("interactiveStarter"))
    if isinstance(obj, dict):
        starter_present = starter_present or bool(obj.get("interactiveStarter")) or bool(obj.get("starter"))

    has_detail = probe["detailExists"]
    has_archive = probe["archiveExists"]
    item["hasDetail"] = has_detail
    item["hasRaw"] = bool(raw_present and (has_detail or has_archive))
    item["hasStarter"] = bool(starter_present and (has_detail or has_archive))
    caps = item.get("capabilities")
    if isinstance(caps, dict):
        caps["canRunLocally"] = bool(has_detail or has_archive)
        caps["hasInteractiveStarter"] = bool(starter_present and (has_detail or has_archive))
        caps["hasRaw"] = item["hasRaw"]
    if not has_detail:
        miss.append("detail")
    if not has_archive:
        miss.append("archive")
    if not probe["coverExists"]:
        miss.append("cover")
    return miss


def _bulk_rebuild_from_embedded(kind: str, item: dict):
    """记录内嵌完整 card/rawJson 时，仅在目标文件缺失时原子重建详情/归档；不覆盖、不删数据。

    返回 (rebuilt, invalid)：invalid 为被安全校验拒绝的目标（detail/archive）说明列表。
    """
    rebuilt: list = []
    invalid: list = []
    card_obj = item.get("card") if isinstance(item.get("card"), dict) else None
    raw_obj = item.get("rawJson") if isinstance(item.get("rawJson"), dict) else None
    if card_obj is None and raw_obj is None:
        return rebuilt, invalid
    item_id = str(item.get("id") or "")
    if not item_id or not SAFE_ID_RE.match(item_id):
        return rebuilt, ["invalid id"]
    dp = _bulk_detail_path(kind, item)
    if dp is None:
        invalid.append("detail path invalid")
    elif not dp.is_file() and isinstance(card_obj, dict):
        detail_env = {"code": 0, "msg": "", "data": item.get("data") or {}, "card": card_obj}
        dp.parent.mkdir(parents=True, exist_ok=True)
        write_json_file(dp, detail_env)
        rebuilt.append("detail")
    shard = _bulk_valid_shard(item.get("shard"), item_id)
    ap = None
    if shard:
        ap = _bulk_confined_root(CARD_ARCHIVE, f"{shard}/{item_id}.json")
    if ap is None:
        invalid.append("archive path invalid")
    if isinstance(raw_obj, dict) and ap is not None and not ap.is_file():
        ap.parent.mkdir(parents=True, exist_ok=True)
        write_json_file(ap, raw_obj)
        rebuilt.append("archive")
    return rebuilt, invalid


def bulk_import_payload(payload: dict):
    if not isinstance(payload, dict):
        raise ValueError("备份文件必须是 JSON 对象")
    raw_items = payload.get("items")
    if not isinstance(raw_items, dict):
        raw_items = payload
    imported = {kind: 0 for kind in _BULK_KINDS}
    duplicates = {kind: 0 for kind in _BULK_KINDS}
    skipped = {kind: 0 for kind in _BULK_KINDS}
    missing_artifacts = {kind: [] for kind in _BULK_KINDS}
    invalid_paths = {kind: [] for kind in _BULK_KINDS}
    loaded = {kind: {} for kind in _BULK_KINDS}
    all_existing_ids = set()
    all_existing_names = set()
    for pool in (apps_all(), books_all(), movies_all(), shorts_all()):
        for x in pool:
            if not isinstance(x, dict):
                continue
            if x.get("id"):
                all_existing_ids.add(str(x.get("id")))
            name = _bulk_name(x)
            if name:
                all_existing_names.add(_bulk_name_key(name))

    for kind in _BULK_KINDS:
        targets = _BULK_TARGETS[kind]
        for bucket, path in targets.items():
            existing = read_json_file(path, [])
            if not isinstance(existing, list):
                existing = []
            loaded.setdefault(kind, {})[bucket] = {
                "path": path,
                "items": existing,
                "ids": {str(x.get("id")) for x in existing if isinstance(x, dict) and x.get("id")},
                "names": {_bulk_name_key(_bulk_name(x)) for x in existing if isinstance(x, dict) and _bulk_name(x)},
            }

    for kind in _BULK_KINDS:
        for raw in raw_items.get(kind) or []:
            if not isinstance(raw, dict):
                skipped[kind] += 1
                continue
            name = _bulk_name(raw)
            if not name:
                skipped[kind] += 1
                continue
            item = _bulk_clean_item(raw)
            item_id = str(item.get("id"))
            name_key = _bulk_name_key(name)
            bucket = _bulk_target_bucket(item)
            store = loaded[kind][bucket]
            if item_id in all_existing_ids or name_key in all_existing_names or item_id in store["ids"] or name_key in store["names"]:
                duplicates[kind] += 1
                continue
            store["items"].append(item)
            store["ids"].add(item_id)
            store["names"].add(name_key)
            all_existing_ids.add(item_id)
            all_existing_names.add(name_key)
            imported[kind] += 1
            # B2-P1-003：内嵌完整数据则仅补缺重建详情/归档；再按真实存在性校正悬空标志。
            _rebuilt, _invalid = _bulk_rebuild_from_embedded(kind, item)
            if _invalid:
                invalid_paths[kind].append({"id": item_id, "name": name, "invalid": _invalid})
            missing = _bulk_correct_imported(kind, item)
            if missing:
                missing_artifacts[kind].append({"id": item_id, "name": name, "missing": missing})
            # V-02：内嵌 card/rawJson 仅作重建输入，不入索引，避免索引大字段二次往返膨胀。
            item.pop("card", None)
            item.pop("rawJson", None)

    with WRITE_LOCK:
        for kind in _BULK_KINDS:
            for bucket, store in loaded[kind].items():
                write_json_file(store["path"], store["items"])

    warnings = []
    total_missing = sum(len(v) for v in missing_artifacts.values())
    if total_missing:
        warnings.append("JSON-only 备份不含详情/归档/封面附件；缺失项标志已按目标环境实际存在性校正，完整附件请使用 zip 备份恢复。")
    total_invalid = sum(len(v) for v in invalid_paths.values())
    if total_invalid:
        warnings.append("部分记录的分片/路径标识非法或越界，已跳过对应详情/归档重建，未写入库根之外。")
    return {"ok": True, "imported": imported, "duplicates": duplicates, "skipped": skipped,
            "warnings": warnings, "missingArtifacts": missing_artifacts,
            "invalidPaths": invalid_paths}


def _bulk_safe_path(rel: str, root: Path, strip_prefix: str = "") -> Optional[Path]:
    rel = str(rel or "").replace("\\", "/").lstrip("/")
    if not rel or rel.startswith(("http://", "https://", "data:")):
        return None
    parts = [p for p in rel.split("/") if p not in ("", ".")]
    if strip_prefix and parts and parts[0] == strip_prefix:
        parts = parts[1:]
    if any(p == ".." for p in parts) or not parts:
        return None
    try:
        root_resolved = root.resolve()
        target = (root_resolved / Path(*parts)).resolve()
    except OSError:
        return None
    if target != root_resolved and not str(target).startswith(str(root_resolved) + os.sep):
        return None
    return target if target.is_file() else None


def _bulk_add_file(zf: zipfile.ZipFile, target: Path, root: Path, arc_prefix: str = "") -> tuple[int, int]:
    if not target or not target.is_file():
        return 0, 0
    arc = target.relative_to(root).as_posix()
    if arc_prefix:
        arc = f"{arc_prefix}/{arc}"
    zf.write(target, arc)
    return 1, target.stat().st_size


def bulk_export_zip_path() -> Path:
    manifest = bulk_export_payload()
    export_dir = DATA / "exports"
    export_dir.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime("%Y%m%d-%H%M%S")
    zip_path = export_dir / f"local-library-backup-{stamp}.zip"
    file_count = 0
    byte_count = 0

    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("manifest.json", json.dumps(manifest, ensure_ascii=False, separators=(",", ":")))
        for kind, items in manifest["items"].items():
            detail_root = DETAIL_ROOTS[kind]
            for item in items:
                if not isinstance(item, dict):
                    continue
                item_id = str(item.get("id") or "").strip()
                shard = str(item.get("shard") or item_id[:2]).strip()
                if not item_id or not shard:
                    continue
                detail_path = detail_root / shard / f"{item_id}.json"
                if detail_path.is_file():
                    added, size = _bulk_add_file(zf, detail_path, ROOT)
                    file_count += added
                    byte_count += size
                if kind == "books":
                    chapters_dir = detail_path.parent / item_id / "chapters"
                    if chapters_dir.is_dir():
                        for chapter_file in chapters_dir.rglob("*.json"):
                            added, size = _bulk_add_file(zf, chapter_file, ROOT)
                            file_count += added
                            byte_count += size
                cover_path = _bulk_safe_path(item.get("cover") or "", ROOT)
                if cover_path:
                    added, size = _bulk_add_file(zf, cover_path, ROOT)
                    file_count += added
                    byte_count += size
                archive_path = _bulk_safe_path(
                    item.get("localPath") or item.get("sourceUrl") or "",
                    LOCAL_FILES_ROOT,
                    strip_prefix="local-files",
                )
                if archive_path:
                    added, size = _bulk_add_file(zf, archive_path, LOCAL_FILES_ROOT, arc_prefix="local-files")
                    file_count += added
                    byte_count += size

    manifest["archive"] = {"files": file_count, "bytes": byte_count}
    zip_path.with_suffix(".manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    # 20261215 修复：备份 zip 按 OFFLINE_LIB_BACKUP_KEEP（默认 5）只留最新 N 份；
    # 仅匹配 local-library-backup-*.zip，manifest 旁车与其它文件一律不碰。
    try:
        keep = int(os.environ.get("OFFLINE_LIB_BACKUP_KEEP", "5") or 5)
        if keep > 0:
            backups = sorted(
                [p for p in export_dir.glob("local-library-backup-*.zip")],
                key=lambda p: p.stat().st_mtime, reverse=True)
            for stale in backups[keep:]:
                stale.unlink()
    except Exception:
        pass
    return zip_path


def bulk_import_archive(content: bytes, filename: str = "") -> dict:
    if zipfile.is_zipfile(io.BytesIO(content)):
        if len(content) > MAX_BULK_IMPORT_BYTES:
            raise ValueError("备份包超过大小上限")
        allowed = {"apps", "books", "movies", "shorts", "covers", "local-files"}
        with zipfile.ZipFile(io.BytesIO(content)) as zf:
            if "manifest.json" not in zf.namelist():
                raise ValueError("备份包缺少 manifest.json")
            manifest = json.loads(zf.read("manifest.json").decode("utf-8-sig"))
            for info in zf.infolist():
                arc = info.filename.replace("\\", "/")
                if arc == "manifest.json" or arc.endswith("/"):
                    continue
                parts = [p for p in arc.split("/") if p]
                if not parts or parts[0] not in allowed:
                    raise ValueError(f"备份包包含非法路径：{arc}")
                ext = Path(parts[-1]).suffix.lower()
                if ext in _BULK_IMPORT_DENY_EXT:
                    raise ValueError(f"备份包包含危险文件类型：{arc}")
                root_resolved = ROOT.resolve()
                target = (root_resolved / Path(*parts)).resolve()
                if target != root_resolved and not str(target).startswith(str(root_resolved) + os.sep):
                    raise ValueError(f"备份包路径越界：{arc}")
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(zf.read(info.filename))
    else:
        manifest = json.loads(content.decode("utf-8-sig"))
    return bulk_import_payload(manifest)


def movie_categories(items=None):
    counts = {}
    for m in (items if items is not None else movies_all()):
        c = str(m.get("category") or "影视")
        counts[c] = counts.get(c, 0) + 1
    return [{"name": k, "count": v} for k, v in sorted(counts.items(), key=lambda x: (-x[1], x[0]))]


def movie_sources(items=None):
    counts = {}
    for m in (items if items is not None else movies_all()):
        s = str(m.get("source") or "本地")
        counts[s] = counts.get(s, 0) + 1
    return [{"name": k, "count": v} for k, v in sorted(counts.items(), key=lambda x: (-x[1], x[0]))]


def _media_page(qs, all_items, seed: str, default_category: str, kind: str):
    page = _int_arg(qs, "page", 1, 1, 100000)
    limit = _int_arg(qs, "limit", 48, 1, 120)
    q = (qs.get("q") or [""])[0].strip().lower()
    categories = _csv_arg(qs, "category")
    sources = _csv_arg(qs, "source")
    sort = (qs.get("sort") or ["updated"])[0].strip()

    if not _preheat_active() and _db_app_search_enabled() and library_search is not None:
        try:
            db_result = _media_page_via_db(
                kind,
                all_items,
                page=page,
                limit=limit,
                q=q,
                categories=categories,
                sources=sources,
                sort=sort,
                seed=seed,
            )
            db_result["categories"] = movie_categories(all_items)
            db_result["sources"] = movie_sources(all_items)
            cfg = _video_config()
            media_kind = "movies" if kind == "movie" else "shorts"
            for item in db_result.get("items") or []:
                _media_rights_view(item, media_kind, cfg)
            return db_result
        except SearchIndexBuilding:
            pass
        except Exception as e:  # noqa: BLE001 检索加速层必须可降级
            _log_server_error(e, kind + "-db-search-fallback")

    result = []
    for m in all_items:
        if categories and str(m.get("category") or "") not in categories:
            continue
        if sources and str(m.get("source") or "本地") not in sources:
            continue
        if q:
            text = " ".join(str(m.get(k) or "") for k in
                            ("title", "category", "region", "actors", "director", "description")).lower()
            if q not in text:
                continue
        result.append(m)
    if sort == "name":
        result.sort(key=lambda x: str(x.get("title") or ""))
    elif sort == "year":
        result.sort(key=lambda x: str(x.get("year") or ""), reverse=True)
    elif sort == "random":
        random.Random(seed).shuffle(result)
    else:
        result.sort(key=lambda x: int(_sort_num(x.get("updated"))), reverse=True)
    total = len(result)
    start = (page - 1) * limit
    # 列表卡片只展示标题/简介/标签，分集在详情接口按需取；这里剔除 episodes 以减小翻页 JSON 体积。
    items = [{k: v for k, v in m.items() if k != "episodes"} for m in result[start:start + limit]]
    cfg = _video_config()
    media_kind = "movies" if kind == "movie" else "shorts"
    for item in items:
        _media_rights_view(item, media_kind, cfg)
    return {
        "ok": True, "total": total, "page": page, "limit": limit,
        "pages": (total + limit - 1) // limit if limit else 0,
        "items": items,
        "categories": movie_categories(all_items),
        "sources": movie_sources(all_items),
    }


def movies_page(qs):
    # 20261217 预热守卫：idle/warming 期间只读 last-good 聚合缓存，不在请求线程解析 movies-index。
    if _preheat_active():
        cached = _MEDIA_AGG_CACHE.get("movies")
        all_items = cached[1] if cached is not None else []
    else:
        all_items = movies_all()
    return _media_page(qs, all_items, "movies", "影视", "movie")


def shorts_page(qs):
    # 20261217 预热守卫：idle/warming 期间只读 last-good 聚合缓存，不在请求线程解析 shorts-index。
    if _preheat_active():
        cached = _MEDIA_AGG_CACHE.get("shorts")
        all_items = cached[1] if cached is not None else []
    else:
        all_items = shorts_all()
    return _media_page(qs, all_items, "shorts", "短视频", "short")


def _episode_key(url: str) -> str:
    return hashlib.sha1(str(url or "").encode("utf-8")).hexdigest()[:12]


_MEDIA_URL_RE = re.compile(r"\.(mp4|m3u8|webm|m4v|mov)(?:\?|$)", re.I)


def _episode_title_key(title: str) -> str:
    text = str(title or "").strip()
    text = re.sub(r"\s*·\s*备用源\s*$", "", text).strip()
    episode_no = re.search(r"第\s*(\d{1,4})\s*[集话期]", text)
    if episode_no:
        return f"第{int(episode_no.group(1)):02d}集"
    return text or "网页来源"


def _episode_sort_key(ep: dict, idx: int):
    """选集排序：本地文件置顶；有集号的按集号升序；无集号的网页兜底排最后。"""
    title = str(ep.get("title") or "")
    if ep.get("kind") == "local":
        return (0, 0, idx)
    m = re.search(r"第\s*(\d{1,4})\s*[集话期]", title)
    if m:
        return (1, int(m.group(1)), idx)
    return (2, 0, idx)


def _episode_host(url: str) -> str:
    try:
        return urlparse(str(url or "")).hostname or ""
    except Exception:
        return ""


def movie_episodes(item: dict) -> list:
    """把本地归档和网页来源规范成播放页可用的选集列表。

    同一集只保留一个可播放直链；备用直链和网页播放器不作为可选选集。
    网页兜底地址写入 item["fallbackUrl"]，只有直链播放失败时由播放页使用。
    """
    if not isinstance(item, dict):
        return []
    episodes = []
    seen = set()
    local_path = str(item.get("localPath") or item.get("sourceUrl") or "")
    is_local = bool(item.get("localImport") or item.get("localPath"))
    local_files = item.get("localFiles")
    if is_local and isinstance(local_files, list) and local_files:
        for rec in local_files:
            if not isinstance(rec, dict):
                continue
            lp = str(rec.get("localPath") or "")
            if not lp:
                continue
            eid = str(rec.get("episodeId") or "ep-local")
            if eid in seen:
                continue
            seen.add(eid)
            episodes.append({
                "id": eid,
                "title": str(rec.get("title") or "本地文件"),
                "kind": "local",
                "url": "",
                "site": "本地",
                "sourceUrl": lp,
            })
    elif is_local and local_path:
        eid = "ep-local"
        seen.add(eid)
        episodes.append({
            "id": eid,
            "title": "本地文件",
            "kind": "local",
            "url": "",
            "site": "本地",
            "sourceUrl": local_path,
        })

    raw_items = []
    fallback_url = ""

    def _collect_episode(raw):
        nonlocal fallback_url
        if not isinstance(raw, dict):
            return
        url = str(raw.get("url") or raw.get("sourceUrl") or "").strip()
        if not url or not re.match(r"^https?://", url):
            return
        kind = str(raw.get("kind") or "web")
        is_media = bool(_MEDIA_URL_RE.search(url))
        if kind == "direct" and not is_media:
            kind = "web"
        title = str(raw.get("title") or raw.get("site") or "网页来源").strip() or "网页来源"
        raw_items.append({
            "id": str(raw.get("id") or ("ep-" + _episode_key(url))),
            "title": title[:120],
            "kind": kind,
            "url": url,
            "site": str(raw.get("site") or _episode_host(url)),
            "sourceUrl": url,
        })
        if not is_media and not fallback_url:
            fallback_url = url

    existing = item.get("episodes")
    if isinstance(existing, list) and existing:
        for raw in existing:
            _collect_episode(raw)
    else:
        sources = item.get("sources") or []
        if not isinstance(sources, list):
            sources = []
        if not sources and item.get("sourceUrl"):
            sources = [{
                "site": item.get("source") or _episode_host(str(item.get("sourceUrl"))),
                "url": item.get("sourceUrl"),
                "title": item.get("title") or "",
            }]
        for raw in sources:
            _collect_episode(raw)

    groups = {}
    order = []
    for raw in raw_items:
        key = _episode_title_key(raw["title"])
        if key not in groups:
            groups[key] = {"direct": None, "web": None}
            order.append(key)
        bucket = groups[key]["direct"] if raw["kind"] == "direct" else groups[key]["web"]
        if bucket is None:
            groups[key]["direct" if raw["kind"] == "direct" else "web"] = raw

    for key in order:
        group = groups[key]
        chosen = group["direct"] or group["web"]
        if not chosen:
            continue
        if chosen["id"] in seen:
            continue
        seen.add(chosen["id"])
        episodes.append(chosen)

    episodes[:] = [ep for _, ep in sorted(
        enumerate(episodes), key=lambda t: _episode_sort_key(t[1], t[0]))]

    item["fallbackUrl"] = str(item.get("sourceUrl") or fallback_url or "")
    return episodes


def _host_of_url(url: str) -> str:
    try:
        return (urlparse(str(url or "")).hostname or "").lower().rstrip(".")
    except Exception:
        return ""


def _movie_proxy_hosts() -> set:
    """本地影视代理只允许回环访问已归档影视来源，避免变成开放代理。"""
    hosts = set()

    def add_host(value):
        host = _host_of_url(value)
        if host:
            hosts.add(host)

    # 20261217 预热守卫：idle/warming 期间只读 last-good 聚合缓存，不重新解析影视索引。
    if _preheat_active():
        proxy_items = _cached_media_items("movies") + _cached_media_items("shorts")
    else:
        proxy_items = movies_all() + shorts_all()
    for m in proxy_items:
        add_host(m.get("sourceUrl"))
        for s in m.get("sources") or []:
            if isinstance(s, dict):
                add_host(s.get("url"))
        for e in m.get("episodes") or []:
            if isinstance(e, dict):
                add_host(e.get("url"))
                add_host(e.get("sourceUrl"))
    return hosts


def _remember_proxy_host(url: str) -> None:
    host = _host_of_url(url)
    if host:
        with _PROXY_LOCK:
            _PROXY_HOST_CACHE[host] = time.time() + _PROXY_HOST_TTL


def _proxy_approved_hosts() -> set:
    hosts = set(_movie_proxy_hosts())
    now = time.time()
    with _PROXY_LOCK:
        for host, expires in list(_PROXY_HOST_CACHE.items()):
            if expires >= now:
                hosts.add(host)
            else:
                _PROXY_HOST_CACHE.pop(host, None)
    return hosts


def _movie_host_allowed(host: str) -> bool:
    host = (host or "").lower().rstrip(".")
    if not host:
        return False
    # SSRF 兜底：回环/链路本地/私网/保留地址即使命中白名单也拒绝（私网段可经 env 放行）。
    blocked, _reason = netguard.host_blocked(host)
    if blocked:
        return False
    for known in _proxy_approved_hosts():
        if host == known or host.endswith("." + known):
            return True
    return False


def _movie_proxy_url_allowed(url: str) -> bool:
    try:
        parsed = urlparse(str(url or ""))
    except Exception:
        return False
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        return False
    blocked, _reason = netguard.host_blocked(parsed.hostname or "")
    if blocked:
        return False
    return _movie_host_allowed(parsed.hostname or "")


def _proxy_manifest_url(target: str, referer: str, base_url: str) -> str:
    query = urlencode({"url": target, "referer": referer or base_url})
    return "/api/video-proxy?" + query


def _rewrite_manifest(text: str, base_url: str, referer: str) -> str:
    # 部分站点的 m3u8 带 UTF-8 BOM；不去掉会把首行 #EXTM3U 当相对 URL 重写，
    # 导致 hls.js 解析失败。只去掉开头的 BOM，不改内容。
    text = str(text or "").lstrip("\ufeff")
    lines = []
    for line in text.splitlines():
        if line.startswith("#"):
            def replace_key(match):
                target = urljoin(base_url, (match.group(1) or "").replace("\\/", "/"))
                return 'URI="' + _proxy_manifest_url(target, referer, base_url) + '"'
            line = re.sub(r'URI="([^"]*)"', replace_key, line)
        elif line.strip():
            target = urljoin(base_url, line.strip())
            line = _proxy_manifest_url(target, referer, base_url)
        lines.append(line)
    return "\n".join(lines) + "\n"


def _proxy_cache_key(target: str, referer: str) -> str:
    return hashlib.sha1((target + "\n" + referer).encode("utf-8")).hexdigest()


def _proxy_cache_get(key: str):
    with _PROXY_LOCK:
        record = _PROXY_CACHE.get(key)
        if record and record["expires"] >= time.time():
            return record
    return None


def _proxy_cache_set(key: str, data: bytes, ttl: int) -> None:
    with _PROXY_LOCK:
        if len(_PROXY_CACHE) >= _PROXY_CACHE_MAX:
            oldest = min(_PROXY_CACHE, key=lambda item: _PROXY_CACHE[item]["expires"])
            _PROXY_CACHE.pop(oldest, None)
        _PROXY_CACHE[key] = {"data": data, "expires": time.time() + ttl}


def _html_attr_escape(v):
    """HTML 属性上下文完整转义（B-023）：& " ' < > 一律转义，属性 breakout 不成立。"""
    return (str(v or "")
            .replace("&", "&amp;").replace('"', "&quot;").replace("'", "&#39;")
            .replace("<", "&lt;").replace(">", "&gt;"))


_CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]")


def _proxy_safe_base(target, referer):
    """B-023：<base> 基准只取已批准上游的 scheme+origin；主机过影视白名单，拒绝控制字符/空白，
    不接受上游页面左右 URL 基准。无安全候选时返回空串（不注入 base，相对路径不导外公网）。"""
    for cand in (referer, target):
        try:
            u = urlparse(str(cand or ""))
        except Exception:
            continue
        if u.scheme not in ("http", "https") or not u.netloc:
            continue
        host = (u.hostname or "").lower().rstrip(".")
        if not _movie_host_allowed(host):
            continue
        if _CONTROL_RE.search(u.netloc + (u.path or "")):
            continue
        origin = f"{u.scheme}://{u.hostname}"
        if u.port:
            origin += f":{u.port}"
        return origin + "/"
    return ""


def _proxy_decode_body(raw, ctype):
    """编码收口：按 Content-Type charset 解码；缺省 utf-8，再回落 gb18030；不把 GBK 内容硬当 UTF-8。"""
    charset = ""
    m = re.search(r"charset=([^\s;]+)", str(ctype or ""), re.I)
    if m:
        charset = m.group(1).strip().strip('"').lower()
    for enc in (charset, "utf-8", "gb18030"):
        if not enc:
            continue
        try:
            return raw.decode(enc)
        except (LookupError, UnicodeDecodeError):
            continue
    return raw.decode("utf-8", errors="replace")


# R-COVER：远端封面代理。本地无封面时按需经后端取图，按文件头魔数识别图片；.bnc 等加密/非图片一律 404 回占位。
_COVER_MAX_BYTES = 12 * 1024 * 1024
_COVER_CACHE_TTL = 1800
_COVER_CTYPE = {
    ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png",
    ".gif": "image/gif", ".webp": "image/webp", ".avif": "image/avif", ".bmp": "image/bmp",
}


def _cover_host_ok(host: str) -> bool:
    """封面代理只放行公网主机；拒绝回环/私网/链路本地/保留/未指定地址，避免本机变成内网探针。"""
    host = (host or "").lower().rstrip(".")
    if not host:
        return False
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
            return False
    return True


def _guess_cover_ctype(data: bytes) -> str:
    ext = _image_ext("", data)
    return _COVER_CTYPE.get(ext, "application/octet-stream")


def open_cover_proxy(target: str, referer: str = ""):
    """抓取远端封面并返回图片字节；非 http/https、内网主机、超限、非图片均抛 RuntimeError。"""
    try:
        parsed = urlparse(str(target or ""))
    except Exception:
        raise RuntimeError("bad cover url")
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise RuntimeError("bad cover scheme")
    if not _cover_host_ok(parsed.hostname or ""):
        raise RuntimeError("cover host blocked")
    cache_key = "cover:" + str(target)
    cached = _proxy_cache_get(cache_key)
    if cached is not None:
        return {"data": cached["data"], "ctype": _guess_cover_ctype(cached["data"])}
    host = parsed.hostname or ""
    headers = {
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8",
        "Referer": referer or ("https://" + host + "/"),
    }
    if site_auth is not None:
        headers.update(site_auth.headers_for(target))
    req = Request(target, headers=headers, method="GET")
    opener = build_opener(_StrictRedirectHandler(_cover_host_ok))
    resp = opener.open(req, timeout=15)
    ctype_up = resp.headers.get("Content-Type", "")
    data = resp.read(_COVER_MAX_BYTES + 1)
    resp.close()
    if len(data) > _COVER_MAX_BYTES:
        raise RuntimeError("cover too large")
    ext = _image_ext(ctype_up, data)
    if not ext:
        raise RuntimeError("cover is not an image")
    _proxy_cache_set(cache_key, data, _COVER_CACHE_TTL)
    return {"data": data, "ctype": _COVER_CTYPE.get(ext, "application/octet-stream")}


def open_movie_proxy(target: str, referer: str = "", range_header: str = ""):
    """按需转发已归档影视的网页/HLS 清单与分片；主机白名单在入口和重定向逐跳校验。"""
    referer = referer or target
    parsed = urlparse(target)
    is_manifest = parsed.path.lower().endswith(".m3u8")
    key = _proxy_cache_key(target, referer)
    cached = _proxy_cache_get(key) if is_manifest else None
    if cached is not None:
        return {
            "manifest": True,
            "data": cached["data"],
            "ctype": "application/vnd.apple.mpegurl",
            "final_url": target,
            "headers": {},
        }

    headers = {
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        "Accept": "*/*",
        "Referer": referer,
    }
    if site_auth is not None:
        headers.update(site_auth.headers_for(target))
    req = Request(target, headers=headers, method="GET")
    if range_header and not is_manifest:
        req.add_header("Range", range_header)
    opener = build_opener(_StrictRedirectHandler(_movie_host_allowed))
    resp = opener.open(req, timeout=20)
    final_url = resp.geturl() or target
    _remember_proxy_host(final_url)
    ctype = resp.headers.get("Content-Type", "")

    if is_manifest or "mpegurl" in ctype.lower():
        raw = resp.read(MAX_PROXY_BODY + 1)
        if len(raw) > MAX_PROXY_BODY:
            raise RuntimeError("proxy body too large")
        text = raw.decode("utf-8", errors="replace")
        rewritten = _rewrite_manifest(text, final_url, referer)
        data = rewritten.encode("utf-8")
        _proxy_cache_set(key, data, _PROXY_MANIFEST_TTL)
        return {
            "manifest": True,
            "data": data,
            "ctype": "application/vnd.apple.mpegurl",
            "final_url": final_url,
            "headers": resp.headers,
        }

    if ctype.lower().startswith("text/html"):
        raw = resp.read(MAX_PROXY_BODY + 1)
        if len(raw) > MAX_PROXY_BODY:
            raise RuntimeError("proxy body too large")
        text = _proxy_decode_body(raw, ctype)
        # B-023：先剥离上游自带的 <base>，避免双重基准；随后至多注入一个经白名单校验的安全 base。
        text = re.sub(r"<base\b[^>]*>", " ", text, flags=re.I)
        inject_parts = []
        base_origin = _proxy_safe_base(final_url, referer)
        if base_origin:
            inject_parts.append(f'<base href="{_html_attr_escape(base_origin)}" />')
        inject_parts.append(
            '<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />')
        inject_parts.append(
            '<style>html,body{width:100%!important;max-width:100%!important;overflow-x:hidden!important;margin:0}'
            'img,video,iframe{max-width:100%!important}video{max-height:100%!important;height:auto!important}'
            '*{box-sizing:border-box}</style>')
        inject = "".join(inject_parts)
        if re.search(r"<head[^>]*>", text, re.I):
            text = re.sub(r"(<head[^>]*>)", lambda m: m.group(1) + inject,
                          text, count=1, flags=re.I)
        else:
            text = f'<!doctype html><head>{inject}</head>' + text
        return {
            "manifest": False,
            "html": True,
            "data": text.encode("utf-8"),
            "ctype": ctype,
            "final_url": final_url,
            "headers": resp.headers,
        }

    return {
        "manifest": False,
        "response": resp,
        "ctype": ctype,
        "final_url": final_url,
        "headers": resp.headers,
    }


def media_detail(kind: str, item_id):
    item_id = str(item_id or "").strip()
    if kind not in ("movies", "shorts") or not item_id or not SAFE_ID_RE.match(item_id):
        return None
    # 20261217 预热守卫：idle/warming 期间只读 last-good 聚合缓存。
    if _preheat_active():
        all_items = _cached_media_items(kind)
    else:
        all_items = movies_all() if kind == "movies" else shorts_all()
    archive_dir = ROOT / "movies" if kind == "movies" else ROOT / "shorts"
    sh = hashlib.sha1(item_id.encode("utf-8")).hexdigest()[:2]
    p = archive_dir / sh / f"{item_id}.json"
    index_item = next((m for m in all_items if str(m.get("id")) == item_id), None)
    detail = None
    if p.exists():
        try:
            obj = json.loads(p.read_text(encoding="utf-8"))
            detail = obj.get("movie") if isinstance(obj, dict) else None
        except Exception:
            detail = None
    if index_item and detail:
        merged = dict(index_item)
        merged.update({k: v for k, v in detail.items() if v not in (None, "", [])})
        # 详情页里没有封面和来源；这两项以已构建的索引为准。
        merged["cover"] = index_item.get("cover") or detail.get("cover") or ""
        merged["category"] = index_item.get("category") or detail.get("category") or ("短视频" if kind == "shorts" else "影视")
        merged["sources"] = index_item.get("sources") or detail.get("sources") or []
        merged["kind"] = kind
        merged["episodes"] = movie_episodes(merged)
        return _media_rights_view(merged, kind)
    if detail:
        detail["kind"] = kind
        detail["episodes"] = movie_episodes(detail)
        return _media_rights_view(detail, kind)
    if index_item:
        index_item = dict(index_item)
        index_item["kind"] = kind
        index_item["episodes"] = movie_episodes(index_item)
        return _media_rights_view(index_item, kind)
    return index_item


def movie_detail(item_id):
    return media_detail("movies", item_id)


def _app_detail_file(app_id: str, item: Dict[str, Any]) -> Optional[Path]:
    if not _safe_app_id(app_id):
        return None
    shard = str(item.get("shard") or "")
    candidates = []
    if shard:
        candidates.append(APPS / shard / f"{app_id}.json")
    candidates.append(APPS / shard_of(app_id) / f"{app_id}.json")
    for p in candidates:
        try:
            if p.exists():
                return p
        except OSError:
            continue
    return None


def _read_app_detail(app_id: str, item: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    p = _app_detail_file(app_id, item)
    if p is None:
        return None
    try:
        obj = json.loads(p.read_text(encoding="utf-8"))
        return obj if isinstance(obj, dict) else None
    except Exception:
        return None


def _archive_candidates(app_id: str, item: Dict[str, Any]) -> list:
    """归档候选路径：记录 localPath/sourceUrl > 记录分片 > sha1 分片 > id 前缀分片。"""
    cands: list = []
    for key in ("localPath", "sourceUrl"):
        rel = str(item.get(key) or "")
        if rel and not rel.startswith(("http://", "https://", "data:")):
            rel = rel.replace("\\", "/").lstrip("/")
            if rel.startswith("local-files/"):
                rel = rel[len("local-files/"):]
            cands.append(LOCAL_FILES_ROOT / rel)
    for sh in {str(item.get("shard") or ""), shard_of(app_id), app_id[:2]}:
        if sh:
            cands.append(CARD_ARCHIVE / sh / f"{app_id}.json")
    seen, out = set(), []
    for c in cands:
        s = str(c)
        if s not in seen:
            seen.add(s)
            out.append(c)
    return out


def _read_archive_card(app_id: str, item: Dict[str, Any]):
    """只读回读归档 JSON。返回 (obj, path, reason)；归档缺失/损坏不抛异常、不致 500。"""
    for p in _archive_candidates(app_id, item):
        try:
            if p.is_file():
                obj = json.loads(p.read_text(encoding="utf-8"))
                if isinstance(obj, dict):
                    return obj, p, None
        except Exception as exc:  # noqa: BLE001 - 回退路径必须容错
            return None, p, f"{type(exc).__name__}: {exc}"
    return None, None, "archive-not-found"


def _rel_or_none(p: Optional[Path]) -> Optional[str]:
    if p is None:
        return None
    try:
        return p.relative_to(ROOT).as_posix()
    except Exception:
        return str(p)


def _extract_alternate_greetings_for_view(card, obj, app_id: str, item: Dict[str, Any]) -> List[str]:
    """详情响应兜底提取备选开场白：既有 card → card.rawJson → 归档原卡 → 旧详情兼容归一化。"""
    if card_formats is None or not isinstance(card, dict):
        return []
    ch = card.get("character") if isinstance(card.get("character"), dict) else {}
    if isinstance(ch.get("alternateGreetings"), list):
        return list(ch.get("alternateGreetings") or [])
    raw_candidates = []
    if isinstance(card.get("rawJson"), dict):
        raw_candidates.append(card["rawJson"])
    if isinstance(obj, dict) and isinstance(obj.get("card"), dict) and isinstance(obj["card"].get("rawJson"), dict):
        raw_candidates.append(obj["card"]["rawJson"])
    if not raw_candidates:
        try:
            _arch_obj, _arch_path, _arch_reason = _read_archive_card(str(app_id), item)
            if isinstance(_arch_obj, dict):
                raw_candidates.append(_arch_obj)
        except Exception:
            pass
    for raw in raw_candidates:
        try:
            _norm = card_formats.normalize_dict(raw)
            _alts = (_norm.get("character") or {}).get("alternateGreetings")
            if isinstance(_alts, list) and _alts:
                return list(_alts)
            _d = raw.get("data") if isinstance(raw.get("data"), dict) else {}
            _has_key = any(k in raw for k in card_formats.ALTERNATE_GREETING_KEYS) or any(
                k in _d for k in card_formats.ALTERNATE_GREETING_KEYS)
            if isinstance(_alts, list) and _has_key:
                return list(_alts)
        except Exception:
            continue
    if isinstance(obj, dict):
        try:
            _legacy = card_formats.normalize_legacy_detail(obj)
            _alts = (_legacy.get("character") or {}).get("alternateGreetings")
            if isinstance(_alts, list):
                return list(_alts)
        except Exception:
            pass
    return []


def app_detail_view(app_id: str) -> Optional[Dict[str, Any]]:
    """详情按 id 二次加载：返回裁剪后的索引 item、既有详情 JSON、归一化卡片视图。

    归一化视图不携带 rawJson；原始 JSON 由 /api/app/<id>/raw-json 按需下发。
    """
    # 20261217 预热守卫：idle/warming 期间只读 last-good apps 缓存，不在请求线程解析索引。
    if _preheat_active():
        pool = _APPS_CACHE["items"] if _APPS_CACHE["items"] is not None else []
    else:
        pool = apps_all()
    item = next((a for a in pool if isinstance(a, dict) and str(a.get("id")) == str(app_id)), None)
    if item is None:
        return None
    obj = _read_app_detail(app_id, item)
    card: Optional[Dict[str, Any]] = None
    if isinstance(obj, dict) and card_formats is not None:
        stored = obj.get("card")
        if isinstance(stored, dict):
            card = dict(stored)
        else:
            card = None
            try:
                # 先按真实格式（catai / Tavern / DIY-AI / 通用 JSON）归一化；
                # 识别不出（旧本地卡）再回落既有详情 schema 的兼容视图。
                detected = card_formats.detect_dict_format(obj)
                if detected != "generic_json":
                    card = card_formats.normalize_dict(obj)
            except Exception:
                card = None
            if card is None:
                try:
                    card = card_formats.normalize_legacy_detail(obj)
                except Exception:
                    card = None
    if card is None:
        caps = item.get("capabilities") or {}
        card = {
            "id": str(item.get("id") or ""),
            "name": item.get("name") or "",
            "summary": item.get("summary") or "",
            "tags": item.get("tags") or [],
            "cover": item.get("cover") or "",
            "sourceFormat": item.get("sourceFormat") or "legacy",
            "character": {"prompt": "", "worldbook": "", "opening": "", "greeting": "",
                          "alternateGreetings": [],
                          "systemPrompt": "", "scenario": "", "personality": "",
                          "exampleDialogues": "", "postHistoryInstructions": ""},
            "mods": [],
            "interactiveStarter": None,
            "capabilities": {
                "canRunLocally": bool(caps.get("canRunLocally") or item.get("hasRaw")),
                "hasPrompt": bool(caps.get("hasPrompt") or item.get("preLength")),
                "hasWorldbook": bool(caps.get("hasWorldbook") or item.get("worldBookLength")),
                "hasInteractiveStarter": bool(caps.get("hasInteractiveStarter") or item.get("hasStarter")),
                "needsPrompt": bool(caps.get("needsPrompt") or item.get("needsPrompt")),
                "warning": caps.get("warning") or item.get("warning") or "",
            },
            "warnings": [],
        }
    # C：退化卡安全回退：主详情 mods 为空 / rawJson 缺失时，只读回读归档补全视图；
    # 归档缺失或损坏不抛 500，结构化记录原因。
    archive_note: Optional[Dict[str, Any]] = None
    if isinstance(card, dict) and not (card.get("mods") or []):
        arch_obj, arch_path, arch_reason = _read_archive_card(str(app_id), item)
        if arch_obj is not None and card_formats is not None:
            try:
                arch_card = card_formats.normalize_dict(arch_obj)
                if arch_card.get("mods"):
                    card["mods"] = arch_card["mods"]
                    if not (card.get("character") or {}).get("prompt"):
                        card["character"] = arch_card.get("character") or card.get("character")
                    archive_note = {"source": _rel_or_none(arch_path), "recovered": True}
                else:
                    archive_note = {"source": _rel_or_none(arch_path), "recovered": False,
                                    "reason": "archive-mods-empty"}
            except Exception as exc:  # noqa: BLE001 - 回退路径容错
                archive_note = {"source": _rel_or_none(arch_path), "recovered": False,
                                "reason": f"{type(exc).__name__}: {exc}"}
        elif arch_obj is None:
            archive_note = {"recovered": False, "reason": arch_reason}
    if archive_note is not None:
        card.setdefault("archiveFallback", archive_note)
        card.setdefault("warnings", [])

    _view_alternates = _extract_alternate_greetings_for_view(card, obj, app_id, item) if isinstance(card, dict) else []
    if isinstance(card, dict):
        _card_char = dict(card.get("character") or {}) if isinstance(card.get("character"), dict) else {}
        _card_char["alternateGreetings"] = list(_view_alternates)
        card["character"] = _card_char

    card.pop("rawJson", None)
    card["id"] = str(item.get("id") or card.get("id") or "")
    # B2-P2-006：detail.obj 包与 card 视图口径一致剥离 rawJson；完整 rawJson 仅由 /raw-json 端点提供。
    if isinstance(obj, dict):
        obj_clean = dict(obj)
        if isinstance(obj_clean.get("data"), dict):
            _data_clean = dict(obj_clean["data"])
            _mc_clean = dict(_data_clean.get("model_config") or {}) if isinstance(_data_clean.get("model_config"), dict) else {}
            _mc_clean["alternate_greetings"] = list(_view_alternates)
            _data_clean["model_config"] = _mc_clean
            obj_clean["data"] = _data_clean
        if isinstance(obj_clean.get("model_config"), dict):
            _mc_clean2 = dict(obj_clean.get("model_config") or {})
            _mc_clean2["alternate_greetings"] = list(_view_alternates)
            obj_clean["model_config"] = _mc_clean2
        if isinstance(obj_clean.get("card"), dict):
            _c = dict(obj_clean["card"])
            _cc = dict(_c.get("character") or {}) if isinstance(_c.get("character"), dict) else {}
            _cc["alternateGreetings"] = list(_view_alternates)
            _c["character"] = _cc
            _c.pop("rawJson", None)
            obj_clean["card"] = _c
        obj_clean.pop("rawJson", None)
        obj = obj_clean
    safe_item = card_formats.trim_list_item(item) if card_formats else item
    return {"item": safe_item, "detail": obj, "card": card}


def app_raw_json(app_id: str) -> Optional[Any]:
    # 20261217 预热守卫：idle/warming 期间只读 last-good apps 缓存。
    if _preheat_active():
        pool = _APPS_CACHE["items"] if _APPS_CACHE["items"] is not None else []
    else:
        pool = apps_all()
    item = next((a for a in pool if isinstance(a, dict) and str(a.get("id")) == str(app_id)), None)
    if item is None:
        return None
    obj = _read_app_detail(app_id, item)
    if isinstance(obj, dict):
        stored = obj.get("card")
        if isinstance(stored, dict) and stored.get("rawJson") is not None:
            return stored["rawJson"]
        # C：rawJson 缺失时安全回读归档原始 schema；归档不可用返回既有详情，不伪造数据。
        arch_obj, _arch_path, _arch_reason = _read_archive_card(str(app_id), item)
        if isinstance(arch_obj, dict) and arch_obj.get("mods"):
            return arch_obj
        return obj
    return None


def _play_history_obj():
    obj = read_json_file(PLAY_HISTORY, {})
    return obj if isinstance(obj, dict) else {}


def read_play_history(kind: str, item_id: str):
    kind = str(kind or "movies")
    if kind not in ("cards", "books", "movies", "shorts"):
        return None
    return _play_history_obj().get(kind, {}).get(str(item_id), None)


def upsert_play_history(payload: dict):
    if not isinstance(payload, dict):
        raise ValueError("body must be object")
    kind = str(payload.get("kind") or "movies")
    if kind not in ("cards", "books", "movies", "shorts"):
        raise ValueError("unsupported history kind")
    item_id = str(payload.get("itemId") or payload.get("id") or "").strip()
    if not item_id or not SAFE_ID_RE.match(item_id):
        raise ValueError("invalid item id")
    now = int(time.time())
    with WRITE_LOCK:
        obj = _play_history_obj()
        bucket = obj.setdefault(kind, {})
        rec = bucket.setdefault(item_id, {"createdAt": now})
        def _num(key, default=0.0):
            try:
                return float(payload.get(key) or default)
            except (TypeError, ValueError):
                return default
        rec.update({
            "itemId": item_id,
            "title": str(payload.get("title") or rec.get("title") or ""),
            "episodeId": str(payload.get("episodeId") or rec.get("episodeId") or ""),
            "episodeTitle": str(payload.get("episodeTitle") or rec.get("episodeTitle") or ""),
            "position": max(0.0, _num("position", float(rec.get("position") or 0))),
            "duration": max(0.0, _num("duration", float(rec.get("duration") or 0))),
            "source": str(payload.get("source") or rec.get("source") or ""),
            "updatedAt": now,
        })
        write_json_file(PLAY_HISTORY, obj)
    return rec


def list_play_history(kind: str):
    kind = str(kind or "movies")
    if kind not in ("cards", "books", "movies", "shorts"):
        return []
    records = []
    for item_id, rec in _play_history_obj().get(kind, {}).items():
        row = dict(rec or {})
        row.setdefault("itemId", str(item_id or ""))
        records.append(row)
    records.sort(key=lambda x: int(x.get("updatedAt") or x.get("createdAt") or 0), reverse=True)
    return records[:100]


def playing_items():
    out = []
    pools = {"movies": movies_all(), "shorts": shorts_all()}
    for kind in ("movies", "shorts"):
        for rec in list_play_history(kind):
            item_id = str(rec.get("itemId") or rec.get("id") or "")
            item = next((x for x in pools[kind] if str(x.get("id")) == item_id), None)
            if not item:
                continue
            out.append({
                "kind": kind,
                "itemId": item_id,
                "title": str((item or {}).get("title") or rec.get("title") or "未命名"),
                "episodeId": str(rec.get("episodeId") or ""),
                "episodeTitle": str(rec.get("episodeTitle") or ""),
                "position": _sort_num(rec.get("position"), 0),
                "duration": _sort_num(rec.get("duration"), 0),
                "updatedAt": int(_sort_num(rec.get("updatedAt") or rec.get("createdAt") or 0)),
                "cover": str((item or {}).get("cover") or ""),
                "sourceUrl": str((item or {}).get("sourceUrl") or ""),
            })
    out.sort(key=lambda x: x["updatedAt"], reverse=True)
    return out[:60]


def books_all():
    local_books = DATA / "local-books.json"
    key = (
        tuple(_stamp(DATA / "books-index.json")),
        tuple(_stamp(DATA / "book-categories.json")),
        tuple(_stamp(OVERRIDES)),
        tuple(_stamp(local_books)),
    )

    def _load():
        raw = read_json_file(DATA / "books-index.json", [])
        items = raw if isinstance(raw, list) else []
        seen = {str(x.get("id")) for x in items if isinstance(x, dict) and x.get("id")}
        if local_library:
            for b in local_library.load_local("books"):
                if isinstance(b, dict) and b.get("id") and str(b["id"]) not in seen:
                    items.append(b)
                    seen.add(str(b["id"]))
        cat_map = book_category_map()
        ov = (read_overrides().get("books") or {})
        for item in items:
            if not isinstance(item, dict):
                continue
            cid = str(item.get("categoryId") or "")
            category = cat_map.get(cid)
            if category:
                item["category"] = category
            elif not item.get("category"):
                item["category"] = "其它"
            if ov.get(str(item.get("id"))):
                _apply_book_override(item, ov[str(item.get("id"))])
        _META_CACHE["key"] = None
        return items

    return _cached_load(_BOOKS_CACHE, key, _load)


def book_word_count(book):
    """读取索引里的字数；缺失或异常按 0 处理，便于统一过滤。"""
    try:
        return int(float(str(book.get("words") or 0).replace(",", "").strip()))
    except (TypeError, ValueError):
        return 0


def books_visible():
    """前台可见书目：有明确字数且不足 1000 的短篇过滤；words=0 视为索引缺字数，保留显示。"""
    out = []
    for b in books_all():
        if not isinstance(b, dict):
            continue
        if b.get("hidden"):
            continue
        words = book_word_count(b)
        if not b.get("localImport") and 0 < words < MIN_BOOK_WORDS:
            continue
        out.append(b)
    return out


def book_categories():
    """原站小说分类（顺序以 /console/api/categories 为准）。"""
    obj = read_json_file(DATA / "book-categories.json", {})
    items = obj.get("categories") if isinstance(obj, dict) else obj
    out = []
    if isinstance(items, list):
        for item in items:
            if isinstance(item, dict) and item.get("id") and item.get("name"):
                out.append({"id": str(item["id"]), "name": str(item["name"]),
                            "slug": str(item.get("slug") or "")})
    if not out:
        out = [
            {"id": "8163594e-0b1b-4a26-a5d0-cecf23fb519c", "name": "玄幻", "slug": "xuanhuan"},
            {"id": "1892f0af-1670-4655-9a51-491eeccbfed9", "name": "都市", "slug": "dushi"},
            {"id": "060cfe72-5678-4c09-8869-a2c8a2cf33bf", "name": "历史", "slug": "lishi"},
            {"id": "b920927d-47f1-4264-ae31-77bb1b98a6db", "name": "网游", "slug": "wangyou"},
            {"id": "8f3ca4bf-23ab-48ac-b2ff-cd9fdf945228", "name": "女频", "slug": "nvpin"},
            {"id": "603d4353-ce5e-4c8a-9dc3-8f786f85f77b", "name": "其它", "slug": "qita"},
        ]
    return out


def book_category_map():
    return {c["id"]: c["name"] for c in book_categories()}


def _read_book_records():
    obj = read_json_file(READ_BOOKS, [])
    if isinstance(obj, dict):
        obj = obj.get("items") or []
    if not isinstance(obj, list):
        return []
    return [dict(x) for x in obj if isinstance(x, dict) and x.get("id")]


def read_books_data():
    """返回已阅读小说书架；标题、作者、封面按当前索引实时补齐。"""
    # 20261217 预热守卫：idle/warming 期间只读 last-good books 缓存。
    if _preheat_active():
        book_pool = _BOOKS_CACHE["items"] if _BOOKS_CACHE["items"] is not None else []
    else:
        book_pool = books_visible()
    books = {str(b.get("id")): b for b in book_pool if isinstance(b, dict) and b.get("id")}
    out = []
    for rec in _read_book_records():
        bid = str(rec.get("id"))
        b = books.get(bid)
        if not b:
            continue
        item = dict(rec)
        for key in ("title", "author", "category", "cover", "coverRemote", "coverTiny",
                    "shard", "words", "clicks", "latestChapter", "latestChapterId"):
            if b.get(key) not in (None, ""):
                item[key] = b[key]
        total = int(item.get("totalChapters") or 0)
        idx = int(item.get("chapterIndex") if item.get("chapterIndex") is not None else -1)
        if total > 0 and idx >= 0:
            item["progress"] = round(min(100.0, (idx + 1) * 100.0 / total), 1)
        else:
            item["progress"] = 0
        item["lastChapter"] = item.get("chapterTitle") or ""
        out.append(item)
    out.sort(key=lambda x: int(x.get("updatedAt") or 0), reverse=True)
    return {"ok": True, "items": out, "total": len(out)}


def save_read_book(obj):
    """记录打开的书和最后读到的章节；同书只保留一条。"""
    if not isinstance(obj, dict):
        raise ValueError("body must be object")
    bid = str(obj.get("id") or "").strip()
    if not bid:
        raise ValueError("id is required")
    now = int(time.time())
    with READ_LOCK:
        records = _read_book_records()
        by_id = {str(x.get("id")): x for x in records}
        rec = by_id.get(bid) or {"id": bid, "addedAt": now}
        for key in ("chapterId", "chapterTitle", "chapterIndex", "totalChapters"):
            if key in obj:
                if key in ("chapterIndex", "totalChapters"):
                    # B-28：非法章节索引/章节数不再静默保留旧值，直接拒绝（400），避免书架进度错位无感知。
                    try:
                        v = int(obj.get(key))
                    except (TypeError, ValueError):
                        raise ValueError(key + " 必须是整数")
                    if v < 0:
                        raise ValueError(key + " 不能为负数")
                    rec[key] = v
                else:
                    rec[key] = str(obj.get(key) or "")
        rec["updatedAt"] = now
        by_id[bid] = rec
        records = list(by_id.values())
        records.sort(key=lambda x: int(x.get("updatedAt") or 0), reverse=True)
        write_json_file(READ_BOOKS, records)
    return rec


def delete_read_book(book_id):
    book_id = str(book_id or "").strip()
    if not book_id:
        raise ValueError("id is required")
    with READ_LOCK:
        records = [x for x in _read_book_records() if str(x.get("id")) != book_id]
        write_json_file(READ_BOOKS, records)


def section_groups_data():
    obj = read_json_file(DATA / "section-groups.json", {"groups": []})
    groups = obj.get("groups") if isinstance(obj, dict) else obj
    return groups if isinstance(groups, list) else []


def _int_arg(qs, name, default, low=1, high=100000):
    try:
        value = int((qs.get(name) or [default])[0])
    except Exception:
        value = default
    return max(low, min(high, value))


def _csv_arg(qs, name):
    """多选参数：tag=a,b / section=a,b / category=a,b。"""
    raw = (qs.get(name) or [""])[0].strip()
    if not raw:
        return []
    return [x.strip() for x in re.split(r"[,，;；]+", raw) if x.strip()]


def _app_search_text(a):
    return (
        str(a.get("name") or "") + " " + str(a.get("author") or "") + " " +
        " ".join(_terms(a.get("tags"))) + " " + str(a.get("category") or "") + " " + str(a.get("summary") or "") + " " +
        str(a.get("searchTerms") or "")
    ).lower()


def _book_search_text(b):
    return (
        str(b.get("title") or "") + " " + str(b.get("author") or "") + " " +
        str(b.get("category") or "") + " " + str(b.get("slogan") or "") + " " +
        str(b.get("description") or "") + " " + str(b.get("searchTerms") or "")
    ).lower()


def apps_page(qs):
    page = _int_arg(qs, "page", 1, 1, 100000)
    limit = _int_arg(qs, "limit", 48, 1, 120)
    q = (qs.get("q") or [""])[0].strip().lower()
    tags = _csv_arg(qs, "tag")
    categories = _csv_arg(qs, "category")
    typ = (qs.get("type") or [""])[0].strip()
    ranking = (qs.get("ranking") or [""])[0].strip()
    author = (qs.get("author") or [""])[0].strip()
    sections = [x for x in _csv_arg(qs, "section") if x != "全部"]
    hide_no_raw = (qs.get("hideNoRaw") or ["1"])[0] not in ("0", "false", "False", "")
    hidden_only = (qs.get("hiddenOnly") or ["0"])[0] in ("1", "true", "True")
    edited_only = (qs.get("editedOnly") or ["0"])[0] in ("1", "true", "True")
    sort = (qs.get("sort") or ["random"])[0].strip()
    seed = (qs.get("seed") or ["shelf"])[0].strip() or "shelf"
    override_ids = set((read_overrides().get("apps") or {}).keys())

    # 20261217 预热守卫：idle/warming 期间不在请求线程全量解析 apps-index，只读 last-good 缓存；
    # 无缓存时回空骨架，等后台预热完成后下次请求再出全量列表。
    if _preheat_active():
        items = _APPS_CACHE["items"] if _APPS_CACHE["items"] is not None else []
    else:
        items = apps_all()
    section_ids = None
    if sections:
        wanted = set(sections)
        section_ids = set()
        for g in section_groups_data():
            if str(g.get("name")) in wanted:
                section_ids.update(str(x) for x in (g.get("appIds") or []))

    # SQLite 派生检索只在预热完成、apps_all() 已有一致快照时接管请求；任何索引
    # 构建/查询异常都记录并回退下方经过长期验证的 Python 过滤路径，不阻断书库。
    if not _preheat_active() and _db_app_search_enabled():
        try:
            return _apps_page_via_db(
                items,
                page=page,
                limit=limit,
                q=q,
                tags=tags,
                categories=categories,
                typ=typ,
                ranking=ranking,
                author=author,
                section_ids=section_ids,
                hidden_only=hidden_only,
                edited_only=edited_only,
                override_ids=override_ids,
                hide_no_raw=hide_no_raw,
                sort=sort,
                seed=seed,
            )
        except SearchIndexBuilding:
            # 大库首次后台构建期间走旧 Python 查询；这是预期降级，不按错误刷日志。
            pass
        except Exception as e:  # noqa: BLE001 检索加速层必须可降级
            _log_server_error(e, "apps-db-search-fallback")

    result = []
    for a in items:
        if not isinstance(a, dict):
            continue
        if hidden_only:
            if not a.get("hidden"):
                continue
        elif a.get("hidden"):
            continue
        if edited_only and str(a.get("id")) not in override_ids and not a.get("custom"):
            continue
        if hide_no_raw and a.get("hasRaw") is False:
            continue
        if section_ids is not None and str(a.get("id")) not in section_ids:
            continue
        if typ and str(a.get("type")) != typ:
            continue
        if categories and str(a.get("category") or "") not in categories:
            continue
        if tags:
            card_tags = set(_terms(a.get("tags")))
            # 多选标签按“同时满足”处理，选得越多范围越窄
            if any(t not in card_tags for t in tags):
                continue
        if ranking and ranking not in (a.get("rankings") or []):
            continue
        if author and str(a.get("author") or "") != author:
            continue
        if q and q not in _app_search_text(a):
            continue
        result.append(card_formats.trim_list_item(a) if card_formats else a)

    if sort == "score":
        result.sort(key=lambda x: _sort_num(x.get("score")), reverse=True)
    elif sort == "players":
        result.sort(key=lambda x: int(_sort_num(x.get("players"))), reverse=True)
    elif sort == "pre":
        result.sort(key=lambda x: int(_sort_num(x.get("preLength"))), reverse=True)
    elif sort == "name":
        result.sort(key=lambda x: str(x.get("name") or ""))
    elif sort == "random":
        # 同一 seed 下顺序固定，翻页不会重复或漏卡；刷新页面会换一个新 seed。
        random.Random(seed).shuffle(result)
    else:
        result.sort(key=lambda x: int(_sort_num(x.get("created"))), reverse=True)

    total = len(result)
    start = (page - 1) * limit
    return {
        "ok": True, "total": total, "page": page, "limit": limit,
        "pages": (total + limit - 1) // limit if limit else 0,
        "items": result[start:start + limit],
    }


def books_page(qs):
    page = _int_arg(qs, "page", 1, 1, 100000)
    limit = _int_arg(qs, "limit", 48, 1, 120)
    q = (qs.get("q") or [""])[0].strip().lower()
    categories = _csv_arg(qs, "category")
    hidden_only = (qs.get("hiddenOnly") or ["0"])[0] in ("1", "true", "True")
    edited_only = (qs.get("editedOnly") or ["0"])[0] in ("1", "true", "True")
    sort = (qs.get("sort") or ["random"])[0].strip()
    seed = (qs.get("seed") or ["shelf"])[0].strip() or "shelf"
    override_ids = set((read_overrides().get("books") or {}).keys())

    # 20261217 预热守卫：idle/warming 期间不请求线程全量解析 books-index，只读 last-good 缓存。
    if _preheat_active():
        visible = _BOOKS_CACHE["items"] if _BOOKS_CACHE["items"] is not None else []
    else:
        visible = books_visible()

    # hiddenOnly 与 books_visible() 的组合是历史行为（可见集已排除隐藏）；该窄路径
    # 直接保留旧循环，避免派生层改变这个边界。其余查询可走 SQLite 并在异常时回退。
    if (
        not _preheat_active()
        and not hidden_only
        and _db_app_search_enabled()
        and library_search is not None
    ):
        try:
            return _books_page_via_db(
                visible,
                page=page,
                limit=limit,
                q=q,
                categories=categories,
                edited_only=edited_only,
                override_ids=override_ids,
                sort=sort,
                seed=seed,
            )
        except SearchIndexBuilding:
            pass
        except Exception as e:  # noqa: BLE001 检索加速层必须可降级
            _log_server_error(e, "books-db-search-fallback")

    result = []
    for b in visible:
        if not isinstance(b, dict):
            continue
        if hidden_only:
            if not b.get("hidden"):
                continue
        elif b.get("hidden"):
            continue
        if edited_only and str(b.get("id")) not in override_ids:
            continue
        if categories and str(b.get("category") or "") not in categories:
            continue
        if q and q not in _book_search_text(b):
            continue
        result.append(b)

    if sort == "score":
        result.sort(key=lambda x: _sort_num(x.get("marks")), reverse=True)
    elif sort == "players":
        result.sort(key=lambda x: int(_sort_num(x.get("clicks"))), reverse=True)
    elif sort == "pre":
        result.sort(key=lambda x: int(_sort_num(x.get("words"))), reverse=True)
    elif sort == "name":
        result.sort(key=lambda x: str(x.get("title") or ""))
    elif sort == "random":
        random.Random(seed).shuffle(result)
    else:
        result.sort(key=lambda x: int(_sort_num(x.get("created"))), reverse=True)

    total = len(result)
    start = (page - 1) * limit
    return {
        "ok": True, "total": total, "page": page, "limit": limit,
        "pages": (total + limit - 1) // limit if limit else 0,
        "items": result[start:start + limit],
    }


def meta_data():
    # 20261217 预热守卫：idle/warming 期间不重新聚合四类索引，只读 last-good meta 缓存；
    # 无 last-good 时才走下方聚合路径（首次冷启动且后台预热并发的窄场景）。
    if _preheat_active() and _META_CACHE["data"] is not None:
        return _META_CACHE["data"]
    key = (tuple(_stamp(DATA / "apps-index.json")), tuple(_stamp(DATA / "books-index.json")),
           tuple(_stamp(DATA / "movies-index.json")), tuple(_stamp(DATA / "shorts-index.json")),
           tuple(_stamp(CARDS_INDEX)),
           tuple(_stamp(DATA / "book-categories.json")),
           tuple(_stamp(OVERRIDES)), tuple(_stamp(CUSTOM)),
           tuple(_stamp(DATA / "section-groups.json")),
           tuple(_stamp(DATA / "local-cards.json")), tuple(_stamp(DATA / "local-books.json")),
           tuple(_stamp(DATA / "local-movies.json")), tuple(_stamp(DATA / "local-shorts.json")),
           tuple(_stamp(TAXONOMY)))
    if _META_CACHE["key"] == key and _META_CACHE["data"] is not None:
        return _META_CACHE["data"]
    apps = apps_all()
    # 分区数量按“当前还存在的卡”实时算，不再直接信抓取时写下的 count。
    # 删除/隐藏之后旧 count 会偏大，这和 2688 那类假统计是同一个毛病。
    live_app_ids = {str(a.get("id")) for a in apps if isinstance(a, dict) and not a.get("hidden")}
    books = books_visible()
    movies = movies_all()
    shorts = shorts_all()
    tag_count = {}
    rank_count = {}
    app_cat = {}
    with_raw = 0
    for a in apps:
        if not isinstance(a, dict) or a.get("hidden"):
            continue
        if a.get("hasRaw") is not False:
            with_raw += 1
        for t in _terms(a.get("tags")):
            tag_count[t] = tag_count.get(t, 0) + 1
        c = str(a.get("category") or "未分类")
        app_cat[c] = app_cat.get(c, 0) + 1
        for r in (a.get("rankings") or []):
            rank_count[str(r)] = rank_count.get(str(r), 0) + 1
    book_cat = {}
    for b in books:
        if not isinstance(b, dict) or b.get("hidden"):
            continue
        c = str(b.get("category") or "未分类")
        book_cat[c] = book_cat.get(c, 0) + 1
    sections = []
    for g in section_groups_data():
        if not isinstance(g, dict):
            continue
        sections.append({
            "name": str(g.get("name") or ""),
            "count": sum(1 for x in (g.get("appIds") or []) if str(x) in live_app_ids),
            "children": [{"name": str(c.get("name") or ""), "count": int(c.get("count") or 0)}
                         for c in (g.get("children") or []) if isinstance(c, dict)],
        })
    authors_obj = read_json_file(DATA / "authors-index.json", {"authors": []})
    authors = authors_obj.get("authors") if isinstance(authors_obj, dict) else []
    sorted_tags = sorted(tag_count.items(), key=lambda x: (-x[1], x[0]))
    tax_cfg = read_taxonomy()
    app_cfg_cats = [str(x) for x in tax_cfg["kinds"]["cards"]["categories"] if str(x).strip()]
    app_cat_names = list(app_cfg_cats) + [k for k, _ in sorted(app_cat.items(), key=lambda x: (-x[1], x[0])) if k not in app_cfg_cats]
    book_cfg_cats = [str(x) for x in tax_cfg["kinds"]["books"]["categories"] if str(x).strip()]
    video_cfg_cats = [str(x) for x in tax_cfg["kinds"]["videos"]["categories"] if str(x).strip()]
    book_cat_names = list(book_cfg_cats) + [k for k, _ in sorted(book_cat.items(), key=lambda x: (-x[1], x[0])) if k not in book_cfg_cats]
    movie_cat_count = {}
    short_cat_count = {}
    for m in movies:
        if isinstance(m, dict) and not m.get("hidden"):
            c = str(m.get("category") or "影视")
            movie_cat_count[c] = movie_cat_count.get(c, 0) + 1
    for s in shorts:
        if isinstance(s, dict) and not s.get("hidden"):
            c = str(s.get("category") or "短视频")
            short_cat_count[c] = short_cat_count.get(c, 0) + 1
    video_extra = [k for k, _ in sorted({**movie_cat_count, **short_cat_count}.items(), key=lambda x: (-x[1], x[0])) if k not in video_cfg_cats]
    video_cat_names = list(video_cfg_cats) + video_extra
    data = {
        "ok": True,
        "root": str(ROOT),
        "rootSource": _ROOT_SRC,
        "apps": {
            "total": sum(1 for a in apps if isinstance(a, dict) and not a.get("hidden")),
            "withRaw": with_raw,
            "tags": [{"name": k, "count": v} for k, v in sorted_tags[:80]],
            "searchTags": [{"name": k, "count": v} for k, v in sorted_tags
                           if v > MIN_SEARCH_TAG_COUNT],
            "tagMinCount": MIN_SEARCH_TAG_COUNT,
            "categories": [{"name": k, "count": app_cat.get(k, 0)} for k in app_cat_names],
            "rankings": rank_count,
            "entryTabs": tax_cfg["entryTabs"],
        },
        "books": {
            "total": sum(1 for b in books if isinstance(b, dict) and not b.get("hidden")),
            "minWords": MIN_BOOK_WORDS,
            "categories": [{"name": k, "count": book_cat.get(k, 0)} for k in book_cat_names],
        },
        "movies": {
            "total": sum(1 for m in movies if isinstance(m, dict) and not m.get("hidden")),
            "covers": sum(1 for m in movies if isinstance(m, dict) and not m.get("hidden") and m.get("cover")),
            "sources": len({str(m.get("source")) for m in movies if m.get("source")}),
            "sourceList": movie_sources(movies),
            "categories": [{"name": k, "count": movie_cat_count.get(k, 0)} for k in video_cat_names],
        },
        "shorts": {
            "total": sum(1 for s in shorts if isinstance(s, dict) and not s.get("hidden")),
            "covers": sum(1 for s in shorts if isinstance(s, dict) and not s.get("hidden") and s.get("cover")),
            "sources": len({str(s.get("source")) for s in shorts if s.get("source")}),
            "sourceList": movie_sources(shorts),
            "categories": [{"name": k, "count": short_cat_count.get(k, 0)} for k in video_cat_names],
        },
        "sections": sections,
        "authors": {"total": len(authors) if isinstance(authors, list) else 0},
    }
    _META_CACHE["key"] = key
    _META_CACHE["data"] = data
    return data


_STATUS_CACHE = {"ts": 0, "data": None}
_IMAGE_RE = re.compile(r'<img\b[^>]*?\bsrc\s*=\s*["\']([^"\']+)', re.I)
_CSS_URL_RE = re.compile(r'url\(\s*["\']?([^"\')]+)', re.I)


def cover_exists(kind, shard, item_id):
    base = COVERS_APPS if kind == "app" else (
        ROOT / "covers" / "books" if kind == "book" else ROOT / "covers" / "movies")
    for ext in ("gif", "webp", "png", "jpg", "jpeg", "avif"):
        if (base / shard / f"{item_id}.{ext}").exists():
            return True
    return False


_SHELF_AUDIT_CACHE = {"ts": 0, "data": None}


# 状态接口的归档审计同步解析索引；索引超大（正在重写/归档膨胀）时跳过解析，避免阻塞下载进度/爬虫状态接口。
_AUDIT_INDEX_MAX_BYTES = 96 * 1024 * 1024


def _empty_audit_group():
    return {
        "total": 0, "details": 0, "covers": 0, "coversExpected": 0,
        "chaptersDone": 0, "chaptersKnown": 0,
        "totalAll": 0, "detailsAll": 0, "coversAll": 0, "coversExpectedAll": 0,
        "chaptersDoneAll": 0, "chaptersKnownAll": 0,
    }


def _audit_shelf(force=False):
    """按当前索引和本地归档重新统计完成量；清理下架/孤儿记录后，不再沿用旧进度 JSON 的总数。

    P0-PREHEAT：预热未就绪时，请求线程只读 last-good 或空骨架，不在请求内全量解析大索引；
    force=True 仅由后台预热工作线程使用，允许同步加载填充缓存。
    """
    now = int(time.time())
    cached = _SHELF_AUDIT_CACHE["data"]
    if cached is not None and now - _SHELF_AUDIT_CACHE["ts"] < 60:
        return cached
    if not force and _PREHEAT["state"] in ("idle", "warming"):
        if cached is not None:
            return cached
        return {k: _empty_audit_group() for k in ("apps", "cards", "books", "movies")}

    def _load(name):
        p = DATA / name
        try:
            if p.exists() and p.stat().st_size > _AUDIT_INDEX_MAX_BYTES:
                _INDEX_STATUS[str(p)] = {"state": "oversize", "size": p.stat().st_size}
                return []
        except OSError:
            pass
        value = read_json_file(p, [])
        return value if isinstance(value, list) else []

    def _group(items, detail_root, cover_root, with_chapters=False, cover_from_fs=False):
        details = covers = expected = 0
        chapters_done = chapters_known = 0
        valid = []
        cover_kind = "book" if cover_root == ROOT / "covers" / "books" else ("movie" if cover_root == ROOT / "covers" / "movies" else "app")
        for item in items:
            if not isinstance(item, dict):
                continue
            item_id = str(item.get("id") or "")
            if not item_id:
                continue
            valid.append(item)
            shard = item.get("shard") or shard_of(item_id)
            detail_path = detail_root / shard / f"{item_id}.json"
            # 封面可用性：角色卡、小说、影视一律看磁盘上的真实文件，
            # 不再用索引里的 cover/hasDetail 字段冒充完成量。
            if item.get("coverRemote") or item.get("coverTiny"):
                expected += 1
                if cover_from_fs:
                    if cover_exists(cover_kind, shard, item_id):
                        covers += 1
                elif item.get("cover"):
                    covers += 1
            if with_chapters:
                # 小说/影视索引里的 hasDetail 不一定回填；小批量条目直接核详情文件。
                if detail_path.exists():
                    details += 1
                    try:
                        raw = json.loads(detail_path.read_text(encoding="utf-8"))
                        payload = raw.get("data") if isinstance(raw, dict) and isinstance(raw.get("data"), dict) else raw
                        chapters = payload.get("chapters") or []
                        expected_ids = {str(ch.get("id")) for ch in chapters
                                        if isinstance(ch, dict) and ch.get("id")}
                        chapters_known += len(expected_ids)
                        chapter_dir = detail_path.parent / item_id / "chapters"
                        actual_ids = {p.stem for p in chapter_dir.glob("*.json")}
                        chapters_done += len(expected_ids & actual_ids)
                    except Exception as e:
                        _log_server_error(e, "chapter-glob")
            else:
                # 详情完成量同样以磁盘文件为准：hasDetail 可能是抓取时写下的旧标记，
                # 文件被删掉/清理后它不会自动变 false，拿它统计就会永远显示“已完成”。
                if detail_path.exists():
                    details += 1
        return {
            "total": len(valid),
            "details": details,
            "covers": covers,
            "coversExpected": expected,
            "chaptersDone": chapters_done,
            "chaptersKnown": chapters_known,
        }

    def _visible(items, kind):
        # 兼容旧版遗留的 hidden 覆写：隐藏条目已经不在前台，就不再算进统计。
        # 新删除已改为物理删除，不再写 hidden；这里只负责读旧数据。
        table = ov.get(kind) or {}
        out = []
        for it in items:
            if not isinstance(it, dict):
                continue
            o = table.get(str(it.get("id") or "")) or {}
            if isinstance(o, dict) and o.get("hidden") is True:
                continue
            out.append(it)
        return out

    try:
        ov = read_overrides()
        apps_all = _load("apps-index.json")
        cards_all = _load("cards-index.json")
        books_all = _load("books-index.json")
        movies_all = _load("movies-index.json")
        apps = _visible(apps_all, "apps")
        cards = _visible(cards_all, "apps")
        # 小说与前台同一个口径：隐藏的不算，不足 1000 字的短篇也不进列表
        books = [b for b in books_visible() if isinstance(b, dict)]
        movies = _visible(movies_all, "movies")
        def _with_all(visible_items, all_items, *args, **kwargs):
            # 前台只看可见条目；进度页的抓取任务看磁盘归档，隐藏的也要算，
            # 否则把书架删空后“探索页全部入口”会显示 0/0，像从没抓过一样。
            g = _group(visible_items, *args, **kwargs)
            a = _group(all_items, *args, **kwargs)
            g.update({
                "totalAll": len(all_items),
                "detailsAll": a["details"],
                "coversAll": a["covers"],
                "coversExpectedAll": a["coversExpected"],
                "chaptersDoneAll": a["chaptersDone"],
                "chaptersKnownAll": a["chaptersKnown"],
            })
            return g

        result = {
            "apps": _with_all(apps, apps_all, APPS, COVERS_APPS, False, True),
            "cards": _with_all(cards, cards_all, APPS, COVERS_APPS, False, True),
            "books": _with_all(books, books_all, ROOT / "books", ROOT / "covers" / "books", True, True),
            "movies": _with_all(movies, movies_all, ROOT / "movies", ROOT / "covers" / "movies", False, True),
        }
    except Exception as e:
        _log_server_error(e, "audit-shelf")
        if cached is not None:
            return cached
        result = {k: _empty_audit_group() for k in ("apps", "cards", "books", "movies")}

    _SHELF_AUDIT_CACHE["ts"] = now
    _SHELF_AUDIT_CACHE["data"] = result
    return result


_COVER_IMAGE_EXTS = {"png", "jpg", "jpeg", "webp", "gif", "avif", "bmp", "ico", "svg"}


def _resolve_cover_path(rel: str) -> Optional[Path]:
    """把索引/详情登记的封面相对路径安全解析到 ``ROOT/covers`` 内。

    拒绝绝对路径、URL/data URI、显式 ``..`` 穿越段与非图片扩展名；
    解析后仍断言真实路径位于 ``ROOT/covers`` 目录树内。
    """
    rel = str(rel or "").strip()
    if not rel or rel.startswith(("http://", "https://", "data:")):
        return None
    if os.path.isabs(rel):
        return None
    parts = [p for p in rel.replace("\\", "/").split("/") if p not in ("", ".")]
    if not parts or any(p == ".." for p in parts):
        return None
    try:
        p = (ROOT / rel).resolve()
        covers_root = (ROOT / "covers").resolve()
    except OSError:
        return None
    if str(p) != str(covers_root) and not str(p).startswith(str(covers_root) + os.sep):
        return None
    ext = p.suffix.lower().lstrip(".")
    if ext not in _COVER_IMAGE_EXTS:
        return None
    return p


def find_cover(item_id):
    """按实际扩展名找本地封面；角色卡优先，其次小说，最后影视。"""
    item_id = str(item_id or "").strip()
    # B-05：id 白名单校验，拒绝路径分隔符、.. 与越界字符。
    if not item_id or item_id in (".", "..") or ".." in item_id \
            or "/" in item_id or "\\" in item_id \
            or not SAFE_ID_RE.match(item_id):
        return None
    sh = hashlib.sha1(str(item_id).encode("utf-8")).hexdigest()[:2]
    for base in (COVERS_APPS, ROOT / "covers" / "books", ROOT / "covers" / "movies", ROOT / "covers" / "shorts"):
        base_resolved = base.resolve()
        for ext in ("gif", "webp", "png", "jpg", "jpeg", "avif"):
            p = base / sh / f"{item_id}.{ext}"
            try:
                resolved = p.resolve()
            except OSError:
                continue
            # resolve() 后断言仍在封面目录内，防止拼接逃出；R2-B-21：前缀必须补路径分隔符，避免兄弟目录前缀误通过。
            base_str = str(base_resolved)
            if not (str(resolved) == base_str or str(resolved).startswith(base_str + os.sep)):
                continue
            if p.exists() and p.stat().st_size > 0:
                return p
    # 回退：本地卡片封面按 id[:2] 分片（与 sha1 哈希分片不同），直接读索引记录的 cover 相对路径。
    if local_library is not None:
        try:
            rel = local_library.cover_record_path(item_id)
        except Exception:
            rel = None
        if rel:
            p = _resolve_cover_path(rel)
            if p and p.exists() and p.stat().st_size > 0:
                return p
    return None


def image_refs(payload):
    refs = set()
    model = payload.get("model_config") or {}
    for key in ("bg_image", "bg_mobile", "background_image"):
        u = str(model.get(key) or "").strip()
        if u:
            refs.add(u)
    app = payload.get("apps") or payload.get("app") or {}
    desc = str(app.get("description") or "")
    for u in _IMAGE_RE.findall(desc):
        refs.add(u.strip())
    css = str(model.get("built_in_css") or "")
    for u in _CSS_URL_RE.findall(css):
        u = u.strip()
        if not u.startswith("data:"):
            refs.add(u)
    return {u for u in refs if u and not u.startswith("data:")}


def _empty_download_group():
    return {
        "total": 0, "complete": 0, "missingAny": 0,
        "covers": {"done": 0, "expected": 0, "missing": 0, "no_source": 0},
        "details": {"done": 0, "missing": 0},
        "images": {"known_items": 0, "known_refs": 0, "downloaded_items": 0, "missing_items": 0, "unknown_items": 0},
    }


def download_status():
    now = int(time.time())
    if _STATUS_CACHE["data"] is not None and now - _STATUS_CACHE["ts"] < 60:
        return _STATUS_CACHE["data"]
    # P0-PREHEAT：预热未就绪时不在请求线程全量解析大索引；只读 last-good，否则回空骨架并标 degraded。
    if _PREHEAT["state"] in ("idle", "warming"):
        if _STATUS_CACHE["data"] is not None:
            return _STATUS_CACHE["data"]
        return {"generatedAt": now, "degraded": True,
                "apps": _empty_download_group(), "books": _empty_download_group()}
    try:
        return _download_status_compute()
    except Exception as e:
        _log_server_error(e, "download-status")
        if _STATUS_CACHE["data"] is not None:
            return _STATUS_CACHE["data"]
        return {"generatedAt": now, "apps": _empty_download_group(), "books": _empty_download_group()}


def _download_status_compute():
    now = int(time.time())
    if _STATUS_CACHE["data"] is not None and now - _STATUS_CACHE["ts"] < 60:
        return _STATUS_CACHE["data"]

    apps = apps_all()
    books = read_json_file(DATA / "books-index.json", [])
    apps = apps if isinstance(apps, list) else []
    books = books if isinstance(books, list) else []

    app_cover_done = app_detail_done = 0
    app_cover_expected = 0
    app_complete = 0
    app_img_items = app_img_refs = 0
    app_img_items_downloaded = 0
    for a in apps:
        i = a.get("id")
        sh = a.get("shard") or shard_of(i)
        if not i:
            continue
        cover_required = bool(a.get("coverRemote") or a.get("coverTiny"))
        if cover_required:
            app_cover_expected += 1
        has_cover = cover_exists("app", sh, i)
        if has_cover:
            app_cover_done += 1
        dp = APPS / sh / f"{i}.json"
        if not dp.exists():
            continue
        app_detail_done += 1
        complete = has_cover or not cover_required
        try:
            raw = json.loads(dp.read_text(encoding="utf-8"))
            payload = raw.get("data") if isinstance(raw, dict) and isinstance(raw.get("data"), dict) else raw
            refs = image_refs(payload if isinstance(payload, dict) else {})
            if refs:
                app_img_items += 1
                app_img_refs += len(refs)
                # 本地配图缓存目录：assets/apps/<shard>/<id>/；当前抓取器暂未下载图片。
                asset_dir = ROOT / "assets" / "apps" / sh / i
                asset_ready = asset_dir.exists() and any(p.is_file() for p in asset_dir.rglob("*"))
                if asset_ready:
                    app_img_items_downloaded += 1
                else:
                    complete = False
        except Exception:
            complete = False
        if complete:
            app_complete += 1

    book_cover_done = book_detail_done = 0
    book_cover_expected = 0
    book_complete = 0
    book_chapters_done = 0
    book_chapters_known = 0
    book_img_items = book_img_refs = 0
    book_img_items_downloaded = 0
    for b in books:
        i = b.get("id")
        sh = b.get("shard") or shard_of(i)
        if not i:
            continue
        cover_required = bool(b.get("coverRemote") or b.get("coverTiny"))
        if cover_required:
            book_cover_expected += 1
        has_cover = cover_exists("book", sh, i)
        if has_cover:
            book_cover_done += 1
        dp = ROOT / "books" / sh / f"{i}.json"
        if not dp.exists():
            continue
        book_detail_done += 1
        complete = has_cover or not cover_required
        try:
            raw = json.loads(dp.read_text(encoding="utf-8"))
            payload = raw.get("data") if isinstance(raw, dict) and isinstance(raw.get("data"), dict) else raw
            chapters = payload.get("chapters") or []
            chapters = chapters if isinstance(chapters, list) else []
            # R2-B-04：按详情 chapters 清单 id 一一比对；孤儿章节不计入完成，缺失章节单独识别，不再只数目录文件个数。
            expected_ids = {str(ch.get("id")) for ch in chapters
                            if isinstance(ch, dict) and ch.get("id")}
            book_chapters_known += len(expected_ids)
            cdir = dp.parent / i / "chapters"
            actual_ids = set()
            chapter_done = 0
            if cdir.exists():
                for cf in cdir.glob("*.json"):
                    actual_ids.add(cf.stem)
                    try:
                        c = json.loads(cf.read_text(encoding="utf-8"))
                        cp = c.get("data") if isinstance(c, dict) and isinstance(c.get("data"), dict) else c
                        content = str((cp.get("chapter") or {}).get("content") or "")
                        refs = {u.strip() for u in _IMAGE_RE.findall(content) if u.strip() and not u.strip().startswith("data:")}
                        if refs:
                            book_img_items += 1
                            book_img_refs += len(refs)
                    except Exception as e:
                        _log_server_error(e, "image-refs")
            missing_ids = expected_ids - actual_ids
            chapter_done = len(expected_ids & actual_ids)
            book_chapters_done += chapter_done
            if missing_ids:
                complete = False
        except Exception:
            complete = False
        if complete:
            book_complete += 1

    data = {
        "generatedAt": now,
        "apps": {
            "total": len(apps),
            "complete": app_complete,
            "missingAny": max(0, len(apps) - app_complete),
            "covers": {"done": app_cover_done, "expected": app_cover_expected,
                       "missing": max(0, app_cover_expected - app_cover_done),
                       "no_source": max(0, len(apps) - app_cover_expected)},
            "details": {"done": app_detail_done, "missing": max(0, len(apps) - app_detail_done)},
            "images": {
                "known_items": app_img_items,
                "known_refs": app_img_refs,
                "downloaded_items": app_img_items_downloaded,
                "missing_items": max(0, app_img_items - app_img_items_downloaded),
                "unknown_items": max(0, len(apps) - app_detail_done),
            },
        },
        "books": {
            "total": len(books),
            "complete": book_complete,
            "missingAny": max(0, len(books) - book_complete),
            "covers": {"done": book_cover_done, "expected": book_cover_expected,
                       "missing": max(0, book_cover_expected - book_cover_done),
                       "no_source": max(0, len(books) - book_cover_expected)},
            "details": {"done": book_detail_done, "missing": max(0, len(books) - book_detail_done)},
            "chapters": {"done": book_chapters_done, "known": book_chapters_known, "missing": max(0, book_chapters_known - book_chapters_done)},
            "images": {
                "known_items": book_img_items,
                "known_refs": book_img_refs,
                "downloaded_items": book_img_items_downloaded,
                "missing_items": max(0, book_img_items - book_img_items_downloaded),
                "unknown_items": max(0, len(books) - book_detail_done),
            },
        },
    }
    _STATUS_CACHE["ts"] = now
    _STATUS_CACHE["data"] = data
    return data


_SCAN_LOCK = threading.Lock()
_SCAN_STATE = {
    "running": False,
    "startedAt": 0,
    "finishedAt": 0,
    "phase": "尚未扫描",
    "processed": 0,
    "total": 0,
    "result": None,
    "error": "",
    "scope": None,
}


def _scan_progress(phase, processed=0, total=0):
    with _SCAN_LOCK:
        _SCAN_STATE["phase"] = str(phase or "")
        _SCAN_STATE["processed"] = int(processed or 0)
        _SCAN_STATE["total"] = int(total or 0)


def _file_ok(path):
    try:
        return path.is_file() and path.stat().st_size > 0
    except OSError:
        return False


SCAN_GROUPS = ("apps", "books", "movies", "shorts")
SCAN_GROUP_LABELS = {
    "apps": "角色卡（详情 + 封面）",
    "books": "小说（详情 + 封面 + 章节）",
    "movies": "影视信息",
    "shorts": "短视频信息",
}


def _normalize_scan_groups(groups):
    """把前端选择归一成固定顺序；空值默认只扫角色卡，避免又变成全量通扫。"""
    if groups is None:
        groups = ["apps"]
    if isinstance(groups, str):
        groups = re.split(r"[,，、;；\s]+", groups)
    if not isinstance(groups, (list, tuple, set)):
        return []
    seen = {str(g).strip() for g in groups if str(g).strip()}
    return [g for g in SCAN_GROUPS if g in seen]


def _scan_site_stages(site):
    """读取某个网址配置的抓取任务，仅用于在结果里标记该来源。"""
    if not site:
        return []
    try:
        cfg = load_crawler_config() or {}
    except Exception:
        return []
    map_ = cfg.get("siteStages") or {}
    if isinstance(map_, dict) and isinstance(map_.get(site), list):
        return [str(x) for x in map_[site]]
    stages = cfg.get("stages")
    return [str(x) for x in stages] if isinstance(stages, list) else []


def _record_host(record):
    for key in ("sourceUrl", "source", "coverRemote", "coverTiny"):
        value = str(record.get(key) or "")
        m = re.search(r"https?://([^/\\]+)", value, re.I)
        if m:
            return m.group(1).lower()
    source = str(record.get("source") or "").lower()
    if re.match(r"^[\w.-]+\.[a-z]{2,}", source):
        return source.split("/")[0]
    return ""


def _scan_allowed_hosts(site, groups=None):
    """缺口扫描的来源判定：只认后台「抓取网址」。

    本地库里的条目本来就只可能来自这些网址（每日更新 / 爬虫都只按它抓），
    所以配了网址就扫全库、不按域名再筛一遍（条目的 sourceUrl 大多为空、
    封面还走 CDN，按域名筛会把真实缺口全漏掉）；一条网址都没配就一条都不扫。
    """
    try:
        cfg = load_crawler_config() or {}
    except Exception:
        cfg = {}
    urls = [str(u) for u in (cfg.get("urls") or []) if isinstance(u, str)]
    if site and site not in ("*", "all", "全部", "全部所选类型网站"):
        urls = [site] if site in urls else []
    return [] if urls else ["\u0000none"]


def scan_missing_data(groups=None, site=""):
    """按选定类别扫描本地缺口；只读文件名，不打开几百万个章节 JSON。"""
    started = time.time()
    groups = _normalize_scan_groups(groups)
    site_label = "全部所选类型网站" if site in ("*", "all", "全部", "全部所选类型网站") else str(site or "")
    scope = {
        "site": str(site or ""),
        "siteLabel": site_label,
        "groups": groups,
        "groupLabels": [SCAN_GROUP_LABELS[g] for g in groups],
        "siteStages": _scan_site_stages(site if site not in ("*", "all", "全部", "全部所选类型网站") else ""),
    }
    scan_apps = "apps" in groups
    scan_books = "books" in groups
    scan_movies = "movies" in groups
    scan_shorts = "shorts" in groups
    allowed_hosts = _scan_allowed_hosts(site, groups)

    def _host_ok(record):
        if record.get("localImport"):
            return True
        host = _record_host(record)
        return not allowed_hosts or host in allowed_hosts

    apps = apps_all() if scan_apps else []
    books = books_all() if scan_books else []
    apps = [a for a in apps if _host_ok(a)]
    books = [b for b in books if _host_ok(b)]
    movies = []
    movies_available = False
    movies_note = ""
    if scan_movies:
        raw_movies = read_json_file(DATA / "movies-index.json", None)
        if isinstance(raw_movies, list):
            movies = raw_movies
            movies_available = True
            if not movies:
                movies_note = "影视索引为空，暂无需要扫描的条目。"
        else:
            movies_note = "暂未接入影视索引（data/movies-index.json），这一类暂时没有可扫描数据。"
    movies = [m for m in movies if _host_ok(m)]
    shorts = []
    shorts_available = False
    shorts_note = ""
    if scan_shorts:
        raw_shorts = read_json_file(DATA / "shorts-index.json", None)
        if isinstance(raw_shorts, list):
            shorts = raw_shorts
            shorts_available = True
            if not shorts:
                shorts_note = "短视频索引为空，暂无需要扫描的条目。"
        else:
            shorts_note = "暂未接入短视频索引（data/shorts-index.json），这一类暂时没有可扫描数据。"
    shorts = [s for s in shorts if _host_ok(s)]

    cover_cache = {}

    def has_cover(kind, shard, item_id):
        key = (kind, shard)
        if key not in cover_cache:
            if kind == "app":
                base = COVERS_APPS
            elif kind == "book":
                base = ROOT / "covers" / "books"
            elif kind == "short":
                base = ROOT / "covers" / "shorts"
            else:
                base = ROOT / "covers" / "movies"
            names = set()
            try:
                with os.scandir(base / shard) as entries:
                    for ent in entries:
                        if ent.is_file():
                            names.add(Path(ent.name).stem)
            except OSError:
                pass
            cover_cache[key] = names
        return item_id in cover_cache[key]

    def _missing_sample(record, reason):
        return {
            "id": str(record.get("id") or ""),
            "title": str(record.get("name") or record.get("title") or record.get("episodeInfo") or "未命名"),
            "author": str(record.get("author") or ""),
            "source": str(record.get("source") or ""),
            "sourceUrl": str(record.get("sourceUrl") or ""),
            "host": _record_host(record),
            "reason": str(reason or ""),
        }

    total_units = max(1, len(apps) + len(books) +
                      (len(movies) if movies_available else 0) +
                      (len(shorts) if shorts_available else 0))
    processed_base = 0

    app_detail_missing = []
    app_cover_missing = []
    app_cover_expected = 0
    app_detail_done = 0
    app_cover_done = 0
    if scan_apps:
        _scan_progress("扫描角色卡详情和封面", 0, total_units)
        for idx, a in enumerate(apps):
            if not isinstance(a, dict) or not a.get("id"):
                continue
            item_id = str(a["id"])
            shard = str(a.get("shard") or shard_of(item_id))
            if _file_ok(APPS / shard / f"{item_id}.json"):
                app_detail_done += 1
            elif len(app_detail_missing) < 30:
                app_detail_missing.append(_missing_sample(a, "缺少本地角色卡详情"))
            if a.get("coverRemote") or a.get("coverTiny"):
                app_cover_expected += 1
                if has_cover("app", shard, item_id):
                    app_cover_done += 1
                elif len(app_cover_missing) < 30:
                    app_cover_missing.append(_missing_sample(a, "缺少本地角色卡封面"))
            if idx % 3000 == 0:
                _scan_progress("扫描角色卡详情和封面", idx, total_units)
        processed_base += len(apps)

    book_detail_missing = []
    book_cover_missing = []
    chapter_missing_samples = []
    book_cover_expected = 0
    book_detail_done = 0
    book_cover_done = 0
    chapter_expected = 0
    chapter_done = 0
    chapter_missing = 0
    chapter_books_missing = 0
    chapter_unknown_books = 0
    if scan_books:
        for idx, b in enumerate(books):
            if not isinstance(b, dict) or not b.get("id"):
                continue
            item_id = str(b["id"])
            shard = str(b.get("shard") or shard_of(item_id))
            detail_path = ROOT / "books" / shard / f"{item_id}.json"
            if _file_ok(detail_path):
                book_detail_done += 1
            else:
                if len(book_detail_missing) < 30:
                    book_detail_missing.append(_missing_sample(b, "缺少本地小说详情"))
                chapter_unknown_books += 1
                if idx % 500 == 0:
                    _scan_progress("扫描小说详情、封面和章节", processed_base + idx, total_units)
                continue
            if b.get("coverRemote") or b.get("coverTiny"):
                book_cover_expected += 1
                if has_cover("book", shard, item_id):
                    book_cover_done += 1
                elif len(book_cover_missing) < 30:
                    book_cover_missing.append(_missing_sample(b, "缺少本地小说封面"))
            try:
                raw = read_json_file(detail_path, {})
                payload = raw.get("data") if isinstance(raw, dict) and isinstance(raw.get("data"), dict) else raw
                chapters = payload.get("chapters") if isinstance(payload, dict) else []
                chapters = chapters if isinstance(chapters, list) else []
                expected_ids = {str(ch.get("id")) for ch in chapters
                                if isinstance(ch, dict) and ch.get("id")}
                cdir = ROOT / "books" / shard / item_id / "chapters"
                actual_ids = set()
                if cdir.is_dir():
                    with os.scandir(cdir) as entries:
                        for ent in entries:
                            if ent.is_file() and ent.name.endswith(".json"):
                                actual_ids.add(ent.name[:-5])
                missing = expected_ids - actual_ids
                chapter_expected += len(expected_ids)
                chapter_done += len(expected_ids) - len(missing)
                chapter_missing += len(missing)
                if missing:
                    chapter_books_missing += 1
                    for cid in list(missing)[:3]:
                        if len(chapter_missing_samples) < 30:
                            sample = _missing_sample(b, "缺少本地小说章节")
                            sample.update({"bookId": item_id, "chapterId": cid, "bookTitle": b.get("title") or ""})
                            for ch in chapters:
                                if isinstance(ch, dict) and str(ch.get("id")) == cid:
                                    sample["bookTitle"] = str(ch.get("title") or b.get("title") or "")
                                    break
                            chapter_missing_samples.append(sample)
            except Exception:
                chapter_unknown_books += 1
            if idx % 300 == 0:
                _scan_progress("扫描小说详情、封面和章节", processed_base + idx, total_units)
        processed_base += len(books)

    movie_detail_missing = []
    movie_cover_missing = []
    movie_cover_expected = 0
    movie_detail_done = 0
    movie_cover_done = 0
    if scan_movies and movies_available:
        for idx, m in enumerate(movies):
            if not isinstance(m, dict) or not m.get("id"):
                continue
            item_id = str(m["id"])
            shard = str(m.get("shard") or shard_of(item_id))
            if _file_ok(ROOT / "movies" / shard / f"{item_id}.json"):
                movie_detail_done += 1
            elif len(movie_detail_missing) < 30:
                movie_detail_missing.append(_missing_sample(m, "缺少本地影视详情"))
            if m.get("coverRemote") or m.get("coverTiny"):
                movie_cover_expected += 1
                if has_cover("movie", shard, item_id):
                    movie_cover_done += 1
                elif len(movie_cover_missing) < 30:
                    movie_cover_missing.append(_missing_sample(m, "缺少本地影视封面"))
            if idx % 500 == 0:
                _scan_progress("扫描影视信息", processed_base + idx, total_units)
        processed_base += len(movies)

    short_detail_missing = []
    short_cover_missing = []
    short_cover_expected = 0
    short_detail_done = 0
    short_cover_done = 0
    if scan_shorts and shorts_available:
        for idx, s in enumerate(shorts):
            if not isinstance(s, dict) or not s.get("id"):
                continue
            item_id = str(s["id"])
            shard = str(s.get("shard") or shard_of(item_id))
            if _file_ok(ROOT / "shorts" / shard / f"{item_id}.json"):
                short_detail_done += 1
            elif len(short_detail_missing) < 30:
                short_detail_missing.append(_missing_sample(s, "缺少本地短视频详情"))
            if s.get("coverRemote") or s.get("coverTiny"):
                short_cover_expected += 1
                if has_cover("short", shard, item_id):
                    short_cover_done += 1
                elif len(short_cover_missing) < 30:
                    short_cover_missing.append(_missing_sample(s, "缺少本地短视频封面"))
            if idx % 500 == 0:
                _scan_progress("扫描短视频信息", processed_base + idx, total_units)
        processed_base += len(shorts)

    _scan_progress("扫描完成", total_units, total_units)
    return {
        "generatedAt": int(time.time()),
        "elapsed": round(time.time() - started, 1),
        "scope": scope,
        "apps": {
            "selected": scan_apps,
            "details": {
                "expected": len(apps),
                "done": app_detail_done,
                "missing": max(0, len(apps) - app_detail_done),
                "samples": app_detail_missing,
            },
            "covers": {
                "expected": app_cover_expected,
                "done": app_cover_done,
                "missing": max(0, app_cover_expected - app_cover_done),
                "samples": app_cover_missing,
            },
        },
        "books": {
            "selected": scan_books,
            "details": {
                "expected": len(books),
                "done": book_detail_done,
                "missing": max(0, len(books) - book_detail_done),
                "samples": book_detail_missing,
            },
            "covers": {
                "expected": book_cover_expected,
                "done": book_cover_done,
                "missing": max(0, book_cover_expected - book_cover_done),
                "samples": book_cover_missing,
            },
            "chapters": {
                "expected": chapter_expected,
                "done": chapter_done,
                "missing": chapter_missing,
                "booksMissing": chapter_books_missing,
                "unknownBooks": chapter_unknown_books,
                "samples": chapter_missing_samples,
            },
        },
        "movies": {
            "selected": scan_movies,
            "available": movies_available,
            "note": movies_note,
            "details": {
                "expected": len(movies),
                "done": movie_detail_done,
                "missing": max(0, len(movies) - movie_detail_done),
                "samples": movie_detail_missing,
            },
            "covers": {
                "expected": movie_cover_expected,
                "done": movie_cover_done,
                "missing": max(0, movie_cover_expected - movie_cover_done),
                "samples": movie_cover_missing,
            },
        },
        "shorts": {
            "selected": scan_shorts,
            "available": shorts_available,
            "note": shorts_note,
            "details": {
                "expected": len(shorts),
                "done": short_detail_done,
                "missing": max(0, len(shorts) - short_detail_done),
                "samples": short_detail_missing,
            },
            "covers": {
                "expected": short_cover_expected,
                "done": short_cover_done,
                "missing": max(0, short_cover_expected - short_cover_done),
                "samples": short_cover_missing,
            },
        },
        "totalMissing": ((max(0, len(apps) - app_detail_done) +
                          max(0, app_cover_expected - app_cover_done)) if scan_apps else 0) +
                         ((max(0, len(books) - book_detail_done) +
                           max(0, book_cover_expected - book_cover_done) +
                           chapter_missing) if scan_books else 0) +
                         ((max(0, len(movies) - movie_detail_done) +
                           max(0, movie_cover_expected - movie_cover_done)) if (scan_movies and movies_available) else 0) +
                         ((max(0, len(shorts) - short_detail_done) +
                           max(0, short_cover_expected - short_cover_done)) if (scan_shorts and shorts_available) else 0),
    }


def _scan_worker(groups, site):
    try:
        result = scan_missing_data(groups, site)
        with _SCAN_LOCK:
            _SCAN_STATE.update({"running": False, "finishedAt": int(time.time()),
                                "phase": "扫描完成", "result": result, "error": ""})
    except Exception as exc:
        # R6-C-N04（对齐 N18 口径）：快照对外只回异常类型名；细节（可能含本地路径/上游目标）
        # 写 logs/，不随 /api/scan-missing 快照回前端。
        _log_server_error(exc, tag="scan-missing")
        with _SCAN_LOCK:
            _SCAN_STATE.update({"running": False, "finishedAt": int(time.time()),
                                "phase": "扫描失败", "error": type(exc).__name__})


def scan_missing_snapshot():
    with _SCAN_LOCK:
        return {
            "ok": True,
            "running": bool(_SCAN_STATE["running"]),
            "startedAt": int(_SCAN_STATE["startedAt"] or 0),
            "finishedAt": int(_SCAN_STATE["finishedAt"] or 0),
            "phase": _SCAN_STATE["phase"],
            "processed": int(_SCAN_STATE["processed"] or 0),
            "total": int(_SCAN_STATE["total"] or 0),
            "result": _SCAN_STATE["result"],
            "error": _SCAN_STATE["error"],
            "scope": _SCAN_STATE["scope"],
        }


def scan_missing_start(groups=None, site=""):
    groups = _normalize_scan_groups(groups)
    if not groups:
        return {"ok": False, "error": "请先选择要扫描的内容类别"}
    # N21：site 参数复用爬虫 clean_url 同类 scheme/格式校验；非法值置空，不直接入快照。
    site = str(site or "")
    if site not in ("*", "all", "全部", "全部所选类型网站"):
        site = clean_crawler_entry_url(site) if clean_crawler_entry_url is not None else site[:200]
    if not site:
        return {"ok": False, "error": "请先选择要扫描的网址或全部所选类型网站"}
    scope = {
        "site": str(site or ""),
        "siteLabel": "全部所选类型网站" if site in ("*", "all", "全部", "全部所选类型网站") else site,
        "groups": groups,
        "groupLabels": [SCAN_GROUP_LABELS[g] for g in groups],
        "siteStages": _scan_site_stages(site if site not in ("*", "all", "全部", "全部所选类型网站") else ""),
    }
    with _SCAN_LOCK:
        if not _SCAN_STATE["running"]:
            _SCAN_STATE.update({
                "running": True, "startedAt": int(time.time()), "finishedAt": 0,
                "phase": "准备扫描", "processed": 0, "total": 0,
                "result": None, "error": "", "scope": scope,
            })
            thread = threading.Thread(target=_scan_worker, args=(groups, site),
                                      daemon=True, name="scan-missing")
            thread.start()
    return scan_missing_snapshot()


_CRAWL_TASKS = [
    {"key": "apps-index", "label": "探索页全部入口", "progress": "progress-apps.json", "unit": "页"},
    {"key": "apps-covers", "label": "角色卡封面", "progress": "progress-apps_covers.json", "unit": "张"},
    {"key": "apps-details", "label": "角色卡详情", "progress": "progress-apps_details.json", "unit": "个"},
    {"key": "books-index", "label": "小说全部入口", "progress": "progress-books.json", "unit": "页"},
    {"key": "books-details", "label": "小说详情", "progress": "progress-books_details.json", "unit": "本"},
    {"key": "books-covers", "label": "小说封面", "progress": "progress-books_covers.json", "unit": "张"},
    {"key": "books-chapters", "label": "小说章节", "progress": "progress-books_chapters.json", "unit": "章"},
    {"key": "authors", "label": "作者榜", "progress": "progress-authors.json", "unit": "位"},
    {"key": "movies-index", "label": "影视全部入口", "progress": "progress-movies.json", "unit": "页"},
    {"key": "movies-details", "label": "影视详情", "progress": "progress-movies_details.json", "unit": "个"},
    {"key": "movies-covers", "label": "影视封面", "progress": "progress-movies_covers.json", "unit": "张"},
    {"key": "cards-index", "label": "站外角色卡入口", "progress": "progress-cards.json", "unit": "页"},
    {"key": "cards-details", "label": "站外角色卡详情", "progress": "progress-cards_details.json", "unit": "个"},
    {"key": "cards-covers", "label": "站外角色卡封面", "progress": "progress-cards_covers.json", "unit": "张"},
]
_CRAWL_LOG_RE = re.compile(
    r"^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\]\s+([\w-]+):\s+"
    r"\+(\d+)/(\d+)\s+\(total\s+(\d+)/(\d+)\)"
)
_INDEX_LOG_RE = re.compile(
    r"^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\]\s+apps-index\[[^\]]+\]:\s+\+(\d+)/(\d+)"
)


def read_task_progress(spec):
    """读取单进程进度；R2-B-03：按运行批次标识归并分片，结束后清理过期分片，陈旧/重复分片不再重复计入 done/total。"""
    main = DATA / spec["progress"]
    base_name = spec["progress"][len("progress-"):-len(".json")]
    main_obj = read_json_file(main, {})
    main_obj = main_obj if isinstance(main_obj, dict) else {}
    main_batch = main_obj.get("batch")
    shards = sorted(DATA.glob("progress-" + base_name + "-*.json"))
    matching = []
    stale = []
    for p in shards:
        q = read_json_file(p, {})
        q = q if isinstance(q, dict) else {}
        q_batch = q.get("batch")
        # 主文件已有批次标识时，无批次标识或批次不一致的分片判为陈旧，不再计入并清理。
        if main_batch and (not q_batch or q_batch != main_batch):
            stale.append(p)
        else:
            matching.append(p)
    for p in stale:
        try:
            p.unlink()
        except OSError:
            pass
    if matching:
        acc = {"done": 0, "total": 0, "animated": 0, "checked": 0,
               "queue": 0, "updated_at": 0, "shards": len(matching),
               "bytes": 0, "requests": 0}
        errors = []
        for p in matching:
            q = read_json_file(p, {})
            q = q if isinstance(q, dict) else {}
            if q.get("status") == "error":
                errors.append(str(q.get("lastError") or "抓取失败"))
            d = q.get("done")
            if d is None:
                d = q.get("pages_done", 0)
            t = q.get("total")
            if t is None:
                t = q.get("pages_total", 0)
            try:
                acc["done"] += int(d or 0)
                acc["total"] += int(t or 0)
            except Exception as e:
                _log_server_error(e, "done-total")
            acc["animated"] += int(q.get("animated") or 0)
            acc["checked"] += int(q.get("checked") or 0)
            acc["queue"] += int(q.get("queue") or 0)
            acc["bytes"] += int(q.get("bytes") or 0)
            acc["requests"] += int(q.get("requests") or 0)
            acc["updated_at"] = max(acc["updated_at"], int(q.get("updated_at") or 0))
        # 主文件的非计数元数据（stage/ranking/shard 等）保留覆盖，避免归并后丢失阶段信息。
        for k in ("stage", "ranking", "shard", "scanning", "scan_total", "done_this_run"):
            if k in main_obj:
                acc[k] = main_obj[k]
        if errors:
            acc["status"] = "error"
            acc["lastError"] = "；".join(sorted(set(errors))[:3])
        elif main_obj.get("status"):
            acc["status"] = main_obj["status"]
            acc["lastError"] = str(main_obj.get("lastError") or "")
        return acc
    return main_obj


def fast_download_status():
    """按缓存后的实际归档统计完整度；旧进度文件只用于爬虫速度/日志，不再决定完成量。"""
    audit = _audit_shelf()
    apps_a = audit["apps"]
    cards_a = audit["cards"]
    books_a = audit["books"]
    movies_a = audit["movies"]

    app_total = apps_a["total"] + cards_a["total"]
    app_det = apps_a["details"] + cards_a["details"]
    app_cov = apps_a["covers"] + cards_a["covers"]
    app_cov_total = apps_a["coversExpected"] + cards_a["coversExpected"]

    book_total = books_a["total"]
    book_det = books_a["details"]
    book_cov = books_a["covers"]
    book_cov_total = books_a["coversExpected"]
    book_ch = books_a["chaptersDone"]
    book_ch_total = books_a["chaptersKnown"]

    app_missing = min(app_total, max(0, app_total - app_det) + max(0, app_cov_total - app_cov))
    book_missing = min(book_total, max(0, book_total - book_det) + max(0, book_cov_total - book_cov))
    return {
        "generatedAt": int(time.time()),
        "fast": True,
        "apps": {
            "total": app_total, "missingAny": app_missing,
            "covers": {"done": app_cov, "expected": app_cov_total or app_total},
            "details": {"done": app_det, "missing": max(0, app_total - app_det)},
            "images": {"known_items": 0, "known_refs": 0, "downloaded_items": 0,
                       "missing_items": 0, "unknown_items": max(0, app_total - app_det)},
        },
        "books": {
            "total": book_total, "missingAny": book_missing,
            "covers": {"done": book_cov, "expected": book_cov_total or book_total},
            "details": {"done": book_det, "missing": max(0, book_total - book_det)},
            "chapters": {"done": book_ch, "known": book_ch_total},
            "images": {"known_items": 0, "known_refs": 0, "downloaded_items": 0,
                       "missing_items": 0, "unknown_items": max(0, book_total - book_det)},
        },
        "movies": {
            "total": movies_a["total"],
            "covers": movies_a["covers"],
            "details": movies_a["details"],
        },
    }


_NET_SAMPLE = {}
_DONE_SAMPLE = {}
# B-18：日志轮询缓存：日志大小/mtime 未变且在 3 秒内，直接复用已解析点位，避免面板轮询反复全量扫日志。
_CRAWL_LOG_CACHE = {"stamp": None, "points": {}, "ts": 0}


def crawl_status():
    now = int(time.time())
    crawler = crawler_snapshot() if CRAWLER is not None else {
        "ok": False, "running": False, "config": {}, "state": {}, "logTail": ""
    }
    crawler_state = crawler.get("state") or {}
    crawler_cfg = crawler.get("config") or {}
    has_urls = bool(crawler_cfg.get("urls"))
    points = {}
    log_path = ROOT / "logs" / "crawl.log"
    try:
        if log_path.exists():
            size = log_path.stat().st_size
            mtime = int(log_path.stat().st_mtime)
            stamp = (size, mtime)
            if _CRAWL_LOG_CACHE["stamp"] == stamp and now - _CRAWL_LOG_CACHE["ts"] < 3:
                points = _CRAWL_LOG_CACHE["points"]
            else:
                with log_path.open("r", encoding="utf-8", errors="replace") as f:
                    if size > 300000:
                        f.seek(size - 300000)
                    for line in f:
                        m = _CRAWL_LOG_RE.match(line.strip())
                        if not m:
                            m2 = _INDEX_LOG_RE.match(line.strip())
                            if m2:
                                try:
                                    ts = int(datetime.strptime(m2.group(1), "%Y-%m-%d %H:%M:%S").timestamp())
                                    points.setdefault("apps-index", []).append(
                                        (ts, int(m2.group(2)), int(m2.group(3))))
                                except Exception as e:
                                    _log_server_error(e, "log-point")
                            continue
                        try:
                            ts = int(datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S").timestamp())
                            points.setdefault(m.group(2), []).append((ts, int(m.group(5)), int(m.group(6))))
                        except Exception as e:
                            _log_server_error(e, "timestamp-parse")
                _CRAWL_LOG_CACHE["stamp"] = stamp
                _CRAWL_LOG_CACHE["points"] = points
                _CRAWL_LOG_CACHE["ts"] = now
    except Exception as e:
        _log_server_error(e, "crawl-cache")

    # 归档审计在整次请求内只算一次，避免每个任务卡重复触发全量索引解析/磁盘扫描。
    audit = _audit_shelf()

    tasks = []
    for spec in (_CRAWL_TASKS if has_urls else []):
        p = read_task_progress(spec)
        p = p if isinstance(p, dict) else {}
        done = p.get("done")
        if done is None:
            done = p.get("pages_done", 0)
        total = p.get("total")
        if total is None:
            total = p.get("pages_total", 0)
        # 索引任务的 total 是条目总数，但进度是按“第几页”推进的；
        # 面板必须显示页数，否则会出现 500/98013=0.5% 这种假进度。
        if spec["key"] in ("apps-index", "books-index") and p.get("pages_total"):
            done = p.get("pages_done", done)
            total = p.get("pages_total", total)
        # 探索页有 10 个入口，进度文件只记当前入口；用 ranking-plan
        # 把前面入口的页数补上，避免每换一个榜单就回到 0%。
        if spec["key"] == "apps-index":
            plan_obj = read_json_file(DATA / "ranking-plan.json", {})
            plan = plan_obj.get("rankings") if isinstance(plan_obj, dict) else []
            plan = plan if isinstance(plan, list) else []
            if plan:
                grand = sum(int(x.get("pages") or 0) for x in plan)
                cur = p.get("ranking") or ""
                before = 0
                for x in plan:
                    if x.get("key") == cur:
                        break
                    before += int(x.get("pages") or 0)
                if cur:
                    cur_pages = 0
                    for x in plan:
                        if x.get("key") == cur:
                            cur_pages = int(x.get("pages") or 0)
                            break
                    done = before + min(done, cur_pages)
                    total = grand
                elif p.get("stage") in ("build", "index") and not p.get("pages_total"):
                    done = total = grand
        try:
            done = int(done or 0)
            total = int(total or 0)
        except Exception:
            done = total = 0

        # 清理下架/孤儿记录后，旧进度文件里的总数已不可信；详情、封面、章节以当前索引和归档实际为准。
        audit_map = {
            "apps-index": ("apps", "index"),
            "apps-details": ("apps", "details"),
            "apps-covers": ("apps", "covers"),
            "books-index": ("books", "index"),
            "books-details": ("books", "details"),
            "books-covers": ("books", "covers"),
            "books-chapters": ("books", "chapters"),
            "movies-index": ("movies", "index"),
            "movies-details": ("movies", "details"),
            "movies-covers": ("movies", "covers"),
            "cards-index": ("cards", "index"),
            "cards-details": ("cards", "details"),
            "cards-covers": ("cards", "covers"),
        }
        stage_running = (crawler_state.get("status") == "running"
                         and crawler_state.get("stage") == spec["key"])
        if spec["key"] == "authors" and not stage_running:
            authors_obj = read_json_file(DATA / "authors-index.json", {})
            authors_rows = authors_obj.get("authors") if isinstance(authors_obj, dict) else authors_obj
            if not isinstance(authors_rows, list) or not authors_rows:
                continue
        unit = spec["unit"]
        if spec["key"] in audit_map:
            group, kind = audit_map[spec["key"]]
            current = audit[group]
            # 归档已经被清空时，旧进度文件里的“已完成 2688”不能再变成任务卡。
            # 只有该阶段正在运行时才保留卡片，避免把“清空后的历史进度”当成当前状态。
            group_total = int(current.get("totalAll") or current.get("total") or 0)
            stage_running = (crawler_state.get("status") == "running"
                             and crawler_state.get("stage") == spec["key"])
            if group_total == 0 and not stage_running:
                continue
            # 进度页统计按“磁盘上真实存在的归档”算，含已隐藏条目。
            if kind == "index":
                done = total = current.get("totalAll", current["total"])
                unit = "条"
            elif kind == "details":
                done = current.get("detailsAll", current["details"])
                total = current.get("totalAll", current["total"])
            elif kind == "covers":
                done = current.get("coversAll", current["covers"])
                total = current.get("coversExpectedAll") or current.get("totalAll") or current["total"]
            elif kind == "chapters":
                done = current.get("chaptersDoneAll", current["chaptersDone"])
                total = current.get("chaptersKnownAll", current["chaptersKnown"])

        updated = int(p.get("updated_at") or 0)
        checked = int(p.get("checked") or 0)
        queue = int(p.get("queue") or 0)
        net_bytes = int(p.get("bytes") or 0)
        age = max(0, now - updated) if updated else None

        # 封面修复会先“补齐缺图”，再继续扫已有静态图；done 到 100% 时
        # 可能还在扫 checked 队列，不能提前标记完成。
        if p.get("status") == "error":
            state = "error"
        elif total > 0 and (done >= total or (queue and checked >= queue)):
            state = "done"
        elif spec["key"].endswith("-covers") and total > 0 and done >= total - 1:
            state = "done"
        elif updated and age is not None and age <= 120:
            state = "running"
        elif updated and age is not None and age <= 300:
            state = "waiting"
        elif updated:
            state = "stalled"
        else:
            state = "not_started"

        # 进度页的“启动/重启”进程是独立子进程；刚启动时可能还在扫描目录，
        # 进度文件尚未刷新。给当前阶段一个短暂宽限期，超过才显示已停滞。
        if (crawler_state.get("status") == "running"
                and crawler_state.get("stage") == spec["key"]
                and not (total > 0 and done >= total)):
            started_at = int(crawler_state.get("startedAt") or 0)
            if updated and age is not None and age <= 120:
                state = "running"
            elif started_at and now - started_at <= 180:
                state = "running"
            else:
                state = "stalled"

        pts = [x for x in points.get(spec["key"], []) if now - x[0] <= 600]
        pts.sort(key=lambda x: x[0])
        speed = 0.0
        if len(pts) >= 2:
            base, last = pts[0], pts[-1]
            dt = last[0] - base[0]
            if dt >= 10 and last[1] >= base[1]:
                speed = (last[1] - base[1]) / float(dt)
        # 日志里没有 +n 行（例如分片封面、索引页）时，用进度文件自身的
        # done 变化估算条目速度；只取最近 90 秒，重启后不吃旧进程的平均值。
        if speed <= 0:
            hist = [x for x in _DONE_SAMPLE.get(spec["key"], []) if now - x[0] <= 90]
            hist.append((now, done))
            _DONE_SAMPLE[spec["key"]] = hist[-24:]
            if len(hist) >= 2:
                b, l = hist[0], hist[-1]
                dt2 = l[0] - b[0]
                if dt2 >= 10 and l[1] >= b[1]:
                    speed = (l[1] - b[1]) / float(dt2)
        remaining = max(0, total - done)
        eta = int(remaining / speed) if speed > 0 and remaining > 0 else None
        last_log = pts[-1][0] if pts else 0

        # 真实网络速度：按进度文件里累计的网络字节做差，而不是按“条/秒”猜。
        # 用 monotonic 浮点秒，避免主页轮询和手动刷新落在同一整数秒导致速度闪成 0。
        net_speed = 0.0
        net_estimated = False
        net_now = time.monotonic()
        prev_net = _NET_SAMPLE.get(spec["key"])
        if prev_net:
            dt_net = net_now - prev_net[0]
            if dt_net > 0 and net_bytes >= prev_net[1]:
                net_speed = (net_bytes - prev_net[1]) / float(dt_net)
            if dt_net > 0 or net_bytes < prev_net[1]:
                _NET_SAMPLE[spec["key"]] = (net_now, net_bytes)
        else:
            _NET_SAMPLE[spec["key"]] = (net_now, net_bytes)
        # 旧版索引进程没有字节计数，用单页平均大小 × 页/秒做保守估算。
        if spec["key"] == "apps-index" and net_speed <= 0 and speed > 0:
            net_speed = speed * 233802
            net_estimated = True

        # 进度页只展示有实际探测记录或当前书架已有条目的阶段；空配置不生成空任务卡。
        has_actual = bool(updated) or done > 0 or total > 0 or checked > 0 or queue > 0 or crawler_state.get("stage") == spec["key"]
        # 没有任何实际进度/队列/当前阶段就跳过这张卡。
        # 旧逻辑在这里用“索引里还有条目”强行补一张 0/0 卡，是空任务卡反复出现的根因之一。
        if not has_actual:
            continue

        tasks.append({
            "key": spec["key"],
            "label": spec["label"],
            "unit": unit,
            "done": done,
            "total": total,
            "checked": checked,
            "queue": queue,
            "percent": round(done * 100.0 / total, 1) if total else 0,
            "updatedAt": updated,
            "ageSec": age,
            "state": state,
            "lastError": str(p.get("lastError") or ""),
            "speed": round(speed, 2),
            "netSpeed": round(net_speed, 1),
            "netEstimated": net_estimated,
            "netBytes": net_bytes,
            "etaSec": eta,
            "lastLogAt": last_log,
        })

    active = sum(1 for t in tasks if t["state"] == "running")
    updated_times = [t["updatedAt"] for t in tasks if t["updatedAt"]]
    return {
        "generatedAt": now,
        "active": active,
        "lastUpdateAt": max(updated_times) if updated_times else 0,
        "tasks": tasks,
        "crawler": crawler,
    }


def _detect_login_issue(snap):
    """从最近一次抓取日志中识别登录/鉴权类错误，供前端弹登录恢复提示。"""
    try:
        if not isinstance(snap, dict) or snap.get("running"):
            return None
        log = str(snap.get("logTail") or "")
        if not log:
            return None
        # 只看最近一次启动之后的日志，避免上次已解决的旧登录错误反复弹窗
        idx = log.rfind("crawler start:")
        tail = log[idx:] if idx >= 0 else log
        lines = [ln.strip() for ln in tail.splitlines() if ln.strip()]
        hint_re = re.compile(r"(?:需要登录|请先登录|登录失效|登录已过期|未登录|登录失败|账号未登录|unauthorized|login\s+required|auth(?:entication)?\s+required|captcha|验证码|cookie\s*(?:失效|过期))", re.I)
        http_auth_re = re.compile(r"\bHTTP\s+(?:401|403)\b", re.I)
        hit = ""
        for ln in reversed(lines):
            if http_auth_re.search(ln) and ("fetch failed" in ln.lower() or "http" in ln.lower()):
                hit = ln
                break
            if hint_re.search(ln):
                hit = ln
                break
        if not hit:
            return None
        m = re.search(r"https?://[^\s，。；;\"'<>]+", hit)
        cfg = snap.get("config") or {}
        state = snap.get("state") or {}
        url = "".join(m.group(0).rstrip("),.;，。；）") if m else "")
        if not url:
            url = str(state.get("url") or cfg.get("activeUrl") or "")
        if not url:
            urls = cfg.get("urls") or []
            url = str(urls[0]) if urls else ""
        return {
            "url": url,
            "message": hit[:240],
            "stage": str(state.get("stage") or "")
        }
    except Exception:
        return None


def crawler_snapshot():
    if CRAWLER is None:
        return {"ok": False, "error": "爬虫控制器未加载", "config": {},
                "state": {}, "running": False, "logTail": ""}
    snap = CRAWLER.snapshot()
    issue = _detect_login_issue(snap)
    if issue:
        snap["loginIssue"] = issue
    if site_auth is not None:
        snap["auth"] = site_auth.public_auth()
    return snap


def site_samples_payload():
    if site_samples is None:
        return {"ok": False, "error": "样本定位模块未加载", "sites": {}, "kinds": {}}
    schema = site_samples.load_schema()
    return {"ok": True, "sites": schema.get("sites", {}), "kinds": site_samples.KIND_LABELS,
            "fields": site_samples.ANCHOR_FIELDS}


def site_samples_learn(obj):
    if site_samples is None:
        raise RuntimeError("样本定位模块未加载")
    kind = str(obj.get("kind") or "").strip().lower()
    url = str(obj.get("url") or "").strip()
    anchors = obj.get("anchors") if isinstance(obj.get("anchors"), dict) else {}
    record = site_samples.learn(kind, url, anchors)
    return {"ok": True, "record": record}


def site_samples_delete(obj):
    if site_samples is None:
        raise RuntimeError("样本定位模块未加载")
    url = str(obj.get("url") or obj.get("host") or "").strip()
    if not url:
        raise ValueError("需要网址或站点域名")
    existed = site_samples.delete_schema(url)
    return {"ok": True, "deleted": existed}


def crawler_action(obj):
    """下载进度页的爬虫控制 API。"""
    if CRAWLER is None:
        raise RuntimeError("爬虫控制器未加载")
    if not isinstance(obj, dict):
        raise ValueError("body must be object")
    action = str(obj.get("action") or "").strip()
    if action == "save":
        cfg = save_crawler_config({
            "enabled": obj.get("enabled"),
            "workers": obj.get("workers"),
            "urls": obj.get("urls"),
            "activeUrl": obj.get("activeUrl"),
            "stages": obj.get("stages"),
            "siteStages": obj.get("siteStages"),
        })
        if not cfg.get("enabled"):
            CRAWLER.stop()
        return {"ok": True, "config": cfg, "snapshot": CRAWLER.snapshot()}
    if action == "add_url":
        u = clean_crawler_entry_url(obj.get("url"))
        if not u:
            raise ValueError("网址必须是 http(s) 入口地址，例如 https://example.com")
        cfg = load_crawler_config()
        if u not in cfg["urls"]:
            if len(cfg["urls"]) >= 60:
                raise ValueError("网址最多 60 个")
            cfg["urls"].append(u)
        if not cfg.get("activeUrl"):
            cfg["activeUrl"] = u
        cfg = save_crawler_config(cfg)
        return {"ok": True, "config": cfg, "snapshot": CRAWLER.snapshot()}
    if action == "update_url":
        old = clean_crawler_entry_url(obj.get("oldUrl") or obj.get("old"))
        new = clean_crawler_entry_url(obj.get("newUrl") or obj.get("url"))
        if not old or not new:
            raise ValueError("原网址和新网址都必须是 http(s) 入口地址")
        cfg = load_crawler_config()
        if old not in cfg["urls"]:
            raise ValueError("要修改的网址不在列表里")
        if old == new:
            return {"ok": True, "config": cfg, "snapshot": CRAWLER.snapshot()}
        if new not in cfg["urls"]:
            cfg["urls"] = [new if x == old else x for x in cfg["urls"]]
        else:
            cfg["urls"] = [x for x in cfg["urls"] if x != old]
        # 网址改名时把该站点的抓取内容一起搬过去，避免退回全局默认。
        site_stages = cfg.get("siteStages")
        if isinstance(site_stages, dict) and old in site_stages:
            if new not in site_stages:
                site_stages[new] = site_stages.get(old)
            site_stages.pop(old, None)
            cfg["siteStages"] = site_stages
        if cfg.get("activeUrl") == old:
            cfg["activeUrl"] = new
        cfg = save_crawler_config(cfg)
        return {"ok": True, "config": cfg, "snapshot": CRAWLER.snapshot()}
    if action == "delete_url":
        u = clean_crawler_entry_url(obj.get("url") or obj.get("oldUrl"))
        if not u:
            raise ValueError("网址无效")
        cfg = load_crawler_config()
        if u not in cfg["urls"]:
            raise ValueError("网址不在列表里")
        if len(cfg["urls"]) <= 1:
            raise ValueError("至少保留一个网址")
        cfg["urls"] = [x for x in cfg["urls"] if x != u]
        site_stages = cfg.get("siteStages")
        if isinstance(site_stages, dict):
            site_stages.pop(u, None)
            cfg["siteStages"] = site_stages
        if cfg.get("activeUrl") == u:
            cfg["activeUrl"] = cfg["urls"][0]
        cfg = save_crawler_config(cfg)
        return {"ok": True, "config": cfg, "snapshot": CRAWLER.snapshot()}
    if action == "set_active":
        u = clean_crawler_entry_url(obj.get("url"))
        if not u:
            raise ValueError("网址无效")
        cfg = load_crawler_config()
        if u not in cfg["urls"]:
            raise ValueError("网址不在列表里")
        cfg["activeUrl"] = u
        cfg = save_crawler_config(cfg)
        return {"ok": True, "config": cfg, "snapshot": crawler_snapshot()}
    if action in ("save_auth", "delete_auth"):
        if site_auth is None:
            raise RuntimeError("站点凭证模块未加载")
        u = clean_crawler_entry_url(obj.get("url") or obj.get("entryUrl"))
        if not u:
            raise ValueError("请填写需要登录的站点地址")
        if action == "delete_auth":
            site_auth.delete_auth(u)
            return {"ok": True, "snapshot": crawler_snapshot()}
        headers = obj.get("headers")
        if isinstance(headers, str):
            try:
                headers = json.loads(headers)
            except Exception:
                raise ValueError("自定义请求头不是合法 JSON")
        if not isinstance(headers, dict):
            headers = {}
        rec = site_auth.save_auth(
            u,
            str(obj.get("cookie") or ""),
            str(obj.get("token") or ""),
            headers,
            str(obj.get("note") or ""),
        )
        return {"ok": True, "auth": rec, "snapshot": crawler_snapshot()}
    if action == "start":
        stage = str(obj.get("stage") or "").strip()
        stages = obj.get("stages")
        res = CRAWLER.start(
            stage=stage or None,
            stages=stages if isinstance(stages, list) else None,
            force=bool(obj.get("force")),
            urls=obj.get("urls") if isinstance(obj.get("urls"), list) else None,
            groups=obj.get("groups") if isinstance(obj.get("groups"), list) else None,
            group=obj.get("group") if isinstance(obj.get("group"), str) else None,
        )
        res["snapshot"] = CRAWLER.snapshot()
        return res
    if action == "stop":
        res = CRAWLER.stop()
        res["snapshot"] = CRAWLER.snapshot()
        return res
    if action == "restart":
        stage = str(obj.get("stage") or "").strip()
        stages = obj.get("stages")
        res = CRAWLER.restart(
            stage=stage or None,
            urls=obj.get("urls") if isinstance(obj.get("urls"), list) else None,
            groups=obj.get("groups") if isinstance(obj.get("groups"), list) else None,
            group=obj.get("group") if isinstance(obj.get("group"), str) else None,
            stages=stages if isinstance(stages, list) else None,
        )
        res["snapshot"] = CRAWLER.snapshot()
        return res
    if action == "set_enabled":
        # 没有网址时不允许“启用”：否则会留下一个 en=true、urls=[] 的假开启状态。
        if obj.get("enabled") and not ((CRAWLER.snapshot().get("config") or {}).get("urls") or []):
            return {"ok": False, "error": "尚未配置抓取网址，请先在“管理抓取网站”添加网址"}
        cfg = CRAWLER.set_enabled(bool(obj.get("enabled")))
        return {"ok": True, "config": cfg, "snapshot": CRAWLER.snapshot()}
    raise ValueError("未知操作：" + action)


_IMAGE_CONTENT_TYPES = {
    "image/jpeg": ".jpg",
    "image/jpg": ".jpg",
    "image/png": ".png",
    "image/webp": ".webp",
    "image/gif": ".gif",
    "image/avif": ".avif",
    "image/bmp": ".bmp",
    "image/svg+xml": ".svg",
}


def _chapter_image_allowed(url):
    """章节插图只允许抓取 catai.wiki 域名，避免本地服务变成开放代理。"""
    try:
        parsed = urlparse(str(url or ""))
    except Exception:
        return False
    if parsed.scheme not in ("http", "https"):
        return False
    host = (parsed.hostname or "").lower().rstrip(".")
    return host == "catai.wiki" or host.endswith(".catai.wiki")


def _image_ext(content_type, data):
    ctype = str(content_type or "").split(";", 1)[0].strip().lower()
    if ctype in _IMAGE_CONTENT_TYPES:
        return _IMAGE_CONTENT_TYPES[ctype]
    if data.startswith(b"\xff\xd8\xff"):
        return ".jpg"
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return ".png"
    if data.startswith(b"GIF8"):
        return ".gif"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return ".webp"
    if b"ftypavif" in data[:32]:
        return ".avif"
    return ""


def chapter_image_cache_path(url):
    digest = hashlib.sha256(str(url).encode("utf-8")).hexdigest()
    folder = CHAPTER_IMAGES / digest[:2]
    if not folder.is_dir():
        return None
    for p in folder.glob(digest + ".*"):
        if p.is_file() and p.suffix.lower() in set(_IMAGE_CONTENT_TYPES.values()) and p.stat().st_size > 0:
            return p
    return None


def fetch_chapter_image(url):
    """按需下载并落盘；下次阅读同一张图直接走本地文件。"""
    cached = chapter_image_cache_path(url)
    if cached:
        return cached
    req_headers = {
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        "Accept": "image/jpeg,image/png,image/gif,image/*;q=0.8",
        "Referer": "https://catai.wiki/",
    }
    if site_auth is not None:
        req_headers.update(site_auth.headers_for(url))
    req = Request(url, headers=req_headers)
    try:
        # B-13：重定向后再校验主机，只允许 catai.wiki 及其子域。
        def _img_host_ok(h):
            h = (h or "").lower().rstrip(".")
            return h == "catai.wiki" or h.endswith(".catai.wiki")

        opener = build_opener(_StrictRedirectHandler(_img_host_ok))
        with opener.open(req, timeout=25) as resp:
            content_type = resp.headers.get("Content-Type", "")
            data = resp.read(MAX_CHAPTER_IMAGE + 1)
    except (HTTPError, URLError) as exc:
        raise RuntimeError("远程插图读取失败：%s" % exc)
    if len(data) > MAX_CHAPTER_IMAGE:
        raise RuntimeError("远程插图超过大小限制")
    ext = _image_ext(content_type, data)
    if not ext:
        raise RuntimeError("远程内容不是可识别的图片")
    digest = hashlib.sha256(str(url).encode("utf-8")).hexdigest()
    folder = CHAPTER_IMAGES / digest[:2]
    folder.mkdir(parents=True, exist_ok=True)
    dest = folder / (digest + ext)
    # R2-B-18：并发下载同一摘要图时 tmp 名带 pid/线程/随机后缀，避免多请求共享固定 tmp 互相踩踏。
    tmp = folder / (digest + ext + ".%d.%d.%s.tmp" % (os.getpid(), threading.get_ident(), uuid.uuid4().hex[:8]))
    try:
        tmp.write_bytes(data)
        os.replace(tmp, dest)
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass
    return dest


# ---------------- B3-212：admin 会话令牌 + CSRF + 对外绑定白名单 ----------------
_ADMIN_SID_COOKIE = "diyai_admin_sid"
_ADMIN_SESSION_TTL = 8 * 3600
_ADMIN_SESSIONS = {}
_ADMIN_SESSION_MAX = 64
_ADMIN_TOKEN = (os.environ.get("DIYAI_LIB_ADMIN_TOKEN") or "").strip()
_ADMIN_ALLOW = [x.strip() for x in (os.environ.get("DIYAI_LIB_ADMIN_ALLOW") or "").split(",") if x.strip()]
_LOOPBACK_HOSTS = ("127.0.0.1", "localhost", "::1")


def admin_host_is_loopback(host):
    h = str(host or "").strip().lower()
    return h in _LOOPBACK_HOSTS


def admin_ip_allowed(ip):
    ip = str(ip or "")
    if ip in ("127.0.0.1", "::1"):
        return True
    return ip in _ADMIN_ALLOW


def admin_new_session(ip):
    import secrets as _secrets
    import time as _time
    now = _time.time()
    for sid in [k for k, v in list(_ADMIN_SESSIONS.items()) if v["exp"] <= now]:
        _ADMIN_SESSIONS.pop(sid, None)
    while len(_ADMIN_SESSIONS) >= _ADMIN_SESSION_MAX:
        _ADMIN_SESSIONS.pop(next(iter(_ADMIN_SESSIONS)), None)
    sid = _secrets.token_urlsafe(32)          # 32B 随机
    csrf = _secrets.token_urlsafe(32)
    _ADMIN_SESSIONS[sid] = {"csrf": csrf, "exp": now + _ADMIN_SESSION_TTL, "ip": str(ip or "")}
    return sid, csrf, int(now + _ADMIN_SESSION_TTL)


def admin_get_session(sid):
    import time as _time
    rec = _ADMIN_SESSIONS.get(str(sid or ""))
    if not rec:
        return None
    if rec["exp"] <= _time.time():
        _ADMIN_SESSIONS.pop(str(sid), None)
        return None
    return rec


class Handler(http.server.SimpleHTTPRequestHandler):
    # 第十二轮 C-07：响应头不泄露 Python/SimpleHTTP 版本
    server_version = "DIYAI-Library"
    sys_version = ""

    def version_string(self):
        return self.server_version

    def end_headers(self):
        # B-010：静态/响应统一禁止 MIME 嗅探；非白名单媒体默认不缓存。
        self.send_header("X-Content-Type-Options", "nosniff")
        # 第十二轮 C-07：补最小防护头（不限制脚本/连接来源，避免影响现有页面）
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "frame-ancestors 'none'; base-uri 'self'; object-src 'none'")
        if not getattr(self, "_cacheable_media", False):
            self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def handle_error(self, request, client_address):
        # B-013：异常只写受控本地日志，不向 stderr/响应体回吐堆栈或绝对部署路径。
        exc = sys.exc_info()[1]
        _log_server_error(exc, "handler")

    def log_message(self, fmt, *args):
        # 20261215 修复：原为 pass（访问日志全关）。默认只记 4xx/5xx；
        # env OFFLINE_LIB_ACCESS_LOG=all 记全部、=off 完全静默。
        try:
            mode = (os.environ.get("OFFLINE_LIB_ACCESS_LOG") or "").strip().lower()
            if mode == "off":
                return
            msg = fmt % args if args else str(fmt)
            status = str(args[1]) if len(args) > 1 else ""
            if mode == "all" or not status.startswith(("2", "3")):
                sys.stderr.write("[access] %s\n" % msg)
        except Exception:
            pass

    def list_directory(self, path):
        # R7-C-N05：无 index.html 时不返回目录索引，避免枚举分片/文件名；403 拒绝列举。
        self.send_error(403, "directory listing forbidden")
        return None

    def send_json(self, obj, status=200):
        body = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def read_body(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_REQUEST_BODY:
            raise ValueError("bad body size")
        return json.loads(self.rfile.read(length).decode("utf-8"))

    def read_form(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_REQUEST_BODY:
            raise ValueError("bad body size")
        body = self.rfile.read(length)
        ctype = self.headers.get("Content-Type") or ""
        if "multipart/form-data" not in ctype:
            return {"fields": json.loads(body.decode("utf-8")), "files": []}
        m = re.search(r"boundary=(?:\"([^\"]+)\"|([^;]+))", ctype, re.I)
        if not m:
            raise ValueError("multipart boundary missing")
        boundary = (m.group(1) or m.group(2) or "").strip()
        fields, files = {}, []
        for part in body.split(b"--" + boundary.encode("ascii", errors="ignore")):
            if part in (b"", b"--", b"\r\n"):
                continue
            try:
                head, _, content = part.partition(b"\r\n\r\n")
                head = head.decode("utf-8", errors="replace")
                headers = {}
                for line in head.split("\r\n"):
                    if ":" in line:
                        k, v = line.split(":", 1)
                        headers[k.strip().lower()] = v.strip()
                disposition = headers.get("content-disposition", "")
                name = re.search(r'name="([^"]*)"', disposition)
                filename = re.search(r'filename="([^"]*)"', disposition)
                field_name = name.group(1) if name else ""
                if filename:
                    files.append({"filename": filename.group(1), "content": content.rstrip(b"\r\n")})
                elif field_name:
                    fields[field_name] = content.decode("utf-8", errors="replace").strip()
            except Exception:
                continue
        return {"fields": fields, "files": files}

    # ── 模型装载器聚合入口：模型清单 / 对话（含 SSE 流式）──────────────────────
    @staticmethod
    def _hub_502_payload(exc):
        reason = str(exc).strip().rstrip("。").strip()
        base = _hub_base_url(force_refresh=True)
        return {
            "ok": False,
            "code": "hub_unreachable",
            "error": "装载器「模型4 · API转发」（%s）连不上：%s。请先在模型装载器里启动模型4 的 API转发 服务。" % (base, reason),
        }

    def handle_hub_models(self):
        try:
            payload = _hub_request(HUB_MODELS_PATH, None, "GET", HUB_TIMEOUT_MODELS)
            groups = _hub_groups(payload)
        except HubUnreachableError as exc:
            self.send_json(self._hub_502_payload(exc), 502)
            return
        # models 原样带出 hub 清单（含 type/source/slot，不做字段白名单裁剪）；groups 供前端分组。
        models = payload.get("data") if isinstance(payload, dict) else []
        self.send_json({"ok": True, "groups": groups, "models": models})

    # ── 独立世界书库 / 书库 Agent（写面均在 do_POST/do_DELETE 的 Host+Origin+CSRF 守卫之后）──

    def _worldbook_card_map(self):
        """本地书库内角色卡 id → 展示名（来自 apps_all 的本地/自制/索引卡）。"""
        card_map = {}
        try:
            for item in apps_all():
                if isinstance(item, dict) and item.get("id"):
                    cid = str(item.get("id"))
                    card_map[cid] = str(item.get("name") or item.get("title") or cid)
        except Exception:
            return {}
        return card_map

    @staticmethod
    def _decorate_worldbook_item(item, card_map):
        """附加解析后的绑定角色卡信息，不改动持久化的 boundCardIds。"""
        out = dict(item) if isinstance(item, dict) else {}
        ids = out.get("boundCardIds") if isinstance(out.get("boundCardIds"), list) else []
        out["boundCardIds"] = [str(x) for x in ids if isinstance(x, str)]
        out["boundCards"] = [
            {
                "id": cid,
                "name": card_map.get(cid) or "（角色卡不存在）",
                "exists": cid in card_map,
            }
            for cid in out["boundCardIds"]
        ]
        return out

    def handle_worldbooks_list(self):
        if worldbook_store is None:
            self.send_json({"ok": False, "error": "worldbook store unavailable"}, 500)
            return
        qs = parse_qs(urlparse(self.path).query)
        card_filter = (qs.get("cardId") or [""])[0].strip()
        card_map = self._worldbook_card_map()
        items = worldbook_store.list_worldbooks()
        if card_filter:
            items = [it for it in items if card_filter in (it.get("boundCardIds") or [])]
        items = [self._decorate_worldbook_item(it, card_map) for it in items]
        self.send_json({
            "ok": True,
            "items": items,
            "count": len(items),
            "cardId": card_filter,
        })

    def handle_worldbooks_get(self):
        if worldbook_store is None:
            self.send_json({"ok": False, "error": "worldbook store unavailable"}, 500)
            return
        path = urlparse(self.path).path
        raw_id = unquote(path[len("/api/worldbooks/"):]).strip()
        if not raw_id or "/" in raw_id or "\\" in raw_id or ".." in raw_id:
            self.send_json({"ok": False, "error": "bad worldbook id"}, 400)
            return
        item = worldbook_store.get_worldbook(raw_id)
        if item is None:
            self.send_json({"ok": False, "error": "世界书不存在"}, 404)
            return
        self.send_json({
            "ok": True,
            "item": self._decorate_worldbook_item(item, self._worldbook_card_map()),
        })

    def handle_worldbooks_save(self):
        if worldbook_store is None:
            self.send_json({"ok": False, "error": "worldbook store unavailable"}, 500)
            return
        body = self.read_body()
        if not isinstance(body, dict):
            raise ValueError("body must be object")
        card_map = self._worldbook_card_map()
        item = worldbook_store.save_worldbook(
            body, lock=WRITE_LOCK, valid_card_ids=set(card_map.keys()))
        item = self._decorate_worldbook_item(item, card_map)
        self.send_json({"ok": True, "item": item})

    def handle_worldbooks_delete(self):
        if worldbook_store is None:
            self.send_json({"ok": False, "error": "worldbook store unavailable"}, 500)
            return
        path = urlparse(self.path).path
        raw_id = unquote(path[len("/api/worldbooks/"):]).strip()
        if not raw_id or "/" in raw_id or "\\" in raw_id or ".." in raw_id:
            raise ValueError("bad worldbook id")
        worldbook_store.delete_worldbook(raw_id, lock=WRITE_LOCK)
        self.send_json({"ok": True, "id": raw_id})

    def handle_agent_status(self):
        agent = get_library_agent()
        if agent is None:
            self.send_json({"ok": False, "error": "library agent unavailable"}, 500)
            return
        models, hub_error = _hub_list_models()
        payload = agent.status(
            hub_ok=models is not None,
            hub_error=hub_error or "",
            default_model=_agent_default_model(),
        )
        self.send_json({"ok": True, **(payload if isinstance(payload, dict) else {})})

    def _agent_json_body(self):
        body = self.read_body()
        if not isinstance(body, dict):
            raise ValueError("body must be object")
        return body

    def handle_agent_chat(self):
        agent = get_library_agent()
        if agent is None:
            self.send_json({"ok": False, "error": "library agent unavailable"}, 500)
            return
        payload = agent.chat(self._agent_json_body())
        self.send_json({"ok": True, **(payload if isinstance(payload, dict) else {})})

    def handle_agent_draft(self):
        agent = get_library_agent()
        if agent is None:
            self.send_json({"ok": False, "error": "library agent unavailable"}, 500)
            return
        payload = agent.draft(self._agent_json_body())
        self.send_json({"ok": True, **(payload if isinstance(payload, dict) else {})})

    # ── 模型路由（text/image/video/tts 持久化选择）─────────────────────────────

    def handle_hub_route(self):
        if not self._host_allowed():
            self.send_json({"ok": False, "error": "host forbidden"}, 403)
            return
        if not self._origin_allowed():
            self.send_json({"ok": False, "error": "origin forbidden"}, 403)
            return
        models, _ = _hub_list_models()
        routes = _load_routes()
        self.send_json(_build_route_view(routes, models))

    def handle_hub_route_save(self):
        if not self._host_allowed():
            self.send_json({"ok": False, "error": "host forbidden"}, 403)
            return
        try:
            body = self.read_body()
        except Exception:
            self.send_json({"ok": False, "error": "请求体不是合法 JSON"}, 400)
            return
        if not isinstance(body, dict):
            self.send_json({"ok": False, "error": "请求体必须是对象"}, 400)
            return
        models, _ = _hub_list_models()
        routes = _load_routes()
        errors, pending = {}, {}
        # 装载器没起（models 为 None）时无法校验清单：照样落盘，只是回包里 available=false +
        # 原因让用户看到「已保存但当前不可用」。否则用户必须先起装载器才能配路由，属于死锁。
        blind = models is None
        for k in ROUTE_KEYS:
            raw = body.get(k, "")
            raw = "" if raw is None else str(raw).strip()
            ok, reason = _route_availability(raw, models)
            if raw and not ok and not blind:
                errors[k] = reason
                continue
            pending[k] = raw
        if errors:
            self.send_json({"ok": False, "error": "部分模型不可用", "details": errors}, 400)
            return
        for k in ROUTE_KEYS:
            routes[k]["model"] = pending[k]
        _save_routes(routes)
        self.send_json(_build_route_view(routes, models))

    # ── 图像 / 语音代理（JSON / 二进制透传）────────────────────────────────────

    def handle_hub_image(self):
        if not self._host_allowed():
            self.send_json({"ok": False, "error": "host forbidden"}, 403)
            return
        self._hub_media_proxy("image")

    def handle_hub_speech(self):
        if not self._host_allowed():
            self.send_json({"ok": False, "error": "host forbidden"}, 403)
            return
        self._hub_media_proxy("tts")

    def _hub_media_proxy(self, media):
        try:
            body = self.read_body()
        except Exception:
            self.send_json({"ok": False, "error": "请求体不是合法 JSON"}, 400)
            return
        if not isinstance(body, dict):
            self.send_json({"ok": False, "error": "请求体必须是对象"}, 400)
            return
        route_key = "image" if media == "image" else "tts"
        routes = _load_routes()
        route_model = routes[route_key]["model"]
        if media == "image" and not route_model:
            # 书库设置里只给了「文本 / 视频 / 语音」三个选择器，图像生成没有独立入口，
            # 因此 image 链路回落取「视频」路由（hub 的 /v1/images/generations 同时接受 kind=image/video）。
            route_model = routes["video"]["model"]
        # body.model 显式给出则覆盖路由值；否则用当前路由。
        model = str(body.get("model") or "").strip() or route_model
        models, _ = _hub_list_models()
        ok, reason = _route_availability(model, models)
        if not ok:
            self.send_json({"error": {"message": reason, "type": "route_unavailable"}}, 409)
            return
        upstream = dict(body)
        upstream["model"] = model
        path = HUB_IMAGE_PATH if media == "image" else HUB_SPEECH_PATH
        url = _hub_base_url() + path
        data = json.dumps(upstream, ensure_ascii=False).encode("utf-8")
        req = Request(url, data=data, headers={
            "Accept": "application/json" if media == "image" else "audio/*",
            "Content-Type": "application/json",
        }, method="POST")
        try:
            resp = urlopen(req, timeout=HUB_TIMEOUT_CHAT)
        except HTTPError as exc:
            # 上游非 2xx：错误体原样带出，状态码沿用。
            try:
                raw = exc.read()
            except Exception:
                raw = b""
            self.send_response(exc.code)
            ctype = exc.headers.get("Content-Type") or "application/json; charset=utf-8"
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        except (URLError, OSError, TimeoutError, socket.timeout) as exc:
            self.send_json({"error": {
                "message": "装载器未启动（%s 连不上）：%s" % (_hub_base_url(force_refresh=True), _hub_reason(exc)),
                "type": "hub_unreachable"}}, 502)
            return
        if media == "image":
            self._proxy_json(resp)
        else:
            self._proxy_binary(resp)

    def _proxy_json(self, resp):
        chunks, size = [], 0
        while True:
            chunk = resp.read(TRANSFER_CHUNK)
            if not chunk:
                break
            size += len(chunk)
            if size > MAX_PROXY_BODY:
                self.send_json({"error": {"message": "上游响应体超过上限", "type": "upstream_error"}}, 502)
                return
            chunks.append(chunk)
        raw = b"".join(chunks)
        ctype = resp.headers.get("Content-Type") or "application/json; charset=utf-8"
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _proxy_binary(self, resp):
        # 语音二进制透传：Content-Type 原样；有 Content-Length 就带，没有就省略 + Connection: close。
        ctype = resp.headers.get("Content-Type") or "application/octet-stream"
        clen = resp.headers.get("Content-Length")
        clen_ok = False
        if clen not in (None, ""):
            try:
                clen = int(clen)
                clen_ok = True
            except Exception:
                clen_ok = False
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        if clen_ok:
            self.send_header("Content-Length", str(clen))
        else:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        try:
            shutil.copyfileobj(resp, self.wfile, TRANSFER_CHUNK)
            self.wfile.flush()
        except Exception as e:
            sys.stderr.write("[server] media binary relay: %s\n" % type(e).__name__)

    def handle_hub_chat(self):
        # 入站鉴权按用户拍板不做；仅保留 Host 回环校验作为防御。
        if not self._host_allowed():
            self.send_json({"ok": False, "error": "host forbidden"}, 403)
            return
        try:
            body = self.read_body()
        except Exception:
            self.send_json({"ok": False, "error": "请求体不是合法 JSON"}, 400)
            return
        if not isinstance(body, dict):
            self.send_json({"ok": False, "error": "请求体必须是对象"}, 400)
            return
        model = str(body.get("model") or "").strip()
        messages = body.get("messages")
        if not model or not isinstance(messages, list) or not messages:
            self.send_json({"ok": False, "error": "缺少 model 或 messages"}, 400)
            return
        upstream = {"model": model, "messages": messages, "stream": bool(body.get("stream", True))}
        for k in ("temperature", "max_tokens"):
            if body.get(k) is not None:
                upstream[k] = body.get(k)
        if upstream["stream"]:
            self._hub_chat_stream(upstream)
        else:
            self._hub_chat_full(upstream)

    def _hub_chat_full(self, upstream):
        try:
            data = _hub_request(HUB_CHAT_PATH, upstream, "POST", HUB_TIMEOUT_CHAT)
        except HubUnreachableError as exc:
            self.send_json(self._hub_502_payload(exc), 502)
            return
        if isinstance(data, dict):
            choices = data.get("choices")
            if isinstance(choices, list):
                for ch in choices:
                    if isinstance(ch, dict) and isinstance(ch.get("message"), dict):
                        _strip_message(ch["message"])
        self.send_json({"ok": True, "data": data})

    def _transform_sse_frame(self, frame, stripper):
        # 解析一帧 SSE；[DONE] 原样透传；解析失败原样回传，不丢上游帧。
        text = frame.decode("utf-8", errors="replace")
        data_lines = []
        for line in text.split("\n"):
            line = line.rstrip("\r")
            if line.startswith("data:"):
                data_lines.append(line[len("data:"):].lstrip(" "))
        if not data_lines:
            return frame
        payload = "\n".join(data_lines).strip()
        if payload == "[DONE]":
            return frame  # 结束帧原样透传，便于客户端收尾
        try:
            obj = json.loads(payload)
        except Exception:
            return frame
        if isinstance(obj, dict):
            choices = obj.get("choices")
            if isinstance(choices, list):
                for ch in choices:
                    if isinstance(ch, dict) and isinstance(ch.get("delta"), dict):
                        _strip_delta(ch["delta"], stripper)
        out = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
        return ("data: " + out + "\n\n").encode("utf-8")

    def _hub_chat_stream(self, upstream):
        url = _hub_base_url() + HUB_CHAT_PATH
        data = json.dumps(upstream, ensure_ascii=False).encode("utf-8")
        req = Request(url, data=data, headers={
            "Accept": "text/event-stream",
            "Content-Type": "application/json",
        }, method="POST")
        try:
            resp = urlopen(req, timeout=HUB_TIMEOUT_CHAT)
        except (URLError, HTTPError, OSError, TimeoutError, socket.timeout) as exc:
            self.send_json(self._hub_502_payload(_hub_reason(exc)), 502)
            return

        stripper = _ThinkingStripper()
        # HTTP/1.1：不设 Content-Length，Connection: close；逐块转发上游 SSE 原始帧。
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()

        def _emit(raw_frame):
            self.wfile.write(raw_frame)
            self.wfile.flush()

        buf = b""
        try:
            with resp:
                while True:
                    chunk = resp.read(HUB_SSE_CHUNK)
                    if not chunk:
                        break
                    buf += chunk
                    # 按空行切帧；最后不完整的帧留在 buf 等下一块。
                    while True:
                        sep = buf.find(b"\r\n\r\n")
                        if sep < 0:
                            sep = buf.find(b"\n\n")
                        if sep < 0:
                            break
                        frame, buf = buf[:sep], buf[sep + (4 if buf[sep:sep + 4] == b"\r\n\r\n" else 2):]
                        if not frame.strip():
                            continue
                        out_frame = self._transform_sse_frame(frame, stripper)
                        if out_frame is not None:
                            _emit(out_frame)
            if buf.strip():
                out_frame = self._transform_sse_frame(buf, stripper)
                if out_frame is not None:
                    _emit(out_frame)
        except (URLError, HTTPError, OSError, TimeoutError, socket.timeout) as exc:
            try:
                err = json.dumps({
                    "error": {"message": "上游对话中途断开：%s。请重试或检查模型装载器。" % _hub_reason(exc)}
                }, ensure_ascii=False).encode("utf-8")
                _emit(b"data: " + err + b"\n\n")
            except Exception:
                pass
        except Exception as exc:
            _log_server_error(exc, "hub-chat-stream")
            try:
                err = json.dumps({"error": {"message": "对话流处理异常，请重试。"}},
                                  ensure_ascii=False).encode("utf-8")
                _emit(b"data: " + err + b"\n\n")
            except Exception:
                pass

    def _send_local_file(self, path, download_name: Optional[str] = None):
        path = Path(path)
        if not path.exists() or not path.is_file():
            self.send_json({"ok": False, "error": "file not found"}, 404)
            return
        ext = path.suffix.lower().lstrip(".")
        ctype = _MIME_TYPES.get(ext, "application/octet-stream")
        # B-007 / B-059：只有图片/音视频等不可变资源长缓存；HTML/JS/CSS/JSON 走短缓存，发版后旧脚本不钉死。
        _LONG_CACHE_EXT = {"png", "jpg", "jpeg", "webp", "avif", "gif", "bmp", "ico",
                           "mp4", "mkv", "webm", "avi", "mov", "m4v", "ts", "flv", "wmv",
                           "mp3", "m4a", "aac", "opus", "flac", "wav", "ogg", "woff2", "woff", "ttf"}
        _SHORT_CACHE_EXT = {"html", "htm", "js", "css", "json"}
        if ext in _LONG_CACHE_EXT:
            cache_policy = "public, max-age=31536000, immutable"
        elif ext in _SHORT_CACHE_EXT:
            cache_policy = "public, max-age=60, must-revalidate"
        else:
            cache_policy = "private, max-age=300"
        size = path.stat().st_size
        start, end = 0, size - 1
        status = 200
        range_header = (self.headers.get("Range") or "").strip()
        if range_header.startswith("bytes="):
            part = range_header[6:].split("-")
            try:
                if part[0]:
                    start = int(part[0])
                if len(part) > 1 and part[1]:
                    end = int(part[1])
                if start < 0 or end >= size or start > end:
                    self.send_json({"ok": False, "error": "range not satisfiable"}, 416)
                    return
                status = 206
            except ValueError:
                self.send_json({"ok": False, "error": "bad range"}, 400)
                return
        self._cacheable_media = True
        stat = path.stat()
        etag = hashlib.sha1(f"{path}|{stat.st_size}|{stat.st_mtime_ns}".encode("utf-8")).hexdigest()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        if download_name:
            self.send_header("Content-Disposition", f'attachment; filename="{download_name}"')
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", cache_policy)
        self.send_header("ETag", f'"{etag}"')
        self.send_header("Last-Modified", self.date_time_string(stat.st_mtime))
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        with path.open("rb") as f:
            f.seek(start)
            remaining = end - start + 1
            while remaining > 0:
                chunk = f.read(min(TRANSFER_CHUNK, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)

    def _peer_loopback(self):
        # B3-213：无 Origin 头时只认本机回环对端；非回环来源即使缺头也拒绝。
        try:
            peer = str(self.client_address[0] or "")
        except Exception:
            return False
        return peer in ("127.0.0.1", "::1", "localhost")

    def _peer_is_local(self):
        # O1-路径脱敏：本机直连判定 = 对端回环 且 未携带对端转发/代理标记。
        # 装载器 /lib/site 透传（Invoke-LibSiteProxy）注入 X-DIYAI-Forwarded: peer；
        # X-Forwarded-For / X-Real-IP 出现同样视为经代理的非本机来源。
        try:
            peer = str(self.client_address[0] or "")
        except Exception:
            peer = ""
        if peer not in ("127.0.0.1", "::1", "localhost"):
            return False
        for _h in ("X-DIYAI-Forwarded", "X-Forwarded-For", "X-Real-IP"):
            if (self.headers.get(_h) or "").strip():
                return False
        return True

    def _redact_paths(self):
        # 经远程 /lib/site 代理或非本机来源访问时，隐藏本机绝对路径。
        return not self._peer_is_local()

    @staticmethod
    def _leaf_name(path):
        s = str(path or "").strip()
        if not s:
            return ""
        name = os.path.basename(s.rstrip("\\/"))
        return name or s

    def _redact_meta_payload(self, meta):
        out = dict(meta)
        out["root"] = "(已隐藏)"
        out.pop("rootSource", None)
        return out

    def _redact_library_payload(self, payload):
        out = dict(payload)
        folders = payload.get("folders")
        if isinstance(folders, list):
            out["folders"] = [self._leaf_name(f) for f in folders]
        configured = payload.get("configuredFolders")
        if isinstance(configured, list):
            out["configuredFolders"] = [self._leaf_name(f) for f in configured]
        if "defaultFolder" in out:
            out["defaultFolder"] = "(已隐藏)"
        return out

    def _origin_allowed(self):
        # R2-B-02：区分「无 Origin 头」与「头存在但空值/畸形/无合法 scheme」。
        # 无头：仅本机回环原生客户端放行；头存在：必须为合法 http/https（或协议相对 //host）且 host 命中回环白名单，否则拒绝。
        if "Origin" not in self.headers:
            return self._peer_loopback()
        origin = (self.headers.get("Origin") or "").strip()
        if not origin:
            return False
        host = ""
        try:
            if origin.startswith("//"):
                # 协议相对写法 //host:port：补伪 scheme 后按 host 校验。
                host = (urlparse("http:" + origin).hostname or "").lower().rstrip(".")
            else:
                u = urlparse(origin)
                if u.scheme not in ("http", "https") or not u.netloc:
                    return False
                host = (u.hostname or "").lower().rstrip(".")
        except Exception:
            return False
        return host in ("127.0.0.1", "localhost", "::1")

    def _cookie_get(self, name):
        raw = self.headers.get("Cookie") or ""
        for part in raw.split(";"):
            k, _, v = part.strip().partition("=")
            if k == name:
                return v
        return ""

    # B3-212：写/删接口必须同时持有会话 cookie + 同值 CSRF 头（双提交），否则 401/403。
    def _admin_write_guard(self):
        ip = (self.client_address or ("", 0))[0]
        if not admin_ip_allowed(ip):
            self.send_json({"ok": False, "error": "ip forbidden"}, 403)
            return False
        rec = admin_get_session(self._cookie_get(_ADMIN_SID_COOKIE))
        if not rec:
            self.send_json({"ok": False, "error": "admin session required"}, 401)
            return False
        token = (self.headers.get("X-CSRF-Token") or "").strip()
        if not token or token != rec["csrf"]:
            self.send_json({"ok": False, "error": "csrf mismatch"}, 403)
            return False
        return True

    def _sensitive_get_guard(self):
        """敏感读面在「对外绑定 / 非回环对端」时要求 admin 会话，口径对齐写面。

        本机回环（HOST 与对端均为回环）保持现有 Origin 校验，不强制会话；
        对外场景：IP 白名单 + 会话 cookie（GET 为只读，不校验 CSRF 双提交；会话记录绑定 IP）。
        """
        peer = (self.client_address or ("", 0))[0]
        if admin_host_is_loopback(HOST) and self._peer_loopback():
            return True
        if not admin_ip_allowed(peer):
            self.send_json({"ok": False, "error": "ip forbidden"}, 403)
            return False
        rec = admin_get_session(self._cookie_get(_ADMIN_SID_COOKIE))
        if not rec:
            self.send_json({"ok": False, "error": "admin session required"}, 401)
            return False
        return True

    def _host_allowed(self):
        # N19：入口校验 Host 头仅为本机回环主机，拒绝 Host 伪造（缓存/跳转投毒类旁路）。
        host = (self.headers.get("Host") or "").strip().lower()
        if not host:
            return False
        if host.startswith("["):
            h = host.split("]")[0].strip("[")
        else:
            h = host.rsplit(":", 1)[0]
        return h in ("127.0.0.1", "localhost", "::1")

    # N1：敏感读面（会话全文、覆写、自定义卡、爬虫配置/状态）
    # 与写面 do_POST/do_DELETE 同级过 Origin 校验；公开目录/列表/封面/章节图保持原口径。
    # R6-C-N01：站点样本选择器（含各站锚点/选择器配置）纳入敏感读面，与 N1 口径同级。
    _SENSITIVE_GET = frozenset({
        "/api/chat-sessions", "/api/overrides",
        "/api/custom-apps", "/api/crawler",
        "/api/download-status", "/api/crawl-status", "/api/scan-missing",
        "/api/read-books", "/api/site-samples", "/api/local-library", "/api/local-file",
        "/api/play-history", "/api/video-proxy", "/api/playing", "/api/taxonomy",
        "/api/bulk-export", "/api/crawler/prompt",
        "/api/admin-purge-links", "/api/meta", "/api/chapter-image", "/api/cover-remote",
        "/api/agent/status", "/api/worldbooks",
        "/api/media-rights", "/api/video-optimizer", "/api/video-optimize",
        "/api/video-subtitles", "/api/video-subtitle",
        "/api/video-upscale", "/api/video-upscale/file",
    })

    @staticmethod
    def _normalize_url_path(path):
        """循环解码到稳定形态（最多 3 轮，挡双重编码），统一正反斜杠、折叠重复斜杠。"""
        p = str(path or "")
        prev = None
        for _ in range(3):
            try:
                p = unquote(p, errors="replace")
            except Exception:
                break
            if p == prev:
                break
            prev = p
        return p.replace("\\", "/")

    # 静态详情/章节 JSON 的 URL 目录 → 详情根（角色卡静态目录名为 apps，对应 DETAIL_ROOTS 的 cards）。
    _STATIC_DETAIL_DIR = {"apps": "cards", "books": "books", "movies": "movies", "shorts": "shorts"}

    def _detail_json_allowed(self, parts):
        """仅放行前端读取的详情 JSON 与章节 JSON：<目录>/<shard>/<id>.json，
        以及 books/<shard>/<id>/chapters/<cid>.json；id 走白名单，realpath 必须落在对应详情根内。
        目录列举、封面/媒体二进制、其它文件仍按受保护路径拒绝。"""
        if not parts:
            return False
        dirname = parts[0]
        kind = self._STATIC_DETAIL_DIR.get(dirname)
        if kind is None:
            return False
        base = DETAIL_ROOTS[kind].resolve()

        def _safe_id(s):
            return bool(SAFE_ID_RE.match(s or ""))

        def _inside(cand):
            try:
                cand = cand.resolve()
                return cand.is_file() and (cand == base or str(cand).startswith(str(base) + os.sep))
            except OSError:
                return False

        # 详情文件: <dir>/<shard>/<id>.json
        if len(parts) == 3 and re.fullmatch(r"[0-9a-f]{2}", parts[1]) and parts[2].endswith(".json"):
            fid = parts[2][:-5]
            if not _safe_id(fid):
                return False
            return _inside(base / parts[1] / parts[2])
        # 章节文件: books/<shard>/<id>/chapters/<cid>.json
        if dirname == "books" and len(parts) == 5 and parts[3] == "chapters" \
                and parts[4].endswith(".json") and re.fullmatch(r"[0-9a-f]{2}", parts[1]):
            cid = parts[4][:-5]
            if not (_safe_id(parts[2]) and _safe_id(cid)):
                return False
            return _inside(base / parts[1] / parts[2] / "chapters" / parts[4])
        return False

    def _static_escape(self, path, raw_path=""):
        """B-003 / RC-2：realpath 规整后再做根前缀比对。
        拦截 ..、%2f/%5c、双重编码、UNC、盘符、符号链接/ Junction 出库、尾点尾空格、大小写差异；
        命中即 403，响应体不回吐真实路径。"""
        if str(raw_path or "").startswith("//"):
            return True
        p = self._normalize_url_path(path)
        while "//" in p:
            p = p.replace("//", "/")
        low = p.lower()
        # scheme 前缀 / UNC 主机段 / 盘符
        if re.match(r"^[a-z][a-z0-9+.-]*:", low):
            return True
        if p.startswith("//"):
            return True
        if re.match(r"^[a-z]:", low):
            return True
        parts = [seg for seg in low.split("/") if seg not in ("", ".")]
        for seg in parts:
            if seg == ".." or seg.endswith(".") or seg.endswith(" "):
                return True
        # 详情/章节 JSON 按白名单放行（仍受 id 字符集与 realpath 根内断言约束）。
        if self._detail_json_allowed(parts):
            return False
        # 数据/代码/日志/媒体目录不对外静态暴露（读取一律走 /api 受控接口）。
        # 例外：进度页前端直读的公开进度/榜单计划 JSON（仅限精确文件名，不放行其它 data 文件）。
        public_data = (
            len(parts) == 2 and parts[0] == "data"
            and (parts[1] == "ranking-plan.json"
                 or re.fullmatch(r"progress-[a-z0-9_]+\.json", parts[1]) is not None)
        )
        blocked_dirs = ("data", "scripts", "logs", "tools", "covers", "apps",
                        "books", "movies", "shorts", "local-files", "images")
        if parts and parts[0] in blocked_dirs and not public_data:
            return True
        name = parts[-1] if parts else ""
        if name.endswith(".tmp") or ".bak" in name or name.endswith(".log"):
            return True
        for ext in (".py", ".cs", ".md", ".ini", ".db", ".sqlite", ".env",
                    ".xml", ".yml", ".yaml", ".ps1", ".bat", ".cmd", ".txt",
                    ".exe", ".url", ".com", ".dll", ".sys",
                    ".pem", ".key", ".p12", ".pfx", ".crt", ".cer",
                    ".keyring", ".keystore", ".jks", ".p7b", ".der",
                    ".zip", ".7z", ".rar", ".tar", ".gz", ".xz", ".bz2", ".tgz"):
            if name.endswith(ext):
                return True
        # realpath 前缀比对：候选真实路径必须落在解析后的 ROOT 之内（挡符号链接出库）。
        rel = p.lstrip("/")
        try:
            candidate = (ROOT / rel).resolve()
            root_resolved = ROOT.resolve()
            candidate.relative_to(root_resolved)
        except (OSError, ValueError):
            return True
        return False

    def do_GET(self):
        path = urlparse(self.path).path
        if not self._host_allowed():
            self.send_json({"ok": False, "error": "host forbidden"}, 403)
            return
        # N1：敏感读面复用与写面同级的 Origin 校验；无 Origin 头的本机原生客户端按既有口径放行。
        if path in self._SENSITIVE_GET or path.startswith("/api/worldbooks/"):
            if not self._origin_allowed():
                self.send_json({"ok": False, "error": "origin forbidden"}, 403)
                return
            # 对外绑定/非回环对端：敏感读面再要求 admin 会话（本机回环浏览不强制）。
            if not self._sensitive_get_guard():
                return
        if path.startswith("/api/cover/") and not self._origin_allowed():
            self.send_json({"ok": False, "error": "origin forbidden"}, 403)
            return
        if path == "/api/hub/models":
            self.handle_hub_models()
            return
        if path == "/api/hub/route":
            self.handle_hub_route()
            return
        if path == "/api/agent/status":
            self.handle_agent_status()
            return
        if path == "/api/worldbooks":
            self.handle_worldbooks_list()
            return
        if path.startswith("/api/worldbooks/"):
            self.handle_worldbooks_get()
            return
        if path == "/api/admin/session":
            # B3-212：本机回环直接签发；对外绑定时必须带 X-Admin-Token（且已配置）+ IP 白名单。
            ip = (self.client_address or ("", 0))[0]
            if not admin_ip_allowed(ip):
                self.send_json({"ok": False, "error": "ip forbidden"}, 403)
                return
            if not admin_host_is_loopback(HOST):
                sent = (self.headers.get("X-Admin-Token") or "").strip()
                if not _ADMIN_TOKEN or sent != _ADMIN_TOKEN:
                    self.send_json({"ok": False, "error": "admin token required"}, 401)
                    return
            sid, csrf, exp = admin_new_session(ip)
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Set-Cookie", "%s=%s; Path=/; HttpOnly; SameSite=Strict; Max-Age=%d"
                             % (_ADMIN_SID_COOKIE, sid, _ADMIN_SESSION_TTL))
            self.end_headers()
            self.wfile.write(json.dumps({"ok": True, "csrf": csrf, "expires": exp}).encode("utf-8"))
            return
        if path == "/api/health":
            # 第十二轮 A-16：对外只回 ok/time，不再吐索引缺失计数与目录存在性。
            self.send_json({"ok": True, "time": int(time.time())})
            return
        if path == "/api/preheat-status":
            # P0-PREHEAT：启动预热状态只读快照；不触发全量解析。
            self.send_json({"ok": True, **preheat_status()})
            return
        if path == "/api/meta":
            # 第十二轮 A-16：meta 默认不下发本机绝对路径（root/rootSource 一律脱敏）。
            meta = meta_data()
            meta = self._redact_meta_payload(meta)
            self.send_json(meta)
            return
        if path == "/api/bulk-export":
            qs = parse_qs(urlparse(self.path).query)
            archive_format = (qs.get("format") or ["json"])[0]
            if archive_format == "zip":
                zip_path = bulk_export_zip_path()
                self._send_local_file(zip_path, download_name="local-library-backup.zip")
            else:
                self.send_json(bulk_export_payload())
            return
        if path == "/api/apps":
            qs = parse_qs(urlparse(self.path).query)
            self.send_json(apps_page(qs))
            return
        if path == "/api/books":
            qs = parse_qs(urlparse(self.path).query)
            self.send_json(books_page(qs))
            return
        if path == "/api/movies":
            qs = parse_qs(urlparse(self.path).query)
            self.send_json(movies_page(qs))
            return
        if path == "/api/shorts":
            qs = parse_qs(urlparse(self.path).query)
            self.send_json(shorts_page(qs))
            return
        if path == "/api/playing":
            self.send_json({"ok": True, "items": playing_items()})
            return
        if path == "/api/taxonomy":
            self.send_json({"ok": True, "taxonomy": read_taxonomy()})
            return
        if path == "/api/read-books":
            self.send_json(read_books_data())
            return
        if path.startswith("/api/app/"):
            app_id = path[len("/api/app/"):].strip()
            if app_id.endswith("/detail"):
                app_id = app_id[:-len("/detail")]
                detail = app_detail_view(app_id)
                if detail is None:
                    self.send_json({"ok": False, "error": "app not found"}, 404)
                else:
                    self.send_json({"ok": True, **detail})
                return
            if app_id.endswith("/raw-json"):
                app_id = app_id[:-len("/raw-json")]
                raw = app_raw_json(app_id)
                if raw is None:
                    self.send_json({"ok": False, "error": "app not found"}, 404)
                else:
                    self.send_json({"ok": True, "rawJson": raw})
                return
            # 20261217 预热守卫：idle/warming 期间只读 last-good apps 缓存。
            if _preheat_active():
                fallback = _APPS_CACHE["items"] if _APPS_CACHE["items"] is not None else []
            else:
                fallback = apps_all()
            for a in fallback:
                if isinstance(a, dict) and str(a.get("id")) == app_id:
                    self.send_json({"ok": True, "item": card_formats.trim_list_item(a) if card_formats else a})
                    return
            self.send_json({"ok": False, "error": "app not found"}, 404)
            return
        if path.startswith("/api/book/"):
            book_id = path[len("/api/book/"):].strip()
            # 20261217 预热守卫：idle/warming 期间只读 last-good books 缓存。
            if _preheat_active():
                book_fallback = _BOOKS_CACHE["items"] if _BOOKS_CACHE["items"] is not None else []
            else:
                book_fallback = books_visible()
            for b in book_fallback:
                if isinstance(b, dict) and str(b.get("id")) == book_id:
                    self.send_json({"ok": True, "item": b})
                    return
            self.send_json({"ok": False, "error": "book not found"}, 404)
            return
        if path.startswith("/api/movie/"):
            movie_id = path[len("/api/movie/"):].strip()
            item = movie_detail(movie_id)
            if item:
                self.send_json({"ok": True, "item": item})
            else:
                self.send_json({"ok": False, "error": "movie not found"}, 404)
            return
        if path.startswith("/api/short/"):
            short_id = path[len("/api/short/"):].strip()
            item = media_detail("shorts", short_id)
            if item:
                self.send_json({"ok": True, "item": item})
            else:
                self.send_json({"ok": False, "error": "short not found"}, 404)
            return
        if path == "/api/overrides":
            self.send_json(read_overrides())
            return
        if path == "/api/custom-apps":
            # D：列表不回传正文/世界书/开场白/CSS/背景/开局器/rawJson 等大字段，
            # 详情经 /api/app/<id>/detail 二次加载；裁剪口径与 /api/apps 一致。
            _custom_items = read_custom()
            if card_formats is not None:
                _custom_items = [card_formats.trim_list_item(x) for x in _custom_items]
            self.send_json({"ok": True, "apps": _custom_items})
            return
        if path == "/api/chat-sessions":
            items = sorted(read_chat_sessions(), key=lambda x: int(x.get("updatedAt") or 0), reverse=True)
            for _x in items:
                if isinstance(_x, dict) and "card" in _x:
                    _cl = _clean_card(_x.get("card"))
                    if _cl is None:
                        _x.pop("card", None)
                    else:
                        _x["card"] = _cl
            self.send_json({"ok": True, "items": items})
            return
        if path == "/api/download-status":
            if "fast=1" in self.path:
                self.send_json(fast_download_status())
                return
            if "refresh=1" in self.path:
                _STATUS_CACHE["ts"] = 0
                _STATUS_CACHE["data"] = None
            self.send_json(download_status())
            return
        if path == "/api/crawl-status":
            self.send_json(crawl_status())
            return
        if path == "/api/scan-missing":
            self.send_json(scan_missing_snapshot())
            return
        if path == "/api/admin-purge-links":
            self.send_json({"ok": True, **purge_job_status()})
            return
        if path == "/api/crawler":
            self.send_json(crawler_snapshot())
            return
        if path == "/api/site-samples":
            self.send_json(site_samples_payload())
            return
        if path == "/api/crawler/prompt":
            if crawler_prompt is None:
                self.send_json({"ok": False, "error": "prompt unavailable"}, 500)
                return
            self.send_json({"ok": True, "prompt": crawler_prompt.load_prompt()})
            return
        if path == "/api/video-optimizer":
            status = video_optimizer.tool_status(ROOT)
            self.send_json({"ok": True, **status})
            return
        if path == "/api/video-upscale":
            qs = parse_qs(urlparse(self.path).query)
            kind = (qs.get("kind") or [""])[0].strip()
            item_id = (qs.get("id") or [""])[0].strip()
            episode = (qs.get("ep") or [""])[0].strip()
            width = (qs.get("width") or ["0"])[0]
            height = (qs.get("height") or ["0"])[0]
            if kind not in ("movies", "shorts") or not item_id or not SAFE_ID_RE.match(item_id):
                self.send_json({"ok": False, "error": "kind and id are required"}, 400)
                return
            self.send_json({"ok": True, **_video_upscale_view(kind, item_id, episode, width, height)})
            return
        if path == "/api/video-upscale/file":
            qs = parse_qs(urlparse(self.path).query)
            kind = (qs.get("kind") or [""])[0].strip()
            item_id = (qs.get("id") or [""])[0].strip()
            epk = (qs.get("epk") or ["main"])[0].strip()
            tier = (qs.get("tier") or [""])[0].strip()
            if kind not in ("movies", "shorts") or not item_id or not SAFE_ID_RE.match(item_id):
                self.send_json({"ok": False, "error": "kind and id are required"}, 400)
                return
            entry = video_upscale.get_cached_by_tier(ROOT, item_id, epk, tier)
            if not entry:
                self.send_json({"ok": False, "error": "upscale cache not found"}, 404)
                return
            self._send_local_file(Path(entry["path"]))
            return
        if path == "/api/video-optimize":
            qs = parse_qs(urlparse(self.path).query)
            job_id = (qs.get("job") or [""])[0].strip()
            if job_id:
                job = get_video_job(job_id)
                if not job:
                    self.send_json({"ok": False, "error": "job not found"}, 404)
                    return
                self.send_json({"ok": True, "job": job})
                return
            self.send_json({"ok": True, "jobs": list_video_jobs()})
            return
        if path == "/api/media-rights":
            qs = parse_qs(urlparse(self.path).query)
            kind = (qs.get("kind") or [""])[0].strip()
            item_id = (qs.get("id") or [""])[0].strip()
            if kind not in ("movies", "shorts") or not item_id or not SAFE_ID_RE.match(item_id):
                self.send_json({"ok": False, "error": "kind and id are required"}, 400)
                return
            item = media_detail(kind, item_id)
            if not item:
                self.send_json({"ok": False, "error": "item not found"}, 404)
                return
            cfg = _video_config()
            view = video_optimizer.normalize_rights(_media_rights_for(kind, item_id), commercial=bool(cfg.get("commercialUse", True)))
            personal_local = bool(cfg.get("personalUseLocal", True) and _media_has_local_file(item, kind, item_id))
            personal_exempt = personal_local and view.get("status") == "unknown"
            gates = _media_rights_gates(view, cfg, personal_local=personal_local)
            self.send_json({
                "ok": True, "kind": kind, "id": item_id, "rights": view,
                "rightsGate": gates, "personalLocalUse": personal_exempt,
                "rightsLabel": (
                    "本地个人使用（免确认）" if personal_exempt
                    else ("未登记（可选）" if view.get("status") == "unknown" else (view.get("statusLabel") or "未登记（可选）"))
                ),
            })
            return
        if path == "/api/local-library":
            if not local_library:
                self.send_json({"ok": False, "error": "local library unavailable"}, 500)
                return
            lib_payload = local_library.payload()
            if self._redact_paths():
                lib_payload = self._redact_library_payload(lib_payload)
            self.send_json(lib_payload)
            return
        if path == "/api/play-history":
            qs = parse_qs(urlparse(self.path).query)
            kind = (qs.get("kind") or ["movies"])[0]
            item_id = (qs.get("id") or [""])[0]
            if item_id:
                self.send_json({"ok": True, "item": read_play_history(kind, item_id)})
            else:
                self.send_json({"ok": True, "items": list_play_history(kind)})
            return
        if path == "/api/video-subtitles":
            qs = parse_qs(urlparse(self.path).query)
            kind = (qs.get("kind") or [""])[0].strip()
            item_id = (qs.get("id") or [""])[0].strip()
            episode_id = (qs.get("ep") or [""])[0].strip()
            if kind not in ("movies", "shorts") or not item_id or not SAFE_ID_RE.match(item_id):
                self.send_json({"ok": False, "error": "kind and id are required"}, 400)
                return
            result = list_video_subtitles(kind, item_id, episode_id)
            if not result.get("ok"):
                self.send_json(result, 404)
                return
            self.send_json(result)
            return
        if path == "/api/video-subtitle":
            qs = parse_qs(urlparse(self.path).query)
            kind = (qs.get("kind") or [""])[0].strip()
            item_id = (qs.get("id") or [""])[0].strip()
            episode_id = (qs.get("ep") or [""])[0].strip()
            track_id = (qs.get("track") or [""])[0].strip()
            if kind not in ("movies", "shorts") or not item_id or not SAFE_ID_RE.match(item_id) or not track_id:
                self.send_json({"ok": False, "error": "kind, id and track are required"}, 400)
                return
            try:
                data = _subtitle_track_bytes(kind, item_id, episode_id, track_id)
            except Exception as exc:
                _log_server_error(exc, tag="video-subtitle")
                self.send_json({"ok": False, "error": "subtitle unavailable"}, 500)
                return
            if data is None:
                self.send_json({"ok": False, "error": "subtitle not found"}, 404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/vtt; charset=utf-8")
            self.send_header("Cache-Control", "private, max-age=300")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if path == "/api/local-file":
            if not local_library:
                self.send_json({"ok": False, "error": "local library unavailable"}, 500)
                return
            qs = parse_qs(urlparse(self.path).query)
            kind = (qs.get("kind") or [""])[0]
            item_id = (qs.get("id") or [""])[0]
            episode_id = (qs.get("ep") or [""])[0]
            download = (qs.get("download") or [""])[0] in ("1", "true", "yes")
            record = local_library.local_file_record(kind, item_id) if local_library else None
            file_path = local_library.resolve_local_file(record) if record else None
            if not file_path:
                file_path = resolve_media_local_file(kind, item_id, episode_id)
            if not file_path:
                self.send_json({"ok": False, "error": "local file not found"}, 404)
                return
            if download:
                cfg = _video_config()
                gate = video_optimizer.rights_gate(
                    _media_rights_for(kind, item_id), "download",
                    commercial=bool(cfg.get("commercialUse", True)),
                    personal_local=bool(cfg.get("personalUseLocal", True)),
                )
                safe_name = re.sub(r'[\\/:*?"<>|\r\n]+', "_", file_path.name)[:160] or "video.bin"
                _video_audit("video_downloaded", kind=kind, id=item_id, episode=episode_id,
                             gateCode=gate.get("code"), personalLocalUse=bool(gate.get("personalLocalUse")))
                self._send_local_file(file_path, download_name=safe_name)
                return
            self._send_local_file(file_path)
            return
        if path == "/api/video-proxy":
            qs = parse_qs(urlparse(self.path).query)
            target = (qs.get("url") or [""])[0].strip()
            referer = (qs.get("referer") or [""])[0].strip()
            if not _movie_proxy_url_allowed(target):
                self.send_json({"ok": False, "error": "movie host not allowed"}, 403)
                return
            try:
                result = open_movie_proxy(target, referer, self.headers.get("Range") or "")
            except Exception as exc:
                self.send_json({"ok": False, "error": type(exc).__name__}, 502)
                return
            self._cacheable_media = bool(result.get("manifest") or result.get("response"))
            status = getattr(result.get("response"), "status", 200) or 200
            self.send_response(status)
            self.send_header("Content-Type", result.get("ctype") or "application/octet-stream")
            # 第十二轮 C-07：同源页面播放不需要通配 CORS，移除 Access-Control-Allow-Origin: *
            if result.get("manifest"):
                data = result["data"]
                etag = hashlib.sha1(data).hexdigest()
                self.send_header("Cache-Control", "public, max-age=300")
                self.send_header("ETag", f'"{etag}"')
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            if result.get("html"):
                data = result["data"]
                self.send_header("Cache-Control", "no-store")
                # P1：代理 HTML 以最小 sandbox 送达；与 iframe sandbox="allow-scripts" 同级。
                self.send_header("Content-Security-Policy", "sandbox allow-scripts")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            resp = result["response"]
            for header_name in _PROXY_MEDIA_HEADERS:
                if header_name.lower() in _PROXY_HEADER_FORBIDDEN:
                    continue
                header_value = resp.headers.get(header_name)
                if header_value:
                    self.send_header(header_name, header_value)
            self.send_header("Cache-Control", "public, max-age=3600")
            self.end_headers()
            while True:
                chunk = resp.read(TRANSFER_CHUNK)
                if not chunk:
                    break
                self.wfile.write(chunk)
            return
        if path == "/api/chapter-image":
            qs = parse_qs(urlparse(self.path).query)
            url = (qs.get("url") or [""])[0].strip()
            if not _chapter_image_allowed(url):
                self.send_json({"ok": False, "error": "image host not allowed"}, 403)
                return
            try:
                p = fetch_chapter_image(url)
            except Exception as exc:
                self.send_json({"ok": False, "error": type(exc).__name__}, 502)
                return
            ext = p.suffix.lower().lstrip(".")
            ctype = _MIME_TYPES.get(ext, "application/octet-stream")
            data = p.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if path == "/api/cover-remote":
            qs = parse_qs(urlparse(self.path).query)
            target = (qs.get("u", [""])[0] or "").strip()
            referer = (qs.get("r", [""])[0] or "").strip()
            if not target:
                self.send_json({"ok": False, "error": "missing cover url"}, 400)
                return
            try:
                cover = open_cover_proxy(target, referer)
            except Exception as exc:
                _log_server_error(exc, "cover-remote", concise=True)
                self.send_json({"ok": False, "error": "cover unavailable"}, 404)
                return
            self.send_response(200)
            self.send_header("Content-Type", cover["ctype"])
            self.send_header("Content-Length", str(len(cover["data"])))
            self.send_header("Cache-Control", "private, max-age=1800")
            self.end_headers()
            self.wfile.write(cover["data"])
            return
        if path.startswith("/api/cover/"):
            item_id = path[len("/api/cover/"):].strip()
            p = find_cover(item_id)
            if not p:
                self.send_json({"ok": False, "error": "cover not found"}, 404)
                return
            ext = p.suffix.lower().lstrip(".")
            ctype = _MIME_TYPES.get(ext, "application/octet-stream")
            data = p.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if path in ("/m", "/mobile", "/phone"):
            self.send_response(302)
            self.send_header("Location", "/site/m.html")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        if path in ("", "/", "/index.html", "/site", "/site/"):
            ua = self.headers.get("User-Agent", "") or ""
            mobile = re.search(r"Android|iPhone|iPad|iPod|Mobile|HarmonyOS|MicroMessenger", ua, re.I)
            self.send_response(302)
            self.send_header("Location", "/site/m.html" if mobile else "/site/index.html")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        if self._static_escape(path, self.path):
            self.send_json({"ok": False, "error": "forbidden: protected path"}, 403)
            return
        super().do_GET()

    def do_POST(self):
        path = urlparse(self.path).path
        # 第十二轮 A-08：hub 四路由在 admin 写守卫之前分流，统一补 Host + Origin（回环）校验；
        # 入站鉴权按用户拍板仍不做，但跨站页面 / 对外绑定下的请求会被 Origin 校验挡住。
        if path in ("/api/hub/chat", "/api/hub/route", "/api/hub/image", "/api/hub/speech"):
            if not self._host_allowed():
                self.send_json({"ok": False, "error": "host forbidden"}, 403)
                return
            if not self._origin_allowed():
                self.send_json({"ok": False, "error": "origin forbidden"}, 403)
                return
        if path == "/api/hub/chat":
            self.handle_hub_chat()
            return
        if path == "/api/hub/route":
            self.handle_hub_route_save()
            return
        if path == "/api/hub/image":
            self.handle_hub_image()
            return
        if path == "/api/hub/speech":
            self.handle_hub_speech()
            return
        if not self._host_allowed():
            self.send_json({"ok": False, "error": "host forbidden"}, 403)
            return
        if not self._origin_allowed():
            self.send_json({"ok": False, "error": "origin forbidden"}, 403)
            return
        if not self._admin_write_guard():
            return
        try:
            if path == "/api/scan-missing":
                try:
                    obj = self.read_body()
                except Exception:
                    obj = {}
                if not isinstance(obj, dict):
                    obj = {}
                groups = obj.get("groups")
                if groups is None:
                    groups = obj.get("scope")
                site = obj.get("site") or obj.get("url") or ""
                self.send_json(scan_missing_start(groups, site))
                return
            if path == "/api/read-books":
                obj = self.read_body()
                rec = save_read_book(obj)
                self.send_json({"ok": True, "item": rec})
                return
            if path == "/api/play-history":
                obj = self.read_body()
                rec = upsert_play_history(obj)
                self.send_json({"ok": True, "item": rec})
                return
            if path == "/api/taxonomy":
                self.send_json({"ok": True, "taxonomy": save_taxonomy(self.read_body())})
                return
            if path == "/api/taxonomy/generate":
                self.send_json({"ok": True, "taxonomy": generate_auto_taxonomy()})
                return
            if path == "/api/media-import":
                form = self.read_form()
                fields = form.get("fields") if isinstance(form.get("fields"), dict) else {}
                kind = str(fields.get("kind") or "").strip()
                files = form.get("files") or []
                if files:
                    rows = parse_import_rows(files[0]["content"], self.headers.get("Content-Type") or "", files[0].get("filename") or "")
                elif isinstance(fields.get("rows"), list):
                    rows = fields["rows"]
                else:
                    rows = []
                self.send_json(import_media_rows(kind, rows))
                return
            if path == "/api/bulk-import":
                ctype = (self.headers.get("Content-Type") or "").lower()
                if "multipart/form-data" in ctype:
                    form = self.read_form()
                    files = form.get("files") or []
                    if not files:
                        raise ValueError("请选择完整备份包或 JSON 备份文件")
                    result = bulk_import_archive(files[0]["content"], files[0].get("filename") or "")
                else:
                    result = bulk_import_payload(self.read_body())
                self.send_json(result)
                return
            if path == "/api/crawler":
                obj = self.read_body()
                self.send_json(crawler_action(obj))
                return
            if path == "/api/site-samples/learn":
                obj = self.read_body()
                self.send_json(site_samples_learn(obj))
                return
            if path == "/api/site-samples/delete":
                obj = self.read_body()
                self.send_json(site_samples_delete(obj))
                return
            if path == "/api/crawler/prompt":
                obj = self.read_body()
                if crawler_prompt is None:
                    raise ValueError("prompt unavailable")
                crawler_prompt.save_prompt(obj.get("prompt") if isinstance(obj, dict) else "")
                self.send_json({"ok": True})
                return
            if path == "/api/local-library/pick-folder":
                if not local_library:
                    raise ValueError("local library unavailable")
                self.send_json(local_library.pick_folder_dialog())
                return
            if path == "/api/local-library/scan":
                if not local_library:
                    raise ValueError("local library unavailable")
                obj = self.read_body() if self.headers.get("Content-Length") else {}
                if not isinstance(obj, dict):
                    obj = {}
                folders = obj.get("folders")
                if folders is not None and not isinstance(folders, list):
                    folders = [folders]
                self.send_json(local_library.scan(obj.get("kind") or None, folders))
                return
            if path == "/api/card-import":
                if not local_library:
                    raise ValueError("local library unavailable")
                ctype = (self.headers.get("Content-Type") or "").lower()
                if "multipart/form-data" in ctype:
                    form = self.read_form()
                    files = form.get("files") or []
                else:
                    # 254：手机端经 P2P 网关导入（JSON）：{"files":[{"name":"卡.png","contentBase64":"..."}]}
                    # 与 multipart 走同一条 local_library.import_card_bytes 管线，不新增存储结构。
                    obj = self.read_body()
                    rows = obj.get("files") if isinstance(obj, dict) and isinstance(obj.get("files"), list) else []
                    files = []
                    for row in rows:
                        if not isinstance(row, dict):
                            continue
                        b64 = str(row.get("contentBase64") or "").strip()
                        name = str(row.get("name") or "").strip()[:200]
                        if not b64:
                            continue
                        if len(b64) > (MAX_CARD_IMPORT_BYTES * 4 // 3) + 64:
                            raise ValueError("图片超过大小上限（%d MiB）" % (MAX_CARD_IMPORT_BYTES // _MIB))
                        try:
                            content = base64.b64decode(b64, validate=True)
                        except Exception:
                            raise ValueError("角色卡文件内容不是有效的 base64（%s）" % (name or "未命名"))
                        # 254：JSON 直传分支对空对象/非法 JSON 先给可读原因，避免落一条“未命名角色卡”脏记录。
                        if content.lstrip()[:1] in (b"{", b"["):
                            try:
                                _probe = json.loads(content.decode("utf-8-sig"))
                            except Exception as exc:
                                raise ValueError("JSON 文件解析失败：%s（%s）" % (exc, name or "未命名"))
                            if isinstance(_probe, list):
                                _probe = next((x for x in _probe if isinstance(x, dict)), None)
                            if not isinstance(_probe, dict) or not _probe:
                                raise ValueError("JSON 中没有可导入的角色卡内容（空对象）：%s" % (name or "未命名"))
                        files.append({"filename": name, "content": content})
                if not files:
                    raise ValueError("请选择角色卡图片或 JSON 文件")
                before_ids = local_library.card_ids_snapshot()
                records = []
                results = []
                for f in files:
                    content = f.get("content") or b""
                    name = f.get("filename") or ""
                    if len(content) > MAX_CARD_IMPORT_BYTES:
                        raise ValueError("图片超过大小上限（%d MiB）" % (MAX_CARD_IMPORT_BYTES // _MIB))
                    rec = local_library.import_card_bytes(content, name)
                    records.append(rec)
                    cid = str(rec.get("id") or "")
                    results.append({
                        "ok": True,
                        "id": cid,
                        "name": rec.get("name") or "",
                        "duplicate": (cid in before_ids) if cid else False,
                        "sourceFormat": rec.get("sourceFormat") or "",
                        "hasStarter": bool(rec.get("hasStarter")),
                        "warning": rec.get("warning") or "",
                        "cover": bool(rec.get("cover")),
                    })
                    if cid:
                        before_ids.add(cid)
                self.send_json({"ok": True, "item": records[0], "items": records, "results": results})
                return
            if path == "/api/local-library/folders":
                if not local_library:
                    raise ValueError("local library unavailable")
                obj = self.read_body()
                folder = str(obj.get("folder") or obj.get("path") or "").strip()
                if not folder:
                    raise ValueError("folder is required")
                self.send_json({"ok": True, **local_library.add_folder(folder)})
                return
            if path == "/api/admin-purge-links":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                if str(obj.get("action") or "start") == "stop":
                    self.send_json(purge_stop())
                    return
                self.send_json(purge_start(
                    kind=str(obj.get("kind") or "both"),
                    apply=bool(obj.get("apply", False)),
                    timeout=float(obj.get("timeout") or 6),
                    concurrency=int(obj.get("concurrency") or 32),
                    max_probe=int(obj.get("maxProbe") or 4),
                    limit=int(obj.get("limit") or 0),
                    max_dead_ratio=float(obj.get("maxDeadRatio") or 0.5),
                    delete_files=bool(obj.get("deleteFiles", True)),
                ))
                return
            if path == "/api/admin-batch":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                result = admin_batch(str(obj.get("kind") or ""), obj.get("ids") or [],
                                     str(obj.get("action") or ""), obj)
                self.send_json({"ok": True, **result})
                return
            if path == "/api/admin-cleanup":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                kind = str(obj.get("kind") or "")
                delete_files = bool(obj.get("deleteFiles", True))
                result = cleanup_invalid_media(kind, delete_files)
                self.send_json({"ok": True, **result})
                return
            if path == "/api/admin-archive":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                kind = str(obj.get("kind") or "")
                result = archive_media_batch(kind, obj.get("ids") or [])
                self.send_json({"ok": True, **result})
                return
            if path == "/api/media-rights":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                kind = str(obj.get("kind") or "")
                ids = obj.get("ids")
                if ids is None and obj.get("id"):
                    ids = [obj.get("id")]
                rights = obj.get("rights")
                saved = _save_media_rights(kind, ids or [], rights)
                self.send_json({"ok": True, **saved})
                return
            if path == "/api/video-upscale":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                kind = str(obj.get("kind") or "")
                item_id = str(obj.get("id") or obj.get("itemId") or "").strip()
                if kind not in ("movies", "shorts") or not item_id or not SAFE_ID_RE.match(item_id):
                    raise ValueError("kind and id are required")
                episode = str(obj.get("episode") or obj.get("ep") or "").strip()
                try:
                    width = int(float(obj.get("width") or 0))
                    height = int(float(obj.get("height") or 0))
                except (TypeError, ValueError):
                    raise ValueError("width/height must be numbers")
                result = _start_video_upscale(kind, item_id, episode, width, height)
                self.send_json({"ok": True, **result}, 202 if result.get("job") and not result.get("cacheHit") else 200)
                return
            if path == "/api/video-optimize":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                kind = str(obj.get("kind") or "")
                if kind not in ("movies", "shorts"):
                    raise ValueError("kind must be movies/shorts")
                ids = obj.get("ids")
                if ids is None and obj.get("id"):
                    ids = [obj.get("id")]
                if not isinstance(ids, list) or not ids:
                    raise ValueError("ids must be a non-empty list")
                mode = str(obj.get("mode") or "lossless").strip().lower()
                if mode not in ("lossless", "max-lossless"):
                    raise ValueError("mode must be lossless or max-lossless")
                job = enqueue_video_job(kind, ids, action="optimize", origin="admin", mode=mode)
                self.send_json({"ok": True, "job": job}, 202)
                return
            if path == "/api/video-optimize/cancel":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                job_id = str(obj.get("jobId") or obj.get("id") or "").strip()
                if not job_id:
                    raise ValueError("jobId is required")
                job = cancel_video_job(job_id)
                if not job:
                    self.send_json({"ok": False, "error": "job not found"}, 404)
                    return
                self.send_json({"ok": True, "job": job})
                return
            if path == "/api/overrides":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                for key in _ADMIN_KINDS:
                    if key in obj and not isinstance(obj[key], dict):
                        raise ValueError(key + " must be object")
                obj["version"] = int(obj.get("version") or 1)
                obj["updatedAt"] = int(time.time())
                # B-04：覆写持久化并入写锁。
                with WRITE_LOCK:
                    write_overrides(obj)
                self.send_json({"ok": True, "updatedAt": obj["updatedAt"]})
                return
            if path == "/api/custom-apps":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                app = save_custom(obj)
                self.send_json({"ok": True, "app": app})
                return
            if path == "/api/creator/card":
                obj = self.read_body()
                if not isinstance(obj, dict):
                    raise ValueError("body must be object")
                if not local_library:
                    raise ValueError("local library unavailable")
                record = local_library.create_card_from_payload(obj)
                self.send_json({"ok": True, "item": record})
                return
            if path == "/api/worldbooks":
                self.handle_worldbooks_save()
                return
            if path == "/api/agent/chat":
                self.handle_agent_chat()
                return
            if path == "/api/agent/draft":
                self.handle_agent_draft()
                return
            if path == "/api/chat-sessions":
                rec = save_chat_session(self.read_body())
                self.send_json({"ok": True, "item": rec})
                return
            self.send_json({"ok": False, "error": "not found"}, 404)
        except Exception as e:
            # R6-C-N05：未预期异常对外只回类型名；面向用户的 ValueError 校验文案保留。
            # 异常细节（可能含本地路径/上游目标）落本地 logs/，不回吐前端。
            if isinstance(e, ValueError):
                msg = str(e) or type(e).__name__
            else:
                _log_server_error(e, tag="post")
                msg = type(e).__name__
            self.send_json({"ok": False, "error": msg}, 400)

    def do_DELETE(self):
        path = urlparse(self.path).path
        if not self._host_allowed():
            self.send_json({"ok": False, "error": "host forbidden"}, 403)
            return
        if not self._origin_allowed():
            self.send_json({"ok": False, "error": "origin forbidden"}, 403)
            return
        if not self._admin_write_guard():
            return
        if path == "/api/read-books":
            try:
                qs = parse_qs(urlparse(self.path).query)
                book_id = (qs.get("id") or [""])[0]
                delete_read_book(book_id)
                self.send_json({"ok": True})
            except Exception as e:
                self.send_json({"ok": False, "error": type(e).__name__}, 400)
            return
        if path.startswith("/api/read-books/"):
            try:
                delete_read_book(path[len("/api/read-books/"):])
                self.send_json({"ok": True})
            except Exception as e:
                self.send_json({"ok": False, "error": type(e).__name__}, 400)
            return
        if path == "/api/local-library/folders":
            if not local_library:
                self.send_json({"ok": False, "error": "local library unavailable"}, 500)
                return
            try:
                qs = parse_qs(urlparse(self.path).query)
                folder = (qs.get("folder") or [""])[0]
                self.send_json({"ok": True, **local_library.remove_folder(folder)})
            except Exception as e:
                self.send_json({"ok": False, "error": type(e).__name__}, 400)
            return
        if path.startswith("/api/chat-sessions/"):
            try:
                delete_chat_session(path[len("/api/chat-sessions/"):])
                self.send_json({"ok": True})
            except Exception as e:
                self.send_json({"ok": False, "error": type(e).__name__}, 400)
            return
        if path.startswith("/api/worldbooks/"):
            try:
                self.handle_worldbooks_delete()
            except ValueError as e:
                self.send_json({"ok": False, "error": str(e) or "worldbook delete failed"}, 400)
            except Exception as e:
                _log_server_error(e, tag="worldbooks-delete")
                self.send_json({"ok": False, "error": type(e).__name__}, 400)
            return
        if path != "/api/custom-apps":
            self.send_json({"ok": False, "error": "not found"}, 404)
            return
        try:
            qs = parse_qs(urlparse(self.path).query)
            app_id = (qs.get("id") or [""])[0]
            if not app_id:
                raise ValueError("id is required")
            delete_custom(app_id)
            self.send_json({"ok": True})
        except Exception as e:
            self.send_json({"ok": False, "error": type(e).__name__}, 400)



class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True
    # R2-B-22：限制并发处理线程数，避免长代理请求累积句柄与内存。
    _REQUEST_SEM = threading.BoundedSemaphore(32)

    def process_request(self, request, client_address):
        self._REQUEST_SEM.acquire()
        try:
            super().process_request(request, client_address)
        except Exception:
            self._REQUEST_SEM.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._REQUEST_SEM.release()



# ---------------- 专属号 v1：复用宿主设备号（书库不自生成、不 enroll、不保存组件凭据） ----------------
# 设备号单点取数：默认读装载器目录下 运行数据\device_id.json 的 deviceId 字段；
# 路径可用环境变量 DIYAI_DEVICE_ID_FILE 覆盖（测试用）。
# 约定格式：24 字符 base32，字符集 A-Z2-7；缺失/损坏/非法一律返回空串并记 WARN，
# 绝不抛异常打断书库启动，也不回退临时生成一个。

_HOST_DEVICE_ID_FILE_ENV = "DIYAI_DEVICE_ID_FILE"
_HOST_DEVICE_ID_RE = re.compile(r"^[A-Z2-7]{24}$")


def _default_device_id_file() -> str:
    # 与装载器共用同一个运行数据目录（模型装载器\运行数据\device_id.json），不写系统用户目录。
    loader_root = Path(__file__).resolve().parents[2]
    return str(loader_root / "运行数据" / "device_id.json")


def host_device_id() -> str:
    """返回宿主专属号（24 位 base32）；任何异常或非法格式都返回空串。"""
    try:
        path = os.environ.get(_HOST_DEVICE_ID_FILE_ENV) or _default_device_id_file()
        with open(path, "r", encoding="utf-8-sig") as f:
            obj = json.load(f)
        if not isinstance(obj, dict):
            raise ValueError("device id payload is not an object")
        raw = str(obj.get("deviceId") or "")
        # 规范化：去空白与连字符、转大写；长度必须 24。
        norm = re.sub(r"[\s-]", "", raw).upper()
        if not _HOST_DEVICE_ID_RE.match(norm):
            raise ValueError("deviceId format invalid: %r" % raw)
        return norm
    except Exception as exc:  # noqa: BLE001 - 启动路径上必须容错，不向上抛
        print("[warn] host_device_id: 读取宿主设备号失败，按空串处理：%s: %s"
              % (type(exc).__name__, str(exc)[:200]), file=sys.stderr)
        return ""


if __name__ == "__main__":
    os.chdir(ROOT)
    if local_library:
        try:
            local_library.scan()
            print("本地书库已重新扫描。")
        except Exception as _local_scan_error:
            print("本地书库扫描失败：", _local_scan_error)
    PORT, _port_src = resolve_port()

    # B3-212：默认 127.0.0.1；改绑定只能靠显式环境变量，且对外监听必须给 IP 白名单。
    _host_env = (os.environ.get("DIYAI_LIB_HOST") or "").strip()
    if _host_env:
        HOST = _host_env
    if not admin_host_is_loopback(HOST) and not _ADMIN_ALLOW:
        print("拒绝启动：DIYAI_LIB_HOST=%s 是对外监听，但未配置 DIYAI_LIB_ADMIN_ALLOW（逗号分隔 IP 白名单）。" % HOST)
        raise SystemExit(4)

    # B-081：单实例预检——端口已被另一进程占用时直接退出，避免装载器重启后旧 python 仍占着端口。
    _probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    _probe.settimeout(0.3)
    try:
        _probe.connect((HOST, PORT))
        _busy = True
    except OSError:
        _busy = False
    finally:
        _probe.close()
    if _busy:
        print(f"端口 {PORT} 已被占用（来源：{_port_src}），疑似旧实例未退出；请先关闭旧进程再启动。")
        raise SystemExit(3)

    try:
        httpd = Server((HOST, PORT), Handler)
    except OSError as e:
        print(f"端口 {PORT} 起不来（来源：{_port_src}）：{type(e).__name__}")
        print(f"改端口：命令行 python serve.py --port 9000，或设环境变量 {PORT_ENV}，或改 {PORT_INI} 的 端口=xxxx")
        raise SystemExit(2)

    def _graceful(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGINT, _graceful)
    if hasattr(signal, "SIGTERM"):
        signal.signal(signal.SIGTERM, _graceful)

    print(f"离线库已启动：http://{HOST}:{PORT}/site/index.html  （端口来源：{_port_src}）")
    print(f"书库根目录：{ROOT}  （根目录来源：{_ROOT_SRC}）")
    print(f"后台管理：http://{HOST}:{PORT}/site/admin.html")
    print("按 Ctrl+C 停止。")
    # P0-PREHEAT：后台单飞预热索引/统计缓存；start_preheat 不阻塞主线程/HTTP accept，
    # BLOCK_MS/MIN_MS 仅为前端启动页等待与展示策略。
    start_preheat()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\n收到终止信号，正在释放端口……")
    finally:
        # 20261217：先取消并收尾后台预热、释放索引/统计缓存，再关闭监听 socket。
        _release_preheat()
        httpd.server_close()
        print("已停止，端口已释放。")



