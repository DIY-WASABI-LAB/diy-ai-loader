# -*- coding: utf-8 -*-
"""爬取逻辑提示词：沉淀书库爬虫架构与规则口径，供据此修改/新增站点抓取逻辑。

不做在线 LLM 兜底抽取；这里只维护一份可在后台查看、编辑的规则提示词，
作为人工或 AI 改写爬虫逻辑时的上下文与字段口径依据。
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"
PROMPT_FILE = DATA / "crawler-prompt.json"

DEFAULT_PROMPT = """# 本地书库爬虫规则说明（据此修改爬取逻辑）

## 1. 收录类别
- cards 角色卡：角色名、作者、设定/世界书、封面、聊天参数。
- books 电子书：书名、作者、简介、分类、状态、字数、封面、章节目录与正文。
- movies 影视：片名、年份、分类、地区、演员、导演、简介、分集/播放源、封面。
- shorts 短视频：短视频名、简介、分集/播放源、封面。

## 2. 模块与阶段
- 调度入口：crawl.py（按阶段执行）、crawler_manager.py（分组/站点/分片调度）。
- 角色卡：card_web.py（站外适配器 + 通用 HTML 发现兜底）。
- 小说：novel_web.py（通用 HTML 模板识别 + 样本选择器 + 启发式）。
- 影视/短视频：movie_web.py（通用正则识别 + 样本选择器；kind=movies/short 分流）。
- 样本定位：site_samples.py（按域名学习选择器，novel/card/movie/short 四类）。
- 阶段：index（发现列表）、details（详情）、covers（封面）、chapters（小说正文）。

## 3. 抽取优先级（每条字段都按此顺序）
1. 样本选择器：该域名在站点样本里学习到的标题/作者/简介/封面/章节选择器，优先使用。
2. 通用启发式：meta/og 标签、标题标签（h1-h6）、正文容器、封面图 class 信号、链接路径片段。
3. 正则兜底：列表卡片链接、章节/分集链接、内嵌 JSON 里的封面与播放地址。
任一层取不到才落到下一层；不允许用空值覆盖已有值。

## 4. 字段口径
- title：详情主标题，去掉站点名/“最新章节”等站点后缀；为空时用列表卡片标题。
- author：作者/发布者；识别不到留空，不要填站点名或“佚名”以外的臆造值。
- description：简介/作品设定片段，保留原文，不缩写、不改写。
- cover：优先 og:image / twitter:image / 内嵌 JSON 封面；其次详情区主图。过滤 logo、头像、图标、sprite、loading、占位图、默认图、广告图、gif 占位。
- chapters/episodes：章节或分集链接，标题含“第 N 章/集/话/回/卷/节”或编号条目；URL 必须是页面真实链接，相对路径补全为绝对地址。
- sourceUrl：条目详情页真实地址；source 取站点域名。

## 5. 新增/调整一个站点的规则步骤
1. 先在后台“样本定位”粘贴一个详情页网址，复制标题、简介等片段，让系统学习该域名选择器。
2. 若站点结构特殊，在对应模块（card_web/novel_web/movie_web）补：发现链接特征、详情字段选择器、封面图定位、章节/分集链接正则。
3. 列表发现：只收指向详情页的链接，排除分类、标签、作者、搜索、排行、翻页等导航链接；同站同域校验。
4. 封面：主图优先；父容器 class/alt 含 cover/book/pic/thumb/poster/info 加权；推荐位通用图不要挂到具体条目。
5. 改完用该站点少量条目验证：标题、简介、封面、章节/分集是否齐全，再批量跑。

## 6. 边界与禁止事项
- 只抽取页面上真实存在的内容；不生成剧情、不编造条目、不补不存在的章节。
- 条目链接必须来自页面真实 <a href> 或内嵌 JSON，禁止拼接臆造地址。
- 封面/图片要做 scheme、域名、私网/回环地址校验；非图片字节不落盘。
- 失败要可回退：选择器未命中走通用启发式；请求失败（429/超时/5xx）记日志并跳过，不污染已有索引。
- 加密 HLS（#EXT-X-KEY 非 NONE）不解密；fMP4(.m4s) 直拼兼容性受限，按现有边界处理。

## 7. 日志与进度
- 抓取日志：logs/crawl.log；样本学习日志：logs/site-samples.log。
- 进度文件：data/progress-*.json；发现/上架索引：data/<kind>-web.json、data/<kind>-index.json。
"""


def load_prompt() -> str:
    try:
        obj = json.loads(PROMPT_FILE.read_text(encoding="utf-8"))
        if isinstance(obj, dict) and isinstance(obj.get("prompt"), str):
            return obj["prompt"]
    except Exception:
        pass
    return DEFAULT_PROMPT


def save_prompt(text: str) -> bool:
    DATA.mkdir(parents=True, exist_ok=True)
    PROMPT_FILE.write_text(
        json.dumps({"prompt": str(text or "")}, ensure_ascii=False, indent=1),
        encoding="utf-8",
    )
    return True
