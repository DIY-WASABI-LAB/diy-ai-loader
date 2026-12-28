#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""角色卡多格式识别 / 归一化模块（契约 §1~§4）。

支持格式（sourceFormat）：

- ``diyai``：顶层 ``app:"DIY-AI"``、``type:"mods"``、``mods:[...]``；保留 mod/rp/dynamic 字段。
- ``catai``：顶层 ``code/msg/data``，``data.apps`` 与 ``data.model_config``；
  ``apps.description`` 若为完整 HTML 文档则归一化为 ``interactiveStarter``，不是纯文本简介。
- ``tavern_v1`` / ``tavern_v2`` / ``tavern_v3``：SillyTavern / TavernAI JSON；
  ``spec === "chara_card_v2"`` / ``"chara_card_v3"`` 数据在 ``data``；v1 直接在顶层。
- ``character_png``：PNG 的 ``tEXt``/``iTXt`` chunk 关键词 ``chara``（V2）或 ``ccv3``（V3），
  值为 base64 JSON；iTXt 压缩块用 zlib 解压，失败给出可读错误。
- ``character_webp``：RIFF/WebP 尽力解析内嵌 ``chara``/``ccv3``；解析不了返回明确错误，不崩溃。
- ``html_card``：单文件 HTML 动态卡；无结构化提示词时 ``needsPrompt=true``。
- ``generic_json``：无明确标识但有 name/description/persona/system_prompt/world_book/mods/opening 等别名。
- 未知格式：抛出 :class:`CardFormatError`，不删除原文件、不崩溃；原始 JSON 仍保留供查看。

归一化内部模型见契约 §2；本模块不写任何原始详情 JSON，产出纯数据 dict，由调用方落盘。
"""

from __future__ import annotations

import base64
import html as _html
import json
import re
import zlib
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

try:
    import image_card_codec as _codec
except Exception:  # pragma: no cover - 编解码模块缺失时回落纯文本/JSON 链路
    _codec = None

# ---------------------------------------------------------------------------
# 常量与工具
# ---------------------------------------------------------------------------

HTML_DOCTYPE_RE = re.compile(r"^\s*(<!doctype\s+html|<html[\s>])", re.I)
HTML_TAG_RE = re.compile(r"<(style|div|section|main|article|table|ul|ol|p|h[1-6]|details|body)\b", re.I)
HTML_CLOSE_RE = re.compile(r"</[a-z][^>]*>", re.I)

OPENING_PLACEHOLDERS = (
    "选择一段开场白", "選擇一段开场白", "Choose an opening line", "オープニングを選択",
)

MAX_SUMMARY = 260
MAX_TAGS = 12
MAX_ALTERNATE_GREETINGS = 100
MAX_GREETING_CHARS = 30000
ALTERNATE_GREETING_KEYS = ("alternate_greetings", "alternateGreetings", "greetings")
GREETING_SEPARATOR_RE = re.compile(r"^\s*(?:-{3,}|={3,}|_{3,}|—{3,})\s*$")

# 图片卡解析安全上限（契约 §3：请求大小、像素/解压炸弹、chunk 长度）。
# 单张图片字节上限 16 MiB；单个内嵌 chunk 上限 2 MiB；zlib 解压后上限 32 MiB；
# 解码像素总数上限 4096*4096（二次核验在 image_card_codec.verify_image）。
MAX_IMAGE_BYTES = 16 * 1024 * 1024
MAX_CHUNK_BYTES = 2 * 1024 * 1024
MAX_ZLIB_OUTPUT = 32 * 1024 * 1024
MAX_IMAGE_PIXELS = 4096 * 4096

# 交互式开局器字段别名（契约 §3 优先级，去重）
STARTER_OBJ_KEYS = ("interactiveStarter", "interactive_starter", "starter")
STARTER_STR_KEYS = ("interactiveStarter", "interactive_starter", "starterHtml",
                     "opening_html", "html_starter", "starterHtml")
STARTER_HTML_KEYS = ("opening_html", "html_starter", "starterHtml")


class CardFormatError(Exception):
    """无法识别 / 解析的卡片格式；调用方应保留原文件并向上游返回可读错误。"""


def _blank(v: Any) -> bool:
    if v is None:
        return True
    if isinstance(v, str):
        return not v.strip()
    if isinstance(v, (list, dict)):
        return not v
    return False


def _s(v: Any) -> str:
    return "" if v is None else str(v)


def _clean(v: Any) -> str:
    s = _html.unescape(_s(v))
    s = re.sub(r"\s+", " ", s).strip()
    return s


def _strip_html(text: str) -> str:
    text = re.sub(r"<script[\s\S]*?</script>", " ", text, flags=re.I)
    text = re.sub(r"<style[\s\S]*?</style>", " ", text, flags=re.I)
    text = re.sub(r"<[^>]+>", "\n", text)
    return _html.unescape(text)


def _is_full_html_doc(text: str) -> bool:
    t = _s(text).lstrip()
    if not t:
        return False
    if HTML_DOCTYPE_RE.match(t):
        return True
    if "<body" in t and "</" in t:
        return True
    return bool(HTML_TAG_RE.search(t)) and bool(HTML_CLOSE_RE.search(t))


def _summary(text: str, limit: int = MAX_SUMMARY) -> str:
    s = _clean(_strip_html(_s(text)))
    if len(s) <= limit:
        return s
    cut = s[:limit - 1]
    for mark in ("。", "！", "？", ".", "!", "?"):
        pos = cut.rfind(mark)
        if pos >= limit * 0.55:
            return cut[:pos + 1]
    return cut + "…"


def _tags(v: Any) -> List[str]:
    if isinstance(v, list):
        out = []
        for x in v:
            if isinstance(x, dict):
                x = x.get("name") or x.get("label") or x.get("title") or x.get("tag") or ""
            s = _clean(x)
            if s:
                out.append(s)
    elif isinstance(v, str):
        out = [x.strip() for x in re.split(r"[,，、;；\s]+", v) if x.strip()]
    else:
        out = []
    return list(dict.fromkeys(out))[:MAX_TAGS]


def _placeholder_opening(v: str) -> str:
    return "" if _s(v).strip() in OPENING_PLACEHOLDERS else _s(v).strip()


def _greeting_text(v: Any) -> str:
    """与手机端 card-core.js ``str()`` 同口径：对象取 text/content/value/name，数组逐行拼接。"""
    if v is None:
        return ""
    if isinstance(v, str):
        return v
    if isinstance(v, list):
        return "\n".join(x for x in (_greeting_text(i) for i in v) if x)
    if isinstance(v, dict):
        for k in ("text", "content", "value", "name"):
            if v.get(k) not in (None, ""):
                return _greeting_text(v.get(k))
        return ""
    return str(v)


def _split_greeting_text(text: str) -> List[str]:
    out: List[str] = []
    current: List[str] = []
    lines = _greeting_text(text).replace("\r\n", "\n").replace("\r", "\n").split("\n")
    for line in lines:
        if GREETING_SEPARATOR_RE.match(line):
            item = "\n".join(current).strip()
            if item:
                out.append(item)
            current = []
        else:
            current.append(line)
    item = "\n".join(current).strip()
    if item:
        out.append(item)
    return out


def normalize_alternate_greetings(value: Any, primary: Any = "") -> List[str]:
    """清理备选开场白：保序、去空、去重、排除首条重复，最多 100 条 / 每条 30000 字。

    与 Android ``card-core.js`` 的 ``normalizeGreetings`` 同口径；数组元素中的 ``---``
    行只是正文，不做拆分；字符串输入才按独立 ``---`` / ``===`` / ``___`` / ``———`` 行拆分。
    """
    if isinstance(value, (list, tuple)):
        source = [_greeting_text(x) for x in value]
    elif isinstance(value, str):
        source = _split_greeting_text(value)
    else:
        source = []
    primary_text = _greeting_text(primary)[:MAX_GREETING_CHARS].strip()
    seen = {primary_text} if primary_text else set()
    out: List[str] = []
    for raw in source:
        item = _greeting_text(raw)[:MAX_GREETING_CHARS].strip()
        if not item or item in seen:
            continue
        seen.add(item)
        out.append(item)
        if len(out) >= MAX_ALTERNATE_GREETINGS:
            break
    return out


def find_alternate_greetings(*sources: Any, primary: Any = "") -> List[str]:
    """依次从映射/直接值中找第一组有效别名（snake/camel/旧 greetings）并规范化。

    空数组 / 空串源继续向后回落，避免旧缓存里的空 canonical 字段压住另一处真实数据。
    """
    for src in sources:
        vals = []
        if isinstance(src, dict):
            for key in ALTERNATE_GREETING_KEYS:
                if key in src and src.get(key) is not None:
                    vals.append(src.get(key))
        elif src is not None:
            vals.append(src)
        for val in vals:
            if isinstance(val, str) and not val.strip():
                continue
            if isinstance(val, (list, tuple)) and not any(_greeting_text(x).strip() for x in val):
                continue
            out = normalize_alternate_greetings(val, primary)
            if out:
                return out
    return []


# ---------------------------------------------------------------------------
# 世界书（character_book）归一化为纯文本
# ---------------------------------------------------------------------------

def _book_text(book: Any) -> str:
    if _blank(book):
        return ""
    if isinstance(book, str):
        return _clean(book)
    if not isinstance(book, dict):
        return ""
    entries = book.get("entries")
    if isinstance(entries, list):
        parts: List[str] = []
        for e in entries:
            if not isinstance(e, dict):
                continue
            keys = e.get("keys") or e.get("key") or e.get("name") or ""
            if isinstance(keys, list):
                keys = "、".join(_clean(k) for k in keys if _clean(k))
            content = e.get("content") or e.get("entry") or e.get("text") or ""
            content = _clean(content)
            if not content:
                continue
            parts.append((_clean(keys) + "：" + content) if _clean(keys) else content)
        return "\n".join(parts)
    if isinstance(entries, str):
        return _clean(entries)
    for k in ("world_book", "worldBook", "book"):
        if not _blank(book.get(k)):
            return _clean(book.get(k))
    return ""


def _mod_worldbook_text(book: Any) -> str:
    """DIY-AI mod.worldbook[]（title/keys/content）归一化为纯文本。"""
    if _blank(book):
        return ""
    if isinstance(book, str):
        return _clean(book)
    if isinstance(book, dict):
        return _book_text(book)
    if isinstance(book, list):
        parts: List[str] = []
        for e in book:
            if not isinstance(e, dict):
                continue
            keys = e.get("keys") or e.get("key") or e.get("name") or ""
            if isinstance(keys, list):
                keys = "、".join(_clean(k) for k in keys if _clean(k))
            title = _clean(e.get("title") or "")
            content = _clean(e.get("content") or e.get("entry") or e.get("text") or "")
            if not content:
                continue
            head = " / ".join(x for x in (title, keys) if x)
            parts.append((head + "：" + content) if head else content)
        return "\n".join(parts)
    return ""


def _coerce_text(v: Any) -> str:
    """把可能是 JSON 字符串的世界书 / 提示词解析回纯文本。"""
    if _blank(v):
        return ""
    if isinstance(v, str):
        s = v.strip()
        if s and s[0] in "[{":
            try:
                decoded = json.loads(s)
                return _coerce_text(decoded)
            except Exception:
                return s
        return s
    if isinstance(v, list):
        return "\n".join(_coerce_text(x) for x in v if not _blank(x))
    if isinstance(v, dict):
        return "\n".join(_clean(f"{k}：{_coerce_text(val)}") for k, val in v.items() if not _blank(val))
    return _clean(v)


# ---------------------------------------------------------------------------
# 多 AI 槽位开关与活动视图归一化（契约 §AI 槽位）
# ---------------------------------------------------------------------------

# AI 槽位有效字段口径：name/avatar/prompt，persona 作为兼容别名（旧卡以 persona 存人设）。
_AI_SLOT_KEYS = ("name", "avatar", "prompt", "persona")


def _ai_slot_valid(a: Any) -> bool:
    """槽位是否有效：对象且 name/avatar/prompt/persona 任一非空白。

    仅带合法头像（avatar）的槽位同样视为有效，不被空白过滤误删。
    """
    if not isinstance(a, dict):
        return False
    for _k in _AI_SLOT_KEYS:
        _v = a.get(_k)
        if isinstance(_v, str) and _v.strip():
            return True
    return False


def _clean_slot(a: Any) -> Dict[str, Any]:
    """返回槽位浅拷贝，剔除纯空白字符串字段；保留既有字段（含 persona 别名与仅头像槽）。"""
    out = dict(a) if isinstance(a, dict) else {}
    for k in list(out.keys()):
        v = out[k]
        if isinstance(v, str) and not v.strip():
            out.pop(k, None)
    return out


def _normalize_rp_ais(rp: Dict[str, Any]) -> Dict[str, Any]:
    """归一化 RP 的多 AI 槽位开关与活动视图。

    - ``groupAiEnabled`` 缺省时按“存在有效额外槽位或 aiCount>1”推断启用，避免旧卡丢槽位；
    - 关闭时活动视图 ``ais=[]``、``aiCount=1``、``extraAiCount=0``；用户已填槽位迁移保留到
      ``aisDraft``，不物理删除；草稿不作为活动角色注入；
    - 开启时活动 ``ais`` 为有效槽位数组，``aiCount=1+有效额外槽位数``，``aisDraft`` 仅作最近编辑备份。

    返回新 dict，不修改入参；原始编辑数据在 raw_schema/rawJson 中另行保留。
    """
    rp = dict(rp)
    ais_in = rp.get("ais") if isinstance(rp.get("ais"), list) else []
    draft_in = rp.get("aisDraft") if isinstance(rp.get("aisDraft"), list) else None
    explicit = rp.get("groupAiEnabled")
    if explicit is None:
        try:
            ai_count = int(rp.get("aiCount") or 1)
        except (TypeError, ValueError):
            ai_count = 1
        inferred = any(_ai_slot_valid(a) for a in ais_in) or ai_count > 1
    else:
        inferred = bool(explicit)
    enabled = inferred

    active = [dict(a) for a in ais_in if _ai_slot_valid(a)]
    draft_valid = [dict(a) for a in draft_in if _ai_slot_valid(a)] if draft_in is not None else []

    # 迁移口径：草稿字段缺省（None）时把活动槽复制进草稿（旧卡备份行为，两态一致）；
    # 草稿为空列表仅在关闭态执行活动→草稿迁移，避免二次保存关闭清空活动槽后静默丢失；
    # 开启态草稿只是编辑备份，空列表不把活动槽反向灌进草稿。
    if draft_in is None and active:
        draft_valid = [dict(a) for a in active]
    elif not enabled and not draft_valid and active:
        draft_valid = [dict(a) for a in active]

    # 开启态回填：活动槽为空而草稿有有效槽时，按草稿恢复活动槽（旧卡草稿保留、活动被清空）。
    if enabled and not active and draft_valid:
        active = [dict(a) for a in draft_valid]

    # 推断开启但无任何有效槽：回退关闭态，避免空面板被误判为群像。
    if enabled and explicit is None and not active and not draft_valid:
        enabled = False

    rp["groupAiEnabled"] = enabled
    rp["aisDraft"] = [_clean_slot(x) for x in draft_valid]
    if enabled:
        rp["ais"] = [_clean_slot(x) for x in active]
        rp["aiCount"] = 1 + len(active)
        rp["extraAiCount"] = len(active)
    else:
        rp["ais"] = []
        rp["aiCount"] = 1
        rp["extraAiCount"] = 0
    return rp


def normalize_rp_ais(rp: Dict[str, Any]) -> Dict[str, Any]:
    """公开入口：归一化 RP 槽位开关与计数（供旧后台保存路径复用，避免前后端两套计数）。"""
    return _normalize_rp_ais(rp)


# ---------------------------------------------------------------------------
# 交互式开局器提取（契约 §3 优先级）
# ---------------------------------------------------------------------------

def _starter_from_obj(obj: Any) -> Optional[Dict[str, Any]]:
    if _blank(obj):
        return None
    if isinstance(obj, str):
        html = obj.strip()
        if html:
            return {"enabled": True, "title": "", "html": html, "url": "", "mode": "html"}
        return None
    if not isinstance(obj, dict):
        return None
    html = _s(obj.get("html") or obj.get("content") or obj.get("url") or "").strip()
    if not html:
        return None
    title = _clean(obj.get("title") or obj.get("name") or "")
    url = _s(obj.get("url") or "")
    mode = "url" if url and not _is_full_html_doc(html) else "html"
    # 保留整个 starter 对象：外层未知键（编辑器模式/视图状态等）与 config 内未知键
    # （customCss/customHtml/customJs/sourceHtml/customHead/structureHtml 等）不被固定白名单裁剪。
    out = dict(obj)
    out["enabled"] = bool(obj.get("enabled", True))
    out["title"] = title
    out["html"] = html
    out["url"] = url
    out["mode"] = mode
    if isinstance(obj.get("config"), dict):
        out["config"] = dict(obj["config"])
    else:
        out.pop("config", None)
    return out


def _extract_starter(raw: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    # 1) interactiveStarter / interactive_starter / starter 对象
    for k in STARTER_OBJ_KEYS:
        if k in raw:
            st = _starter_from_obj(raw[k])
            if st:
                return st
    # 2) 字符串型开局器
    for k in STARTER_STR_KEYS:
        if not _blank(raw.get(k)):
            st = _starter_from_obj(raw[k])
            if st:
                return st
    # 3) 别名 HTML 字段
    for k in STARTER_HTML_KEYS:
        if not _blank(raw.get(k)):
            st = _starter_from_obj({"html": raw[k]})
            if st:
                return st
    # 4) DIY-AI mods[i].interactiveStarter
    mods = raw.get("mods")
    if isinstance(mods, list):
        for mod in mods:
            if isinstance(mod, dict):
                st = _starter_from_obj(mod.get("interactiveStarter") or mod.get("interactive_starter"))
                if st:
                    return st
    # 5) catai data.apps.description（完整 HTML 文档）
    data = raw.get("data")
    if isinstance(data, dict):
        apps = data.get("apps")
        if isinstance(apps, dict):
            desc = _s(apps.get("description") or "")
            if _is_full_html_doc(desc):
                return {"enabled": True, "title": _clean(apps.get("name") or ""),
                        "html": desc, "url": "", "mode": "html"}
    # 6) 顶层 html 字段（完整 HTML 文档）
    top_html = _s(raw.get("html") or "")
    if _is_full_html_doc(top_html):
        return {"enabled": True, "title": "", "html": top_html, "url": "", "mode": "html"}
    return None


# ---------------------------------------------------------------------------
# 各格式归一化
# ---------------------------------------------------------------------------

def _base_capabilities(has_prompt: bool, has_worldbook: bool,
                       has_starter: bool) -> Dict[str, Any]:
    can_run = has_prompt or has_worldbook
    needs = not can_run
    warning = "仅开局展示/需补提示词" if needs else ""
    return {
        "canRunLocally": can_run,
        "hasPrompt": has_prompt,
        "hasWorldbook": has_worldbook,
        "hasInteractiveStarter": has_starter,
        "needsPrompt": needs,
        "warning": warning,
    }


def _normalize_common(raw: Dict[str, Any], *, source_format: str,
                     prompt: str, worldbook: str, opening: str,
                     greeting: str, system_prompt: str, scenario: str,
                     personality: str, example_dialogues: str,
                     post_history: str, mods: List[Any],
                     name: str, summary: str, tags: List[str], cover: str,
                     starter: Optional[Dict[str, Any]], warnings: List[str],
                     raw_json: Any,
                     alternate_greetings: Optional[List[str]] = None) -> Dict[str, Any]:
    has_prompt = bool(prompt.strip())
    has_wb = bool(worldbook.strip())
    has_starter = bool(starter and starter.get("enabled") and starter.get("html"))
    return {
        "id": "",
        "name": name or "未命名角色卡",
        "summary": summary,
        "tags": tags,
        "cover": cover,
        "sourceFormat": source_format,
        "character": {
            "prompt": prompt,
            "worldbook": worldbook,
            "opening": opening,
            "greeting": greeting,
            "alternateGreetings": list(alternate_greetings or []),
            "systemPrompt": system_prompt,
            "scenario": scenario,
            "personality": personality,
            "exampleDialogues": example_dialogues,
            "postHistoryInstructions": post_history,
        },
        "mods": mods if isinstance(mods, list) else [],
        "interactiveStarter": starter,
        "capabilities": _base_capabilities(has_prompt, has_wb, has_starter),
        "rawJson": raw_json,
        "warnings": warnings,
    }


def _norm_catai(raw: Dict[str, Any]) -> Dict[str, Any]:
    data = raw.get("data") if isinstance(raw.get("data"), dict) else {}
    apps = data.get("apps") if isinstance(data.get("apps"), dict) else {}
    mc = data.get("model_config") if isinstance(data.get("model_config"), dict) else {}

    name = _clean(apps.get("name") or apps.get("title") or raw.get("name") or "")
    desc = _s(apps.get("description") or "")
    summary_text = _clean(apps.get("summary") or apps.get("summary_text") or desc)
    prompt = _coerce_text(mc.get("pre_prompt") or mc.get("system") or "")
    worldbook = _coerce_text(mc.get("world_book") or mc.get("worldBook") or "")
    opening = _placeholder_opening(mc.get("opening_statement") or mc.get("opening") or "")
    alternate_greetings = find_alternate_greetings(
        mc, apps, data, raw, primary=opening)
    starter = _extract_starter(raw)
    tags = _tags(data.get("tags") or apps.get("tags") or raw.get("tags") or [])
    cover = _s(apps.get("cover") or apps.get("icon") or "")

    warnings: List[str] = []
    if not prompt.strip() and not worldbook.strip():
        warnings.append("该卡未下发设定提示词 / 世界书，仅可展示开局器或原页。")

    return _normalize_common(
        raw, source_format="catai",
        prompt=prompt, worldbook=worldbook, opening=opening, greeting=opening,
        system_prompt="", scenario="", personality="", example_dialogues="",
        post_history="", mods=[],
        name=name, summary=_summary(summary_text), tags=tags, cover=cover,
        starter=starter, warnings=warnings, raw_json=raw,
        alternate_greetings=alternate_greetings,
    )


def _norm_diyai(raw: Dict[str, Any]) -> Dict[str, Any]:
    mods = raw.get("mods") if isinstance(raw.get("mods"), list) else []
    mod = next((m for m in mods if isinstance(m, dict)), {})
    rp_raw = mod.get("rp") if isinstance(mod.get("rp"), dict) else {}
    rp = _normalize_rp_ais(rp_raw)
    # 归一化副本：活动 ais/aiCount/extraAiCount 镜像写进副本；raw_json 仍保留原始编辑数据。
    norm_mods: List[Any] = []
    for m in mods:
        if isinstance(m, dict):
            m_copy = dict(m)
            if isinstance(m_copy.get("rp"), dict):
                m_copy["rp"] = _normalize_rp_ais(m_copy["rp"])
            norm_mods.append(m_copy)
        else:
            norm_mods.append(m)

    name = _clean(mod.get("name") or rp.get("name") or raw.get("name") or raw.get("title")
                  or (raw.get("apps") or {}).get("name") or "")
    desc = _clean(mod.get("summary") or raw.get("summary") or raw.get("description")
                  or (raw.get("apps") or {}).get("description") or "")

    # 提示词：mod.prompt 优先（已汇总 persona/world），回落 rp.prompt；仍空再拼 persona/world。
    prompt = _coerce_text(mod.get("prompt") or rp.get("prompt") or "")
    if not prompt.strip():
        prompt_parts: List[str] = []
        for v in (rp.get("persona"), rp.get("world")):
            t = _coerce_text(v)
            if t and t not in prompt_parts:
                prompt_parts.append(t)
        prompt = "\n\n".join(prompt_parts)
    if not prompt.strip():  # 旧结构顶层字段兜底
        prompt = _coerce_text(raw.get("pre_prompt") or raw.get("system") or raw.get("personality") or "")

    worldbook = _mod_worldbook_text(mod.get("worldbook") or mod.get("worldBook")
                                    or raw.get("world_book") or raw.get("worldBook")
                                    or raw.get("character_book"))
    opening = _placeholder_opening(rp.get("opening") or mod.get("opening") or mod.get("first_mes")
                                  or raw.get("opening_statement") or raw.get("opening") or raw.get("first_mes") or "")
    ch_raw = mod.get("character") if isinstance(mod.get("character"), dict) else {}
    alternate_greetings = find_alternate_greetings(
        rp, ch_raw, mod, raw, primary=opening)
    starter = _extract_starter(raw)
    tags = _tags(mod.get("tags") or raw.get("tags") or [])
    cover = _s(mod.get("cover") or mod.get("image") or rp.get("cover")
               or (rp.get("meta") or {}).get("cover") or raw.get("cover")
               or (raw.get("apps") or {}).get("cover") or "")

    warnings: List[str] = []
    if not prompt.strip() and not worldbook.strip():
        warnings.append("该卡未下发设定提示词 / 世界书，仅可展示开局器或原页。")
    return _normalize_common(
        raw, source_format="diyai",
        prompt=prompt, worldbook=worldbook, opening=opening, greeting=opening,
        system_prompt="", scenario="", personality="", example_dialogues="",
        post_history="", mods=norm_mods,
        name=name, summary=_summary(desc), tags=tags, cover=cover,
        starter=starter, warnings=warnings, raw_json=raw,
        alternate_greetings=alternate_greetings,
    )


def _norm_tavern(raw: Dict[str, Any], spec: str) -> Dict[str, Any]:
    if spec == "tavern_v1":
        data = raw
    else:
        data = raw.get("data") if isinstance(raw.get("data"), dict) else raw
        if not data:
            data = raw

    name = _clean(data.get("name") or data.get("char_name") or "")
    description = _clean(data.get("description") or "")
    personality = _clean(data.get("personality") or data.get("persona") or "")
    scenario = _clean(data.get("scenario") or "")
    first_mes_raw = data.get("first_mes") or data.get("char_greeting") or data.get("greeting") or ""
    first_mes = _clean(first_mes_raw)
    mes_example = _clean(data.get("mes_example") or data.get("example_dialogue") or "")
    system_prompt = _clean(data.get("system_prompt") or data.get("system") or "")
    post_history = _clean(data.get("post_history_instructions") or "")
    book = data.get("character_book") or data.get("characterBook") or data.get("world_book")
    worldbook = _book_text(book)
    tags = _tags(data.get("tags") or [])
    cover = _s(data.get("cover") or data.get("icon") or "")

    # 提示词：人设 + 场景 + 描述合并进 prompt；systemPrompt 单独保留。
    prompt_parts = [x for x in (description, personality, scenario) if x]
    prompt = "\n\n".join(prompt_parts)
    opening = first_mes
    alternate_greetings = find_alternate_greetings(data, primary=first_mes_raw)
    starter = _extract_starter(raw)
    warnings: List[str] = []
    if not prompt.strip() and not worldbook.strip() and not system_prompt.strip():
        warnings.append("该卡缺少结构化设定，仅可展示开场白 / 原页。")
    return _normalize_common(
        raw, source_format=spec,
        prompt=prompt, worldbook=worldbook, opening=opening, greeting=first_mes,
        system_prompt=system_prompt, scenario=scenario, personality=personality,
        example_dialogues=mes_example, post_history=post_history, mods=[],
        name=name, summary=_summary(description), tags=tags, cover=cover,
        starter=starter, warnings=warnings, raw_json=raw,
        alternate_greetings=alternate_greetings,
    )


def _norm_html_card(raw_text: str) -> Dict[str, Any]:
    warnings = ["单文件 HTML 动态卡：未检测到结构化提示词 / 世界书，需补提示词后才能本地运行。"]
    starter = {"enabled": True, "title": "", "html": raw_text, "url": "", "mode": "html"}
    return _normalize_common(
        {}, source_format="html_card",
        prompt="", worldbook="", opening="", greeting="",
        system_prompt="", scenario="", personality="", example_dialogues="",
        post_history="", mods=[],
        name="HTML 动态卡", summary="", tags=[], cover="",
        starter=starter, warnings=warnings, raw_json={"html": raw_text},
    )


def _norm_generic(raw: Dict[str, Any]) -> Dict[str, Any]:
    name = _clean(raw.get("name") or raw.get("title") or raw.get("char_name") or "")
    description = _clean(raw.get("description") or raw.get("desc") or raw.get("简介") or "")
    personality = _clean(raw.get("personality") or raw.get("persona") or raw.get("性格") or "")
    scenario = _clean(raw.get("scenario") or raw.get("场景") or raw.get("设定") or "")
    prompt = _coerce_text(raw.get("system_prompt") or raw.get("pre_prompt") or raw.get("system") or raw.get("persona") or "")
    book = raw.get("world_book") or raw.get("worldBook") or raw.get("character_book") or raw.get("worldbook")
    worldbook = _book_text(book) or _coerce_text(book)
    opening = _placeholder_opening(raw.get("opening") or raw.get("first_mes") or raw.get("greeting") or raw.get("opening_statement") or "")
    primary_raw = raw.get("opening") or raw.get("first_mes") or raw.get("greeting") or raw.get("opening_statement") or ""
    nested_data = raw.get("data") if isinstance(raw.get("data"), dict) else {}
    nested_char = raw.get("character") if isinstance(raw.get("character"), dict) else {}
    alt_greetings = find_alternate_greetings(raw, nested_char, nested_data, primary=primary_raw)
    starter = _extract_starter(raw)
    tags = _tags(raw.get("tags") or [])
    cover = _s(raw.get("cover") or raw.get("icon") or "")
    mods = raw.get("mods") if isinstance(raw.get("mods"), list) else []
    warnings: List[str] = []
    if not prompt.strip() and not worldbook.strip():
        warnings.append("未识别到设定提示词 / 世界书，需补提示词后才能本地运行。")
    return _normalize_common(
        raw, source_format="generic_json",
        prompt=prompt, worldbook=worldbook, opening=opening, greeting=opening,
        system_prompt="", scenario=scenario, personality=personality,
        example_dialogues="", post_history="", mods=mods,
        name=name, summary=_summary(description), tags=tags, cover=cover,
        starter=starter, warnings=warnings, raw_json=raw,
        alternate_greetings=alt_greetings,
    )


# ---------------------------------------------------------------------------
# 格式识别
# ---------------------------------------------------------------------------

def detect_dict_format(raw: Dict[str, Any]) -> str:
    if not isinstance(raw, dict):
        raise CardFormatError("不是合法的 JSON 对象")
    # DIY-AI mods
    if _s(raw.get("app")) == "DIY-AI" and _s(raw.get("type")) == "mods" and isinstance(raw.get("mods"), list):
        return "diyai"
    # catai
    if isinstance(raw.get("data"), dict) and (
        isinstance(raw["data"].get("apps"), (dict, list)) or isinstance(raw["data"].get("model_config"), dict)
    ):
        return "catai"
    # Tavern V2 / V3
    spec = _s(raw.get("spec"))
    if spec == "chara_card_v2":
        return "tavern_v2"
    if spec == "chara_card_v3":
        return "tavern_v3"
    # Tavern V1：有 name 且带 first_mes/personality/scenario 等旧字段
    if any(k in raw for k in ("first_mes", "personality", "scenario", "mes_example")) and not spec:
        return "tavern_v1"
    return "generic_json"


def normalize_dict(raw: Dict[str, Any]) -> Dict[str, Any]:
    """把任意已解析的 JSON dict 归一化为内部模型；未知别名归入 generic_json。"""
    fmt = detect_dict_format(raw)
    if fmt == "catai":
        return _norm_catai(raw)
    if fmt == "diyai":
        return _norm_diyai(raw)
    if fmt in ("tavern_v1", "tavern_v2", "tavern_v3"):
        return _norm_tavern(raw, fmt)
    return _norm_generic(raw)


# ---------------------------------------------------------------------------
# 二进制解析：PNG / WebP
# ---------------------------------------------------------------------------


def _decode_chunk_object(value: Optional[bytes]) -> Optional[Dict[str, Any]]:
    """把 chunk 的 base64 值解码为 dict；非 JSON / 非对象返回 None（不抛错）。"""
    if not value:
        return None
    try:
        decoded = base64.b64decode(value)
        obj = json.loads(decoded.decode("utf-8"))
    except Exception:
        return None
    return obj if isinstance(obj, dict) else None


def _diyai_extension(obj: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    """取 Tavern V2/V3 ``data.extensions.diyai`` 完整 DIY envelope（契约 §1.1）。"""
    data = obj.get("data")
    if not isinstance(data, dict):
        return None
    ext = data.get("extensions")
    if not isinstance(ext, dict):
        return None
    env = ext.get("diyai")
    return env if isinstance(env, dict) else None


def _looks_like_diyai(obj: Dict[str, Any]) -> bool:
    return (_s(obj.get("app")) == "DIY-AI" and _s(obj.get("type")) == "mods"
            and isinstance(obj.get("mods"), list))


def _read_png_chunks(data: bytes) -> Dict[str, bytes]:
    """遍历 PNG 块，抽取 tEXt/iTXt 关键词 chara/ccv3/diyai 的原始值（未解码）。"""
    out: Dict[str, bytes] = {}
    offset = 8
    n = len(data)
    while offset + 8 <= n:
        length = int.from_bytes(data[offset:offset + 4], "big")
        if length > MAX_CHUNK_BYTES:
            raise CardFormatError("PNG chunk 长度超过上限")
        ctype = data[offset + 4:offset + 8].decode("latin-1", errors="ignore")
        chunk = data[offset + 8:offset + 8 + length]
        if ctype == "tEXt":
            key, _, value = chunk.partition(b"\x00")
            k = key.strip().lower().decode("latin-1", errors="ignore")
            if k in ("chara", "ccv3", "diyai"):
                out[k] = value
        elif ctype == "iTXt":
            # keyword\0 flag\0 method\0 lang\0 translated\0 text
            parts = chunk.split(b"\x00", 5)
            if len(parts) >= 6:
                k = parts[0].strip().lower().decode("latin-1", errors="ignore")
                if k in ("chara", "ccv3", "diyai"):
                    flag = parts[1]
                    text = parts[5]
                    if flag == b"\x01":
                        try:
                            text = zlib.decompress(text)
                        except Exception as exc:
                            raise CardFormatError("iTXt 压缩块解压失败：%s" % exc)
                        if len(text) > MAX_ZLIB_OUTPUT:
                            raise CardFormatError("iTXt 解压后大小超过上限")
                    out[k] = text
        offset += 12 + length
    return out


def _primary_from_chunks(chunks: Dict[str, bytes]) -> Tuple[Dict[str, Any], str]:
    """按契约优先级选主对象：diyai chunk > data.extensions.diyai > chara/ccv3。"""
    env = _decode_chunk_object(chunks.get("diyai"))
    if env is not None and _looks_like_diyai(env):
        return env, "diyai"
    for key in ("chara", "ccv3"):
        obj = _decode_chunk_object(chunks.get(key))
        if obj is None:
            continue
        ext_env = _diyai_extension(obj)
        if ext_env is not None and _looks_like_diyai(ext_env):
            return ext_env, "diyai"
        return obj, key
    raise CardFormatError("图片内未找到 chara / ccv3 / diyai 嵌入数据")


def _assemble_image_card(chunks: Dict[str, bytes], source_kind: str) -> Dict[str, Any]:
    """组装归一化模型；原始对象整体进 ``rawJson``，未知扩展字段不做白名单裁剪。"""
    primary, source = _primary_from_chunks(chunks)
    normalized = normalize_dict(primary)
    normalized["sourceFormat"] = source_kind
    normalized["rawJson"] = primary
    label = "PNG" if source_kind == "character_png" else "WebP"
    normalized["warnings"].append("来源：%s 内嵌角色卡（%s）" % (label, source))
    return normalized


def _parse_png(data: bytes) -> Dict[str, Any]:
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise CardFormatError("不是 PNG 文件")
    chunks = _read_png_chunks(data)
    if not chunks:
        raise CardFormatError("PNG 内未找到 chara / ccv3 / diyai 嵌入数据")
    return _assemble_image_card(chunks, "character_png")


def _parse_webp(data: bytes) -> Dict[str, Any]:
    if data[:4] != b"RIFF" or data[8:12] != b"WEBP":
        raise CardFormatError("不是 WebP 文件")
    chunks: Dict[str, bytes] = {}
    offset = 12
    n = len(data)
    while offset + 8 <= n:
        fourcc = data[offset:offset + 4].decode("latin-1", errors="ignore")
        # RIFF/WebP 块大小为小端（LE），对齐到偶数字节。
        size = int.from_bytes(data[offset + 4:offset + 8], "little")
        if size > MAX_CHUNK_BYTES:
            raise CardFormatError("WebP chunk 长度超过上限")
        body = data[offset + 8:offset + 8 + size]
        if fourcc in ("chara", "ccv3", "diyai"):
            chunks[fourcc] = body
        offset += 8 + size + (size & 1)
    if not chunks:
        raise CardFormatError("WebP 内未找到可解析的 chara / ccv3 / diyai 嵌入数据")
    return _assemble_image_card(chunks, "character_webp")


# ---------------------------------------------------------------------------
# 文件入口
# ---------------------------------------------------------------------------


def parse_card_file(path: Path) -> Dict[str, Any]:
    """读取并解析一张角色卡文件；返回归一化内部模型。

    失败时抛 :class:`CardFormatError`，调用方不得删除原文件。
    """
    path = Path(path)
    raw_bytes = path.read_bytes()
    return parse_card_bytes(raw_bytes, filename=path.name)


def parse_card_bytes(data: bytes, filename: str = "") -> Dict[str, Any]:
    """解析字节内容；filename 仅用于扩展名兜底判断。"""
    if not data:
        raise CardFormatError("空文件")
    if len(data) > MAX_IMAGE_BYTES:
        raise CardFormatError("图片超过大小上限（%d MiB）" % (MAX_IMAGE_BYTES // 1024 // 1024))
    suffix = Path(filename).suffix.lower()
    head = data[:16]

    if head[:8] == b"\x89PNG\r\n\x1a\n":
        return _parse_png(data)
    if head[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return _parse_webp(data)
    if head[:3] == b"\xff\xd8\xff":
        if _codec is None:
            raise CardFormatError("JPEG 解析模块不可用")
        raw = _codec.decode_jpeg_card(data)
        if raw is None:
            raise CardFormatError("JPEG 内未解析到角色卡元数据")
        normalized = normalize_dict(raw)
        normalized["sourceFormat"] = "character_jpeg"
        normalized["rawJson"] = raw
        return normalized
    # 文本类：JSON / HTML
    try:
        text = data.decode("utf-8-sig")
    except UnicodeDecodeError:
        text = data.decode("gb18030", errors="ignore")
    stripped = text.lstrip()
    if stripped[:1] in ("{", "["):
        try:
            obj = json.loads(text)
        except Exception as exc:
            raise CardFormatError("JSON 解析失败：%s" % exc)
        if isinstance(obj, list):
            # 兼容数组型卡：取首对象
            obj = next((x for x in obj if isinstance(x, dict)), {})
        if not isinstance(obj, dict):
            raise CardFormatError("JSON 顶层不是对象")
        return normalize_dict(obj)
    if HTML_DOCTYPE_RE.match(stripped) or "<html" in stripped[:200].lower():
        return _norm_html_card(text)
    if suffix in (".html", ".htm"):
        return _norm_html_card(text)
    raise CardFormatError("无法识别的卡片格式（既不是合法 JSON / PNG / WebP，也不是 HTML 文档）")


def extract_embedded_object(data: bytes, filename: str = "") -> Dict[str, Any]:
    """返回图片内嵌的**原始**角色卡对象（diyai envelope 或 chara/ccv3 原始 dict）。

    供旧链路回落与直传入库取原始 schema 使用；不做归一化，不裁剪未知字段。
    解析失败抛 :class:`CardFormatError`，调用方不得删除原文件。
    """
    if not data:
        raise CardFormatError("空文件")
    if len(data) > MAX_IMAGE_BYTES:
        raise CardFormatError("图片超过大小上限")
    head = data[:16]
    if head[:8] == b"\x89PNG\r\n\x1a\n":
        chunks = _read_png_chunks(data)
        primary, _ = _primary_from_chunks(chunks)
        return primary
    if head[:4] == b"RIFF" and data[8:12] == b"WEBP":
        chunks: Dict[str, bytes] = {}
        offset = 12
        n = len(data)
        while offset + 8 <= n:
            fourcc = data[offset:offset + 4].decode("latin-1", errors="ignore")
            size = int.from_bytes(data[offset + 4:offset + 8], "little")
            if size > MAX_CHUNK_BYTES:
                raise CardFormatError("WebP chunk 长度超过上限")
            body = data[offset + 8:offset + 8 + size]
            if fourcc in ("chara", "ccv3", "diyai"):
                chunks[fourcc] = body
            offset += 8 + size + (size & 1)
        primary, _ = _primary_from_chunks(chunks)
        return primary
    if head[:3] == b"\xff\xd8\xff":
        if _codec is None:
            raise CardFormatError("JPEG 解析模块不可用")
        raw = _codec.decode_jpeg_card(data)
        if raw is None:
            raise CardFormatError("JPEG 内未解析到角色卡元数据")
        return raw
    raise CardFormatError("无法识别的卡片格式（既不是合法 JSON / PNG / WebP，也不是 HTML 文档）")


# ---------------------------------------------------------------------------
# 旧详情 JSON（本库既有 schema）归一化兼容视图
# ---------------------------------------------------------------------------

def normalize_legacy_detail(detail: Dict[str, Any]) -> Dict[str, Any]:
    """把本库既有详情 JSON（``data.apps`` / ``data.model_config``）转成内部模型。

    用于服务端详情接口 / 前端统一展示；不改动既有落盘结构。
    """
    if not isinstance(detail, dict):
        raise CardFormatError("详情 JSON 不是对象")
    data = detail.get("data") if isinstance(detail.get("data"), dict) else detail
    apps = data.get("apps") if isinstance(data.get("apps"), dict) else (
        data.get("app") if isinstance(data.get("app"), dict) else data)
    mc = data.get("model_config") if isinstance(data.get("model_config"), dict) else {}
    apps = apps if isinstance(apps, dict) else {}

    name = _clean(apps.get("name") or apps.get("title") or "")
    summary = _clean(apps.get("summary") or apps.get("description") or "")
    prompt = _coerce_text(mc.get("pre_prompt") or apps.get("prePrompt") or apps.get("pre_prompt") or "")
    worldbook = _coerce_text(mc.get("world_book") or apps.get("worldBook") or apps.get("world_book") or "")
    opening = _placeholder_opening(
        mc.get("opening_statement") or mc.get("opening") or apps.get("opening") or "")
    detail_card = detail.get("card") if isinstance(detail.get("card"), dict) else {}
    detail_character = detail_card.get("character") if isinstance(detail_card.get("character"), dict) else {}
    alternate_greetings = find_alternate_greetings(
        mc, apps, data, detail_character, detail_card, detail, primary=opening)
    desc = _s(apps.get("descriptionRaw") or apps.get("description_raw") or apps.get("description") or "")
    starter = None
    if _is_full_html_doc(desc):
        starter = {"enabled": True, "title": name, "html": desc, "url": "", "mode": "html"}
    tags = _tags(apps.get("tags") or data.get("tags") or [])
    cover = _s(apps.get("cover") or apps.get("coverRemote") or "")

    normalized = _normalize_common(
        detail, source_format="legacy",
        prompt=prompt, worldbook=worldbook, opening=opening, greeting=opening,
        system_prompt="", scenario="", personality="", example_dialogues="",
        post_history="", mods=[],
        name=name, summary=_summary(summary), tags=tags, cover=cover,
        starter=starter, warnings=[], raw_json=detail,
        alternate_greetings=alternate_greetings,
    )
    return normalized


def trim_list_item(item: Dict[str, Any]) -> Dict[str, Any]:
    """列表 / 索引响应裁剪：剔除大字段，只留摘要、类型、大小、能力 flags、封面。

    详情接口再按 id 二次加载；列表响应不携带完整 descriptionRaw / rawJson /
    starter HTML / 大 worldbook / 大 prompt。
    """
    if not isinstance(item, dict):
        return item
    big_fields = (
        "descriptionRaw", "description_raw", "rawDescription", "raw_description",
        "rawJson", "prePrompt", "worldBook", "opening", "builtInCss", "bgImage",
        "bgMobile", "built_in_css", "bg_image", "bg_mobile", "interactiveStarter",
        "starter",
    )
    out = dict(item)
    for k in big_fields:
        out.pop(k, None)
    # 摘要截断，避免长 description 进列表
    if isinstance(out.get("summary"), str):
        out["summary"] = _summary(out["summary"])
    return out
