# -*- coding: utf-8 -*-
"""本地书库内部原生助手（无学习、无画像、无状态沉淀）。

权限与边界：
    - 只读取本地书库 ``data/`` 下的角色卡索引、详情与独立世界书，不读写书库外文件；
    - 不执行 shell/命令，不直接访问网络；模型调用只经注入的 ``hub_chat`` 回调；
    - 不持久化学习画像/规则/记忆，不向前端暴露学习接口；
    - 返回的草稿只是预览数据，是否保存/套用完全由用户显式决定；
    - 不记录模型 key、完整 prompt 或完整用户输入。

纯标准库，Python 3.13 兼容。
"""
from __future__ import annotations

import json
import re
import threading
import time
from pathlib import Path
from typing import Any, Callable, Optional

import card_formats
import libroot
import worldbook_store


class HubUnavailable(Exception):
    """模型装载器不可用（未注入 / 连接失败 / 上游报错）。"""


_MAX_TAGS_DRAFT = 20
_MAX_MESSAGES = 20
_MAX_MSG_CHARS = 8000
_MAX_RELATED = 5
_INDEX_FILES = ("local-cards.json", "custom-apps.json", "apps-index.json", "cards-index.json")
_SAFE_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")

SCOPE_NOTE = (
    "你是本地书库内部助手，只基于本地书库内的角色卡、世界书与书库概览提供建议；"
    "超出书库范围不做：不读写书库外文件、不执行命令、不访问其它网络。"
)

_DRAFT_LIMITS = {
    "name": 120,
    "author": 60,
    "summary": 500,
    "personality": 1000,
    "scenario": 1000,
    "systemPrompt": 30000,
    "exampleDialogues": 10000,
    "opening": 30000,
    "postHistoryInstructions": 10000,
}
_DRAFT_ALT_KEYS = ("alternateGreetings", "alternate_greetings", "greetings", "altGreetings")
_DRAFT_WB_KEYS = ("worldbook", "worldBook", "character_book", "characterBook")


def _coerce_str(value: Any, limit: int) -> str:
    """任意值收敛为限长字符串。"""
    if value is None:
        return ""
    if isinstance(value, str):
        text = value
    elif isinstance(value, (dict, list)):
        try:
            text = json.dumps(value, ensure_ascii=False)
        except Exception:
            text = str(value)
    else:
        text = str(value)
    return text.strip()[:limit]


def _now() -> int:
    return int(time.time())


def _extract_json_object(text: str) -> Optional[dict[str, Any]]:
    """从模型回复中容错提取首个 JSON 对象（支持 ```json 代码块）。"""
    if not isinstance(text, str):
        return None
    s = text.strip()
    fence = re.match(r"^```(?:json)?\s*(.*?)\s*```$", s, re.S)
    if fence:
        s = fence.group(1).strip()
    start = s.find("{")
    if start < 0:
        return None
    depth = 0
    in_str = False
    escape = False
    end = -1
    for i in range(start, len(s)):
        ch = s[i]
        if in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                end = i
                break
    if end < 0:
        return None
    try:
        obj = json.loads(s[start:end + 1])
        return obj if isinstance(obj, dict) else None
    except (ValueError, TypeError):
        return None


def normalize_draft(raw: Any, source: str = "model") -> dict[str, Any]:
    """规范化角色卡草稿：固定字段齐全、限长、开场白/世界书复用既有归一化口径。"""
    if not isinstance(raw, dict):
        raw = {}

    name = _coerce_str(raw.get("name"), _DRAFT_LIMITS["name"]) or "未命名草稿"

    raw_tags = raw.get("tags")
    if isinstance(raw_tags, str):
        raw_tags = [x for x in re.split(r"[,，、\s]+", raw_tags) if x]
    elif not isinstance(raw_tags, (list, tuple)):
        raw_tags = []
    tags: list[str] = []
    seen: set[str] = set()
    for item in raw_tags:
        tag = _coerce_str(item, 40)
        if tag and tag not in seen:
            seen.add(tag)
            tags.append(tag)
        if len(tags) >= _MAX_TAGS_DRAFT:
            break

    opening = _coerce_str(raw.get("opening"), _DRAFT_LIMITS["opening"])
    prompt = _coerce_str(raw.get("prompt"), 30000)

    draft: dict[str, Any] = {
        "name": name,
        "author": _coerce_str(raw.get("author"), _DRAFT_LIMITS["author"]),
        "summary": _coerce_str(raw.get("summary"), _DRAFT_LIMITS["summary"]),
        "tags": tags,
        "prompt": prompt,
        "personality": _coerce_str(raw.get("personality"), _DRAFT_LIMITS["personality"]),
        "scenario": _coerce_str(raw.get("scenario"), _DRAFT_LIMITS["scenario"]),
        "systemPrompt": _coerce_str(raw.get("systemPrompt"), _DRAFT_LIMITS["systemPrompt"]),
        "exampleDialogues": _coerce_str(raw.get("exampleDialogues"), _DRAFT_LIMITS["exampleDialogues"]),
        "opening": opening,
        "postHistoryInstructions": _coerce_str(
            raw.get("postHistoryInstructions"), _DRAFT_LIMITS["postHistoryInstructions"]),
    }

    alt_value = next((raw[k] for k in _DRAFT_ALT_KEYS if k in raw and raw[k] is not None), None)
    if card_formats is not None:
        draft["alternateGreetings"] = card_formats.normalize_alternate_greetings(alt_value, primary=opening)
    else:
        draft["alternateGreetings"] = [
            _coerce_str(x, 30000) for x in (alt_value or []) if _coerce_str(x, 30000)
        ]

    wb_value = next((raw[k] for k in _DRAFT_WB_KEYS if k in raw and raw[k] is not None), None)
    draft["worldbook"] = worldbook_store.normalize_entries(wb_value)
    draft["source"] = source if source in ("model", "offline") else "model"
    return draft


def _offline_draft(idea: Any) -> dict[str, Any]:
    """离线确定性占位草稿：全部字段齐全，不写库。"""
    name = _coerce_str(idea, 20) or "未命名新卡（离线草稿）"
    return normalize_draft(
        {
            "name": name,
            "summary": "离线生成的占位草稿，待连接模型后补充完善。",
            "tags": ["草稿"],
        },
        source="offline",
    )


def _compact_current_draft(raw: Any) -> Optional[dict[str, Any]]:
    """裁剪前端传入的当前草稿，仅用于对话参考；不持久化、不写库。"""
    if not isinstance(raw, dict):
        return None
    out: dict[str, Any] = {
        "name": _coerce_str(raw.get("name"), 120),
        "author": _coerce_str(raw.get("author"), 60),
        "summary": _coerce_str(raw.get("summary"), 500),
        "prompt": _coerce_str(raw.get("prompt"), 2000),
        "personality": _coerce_str(raw.get("personality"), 500),
        "scenario": _coerce_str(raw.get("scenario"), 500),
        "systemPrompt": _coerce_str(raw.get("systemPrompt"), 800),
        "opening": _coerce_str(raw.get("opening"), 1000),
        "postHistoryInstructions": _coerce_str(raw.get("postHistoryInstructions"), 500),
    }
    raw_tags = raw.get("tags")
    if isinstance(raw_tags, str):
        raw_tags = [x for x in re.split(r"[,，、\s]+", raw_tags) if x]
    if not isinstance(raw_tags, (list, tuple)):
        raw_tags = []
    out["tags"] = [_coerce_str(x, 40) for x in raw_tags if _coerce_str(x, 40)][:20]
    raw_alts = raw.get("alternateGreetings")
    if not isinstance(raw_alts, list):
        raw_alts = raw.get("alternate_greetings")
    out["alternateGreetings"] = [
        _coerce_str(x, 600) for x in (raw_alts or [])[:5] if _coerce_str(x, 600)
    ] if isinstance(raw_alts, list) else []
    raw_wb = raw.get("worldbook")
    if isinstance(raw_wb, list):
        wb = []
        for item in raw_wb[:20]:
            if not isinstance(item, dict):
                continue
            title = _coerce_str(item.get("title"), 120)
            content = _coerce_str(item.get("content"), 500)
            if not title and not content:
                continue
            keys = item.get("keys")
            if isinstance(keys, str):
                keys = [x for x in re.split(r"[,，、\s]+", keys) if x]
            if not isinstance(keys, (list, tuple)):
                keys = []
            wb.append({
                "title": title,
                "keys": [_coerce_str(k, 40) for k in keys[:10] if _coerce_str(k, 40)],
                "content": content,
                "enabled": item.get("enabled", True) is not False,
            })
        out["worldbook"] = wb
    else:
        out["worldbook"] = []
    if not any([out["name"], out["summary"], out["prompt"], out["opening"], out["tags"], out["worldbook"]]):
        return None
    return out


class LibraryAgent:
    """书库边界内的原生助手：实时读取书库概览/相关卡，提供对话与草稿预览。

    :param root: 数据根目录；缺省走 ``libroot.get_root(__file__)``。
    :param hub_chat: 模型回调，``hub_chat(model, messages, max_tokens=None, temperature=None) -> str``。
    :param lock: 兼容 serve 的写锁参数；本模块不写任何状态文件，不持有该锁做 I/O。
    :param default_model_fn: 无显式 model 时返回当前文本路由模型字符串。
    """

    def __init__(
        self,
        root: Any = None,
        hub_chat: Optional[Callable[..., str]] = None,
        lock: Any = None,
        default_model_fn: Optional[Callable[[], str]] = None,
    ) -> None:
        if root is None:
            root, _src = libroot.get_root(__file__)
        self.ROOT = Path(root)
        self._hub_chat = hub_chat
        self._external_lock = lock
        self._default_model_fn = default_model_fn
        self._thread_lock = threading.RLock()

    # -- 只读书库扫描 ------------------------------------------------------

    def _data_file(self, name: str) -> Path:
        return self.ROOT / "data" / name

    @staticmethod
    def _read_json(path: Path) -> Any:
        try:
            return json.loads(path.read_text(encoding="utf-8-sig"))
        except (OSError, ValueError, UnicodeDecodeError):
            return None

    def _read_index(self) -> list[tuple[str, dict[str, Any]]]:
        """只读 data/ 下索引文件并按 id 去重（先出现者优先）。"""
        ordered: list[tuple[str, dict[str, Any]]] = []
        seen: set[str] = set()
        for fname in _INDEX_FILES:
            data = self._read_json(self._data_file(fname))
            if isinstance(data, list):
                entries = data
            elif isinstance(data, dict):
                entries = list(data.values())
            else:
                entries = []
            for entry in entries:
                if not isinstance(entry, dict):
                    continue
                cid = _coerce_str(entry.get("id"), 120)
                if not cid or cid in seen:
                    continue
                seen.add(cid)
                ordered.append((cid, entry))
        return ordered

    def _load_detail(self, card_id: str) -> Optional[dict[str, Any]]:
        """只读书库内 ``apps/<shard>/<id>.json``；路径穿越由白名单阻断。"""
        if not isinstance(card_id, str) or not _SAFE_ID_RE.match(card_id):
            return None
        if ".." in card_id or "/" in card_id or "\\" in card_id:
            return None
        detail = self._read_json(self.ROOT / "apps" / card_id[:2] / (card_id + ".json"))
        return detail if isinstance(detail, dict) else None

    @staticmethod
    def _extract_card_fields(detail: Optional[dict[str, Any]], index_entry: dict[str, Any]) -> dict[str, Any]:
        """从详情/索引中提取只读概览与检索文本；单卡异常由调用方兜底。"""
        card = detail.get("card") if isinstance(detail, dict) and isinstance(detail.get("card"), dict) else {}
        ch = card.get("character") if isinstance(card.get("character"), dict) else {}
        mods = card.get("mods") if isinstance(card.get("mods"), list) else []
        mod = mods[0] if mods and isinstance(mods[0], dict) else {}
        rp = mod.get("rp") if isinstance(mod.get("rp"), dict) else {}
        mc = detail.get("model_config") if isinstance(detail, dict) and isinstance(detail.get("model_config"), dict) else {}
        apps = detail.get("apps") if isinstance(detail, dict) and isinstance(detail.get("apps"), dict) else {}

        name = _coerce_str(
            index_entry.get("name") or apps.get("name") or mod.get("name") or card.get("name"), 200)
        raw_tags = index_entry.get("tags") or apps.get("tags") or card.get("tags") or mod.get("tags") or []
        if isinstance(raw_tags, str):
            raw_tags = re.split(r"[,，、\s]+", raw_tags)
        if not isinstance(raw_tags, (list, tuple)):
            raw_tags = []
        tags = []
        seen_tags: set[str] = set()
        for t in raw_tags:
            tag = _coerce_str(t, 40)
            if tag and tag not in seen_tags:
                seen_tags.add(tag)
                tags.append(tag)
            if len(tags) >= 30:
                break
        summary = _coerce_str(
            index_entry.get("summary") or apps.get("summary") or card.get("summary") or rp.get("summary"), 500)
        prompt = _coerce_str(
            ch.get("prompt") or mod.get("prompt") or apps.get("prePrompt") or rp.get("prompt") or mc.get("pre_prompt"), 30000)
        opening = _coerce_str(
            ch.get("opening") or mod.get("opening") or apps.get("opening") or rp.get("opening") or mc.get("opening"), 30000)
        personality = _coerce_str(ch.get("personality") or rp.get("personality"), 1000)
        scenario = _coerce_str(ch.get("scenario") or rp.get("world") or rp.get("scenario"), 1000)

        wb_count = 0
        wb_candidates: list[Any] = []
        if isinstance(mod.get("worldbook"), list):
            wb_candidates.append(mod["worldbook"])
        if isinstance(card.get("worldbook"), list):
            wb_candidates.append(card["worldbook"])
        if isinstance(detail, dict):
            if isinstance(detail.get("worldbook"), list):
                wb_candidates.append(detail["worldbook"])
            if isinstance(mc.get("worldbook"), list):
                wb_candidates.append(mc["worldbook"])
            book = mc.get("character_book") or mc.get("world_book") or apps.get("worldBook") or card.get("character_book")
            if isinstance(book, dict) and isinstance(book.get("entries"), list):
                wb_candidates.append(book["entries"])
            if isinstance(book, str) and book.strip():
                wb_count = max(wb_count, 1)
        for c in wb_candidates:
            wb_count = max(wb_count, len(c))
        if wb_count == 0 and str(ch.get("worldbook") or "").strip():
            wb_count = 1

        alt_raw: Any = ch.get("alternateGreetings")
        if not isinstance(alt_raw, list):
            alt_raw = ch.get("alternate_greetings")
        if not isinstance(alt_raw, list) and isinstance(mc.get("alternate_greetings"), list):
            alt_raw = mc.get("alternate_greetings")
        if not isinstance(alt_raw, list) and isinstance(rp.get("alternateGreetings"), list):
            alt_raw = rp.get("alternateGreetings")
        alt_count = len([x for x in (alt_raw or []) if str(x).strip()]) if isinstance(alt_raw, list) else 0

        return {
            "id": _coerce_str(index_entry.get("id"), 120),
            "name": name,
            "tags": tags,
            "summary": summary,
            "promptHead": prompt[:800],
            "openingHead": opening[:800],
            "personality": personality[:400],
            "scenario": scenario[:600],
            "worldbookCount": wb_count,
            "alternateCount": alt_count,
            "hasStarter": bool(mod.get("interactiveStarter") or (detail or {}).get("interactiveStarter")),
        }

    def _scan_library(self) -> list[dict[str, Any]]:
        """只读扫描本地书库；单卡读失败跳过，不影响整体。"""
        out: list[dict[str, Any]] = []
        for cid, entry in self._read_index():
            try:
                detail = self._load_detail(cid)
                fields = self._extract_card_fields(detail, entry)
                if fields.get("id"):
                    out.append(fields)
            except Exception:
                continue
        return out

    def _worldbook_count(self) -> int:
        try:
            return len(worldbook_store.list_worldbooks())
        except Exception:
            return 0

    def _overview(self, cards: Optional[list[dict[str, Any]]] = None) -> dict[str, Any]:
        """实时书库概览；不读取/写入任何学习状态。"""
        cards = self._scan_library() if cards is None else cards
        tag_counts: dict[str, int] = {}
        for c in cards:
            for t in c.get("tags") or []:
                tag_counts[t] = tag_counts.get(t, 0) + 1
        top_tags = sorted(tag_counts.items(), key=lambda x: (-x[1], x[0]))[:10]
        wb_books = self._worldbook_count()
        wb_cards = sum(1 for c in cards if int(c.get("worldbookCount") or 0) > 0)
        alt_cards = sum(1 for c in cards if int(c.get("alternateCount") or 0) > 0)
        starter_cards = sum(1 for c in cards if c.get("hasStarter"))
        top_tag_text = "、".join("%s(%d)" % (t, n) for t, n in top_tags) or "暂无"
        summary_text = (
            "当前本地书库共 %d 张角色卡、%d 本独立世界书；常见标签：%s；"
            "含世界书内容的角色卡 %d 张，含备选开场白 %d 张，含互动开局 %d 张。"
            % (len(cards), wb_books, top_tag_text, wb_cards, alt_cards, starter_cards)
        )
        return {
            "totalCards": len(cards),
            "worldbookCount": wb_books,
            "cardsWithWorldbook": wb_cards,
            "cardsWithAlternate": alt_cards,
            "cardsWithStarter": starter_cards,
            "tagCount": len(tag_counts),
            "topTags": [{"tag": t, "count": n} for t, n in top_tags],
            "summaryText": summary_text,
        }

    # -- 模型回调封装 -------------------------------------------------------

    def _resolve_model(self, payload_model: Optional[str]) -> Optional[str]:
        if payload_model:
            return str(payload_model)
        if callable(self._default_model_fn):
            try:
                return self._default_model_fn()
            except Exception:
                return None
        return None

    def _call_hub(self, model: str, messages: list[dict[str, str]],
                  max_tokens: Optional[int] = None,
                  temperature: Optional[float] = None) -> str:
        if self._hub_chat is None:
            raise HubUnavailable("模型装载器未注入")
        try:
            return self._hub_chat(model, messages, max_tokens, temperature)
        except HubUnavailable:
            raise
        except Exception as exc:
            raise HubUnavailable(type(exc).__name__) from None

    # -- 对外：状态 ---------------------------------------------------------

    def status(self, hub_ok: bool = True, hub_error: str = "", default_model: str = "") -> dict[str, Any]:
        """只返回书库概览与 hub 状态；不含任何学习统计。"""
        overview = self._overview()
        return {
            "scope": "library",
            "scopeNote": SCOPE_NOTE,
            "totalCards": overview["totalCards"],
            "worldbookCount": overview["worldbookCount"],
            "tagCount": overview["tagCount"],
            "overviewSummary": overview["summaryText"],
            "hub": {"available": bool(hub_ok), "error": _coerce_str(hub_error, 200)},
            "defaultModel": _coerce_str(default_model, 120),
        }

    # -- 对话相关卡片检索 ---------------------------------------------------

    @staticmethod
    def _keywords(query: str) -> list[str]:
        parts = [t.strip().lower() for t in re.split(r"[\s,，、。!?！?：:；;]+", query or "")]
        return [t for t in parts if len(t) >= 2]

    def _related_cards(self, query: str, cards: list[dict[str, Any]], limit: int = _MAX_RELATED) -> list[dict[str, Any]]:
        kws = self._keywords(query)
        qlow = (query or "").lower()
        scored: list[tuple[float, str, dict[str, Any]]] = []
        for c in cards:
            hay = " ".join([
                str(c.get("name", "")),
                " ".join(c.get("tags", [])),
                str(c.get("summary", "")),
                str(c.get("promptHead", "")),
                str(c.get("personality", "")),
                str(c.get("scenario", "")),
            ]).lower()
            score = 0.0
            name_low = str(c.get("name", "")).lower()
            if name_low and name_low in qlow:
                score += 5.0
            for kw in kws:
                if kw and kw in hay:
                    score += 1.0
            for tag in c.get("tags", []):
                tl = str(tag).lower()
                if tl and tl in qlow:
                    score += 0.5
            if score > 0:
                scored.append((score, str(c.get("id", "")), c))
        scored.sort(key=lambda x: (-x[0], x[1]))
        picked = scored[:limit]
        if not picked and not kws:
            picked = [(0.0, str(c.get("id", "")), c) for c in cards[:min(3, limit)]]
        return [
            {
                "id": cid,
                "name": c.get("name", ""),
                "tags": c.get("tags", []),
                "summary": c.get("summary", ""),
            }
            for _, cid, c in picked
        ]

    def _system_prompt(self, overview: dict[str, Any], related: list[dict[str, Any]],
                       current_draft: Optional[dict[str, Any]] = None) -> str:
        related_text = "\n".join(
            "- [%s] %s（标签：%s）摘要：%s" % (
                c["id"], c["name"], "、".join(c["tags"]) or "无", c["summary"] or "无")
            for c in related
        ) or "暂无"
        draft_text = (
            json.dumps(current_draft, ensure_ascii=False)
            if current_draft else "（当前未提供草稿）"
        )
        return (
            SCOPE_NOTE + "\n"
            "【书库概览】%s\n"
            "【与问题相关的书库角色卡】\n%s\n"
            "【当前草稿（仅用于检查与建议，不会自动保存或改库）】\n%s\n"
            "回答要求：只使用上面的书库概览、相关角色卡、当前草稿以及用户在对话中提供的书库内信息；"
            "保留当前会话的多轮上下文；不要声称已读取书库外文件、执行命令或访问其它网络；"
            "不要自动修改/保存任何角色卡或世界书，如需草稿，请在回复末尾附上 JSON，"
            "由用户自行决定是否保存或套用。"
            % (overview["summaryText"], related_text, draft_text)
        )

    @staticmethod
    def _normalize_messages(payload: dict[str, Any]) -> list[dict[str, str]]:
        """只接受 user/assistant 消息；客户端传入的 system/tool 角色统一丢弃。"""
        raw = payload.get("messages")
        if isinstance(raw, list) and raw:
            messages = raw
        else:
            msg = _coerce_str(payload.get("message"), _MAX_MSG_CHARS)
            messages = [{"role": "user", "content": msg}] if msg else []
        out: list[dict[str, str]] = []
        for item in messages[-_MAX_MESSAGES:]:
            if not isinstance(item, dict):
                continue
            role = (_coerce_str(item.get("role"), 20) or "user").strip().lower()
            if role not in ("user", "assistant"):
                continue
            content = _coerce_str(item.get("content"), _MAX_MSG_CHARS)
            if content:
                out.append({"role": role, "content": content})
        return out

    # -- 对外：对话 ---------------------------------------------------------

    def chat(self, payload: Optional[dict[str, Any]] = None) -> dict[str, Any]:
        payload = payload if isinstance(payload, dict) else {}
        messages = self._normalize_messages(payload)
        if not messages or not any(m["role"] == "user" for m in messages):
            messages = [{"role": "user", "content": "你好"}]

        cards = self._scan_library()
        overview = self._overview(cards)
        last_user = next((m["content"] for m in reversed(messages) if m["role"] == "user"), "")
        related = self._related_cards(last_user, cards)

        model = self._resolve_model(payload.get("model"))
        current_draft = _compact_current_draft(payload.get("currentDraft") or payload.get("current_draft"))
        system = self._system_prompt(overview, related, current_draft)
        hub_messages = [{"role": "system", "content": system}] + messages

        result: dict[str, Any] = {
            "scope": "library",
            "scopeNote": SCOPE_NOTE,
            "reply": "",
            "degraded": False,
            "model": model or "",
            "relatedCards": related,
            "overview": overview,
            "overviewSummary": overview["summaryText"],
            "currentDraftInjected": bool(current_draft),
        }

        if model and self._hub_chat is not None:
            try:
                reply = self._call_hub(model, hub_messages, max_tokens=1600, temperature=0.6)
                result["reply"] = _coerce_str(reply, 8000)
                draft_raw = _extract_json_object(reply)
                if draft_raw and any(k in draft_raw for k in
                                     ("name", "prompt", "opening", "alternateGreetings", "worldbook")):
                    result["draft"] = normalize_draft(draft_raw, source="model")
                return result
            except HubUnavailable as exc:
                reason = _coerce_str(str(exc), 120)
                result["degraded"] = True
                result["reply"] = (
                    "当前未能连接模型装载器（%s）。以下为书库内部离线概览：%s\n"
                    "（书库内部助手仅基于书库数据回答，超出书库范围不做。）"
                    % (reason, overview["summaryText"])
                )
                return result

        result["degraded"] = True
        result["reply"] = (
            "当前未能连接模型装载器（%s）。以下为书库内部离线概览：%s\n"
            "（书库内部助手仅基于书库数据回答，超出书库范围不做。）"
            % ("未配置可用模型", overview["summaryText"])
        )
        return result

    # -- 对外：草稿生成（只预览，不写库） -----------------------------------

    def draft(self, payload: Optional[dict[str, Any]] = None) -> dict[str, Any]:
        payload = payload if isinstance(payload, dict) else {}
        idea = payload.get("idea")
        requirements = _coerce_str(payload.get("requirements"), 4000)
        model = self._resolve_model(payload.get("model"))

        result: dict[str, Any] = {
            "scope": "library",
            "scopeNote": SCOPE_NOTE,
            "reply": "",
            "degraded": False,
            "model": model or "",
            "draft": None,
        }

        if model and self._hub_chat is not None:
            overview = self._overview(self._scan_library())
            system = (
                SCOPE_NOTE + "\n"
                "【书库概览】" + overview["summaryText"] + "\n"
                "根据用户的创意与要求生成角色卡草稿，只返回 JSON 对象，字段固定为："
                "name, author, summary, tags, prompt, personality, scenario, systemPrompt, "
                "exampleDialogues, opening, alternateGreetings, worldbook, postHistoryInstructions。"
                "草稿只是预览，不会自动保存或修改书库；不要输出 JSON 以外的解释文字。"
            )
            current_draft = _compact_current_draft(payload.get("currentDraft") or payload.get("current_draft"))
            user = json.dumps({"idea": idea, "requirements": requirements, "currentDraft": current_draft},
                              ensure_ascii=False)
            try:
                reply = self._call_hub(model, [
                    {"role": "system", "content": system},
                    {"role": "user", "content": user},
                ], max_tokens=2000, temperature=0.7)
                parsed = _extract_json_object(reply)
                if parsed is not None:
                    result["draft"] = normalize_draft(parsed, source="model")
                    result["reply"] = _coerce_str(reply, 8000)
                else:
                    result["degraded"] = True
                    result["reply"] = "模型回复无法解析为草稿 JSON，已返回离线占位草稿（仅预览，不写库）。"
                    result["draft"] = _offline_draft(idea)
                return result
            except HubUnavailable as exc:
                reason = _coerce_str(str(exc), 120)
                result["degraded"] = True
                result["reply"] = "当前未能连接模型装载器（%s），已返回离线占位草稿（仅预览，不写库）。" % reason
                result["draft"] = _offline_draft(idea)
                return result

        result["degraded"] = True
        result["reply"] = "当前未配置可用模型，已返回离线占位草稿（仅预览，不写库）。"
        result["draft"] = _offline_draft(idea)
        return result
