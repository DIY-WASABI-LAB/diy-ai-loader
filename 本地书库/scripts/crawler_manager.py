#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""下载进度页使用的爬虫控制器。

只负责启动/停止本机 scripts\\crawl.py，不改抓取逻辑本身。
状态放在 data\\crawler-state.json，配置放在 data\\crawler-config.json。
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import threading
import time
from pathlib import Path
from urllib.parse import urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402
import netguard  # noqa: E402  SSRF 私网/回环/链路本地公共判定

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
LOGS = ROOT / "logs"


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
CONFIG = DATA / "crawler-config.json"
STATE = DATA / "crawler-state.json"
DOMAIN = DATA / "active-domain.json"
CRAWL = ROOT / "scripts" / "crawl.py"
# R6-C-N09：日志尾部对外掩码用的 URL / 本地路径模式。
_URL_RE = re.compile(r"https?://[^\s\]\"'<>()]+", re.I)
_WIN_PATH_RE = re.compile(r"[A-Za-z]:\\[^\s\]\"'<>()]+")
_POSIX_PATH_RE = re.compile(r"(?<![A-Za-z0-9])/(?:[\w.-]+/)+[\w.-]+")
# R7-C-N04：补 UNC 路径、裸 IPv4/IPv6 字面量、行内密钥/Bearer 片段掩码。
_UNC_RE = re.compile(r'\\\\[^\s\\"\'<>()]+(?:\\[^\s\\"\'<>()]+)*')
_IPV6_RE = re.compile(r"\b(?:[0-9A-Fa-f]{1,4}:){2,7}[0-9A-Fa-f]{1,4}\b")
_IPV4_RE = re.compile(r"\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|\d?\d)\b")
_SECRET_RE = re.compile(
    r'(Bearer\s+[^\s,;"\'<>()]+|(?:key|token|secret|password|passwd|api[_-]?key)\s*=\s*[^\s,;"\'<>()]+)',
    re.I)
# B-04：爬虫配置读-改-提交并入写锁，避免面板多次保存并发覆盖。
CONFIG_LOCK = threading.RLock()

DEFAULT_STAGES = [
    "apps-index",
    "sections",
    "authors",
    "apps-details",
    "apps-covers",
    "books-details",
    "books-covers",
    "books-chapters",
    "build-index",
]
# 站点选择器里展示的完整顺序。DEFAULT_STAGES 保持旧默认值，避免升级后
# 自动给所有站点多跑 books-index / ranking-plan。
STAGE_ORDER = [
    "apps-index",
    "sections",
    "authors",
    "apps-details",
    "apps-covers",
    "books-index",
    "books-details",
    "books-covers",
    "books-chapters",
    "movies-index",
    "movies-details",
    "movies-covers",
    "shorts-index",
    "shorts-details",
    "shorts-covers",
    "cards-index",
    "cards-details",
    "cards-covers",
    "ranking-plan",
    "build-index",
]
ALL_STAGES = set(STAGE_ORDER)
STAGE_GROUPS = {
    "cards": ["apps-index", "sections", "authors", "apps-details", "apps-covers",
              "cards-index", "cards-details", "cards-covers"],
    "books": ["books-index", "books-details", "books-covers", "books-chapters"],
    "movies": ["movies-index", "movies-details", "movies-covers"],
    "shorts": ["shorts-index", "shorts-details", "shorts-covers"],
}
GROUP_LABELS = {"cards": "角色卡", "books": "小说", "movies": "影视", "shorts": "短视频"}
STAGE_LABELS = {
    "apps-index": "探索页全部入口",
    "sections": "分区",
    "authors": "作者榜",
    "apps-details": "角色卡详情",
    "apps-covers": "角色卡封面",
    "books-index": "小说全部入口",
    "books-details": "小说详情",
    "books-covers": "小说封面",
    "books-chapters": "小说章节",
    "movies-index": "影视全部入口",
    "movies-details": "影视详情",
    "movies-covers": "影视封面",
    "shorts-index": "短视频全部入口",
    "shorts-details": "短视频详情",
    "shorts-covers": "短视频封面",
    "cards-index": "站外角色卡入口",
    "cards-details": "站外角色卡详情",
    "cards-covers": "站外角色卡封面",
    "build-index": "重建索引",
    "ranking-plan": "榜单计划",
}
MAX_WORKERS = 96


def _clean_stages(value, fallback=None, allow_empty=False):
    """把任意配置值规范成去重后的任务列表。

    allow_empty=True 用于“这个网址什么都不抓”的明确选择；如果列表里
    全是无效任务名，则退回 fallback，避免手误把站点配置弄空。
    """
    out = []
    if isinstance(value, list):
        for item in value:
            key = str(item or "")
            if key in ALL_STAGES and key not in out:
                out.append(key)
        if out:
            return out
        if allow_empty and not value:
            return []
    return list(fallback or [])


def _read_json(path: Path, default):
    try:
        obj = json.loads(path.read_text(encoding="utf-8"))
        return obj
    except Exception:
        return default


def _write_json(path: Path, obj):
    """Windows 下进度文件可能被杀软短暂占用，替换失败时重试，不让爬虫直接崩。"""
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
            break
    # 替换持续失败时直接覆盖原文件，至少保住状态，不让整个任务因写进度退出。
    try:
        path.write_text(payload, encoding="utf-8")
        return
    except Exception:
        if last:
            raise last


def clean_entry_url(value: str) -> str:
    """站点入口地址：允许路径，用于 A 站分类页、MacCMS 子目录等。

    影视站的入口不一定在域名根目录，例如 AcFun 的 /v/list106/index.htm。
    保留路径但去掉 query / fragment 和末尾斜杠；根地址继续和旧配置兼容。
    """
    raw = str(value or "").strip()
    if not raw:
        return ""
    if not re.match(r"^https?://", raw, re.I):
        return ""
    try:
        p = urlparse(raw)
    except Exception:
        return ""
    if not p.netloc:
        return ""
    # SSRF：爬虫入口拦截回环/链路本地/私网/保留地址（私网段可经 DIYAI_LIB_PRIVATE_ALLOW 放行）。
    blocked, _reason = netguard.url_blocked(raw)
    if blocked:
        return ""
    path = p.path or ""
    if path == "/":
        path = ""
    path = path.rstrip("/")
    return (p.scheme.lower() + "://" + p.netloc.lower() + path).rstrip("/")


def clean_url(value: str) -> str:
    """只接受站点根地址，避免把 /zh 之类路径拼进 API 地址。"""
    raw = str(value or "").strip()
    if not raw:
        return ""
    if not re.match(r"^https?://", raw, re.I):
        return ""
    try:
        p = urlparse(raw)
    except Exception:
        return ""
    if not p.netloc or p.path not in ("", "/"):
        return ""
    # SSRF：爬虫入口拦截回环/链路本地/私网/保留地址（私网段可经 DIYAI_LIB_PRIVATE_ALLOW 放行）。
    blocked, _reason = netguard.url_blocked(raw)
    if blocked:
        return ""
    return (p.scheme.lower() + "://" + p.netloc.lower()).rstrip("/")


def default_config():
    # 正式分发版本不预置来源网址；首次启动为空，由用户在进度页自行添加。
    stages = list(DEFAULT_STAGES)
    return {
        "enabled": False,
        "workers": 48,
        "urls": [],
        "activeUrl": "",
        "stages": stages,
        "siteStages": {},
        "updatedAt": int(time.time()),
    }


def load_config():
    cfg = _read_json(CONFIG, {})
    base = default_config()
    if not isinstance(cfg, dict):
        cfg = {}
    urls = []
    raw_urls = cfg.get("urls")
    if isinstance(raw_urls, list):
        for item in raw_urls:
            if isinstance(item, dict):
                item = item.get("url")
            u = clean_entry_url(item)
            if u and u not in urls:
                urls.append(u)
    try:
        workers = int(cfg.get("workers") or base["workers"])
    except Exception:
        workers = base["workers"]
    workers = max(1, min(MAX_WORKERS, workers))
    active = clean_entry_url(cfg.get("activeUrl") or cfg.get("active_url") or "")
    if active not in urls:
        active = ""
    stages = cfg.get("stages")
    if not isinstance(stages, list):
        stages = base["stages"]
    stages = _clean_stages(stages, base["stages"])
    if not stages:
        stages = list(base["stages"])
    raw_site = cfg.get("siteStages")
    if not isinstance(raw_site, dict):
        raw_site = {}
    site_stages = {}
    for u in urls:
        if u in raw_site:
            site_stages[u] = _clean_stages(raw_site.get(u), stages, allow_empty=True)
        else:
            site_stages[u] = list(stages)
    enabled = cfg.get("enabled")
    if not isinstance(enabled, bool):
        enabled = base["enabled"]
    out = {
        "enabled": enabled,
        "workers": workers,
        "urls": urls,
        "activeUrl": active,
        "stages": stages,
        "siteStages": site_stages,
        "updatedAt": int(cfg.get("updatedAt") or 0),
    }
    return out


def save_config(cfg):
    cfg = cfg if isinstance(cfg, dict) else {}
    with CONFIG_LOCK:
        old = load_config()
        urls = []
        raw_urls = cfg.get("urls")
        if raw_urls is None:
            urls = list(old["urls"])
        else:
            for item in raw_urls:
                if isinstance(item, dict):
                    item = item.get("url")
                u = clean_entry_url(item)
                if u and u not in urls:
                    urls.append(u)
        if len(urls) > 60:
            raise ValueError("网址最多 60 个")
        try:
            workers = int(cfg.get("workers") or old["workers"])
        except Exception:
            raise ValueError("爬虫数量必须是数字")
        workers = max(1, min(MAX_WORKERS, workers))
        active = clean_entry_url(cfg.get("activeUrl") or "")
        if active not in urls:
            active = ""
        enabled = cfg.get("enabled")
        if not isinstance(enabled, bool):
            enabled = old.get("enabled", False)
        stages = cfg.get("stages")
        if not isinstance(stages, list):
            stages = old["stages"]
        stages = _clean_stages(stages, old["stages"])
        if not stages:
            stages = list(old["stages"])
        old_site = old.get("siteStages") if isinstance(old.get("siteStages"), dict) else {}
        raw_site = cfg.get("siteStages")
        if not isinstance(raw_site, dict):
            raw_site = {}
        site_stages = {}
        for u in urls:
            if u in raw_site and isinstance(raw_site.get(u), list):
                site_stages[u] = _clean_stages(raw_site.get(u), stages, allow_empty=True)
            elif u in old_site:
                site_stages[u] = _clean_stages(old_site.get(u), stages, allow_empty=True)
            else:
                site_stages[u] = list(stages)
        out = {
            "enabled": bool(enabled),
            "workers": workers,
            "urls": urls,
            "activeUrl": active,
            "stages": stages,
            "siteStages": site_stages,
            "updatedAt": int(time.time()),
        }
        _write_json(CONFIG, out)
    return out


def _normalize_plan_groups(groups, group=None):
    raw = []
    if isinstance(groups, str):
        raw.append(groups)
    elif isinstance(groups, (list, tuple, set)):
        raw.extend(groups)
    if isinstance(group, str) and group.strip():
        raw.append(group.strip())
    return [str(g) for g in raw if str(g) in STAGE_GROUPS]


def resolve_plan(cfg, urls=None, groups=None, group=None, stages=None):
    """把前端选择归一成站点任务计划。

    支持：单站、多站、按类别选择该类别下全部站点；不选择时沿用当前网址。
    """
    site_stages = cfg.get("siteStages") or {}
    if isinstance(urls, str):
        urls = [urls]
    plan_groups = _normalize_plan_groups(groups, group)
    wanted = set()
    for plan_group in plan_groups:
        wanted.update(STAGE_GROUPS[plan_group])
    selected_urls = []
    if isinstance(urls, list) and urls:
        for u in urls:
            u = clean_entry_url(str(u))
            if u in cfg["urls"] and u not in selected_urls:
                selected_urls.append(u)
    elif plan_groups:
        for u in cfg["urls"]:
            if any(s in wanted for s in site_stages.get(u, [])):
                selected_urls.append(u)
    if not selected_urls:
        active = clean_entry_url(str(cfg.get("activeUrl") or ""))
        if active in cfg["urls"]:
            selected_urls.append(active)
    requested = {str(x) for x in (stages or []) if str(x)}
    plan = []
    for u in selected_urls:
        allowed = list(site_stages.get(u, []))
        if requested:
            allowed = [x for x in allowed if x in requested]
        if wanted:
            allowed = [x for x in allowed if x in wanted]
        allowed = [x for x in allowed if x in ALL_STAGES]
        dedup = []
        for x in allowed:
            if x not in dedup:
                dedup.append(x)
        if dedup:
            plan.append({"url": u, "stages": dedup})
    return plan


def _pid_alive(pid):
    try:
        pid = int(pid)
    except Exception:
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
        handle = kernel32.OpenProcess(0x1000, False, int(pid))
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


def _kill_tree(pid):
    try:
        pid = int(pid)
    except Exception:
        return
    if pid <= 0:
        return
    try:
        if os.name == "nt":
            flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
            subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=15, creationflags=flags)
        else:
            os.killpg(os.getpgid(pid), 15)
    except Exception:
        pass


def _sanitize_log_tail(text: str) -> str:
    # R6-C-N09：对外日志尾部掩码上游 URL 与异常串中的本地路径；不含密钥。
    # R7-C-N04：补 UNC、裸 IP、行内密钥/Bearer 片段；既有 URL/Win/POSIX 三条规则保持不变。
    # 前端以 textContent 渲染（见 crawler-control.js），无 XSS 面；此处仅收敛信息泄露。
    text = _UNC_RE.sub("[redacted-unc]", text)
    text = _WIN_PATH_RE.sub("[redacted-path]", text)
    text = _URL_RE.sub("[redacted-url]", text)
    text = _POSIX_PATH_RE.sub("[redacted-path]", text)
    text = _IPV6_RE.sub("[redacted-ip]", text)
    text = _IPV4_RE.sub("[redacted-ip]", text)
    text = _SECRET_RE.sub("[redacted-secret]", text)
    return text


def _tail(path: Path, limit=6000):
    try:
        size = path.stat().st_size
        with path.open("r", encoding="utf-8", errors="replace") as f:
            if size > limit * 2:
                f.seek(max(0, size - limit))
            text = f.read()
            return _sanitize_log_tail(text[-limit:])
    except Exception:
        return ""


class CrawlerManager:
    def __init__(self):
        self.lock = threading.RLock()
        self._thread = None
        self._proc = None
        self._stop = threading.Event()
        self._stages = []
        self._plan = []
        self._base = ""
        self._workers = 48
        self._stage = ""
        try:
            DATA.mkdir(parents=True, exist_ok=True)
            LOGS.mkdir(parents=True, exist_ok=True)
        except Exception as e:
            libroot.warn("logs-mkdir", e)
        self._repair_state()

    def _repair_state(self):
        st = _read_json(STATE, {}) or {}
        if not isinstance(st, dict):
            st = {}
        pid = int(st.get("pid") or 0)
        if st.get("status") in ("running", "starting") and not _pid_alive(pid):
            st["status"] = "stopped"
            st["pid"] = 0
            st["finishedAt"] = int(st.get("finishedAt") or time.time())
            st["lastError"] = st.get("lastError") or "上次进程已退出"
            _write_json(STATE, st)

    def _state(self):
        st = _read_json(STATE, {}) or {}
        if not isinstance(st, dict):
            st = {}
        return st

    def snapshot(self):
        cfg = load_config()
        st = self._state()
        pid = int(st.get("pid") or 0)
        alive = _pid_alive(pid)
        status = str(st.get("status") or "stopped")
        # 进程还在就说明任务在跑；启动瞬间状态文件可能还没写入 pid，
        # 用管理器线程补上，避免面板一瞬间显示“已停止”。
        thread_alive = bool(self._thread and self._thread.is_alive())
        if alive:
            status = "running"
            st["status"] = "running"
        elif status == "starting" and thread_alive:
            status = "running"
        elif status == "running" and not alive and not thread_alive:
            status = "stopped"
            st["status"] = status
            st["pid"] = 0
            st["finishedAt"] = int(st.get("finishedAt") or time.time())
            try:
                _write_json(STATE, st)
            except Exception as e:
                libroot.warn("state-write", e)
        stage = str(st.get("stage") or "")
        return {
            "ok": True,
            "config": cfg,
            "state": {
                "status": status,
                "alive": alive,
                "stage": stage,
                "stageLabel": STAGE_LABELS.get(stage, stage),
                "stages": st.get("stages") or [],
                "pid": pid if alive else 0,
                "url": st.get("url") or "",
                "plan": st.get("plan") or self._plan or [],
                "workers": st.get("workers") or 0,
                "startedAt": int(st.get("startedAt") or 0),
                "finishedAt": int(st.get("finishedAt") or 0),
                "heartbeatAt": int(st.get("heartbeatAt") or 0),
                "lastError": str(st.get("lastError") or ""),
            },
            "running": bool(status in ("running", "starting") and (alive or thread_alive)),
            "logTail": _tail(LOGS / "crawl.log", 7000),
            "stages": [{"key": k, "label": STAGE_LABELS.get(k, k)} for k in cfg["stages"]],
            "allStages": [{"key": k, "label": STAGE_LABELS.get(k, k)} for k in STAGE_ORDER],
            "siteStages": cfg.get("siteStages") or {},
            "activeStages": (cfg.get("siteStages") or {}).get(cfg.get("activeUrl") or "", []),
        }

    def _write_state(self, **kw):
        with self.lock:
            st = self._state()
            st.update(kw)
            st["updatedAt"] = int(time.time())
            _write_json(STATE, st)
            return st

    def start(self, stage=None, stages=None, force=False, urls=None, groups=None, group=None, plan=None):
        with self.lock:
            if self._thread and self._thread.is_alive():
                return {"ok": False, "error": "已有爬虫在运行，请先停止或点重启"}
            st = self._state()
            old_pid = int(st.get("pid") or 0)
            if _pid_alive(old_pid):
                if not force:
                    return {"ok": False, "error": "已有爬虫进程在运行，请先停止"}
                _kill_tree(old_pid)
                time.sleep(0.4)
            cfg = load_config()
            if not cfg["enabled"]:
                return {"ok": False, "error": "爬虫已关闭，请先开启"}
            if not plan:
                plan = resolve_plan(cfg, urls=urls, groups=groups, group=group, stages=stages)
            if stage:
                plan = [{"url": p["url"], "stages": [str(stage)]} for p in plan
                        if str(stage) in p["stages"]]
            if not plan:
                return {"ok": False, "error": "没有可运行的站点或任务，请先选择网址和抓取内容"}
            all_stages = [s for p in plan for s in p["stages"]]
            blocked = [x for x in all_stages if x not in ALL_STAGES]
            if blocked:
                return {"ok": False, "error": "未知抓取任务：" + "、".join(blocked)}
            base = plan[0]["url"]
            self._stop.clear()
            self._plan = plan
            self._stages = all_stages
            self._base = base
            self._workers = cfg["workers"]
            self._stage = plan[0]["stages"][0]
            self._proc = None
            now = int(time.time())
            self._write_state(status="starting", stage=self._stage, stages=all_stages,
                              plan=plan, pid=0, url=base, workers=cfg["workers"],
                              startedAt=now, finishedAt=0, heartbeatAt=now, lastError="")
            self._thread = threading.Thread(target=self._run_plan, args=(plan, cfg["workers"]),
                                             name="crawler-runner", daemon=True)
            self._thread.start()
            return {"ok": True, "started": True, "stages": all_stages, "plan": plan,
                    "url": base, "workers": cfg["workers"]}

    def _spawn(self, stage, base, workers):
        LOGS.mkdir(parents=True, exist_ok=True)
        log_path = LOGS / "crawl.log"
        _rotate_log_file(log_path)
        env = os.environ.copy()
        env["PYTHONUTF8"] = "1"
        env["DIYAI_BASE"] = base
        env["DIYAI_CRAWL_STDIO_LOG"] = "1"
        args = [sys.executable, str(CRAWL), stage]
        # 小说详情/章节是远端 HTML 串行解析，80 并发会触发 429 并把请求堆在队列里；
        # 这里单独压低并发，封面/索引等其它阶段仍沿用配置值。
        stage_workers = min(workers, 8 if stage in ("books-chapters", "books-details") else 16)
        if stage not in ("build-index",):
            args += ["--workers", str(stage_workers)]
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0
        with log_path.open("a", encoding="utf-8", errors="replace") as logf:
            logf.write("\n[%s] crawler start: %s workers=%s base=%s\n" %
                       (time.strftime("%Y-%m-%d %H:%M:%S"), stage, stage_workers, base))
            logf.flush()
            p = subprocess.Popen(args, cwd=str(ROOT), env=env,
                                 stdout=logf, stderr=subprocess.STDOUT,
                                 creationflags=flags)
        return p, stage_workers

    def _run_plan(self, plan, workers):
        last_hb = 0.0
        try:
            for plan_item in plan:
                base = plan_item["url"]
                for stage in plan_item["stages"]:
                    if self._stop.is_set():
                        break
                    self._stage = stage
                    self._write_state(status="running", stage=stage, url=base, pid=0,
                                      stageStartedAt=int(time.time()), lastError="")
                    p, stage_workers = self._spawn(stage, base, workers)
                    self._proc = p
                    self._write_state(pid=p.pid, workers=stage_workers, heartbeatAt=int(time.time()))
                    while True:
                        try:
                            rc = p.wait(timeout=2)
                            break
                        except subprocess.TimeoutExpired:
                            now = time.time()
                            if now - last_hb >= 10:
                                last_hb = now
                                self._write_state(heartbeatAt=int(now))
                            if self._stop.is_set():
                                _kill_tree(p.pid)
                                try:
                                    p.wait(timeout=8)
                                except Exception as e:
                                    libroot.warn("child-wait", e)
                                break
                    if self._stop.is_set():
                        break
                    rc = p.returncode
                    if rc != 0:
                        self._write_state(status="error", stage=stage, url=base, pid=0,
                                          finishedAt=int(time.time()),
                                          lastError="%s 退出码 %s" % (stage, rc))
                        return
                    self._write_state(stageDone=stage, stageDoneAt=int(time.time()),
                                      pid=0, heartbeatAt=int(time.time()))
                if self._stop.is_set():
                    break
            if self._stop.is_set():
                self._write_state(status="stopped", pid=0, finishedAt=int(time.time()))
            else:
                self._write_state(status="done", stage="", pid=0,
                                  finishedAt=int(time.time()))
        except Exception as e:
            # N18：快照接口仅回异常类型；异常细节（可能含本地路径/进程目标）写 logs/，不回吐前端。
            detail = type(e).__name__ + ": " + str(e)[:240]
            try:
                err_log = LOGS / "crawl.log"
                _rotate_log_file(err_log)
                with err_log.open("a", encoding="utf-8", errors="replace") as lf:
                    lf.write("[%s] crawler manager error: %s\n" %
                             (time.strftime("%Y-%m-%d %H:%M:%S"), detail))
            except Exception as e:
                libroot.warn("crawl-log-write", e)
            self._write_state(status="error", pid=0, finishedAt=int(time.time()),
                              lastError=type(e).__name__)
        finally:
            self._proc = None

    def stop(self):
        self._stop.set()
        with self.lock:
            p = self._proc
        if p is not None:
            _kill_tree(getattr(p, "pid", 0))
        # 服务重启后 _proc 可能为空，但上次的子进程 PID 还在状态文件里。
        old_pid = int(self._state().get("pid") or 0)
        if old_pid and _pid_alive(old_pid):
            _kill_tree(old_pid)
        t = self._thread
        if t and t.is_alive():
            t.join(timeout=12)
        self._write_state(status="stopped", pid=0, finishedAt=int(time.time()))
        return {"ok": True, "stopped": True}

    def restart(self, stage=None, urls=None, groups=None, group=None, stages=None):
        cfg = load_config()
        plan = resolve_plan(cfg, urls=urls, groups=groups, group=group, stages=stages)
        if stage:
            plan = [{"url": p["url"], "stages": [str(stage)]} for p in plan
                    if str(stage) in p["stages"]]
        if not plan:
            return {"ok": False,
                    "error": "当前选择没有可运行的站点或任务，请先勾选网址和抓取内容"}
        self.stop()
        return self.start(plan=plan, force=True)

    def set_enabled(self, enabled):
        cfg = load_config()
        cfg["enabled"] = bool(enabled)
        save_config(cfg)
        if not enabled:
            self.stop()
        return cfg


__all__ = ["CrawlerManager", "load_config", "save_config", "clean_url",
           "STAGE_LABELS", "ALL_STAGES", "MAX_WORKERS"]




