#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
#163 卡片 HTML 设定抽取共享模块。

口径（与任务锁定一致）：
- 只做离线库本地；开场白/问题不走本模块，仍由 cleanOpening/cleanQuestions 链处理。
- 既有结构化字段（pre_prompt/world_book）非空优先保留，HTML 抽取只补空，不覆盖人工字段。
- 无明确区块标题/标签时保守留空，状态标 unknown；禁止把整页正文当设定硬拼。
- 噪音容器（表单/导航/按钮/脚本/样式/注释/链接/图片/音频/视频/水印/玩法阶段）一律剔除。

本模块不写任何原始详情 JSON；产出纯数据 dict，由调用方决定落盘方式。
"""
import re
import html as _html
from html.parser import HTMLParser

RAW_KEYS = ("descriptionRaw", "description_raw", "rawDescription", "raw_description",
            "descriptionHTML", "description_html", "descriptionHtml", "rawHTML", "raw_html")

# ---------------- 词表 ----------------

# 世界书类区块标题（命中归入 worldBook）
WORLD_HEADINGS = (
    "世界观", "世界书", "九州志", "世界设定", "世界背景", "背景故事", "故事背景",
    "大陆", "年代背景", "时代背景", "势力分布", "地理",
)
# 人设类区块标题（命中归入 prePrompt）
PERSONA_HEADINGS = (
    "人设", "角色介绍", "角色设定", "女主介绍", "男主介绍", "人物介绍", "人物设定",
    "性格", "外貌", "外观", "身份", "背景", "种族", "姓名", "年龄", "关系", "人际",
    "其他设定", "详细设定", "补充设定", "特殊设定", "能力", "体质", "弱点",
)
# 噪音区块标题（整段剔除，直到下一个标题）
NOISE_HEADINGS = (
    "玩法", "核心玩法", "提示", "小提示", "警告", "阶段", "进化链", "发展阶段",
    "任务", "奖励", "提升方式", "能量消耗", "剩余点数", "输入格式", "格式",
    "复制", "剪贴板", "下载", "登录", "注册", "作者", "版本", "更新时间",
    "标签", "热度", "评分", "示例", "对话", "开场白", "问题", "自定义", "主角自定义",
    "开局场景", "初始势力", "初始角色", "天赋", "魂宠", "品质", "数值", "好感度",
    "防失忆", "使用方法", "开局三步", "换人", "清空重来", "视角切换", "玩法提示",
    "选择", "道路", "包厢", "舞台", "开局剧情", "玩家自定义", "自定义剧情", "剧情选择",
)

# 世界书类条目标签
WORLD_LABELS = (
    "世界观", "世界书", "九州志", "背景故事", "故事背景", "世界设定", "世界背景",
    "时代背景", "年代", "地理", "势力", "大陆", "世界规则", "设定资料",
)
# 人设类条目标签
PERSONA_LABELS = (
    "人设", "性格", "性格特点", "特质", "特点", "喜好", "立场", "弱点", "致命弱点",
    "态度", "对你的态度", "外貌", "外观", "外貌特征", "外貌描述", "外貌身材",
    "身材", "容貌", "衣着", "身高", "身量", "身份", "姓名", "全名", "年龄", "性别",
    "种族", "血脉", "能力", "特殊能力", "体质", "智力", "灵根", "修为", "等阶",
    "身世", "出身", "经历", "家族秘闻", "人际关系", "关系", "简介", "爱好", "雷点",
)
# 噪音条目标签（条目级剔除）
NOISE_LABELS = (
    "玩法", "提示", "警告", "任务", "奖励", "阶段", "消耗", "点数", "输入", "格式",
    "复制", "下载", "标签", "热度", "评分", "作者", "版本", "开场白", "问题", "示例",
    "对话", "已选择", "初始", "天赋", "好感", "数值", "规则说明", "使用方法",
)

SKIP_TAGS = {
    "script", "style", "form", "nav", "button", "select", "textarea", "option",
    "label", "svg", "a", "video", "audio", "noscript",
    "iframe", "header", "footer", "figure", "picture", "toast",
}
# 空元素（无闭合标签）：不得计入 skip 深度，否则会吞掉后续全部内容
VOID_TAGS = {"img", "input", "source", "br", "hr", "meta", "link", "area",
             "base", "col", "embed", "track", "wbr"}
HEADING_TAGS = {"h1", "h2", "h3", "h4", "h5", "h6"}
BLOCK_TAGS = {"p", "li", "td", "th", "summary", "div", "section", "article", "dt", "dd", "details"}
INLINE_BOLD = {"strong", "b"}

# 行内噪音/占位/水印正则
NOISE_LINE_RES = (
    r"请输入", r"请填写", r"placeholder", r"点击.*(按钮|骰子|随机)", r"骰子", r"随机生成",
    r"已选择", r"复制下方", r"剪贴板", r"下载地址?", r"登录", r"注册",
    r"作者\s*[:：]", r"更新于", r"更新时间", r"热度", r"评分", r"生成器", r"万能生成",
    r"本页面采用", r"tab-", r"请选择", r"初始势力", r"初始角色",
    r"展开查看", r"展开全部", r"查看全部", r"填完点", r"粘贴进聊天框", r"生成档案",
    r"档案已生成", r"已选这条", r"点开可看", r"自定义剧情", r"时间线互相独立",
    r"按钮生成", r"粘贴到聊天",
    # 页脚水印 / 站点外壳 / 模型建议
    r"©", r"本地书库", (r"AI[ \t]*" + "\u98ce\u6708"), r"无赞助", r"网页使用此卡", r"本卡生成", r"信息已成功复制",
    r"一键复制", r"复制配置", r"复制角色资讯", r"模型建议", r"记忆调到", r"记忆推荐",
    r"适配\s*[:：]", r"gemini", r"claude", r"请不要将复制", r"PA1",
    r"已成功复制", r"复制成功", r"信息已成功", r"载入粘贴板", r"粘贴板",
    r"已成功刻印", r"刻印档案",
    # 等级/数值表机械行
    r"Level\s*\d", r"SYSTEM LEVEL",
    # #163b 复核新增：UI 外壳 / 表单模板 / 奖励档位 / 编辑器提示
    r"点击图片放大", r"实时同步", r"右侧预览", r"预览将在", r"预览在此", r"实时显示",
    r"选择开场白", r"选择开局场景", r"示例对话", r"示例\s*[:：]",
    r"粘贴至", r"复制粘贴", r"右上角齿轮", r"人物设定预览", r"配置预览",
    r"信息预览区", r"请将User", r"叙事人称", r"点击卡片切换",
    r"通关奖励", r"专属奖励", r"高危区域", r"征服难度", r"品质\s*[:：]",
    r"尚未选择", r"尚未生成", r"未填写", r"未设定", r"未选择开场白",
    # 填写引导句 / 记忆区 UI 标签（裸「记忆区」不剥，避免误伤 mod 引用句）
    r"自由填写", r"记录已完成的剧情", r"记录实际发生的变化", r"记录尚未揭晓",
    r"长期记忆", r"短期记忆", r"剧情记忆",
    r"填写姓名", r"预览并复制", r"一键全选", r"粘贴到右侧", r"请在上方填写",
    r"已自动复制", r"^必填$", r"点击/长按",
    # 作者模型调优备注（非设定）
    r"推荐\s*0?\.?\d", r"记忆调", r"哈基米", r"切\s*flash", r"刷新网页",
    r"破甲", r"减消耗", r"减少消耗",
    # #164b 复核新增：模板壳 / 功能网格 / 页码碎片 / 复制填表单引导
    r"暂未选择", r"第\s*\d+\s*/\s*\d+\s*页",
    r"点击关键词", r"一次复制全部", r"已复制",
    r"粘贴到对话框", r"填好你的角色", r"完善下方信息", r"快去聊天框粘贴",
    r"每次随机展示", r"选择以下高级功能", r"扩展您的创作能力",
    r"你怎么玩", r"操作方式", r"你在玩什么",
    r"点击复制，将人物设定", r"粘贴到自定义配置", r"请粘贴到对话框",
    r"【开始",
    # #168 表单操作引导 / 预览壳 / 作者备注（非设定正文）
    r"粘贴", r"复制后", r"复制框内", r"手动复制", r"自动复制",
    r"Ctrl\+[AC]", r"全选下方", r"复制设定", r"复制角色卡", r"复制信息", r"复制纯文本",
    r"一键复制", r"可直接粘贴", r"可直接复制", r"可直接用于游戏", r"档案可编辑",
    # 复制/粘贴必须带明确 UI 目标，避免误伤正文中“复制到身边/复制体”等能力描述
    r"复制到\s*(?:AI|对话|聊天|提示词|前置词|配置|自定义|世界书|下方|上方|右侧|游戏|作品|梦境|角色档案)",
    r"复制给\s*(?:AI|任何|任一|任\b|对话|聊天)",
    r"角色卡预览", r"档案预览", r"预览框", r"预览区", r"等待填写后自动生成",
    r"预览会根据", r"预览会随", r"内容会根据你的填写实时变化", r"下方预览",
    r"实时更新 · 直接复制", r"此处的设定将作为游戏开始的依据", r"近照粘贴处",
    r"请各位友友", r"支持一下新作", r"有建议或者问题", r"玩家反馈", r"还有很多要学",
    r"不知道现在啥模型好用",
    # #170 表单填写引导 / 预览操作短句（整行纯 UI 引导，非设定正文）
    r"请长按上方", r"长按下方文本框", r"点击图案复制", r"请复制以下内容", r"复制上方内容",
    r"复制并开始游戏", r"一键预览", r"此处填写势力介绍", r"请在左侧填写", r"在此填写",
    r"填写表单内容", r"填写你的详细信息", r"填写你的开局档案", r"填写你的咸鱼档案",
    r"填写你的灵根", r"填写你的身份", r"请认真填写", r"请先填写", r"请先选择一个开局",
    r"请点击填写", r"请开始填写", r"请为你的角色填写", r"简单填写", r"返回不会清空填写内容",
    r"玩家档案与偏好填写", r"主角信息填写", r"学籍卡填写", r"你的角色尚未保存",
    r"点击或填写上方信息", r"填写上方信息", r"汇总当前填写的信息", r"请完成上述配置",
    r"点击「一键预览」", r"填写表单", r"点击\s*生成信息", r"在此处实时预览", r"在此预览",
    r"角色信息将在此处", r"填写须知", r"生成后请在聊天框",
    # #171 作者模型推荐 / Token 调试 / 技术实现备注（非设定正文）
    r"Token 消耗", r"减少 Token", r"推荐配置", r"建议调到", r"Checkbox Hack",
    r"开启VPN", r"GitHub部署", r"计算规则", r"全链路", r"接入创建校验", r"回填与重置",
    r"要色色就用", r"基于HTML5", r"JavaScript构建",
)
# #169 纯占位壳 / 图谱节点提示：仅在剥除壳词后剩余有效文字不足时整块丢弃，避免误杀夹带真实设定的混合块
SHELL_PHRASE_RE = re.compile(
    r"等待填写|等待输入|正在等待输入|尚未输入完整|个人信息未设置|当前未选择|婚书尚待填写|"
    r"未输入外貌|未输入额外|点击图谱|节点展开|展开详细介绍|"
    r"点击「查看」载入|点击查看|点击骰子|查看」载入")
NOISE_LINE_RE = re.compile("|".join(NOISE_LINE_RES), re.I)
# 裸 HTML 属性碎片：div class="…"> / href="…" target="_blank"> / data-tooltip="…">
ATTR_FRAG_RE = re.compile(r'class\s*=|style\s*=|href\s*=|data-tooltip\s*=|target\s*=|data-\w+\s*=|\)\s*["\']?\s*>')
ATTR_FRAG_VAL_RE = re.compile(
    r'\w+\s*=\s*"[^"]*"|\w+\s*=\s*\'[^\']*\'|\)\s*["\']?\s*>'
    r'|["\']?\s*data-\w+\s*[=\w\s-]*\s*>?'
    r'|["\']\s*>')


def _strip_attr_fragments(text: str) -> str:
    return ATTR_FRAG_VAL_RE.sub("", text)

# 纯占位值：整条无有效内容
PLACEHOLDER_BODY = {"", "无", "暂无", "无。", "未填写", "尚未选择", "未设定", "未选择",
                     "—", "-", "——", "未知", "未描述", "待定", "未填", "未写", "未设置", "未选",
                     "无 / 暂无", "暂无。", "？？？", "???",
                     "完全未知", "未命名", "未输入", "尚未输入", "选填", "必填", "非必填",
                     "未选）", "（选填）", "（必填）",
                     "等待填写设定", "等待填写信息", "等待填写...", "等待输入...", "正在等待输入...",
                     "尚未设置", "个人信息未设置", "当前未选择", "未命名旅人", "未命名主角",
                     "未命名男配", "未命名角色", "未命名守护灵", "USER，待输入",
                     # #170 独立空标签壳 / 纯表单生成占位（仅整行精确命中）
                     "待补充", "尚未描述", "尚未抽取", "尚未定义", "尚未确定", "尚未公开",
                     "尚未收容", "尚未选定", "尚未挑选", "尚未测定", "尚未设计", "尚未积累",
                     "等待生成...", "等待录入...", "等待录入数据...", "等待档案生成...",
                     "等待数据输入...", "等待数据生成...", "等待数据录入...", "等待数据接入...",
                     "等待数据注入...", "等待配置生成...", "等待配置...", "等待登记...",
                     "等待创建...", "等待设定...", "等待填入信息…", "等待填入信息...",
                     "等待录入身份信息...", "等待生成人物信息", "等待你的思索...",
                     "档案待生成...", "等待生成你的人设卡...", "等待生成你的秘密档案...",
                     "[等待填写信息...]", "[待玩家填写]", "[待您填写]", "[待填写]",
                     "[等待配置生成...]", "[等待数据输入...]", "[等待数据录入...]",
                     "[等待生成配置...]", "[等待剧情选择...]", "[等待指令... 内容将在此处生成]",
                     "（自行填写）", "(自行填写)", "由玩家填写", "自行填写", "本人填写", "考生填写",
                     "可填写", "可召唤人物预览", "填写须知", "人物填写", "基础信息填写"}
# 花名册/奖励档位行（NPC 表格，非人设设定）
ROSTER_RE = re.compile(r"品质\s*[:：]|征服难度|专属奖励|通关奖励|奖励\s*[:：]\s*[0-9¤]|高危区域")
# 抽卡档位表：传说（5%）史诗（15%）…
RARITY_RE = re.compile(r"(?:传说|史诗|稀有|精良|优秀|普通)\s*[（(]\s*\d+\s*%")
# 表单模板变量：{{ player.statSpeed }} / {{ profileExtra.appearance }}
# 注意：标准 RP 占位符 {{user}} {{char}} {{mood}} 属于正文，不能剔除。
_TEMPLATE_VAR_RE = re.compile(r"\{\{\s*([^}]*?)\s*\}\}")
_SINGLE_VAR_RE = re.compile(r"\{\s*([^{}]{1,12}?)\s*\}")
_DOLLAR_VAR_RE = re.compile(r"\$\{\s*([^}]*?)\s*\}")
_TEMPLATE_CAMEL_RE = re.compile(r"[a-z][A-Z]")
# 未解析 JS 代码构造 / HTML 注释箭头：=>、.map/.join/.length、selectedXxx、<!-- -->、JS 块注释 {/* */}
_JS_EXPR_RE = re.compile(r"\b=>\b|\.map\(|\.join\(|\.length\b|selected[A-Z]\w*|function\s*\(|<!--|-->|\{/\*|\*/}")
# 孤立图片文件名占位：光翼展开.jpg / 猫猫暗中磨刀.jpg] / （百合...早餐.JPG）
_IMG_FILE_RE = re.compile(r"[^\s，。；、（）()【】\[\]「」“”'’]+?\.(?:jpg|jpeg|png|gif|webp)\]?", re.I)
# 纯预览/复制 UI 壳词：命中后需再看剥除壳词后的残差有效文字，不足才整块丢弃
PREVIEW_SHELL_RE = re.compile(
    r"实时预览|信息预览|人物信息预览|角色信息预览|角色预览|设定预览|档案预览|身份卡预览|身份数据预览|"
    r"数据预览|视觉预览|封面预览|预览区|预览框|预览内容|预览信息|预览结果|预览加载|加载预览|生成预览|"
    r"正在生成预览|正在加载预览|预览中|PREVIEW|LIVE PREVIEW|预览\s*\d*\s*字|"
    r"复制区|复制文本|复制玩家信息|复制你的角色信息|复制主角设定|复制完整设定|复制完整配置|复制资料|"
    r"复制契约|复制档案|复制身份卡|复制开局|复制学生手册|复制设定|复制角色|复制技能|复制能力|"
    r"复制队友|复制目标|复制丸|纯文本复制|可编辑|长按复制|全选复制|点击复制|复制内容|开局复制|"
    r"信息预览与复制|人物信息预览与复制|预览/复制|自定义·复制|"
    # #170 纯预览标签（残差 <6 才整块丢弃，保护夹带真实人设的混合块）
    r"设定卡预览|人设预览|人物卡预览|人物预览|角色形象预览|自定义模板预览|镜面预览|头像预览|"
    r"导入内容预览|生成内容预览|生成结果预览|完整预览|家庭单元详情预览|关系网预览|身份令牌预览|"
    r"小剧场预览|阶段预览|契约预览|天书预览|卡片预览|档案卡预览|预览导出|剧本预览|实时信息", re.I)
# 填写进度计数 / 预览字数计数 UI：已填写 0 / 18 项、Prompt 预览 0 字
COUNTER_UI_RE = re.compile(r"已?填写\s*\d+\s*[/／]\s*\d+\s*项|预览\s*\d+\s*字|信息已填写\s*\d+")
# #171 Material 图标 slug / 纯小写蛇形标识符：arrow_back / more_vert / done_all
ICON_SLUG_RE = re.compile(r"^[a-z][a-z0-9]*(?:_[a-z0-9]+)+$")
# #171 空尾标签行：纯标签 + 冒号、正文为空（长引导句/混合前缀不在此列）
EMPTY_LABEL_TAIL_RE = re.compile(
    r"^(?:性别|年龄|身高|体重|属性|性格|体力|羁绊|悟性|魅力|仙缘|外貌|身份|种族|叙事|格调|"
    r"基调|额外背景|开场|关联角色|汤|体质|特质|喜好|立场|身材|容貌|衣着|出身|经历|简介|爱好|"
    r"弱点|关系|人际|姓名|全名|称号)[：:]\s*$")
# #171 方括号占位 token 整行：[玩家自定义…]/[您的姓名]/[等待…]/[分析中...]
_PLACEHOLDER_CORE = (
    r"(?:玩家自定义[^]]*|由你自拟|您的姓名|您的性别|您的年龄|你的名字|等待[^]]*|"
    r"数据部分可见|分析中[^]]*|未记录|默认女性|信号丢失区域|"
    r"姓名|年龄|身高|性别|体重|外貌描述|性格描述|外貌|性格|职业|身份|昵称|称号|出身|经历|爱好|种族|三围|你|她|主角|"
    r"[^\]]{0,12}(?:等|示例|占位|自拟|默认|填写|参考|自定义)[^\]]*)")
BRACKET_PLACEHOLDER_RE = re.compile(r"^\[\s*" + _PLACEHOLDER_CORE + r"\s*\]$")
BODY_PLACEHOLDER_RE = re.compile(r"^\s*" + _PLACEHOLDER_CORE + r"\s*$")


def _is_unresolved(inner: str) -> bool:
    if not inner:
        return True
    if "." in inner or "_" in inner:
        return True
    if _TEMPLATE_CAMEL_RE.search(inner):
        return True
    if re.fullmatch(r"[\u4e00-\u9fff]{4,}", inner):
        return True
    return False


def _strip_unresolved_template(line: str) -> str:
    """剥掉未解析表单字段模板；标准 RP 占位符 {{user}}/{{char}} 原样保留。
    单花括号 {玩家名称} 同口径处理；2–3 字中文昵称别名（{琳香}）保留。"""
    def repl(m):
        return "" if _is_unresolved(m.group(1).strip()) else m.group(0)
    line = _TEMPLATE_VAR_RE.sub(repl, line)
    line = _SINGLE_VAR_RE.sub(repl, line)
    line = _DOLLAR_VAR_RE.sub("", line)  # JS 插值一律未解析，直接剥除
    line = re.sub(r"\$\s*", "", line)  # 残留孤立 $
    line = re.sub(r"\s*[一-龥]{2,8}[:：]\s*$", "", line)  # 行尾空标签
    return line


def _has_unresolved_template(line: str) -> bool:
    hits = list(_TEMPLATE_VAR_RE.finditer(line)) + list(_SINGLE_VAR_RE.finditer(line))
    if _DOLLAR_VAR_RE.search(line):
        return True
    return any(_is_unresolved(m.group(1).strip()) for m in hits)
# 纯符号/装饰行（无汉字、字母、数字）：▼ ✅ 🌍 ◇◆ ─ ✟ ─
SYMBOL_ONLY_RE = re.compile(r"^[\W_]+$")
# 标签裸词 + 尾挂占位：种族类型 未选择
LABEL_PLACEHOLDER_TAIL_RE = re.compile(r"^\S{2,10}\s+未选择$")
# 阶段编号碎片行：1 / 正常阶段 / 2 / 暧昧阶段 / 3 / 突破阶段
STAGE_FRAG_RE = re.compile(r"^\s*(?:\d+\s*[/／]\s*){2,}")
# 章节索引标签行：IDENTITY / 03、ARCHIVE / 01
SECTION_TAG_RE = re.compile(r"^\s*[A-Za-z][A-Za-z /]{1,18}\s*\d{1,2}\s*$")
# 多标签行（≥3 个冒号）；用于识别「性别： 年龄： 外貌：」这类空模板
_MULTI_LABEL_RE = re.compile(r"[：:]")
# 阶段编号内联碎片：1 / 正常阶段 / 2 / 暧昧阶段 / 3 / 突破阶段
STAGE_TOKEN_RE = re.compile(
    r"\s*\d+\s*[/／]\s*(?:正常阶段|暧昧阶段|突破阶段|发展阶段|进化阶段|好感度档位|阶段|结局)")
# 孤立阶段标签行 / 纯数字碎片行
STAGE_LABEL_RE = re.compile(r"^(?:正常|暧昧|突破|发展|进化|好感度)?阶段$|^好感度档位$|^进化链$|^结局$")
ORPHAN_NUM_RE = re.compile(r"^\d{1,3}$")
TIME_ONLY_RE = re.compile(r"^(运行时间|运行时长|计时器)[:：]?\s*\d{1,2}:\d{2}(?::\d{2})?$|^\d{1,2}:\d{2}(?::\d{2})$")
LABEL_RE = re.compile(r"^\s*(?:【|\[)?\s*([^：:<>【】\[\]，,。]{1,20}?)\s*(?:】|\])?\s*[：:]\s*(.*)$", re.S)


def _norm_body(b: str) -> str:
    return b.strip().strip("[]【】（）() \t")


def _strip_lead_sep(s: str) -> str:
    """剥除行首残留的冒号 / 项目符号 / 破折号 / emoji / 下划线，再做占位判定。"""
    return re.sub(r"^[^\u4e00-\u9fffA-Za-z0-9]+", "", s.strip()).strip()


def _is_placeholder_or_guidance(b: str) -> bool:
    nb = _norm_body(b)
    if nb in PLACEHOLDER_BODY or nb in {"[待填写]", "[待定]", "[未选择]", "____", "___", "……"}:
        return True
    nb2 = _strip_lead_sep(nb)
    if nb2 in PLACEHOLDER_BODY:
        return True
    # 正文以占位/待填前缀开头（容忍尾部残留的下一标签词）
    if re.match(r"^(待填写|待输入|等待输入|等待填写|等待选择|待定|未选择|未填写|未设定|未设置|尚未设置|未描述|未知|未填|未写|未选|未命名|未输入|尚未输入|完全未知|个人信息未设置|当前未选择|婚书尚待填写|暂无|——+|____+|……)", nb):
        return True
    # #170 独立空标签壳 / 纯生成占位前缀（窄口径：等待类仅限配置/录入/生成等壳动词，
    # 不覆盖「等待真实会面/等待发现/等待站队」等剧情状态句）
    if re.match(r"^(待补充|尚未抽取|尚未描述|尚未定义|尚未确定|尚未公开|尚未收容|尚未选定|尚未挑选|尚未测定|尚未设计|尚未积累|"
                r"等待生成|等待录入|等待档案|等待数据|等待配置|等待登记|等待创建|等待设定|等待填入|等待读取|"
                r"等待系统录入|等待云端|等待命谱|等待识海|等待仙缘|等待同步信息|等待填入信息|"
                r"正在等待数据|正在等待录入|等待生成你的)", nb2):
        return True
    if re.match(r"^[（(]", b):
        return True
    if re.search(r"推荐\s*\d|可以不写|自选|体验不是很好|欢迎交流|人物设定示例", b):
        return True
    return False


def _multi_label_empty(text: str) -> bool:
    """≥3 个标签冒号，且每个标签后的正文都为空/占位/填写引导，才判定为空模板行。

    按「标签：」片段切分，正文取两标签之间的文字，避免把下一个标签词误判为正文。
    """
    marks = list(re.finditer(r"([^：:]{1,20}?)[：:]", text))
    if len(marks) < 2:
        return False
    bodies = []
    for i, m in enumerate(marks):
        end = marks[i + 1].start() if i + 1 < len(marks) else len(text)
        bodies.append(text[m.end():end].strip())
    return all(_label_body_emptyish(b) for b in bodies)


def _label_body_emptyish(b: str) -> bool:
    if re.fullmatch(r"【[^】]{1,12}】|\[[^\]]{1,12}\]", b.strip()):
        return True
    if _is_placeholder_or_guidance(b):
        return True
    # 正文剥除未解析模板变量后已无任何真实文字（纯 var/符号壳），按空正文处理
    stripped = _strip_unresolved_template(b)
    if not re.search(r"[\u4e00-\u9fffA-Za-z0-9]", stripped):
        return True
    return False

MAX_PRE = 4000
MAX_WB = 4000
MIN_HIT_CHARS = 12


def _clean_text(s: str) -> str:
    s = _html.unescape(str(s or ""))
    # 字面转义序列归一化：\n \r \t 为空白，\" \' 还原引号，\uXXXX 解码
    s = s.replace("\\n", " ").replace("\\r", " ").replace("\\t", " ")
    s = s.replace('\\"', '"').replace("\\'", "'")
    s = re.sub(r"\\u([0-9a-fA-F]{4})", lambda m: chr(int(m.group(1), 16)), s)
    s = re.sub(r"<[^>]+>", " ", s)  # 残留标签（含转义后还原的 img）
    s = re.sub(r"[（(]\s*[）)]", "", s)  # 剥占位符后留下的空括号
    s = s.replace("**", "").replace("`", "")  # Markdown 加粗/代码标记
    s = s.replace("##", "")  # Markdown 标题井号（行内残留一并剥）
    s = re.sub(r"^#{1,6}\s*", "", s)
    s = re.sub(r"\s+", " ", s).strip()
    s = re.sub(r"[▼▲▼▶▷\s]+$", "", s).strip()
    return s


def detail_parts(obj):
    """兼容详情 JSON 的 data.apps / data.app / 顶层 apps；返回 (app, model_config)。"""
    if not isinstance(obj, dict):
        return {}, {}
    data = obj.get("data") if isinstance(obj.get("data"), dict) else obj
    app = data.get("apps") if isinstance(data.get("apps"), dict) else (
        data.get("app") if isinstance(data.get("app"), dict) else data)
    mc = data.get("model_config") if isinstance(data.get("model_config"), dict) else (
        obj.get("model_config") if isinstance(obj.get("model_config"), dict) else {})
    return app if isinstance(app, dict) else {}, mc if isinstance(mc, dict) else {}


def pick_html(app: dict) -> str:
    for k in RAW_KEYS:
        v = app.get(k)
        if isinstance(v, str) and v.strip():
            return v
    desc = app.get("description")
    return desc if isinstance(desc, str) else ""


def looks_html(s: str) -> bool:
    t = str(s or "").lstrip().lower()
    if t.startswith("<!doctype html") or t.startswith("<html") or ("<body" in t and "</" in t):
        return True
    return bool(re.search(r"<(style|div|section|main|article|table|ul|ol|p|h[1-6]|details)\b", t, re.I)) \
        and bool(re.search(r"</[a-z][^>]*>", t, re.I))


def _match_any(text: str, vocab) -> str:
    for v in vocab:
        if v and v in text:
            return v
    return ""


def classify_heading(text: str):
    t = _clean_text(text)
    if not t:
        return None, ""
    hit = _match_any(t, NOISE_HEADINGS)
    if hit:
        return "noise", hit
    hit = _match_any(t, WORLD_HEADINGS)
    if hit:
        return "world", hit
    hit = _match_any(t, PERSONA_HEADINGS)
    if hit:
        return "persona", hit
    return None, ""


def classify_label(label: str):
    t = _clean_text(label)
    if not t:
        return None, ""
    hit = _match_any(t, NOISE_LABELS)
    if hit:
        return "noise", hit
    hit = _match_any(t, WORLD_LABELS)
    if hit:
        return "world", hit
    hit = _match_any(t, PERSONA_LABELS)
    if hit:
        return "persona", hit
    return None, ""


class _Extractor(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.skip = 0
        self.heading_family = None
        self.heading_hit = ""
        self._head_buf = []
        self._in_heading = False
        self._cur = None  # {"text": [], "bold": []}
        self._bold = 0
        self.persona_lines = []
        self.world_lines = []
        self.persona_src = []
        self.world_src = []
        self.noise_blocks = 0

    # -- helpers --
    def _flush_block(self):
        if not self._cur:
            return
        text = _clean_text(" ".join(self._cur["text"]))
        self._cur = None
        text = _clean_text(STAGE_TOKEN_RE.sub(" ", text))
        if not text:
            return
        if re.match(r"^(?:https?:)?//|^www\.|^<img", text, re.I):
            self.noise_blocks += 1
            return
        if NOISE_LINE_RE.search(text):
            self.noise_blocks += 1
            return
        # #170 填写进度计数 / 预览字数计数 UI（已填写 0 / 18 项、预览 0 字）
        if COUNTER_UI_RE.search(text):
            self.noise_blocks += 1
            return
        # #171 纯图标标识符 slug / 方括号占位 token / 空尾标签行
        stripped171 = _strip_lead_sep(text)
        after_colon = re.split(r"[：:]", stripped171, maxsplit=1)
        label171 = after_colon[0] if len(after_colon) == 2 else ""
        body171 = _strip_lead_sep(after_colon[1]) if len(after_colon) == 2 else stripped171
        body171 = body171.strip("[]【】()（）")
        body171_short = len(re.findall(r"[\u4e00-\u9fffA-Za-z0-9]", body171)) <= 16
        label171_short = len(re.findall(r"[\u4e00-\u9fffA-Za-z0-9]", label171)) <= 12
        if ICON_SLUG_RE.match(text) or BRACKET_PLACEHOLDER_RE.match(stripped171) \
                or (label171_short and body171_short and BODY_PLACEHOLDER_RE.match(body171)) \
                or EMPTY_LABEL_TAIL_RE.match(stripped171):
            self.noise_blocks += 1
            return
        # 纯预览/复制 UI 标签块：剥除壳词后剩余有效文字不足，整块丢弃（保护含“复制/预览”的真实设定）
        if PREVIEW_SHELL_RE.search(text):
            residual = _clean_text(PREVIEW_SHELL_RE.sub("", text))
            if len(re.findall(r"[\u4e00-\u9fffA-Za-z0-9]", residual)) < 6:
                self.noise_blocks += 1
                return
        # 纯占位壳/图谱提示块：剥除壳词后剩余有效文字不足，整块丢弃
        if SHELL_PHRASE_RE.search(text):
            if re.fullmatch(r"[（(][^）)]*[）)]", text):
                self.noise_blocks += 1
                return
            residual = _clean_text(SHELL_PHRASE_RE.sub("", text))
            if len(re.findall(r"[\u4e00-\u9fffA-Za-z0-9]", residual)) < 6:
                self.noise_blocks += 1
                return
        if ROSTER_RE.search(text) or STAGE_FRAG_RE.match(text) or SECTION_TAG_RE.match(text):
            self.noise_blocks += 1
            return
        if STAGE_LABEL_RE.match(text) or ORPHAN_NUM_RE.match(text):
            self.noise_blocks += 1
            return
        # 未解析 JS 表达式 / 模板串 / HTML 注释箭头（脚本残留，非设定正文）
        if _JS_EXPR_RE.search(text):
            self.noise_blocks += 1
            return
        # 多标签空模板行：性别： 年龄：… 外貌： 性格：（各标签正文全空/占位）
        if _multi_label_empty(text):
            self.noise_blocks += 1
            return
        # 孤立图片文件名占位：剥除 token 与空括号，剩余有效文字不足再整行丢弃
        if _IMG_FILE_RE.search(text):
            stripped = _clean_text(_IMG_FILE_RE.sub("", text))
            stripped = re.sub(r"[（(]\s*[）)]", "", stripped)
            if len(re.findall(r"[\u4e00-\u9fffA-Za-z0-9]", stripped)) < 6:
                self.noise_blocks += 1
                return
            text = stripped
        # 裸 HTML 属性碎片：先剥属性片段，剩余有效文字不足再整行丢弃
        if ATTR_FRAG_RE.search(text):
            stripped = _clean_text(_strip_attr_fragments(text))
            if len(re.findall(r"[\u4e00-\u9fffA-Za-z0-9]", stripped)) < 6:
                self.noise_blocks += 1
                return
            text = stripped
        # 未解析表单模板：先剥 token，剩余有效文字不足再整行丢弃
        if _has_unresolved_template(text):
            stripped = _clean_text(_strip_unresolved_template(text))
            if len(re.findall(r"[\u4e00-\u9fffA-Za-z0-9]", stripped)) < 6:
                self.noise_blocks += 1
                return
            text = stripped
        # 抽卡档位表 / 纯装饰符号行 / 裸词+未选择尾挂
        if RARITY_RE.search(text) or SYMBOL_ONLY_RE.match(text) \
                or LABEL_PLACEHOLDER_TAIL_RE.match(text) or TIME_ONLY_RE.match(text):
            self.noise_blocks += 1
            return
        label, body = "", text
        lm = LABEL_RE.match(text)
        if lm:
            label, body = _clean_text(lm.group(1)), _clean_text(lm.group(2))
        if label:
            lfam, lhit = classify_label(label)
            if lfam == "noise":
                self.noise_blocks += 1
                return
            fam = lfam or self.heading_family
        else:
            fam = self.heading_family
        if fam not in ("persona", "world"):
            return
        if not body or _norm_body(body) in PLACEHOLDER_BODY \
                or _strip_lead_sep(_norm_body(body)) in PLACEHOLDER_BODY:
            return
        nb_body = _strip_lead_sep(_norm_body(body))
        if re.match(r"^(待填写|待输入|等待输入|等待选择|待定|未选择|未填写|未设定|未设置|暂无|未选|____+|……)", nb_body):
            self.noise_blocks += 1
            return
        # #170 窄口径壳前缀：不覆盖「未知（外表…）」「等待真实会面」等带真实信息的正文
        if re.match(r"^(待补充|尚未抽取|尚未描述|尚未定义|尚未确定|尚未公开|尚未收容|尚未选定|尚未挑选|尚未测定|"
                    r"等待生成|等待录入|等待档案|等待数据|等待配置|等待登记|等待创建|等待设定|等待填入|"
                    r"正在等待数据|正在等待录入|等待生成你的)", nb_body) \
                and len(re.findall(r"[\u4e00-\u9fffA-Za-z0-9]", nb_body)) <= 12:
            self.noise_blocks += 1
            return
        # 版本号壳：IDENTITY_CARD_V7.2 这类模板版本标识行，非设定正文
        if re.fullmatch(r"[A-Z][A-Za-z0-9_]*[._]\d(?:\.\d+)?", nb_body):
            self.noise_blocks += 1
            return
        # 标签后仅剩孤立数字（摘要表镜像值，无标签词本身无意义）
        if label and re.fullmatch(r"\d{1,3}(?:\.\d+)?", _norm_body(body)):
            self.noise_blocks += 1
            return
        # 标签作为来源记录；正文条目加入对应族
        src = label or self.heading_hit
        if fam == "persona":
            self.persona_lines.append(body)
            if src and src not in self.persona_src:
                self.persona_src.append(src)
        else:
            self.world_lines.append(body)
            if src and src not in self.world_src:
                self.world_src.append(src)

    def _flush_heading(self):
        text = _clean_text(" ".join(self._head_buf))
        self._head_buf = []
        self._in_heading = False
        if not text:
            self.heading_family, self.heading_hit = None, ""
            return
        fam, hit = classify_heading(text)
        self.heading_family, self.heading_hit = fam, hit

    # -- parser hooks --
    def handle_starttag(self, tag, attrs):
        if tag in VOID_TAGS:
            return
        if self.skip > 0:
            self.skip += 1
            return
        if tag in SKIP_TAGS:
            self.skip += 1
            return
        if tag in HEADING_TAGS:
            self._flush_block()
            self._head_buf = []
            self._in_heading = True
            return
        if tag in BLOCK_TAGS:
            self._flush_block()
            self._cur = {"text": [], "bold": []}
            return
        if tag in INLINE_BOLD:
            self._bold += 1

    def handle_endtag(self, tag):
        if self.skip > 0:
            self.skip -= 1
            return
        if tag in HEADING_TAGS:
            self._flush_heading()
            return
        if tag in BLOCK_TAGS:
            self._flush_block()
            return
        if tag in INLINE_BOLD and self._bold > 0:
            self._bold -= 1

    def handle_data(self, data):
        if self.skip > 0:
            return
        if getattr(self, "_in_heading", False):
            self._head_buf.append(data)
            if not data.strip():
                self._in_heading = False
            return
        if self._cur is None:
            self._cur = {"text": [], "bold": []}
        self._cur["text"].append(data)
        if self._bold > 0:
            self._cur["bold"].append(data)


def _dedupe_join(lines, limit):
    seen = set()
    out = []
    for ln in lines:
        ln = _clean_text(ln)
        if not ln or ln in seen:
            continue
        if SYMBOL_ONLY_RE.match(ln) or _norm_body(ln) in PLACEHOLDER_BODY:
            continue
        seen.add(ln)
        out.append(ln)
    text = "\n".join(out)
    return text[:limit], len(out)


def _locate_model(obj: dict) -> dict:
    """定位/创建 model_config 字典（兼容 data.model_config 与顶层 model_config）。"""
    data = obj.get("data") if isinstance(obj.get("data"), dict) else obj
    if isinstance(data.get("model_config"), dict):
        return data["model_config"]
    if isinstance(obj.get("model_config"), dict):
        return obj["model_config"]
    if isinstance(obj.get("data"), dict):
        obj["data"].setdefault("model_config", {})
        return obj["data"]["model_config"]
    obj.setdefault("model_config", {})
    return obj["model_config"]


def apply_to_detail(obj: dict, rec: dict):
    """把抽取结果回填进详情对象；既有非空字段优先保留，只补空。

    返回 (pre_set, wb_set)：本次实际新写入哪两个字段。不改 HTML 原文与其他字段。
    """
    if not isinstance(obj, dict) or not isinstance(rec, dict):
        return False, False
    mc = _locate_model(obj)
    pre_existing = str(mc.get("pre_prompt") or mc.get("prePrompt") or "").strip()
    wb_existing = str(mc.get("world_book") or mc.get("worldBook") or "").strip()
    pre_set = wb_set = False
    if not pre_existing and str(rec.get("prePrompt") or "").strip():
        mc["pre_prompt"] = str(rec["prePrompt"])
        pre_set = True
    if not wb_existing and str(rec.get("worldBook") or "").strip():
        mc["world_book"] = str(rec["worldBook"])
        wb_set = True
    return pre_set, wb_set


def extract_card(obj: dict) -> dict:
    """从一张详情 JSON 抽取设定/世界书候选。

    返回 dict：prePrompt/worldBook/opening(留空)/来源/字数/状态/htmlLen/note。
    既有 mc.pre_prompt/world_book 非空时原样保留，不从 HTML 覆盖。
    """
    app, mc = detail_parts(obj)
    app_id = str(app.get("id") or mc.get("app_id") or "")
    name = _clean_text(app.get("name") or "")

    existing_pre = str(mc.get("pre_prompt") or app.get("prePrompt") or app.get("pre_prompt") or "").strip()
    existing_wb = str(mc.get("world_book") or app.get("worldBook") or app.get("world_book") or "").strip()

    html = pick_html(app)
    html_len = len(html)
    result = {
        "appId": app_id,
        "cardName": name,
        "prePrompt": "",
        "worldBook": "",
        "opening": "",  # 开场白走既有 cleanOpening 链，本模块不摘
        "preSource": [],
        "worldSource": [],
        "preLen": 0,
        "worldLen": 0,
        "status": "empty",
        "htmlLen": html_len,
        "note": "",
    }

    # 人工既有字段优先保留
    if existing_pre:
        result["prePrompt"] = existing_pre
        result["preLen"] = len(existing_pre)
        result["preSource"] = ["existing"]
    if existing_wb:
        result["worldBook"] = existing_wb
        result["worldLen"] = len(existing_wb)
        result["worldSource"] = ["existing"]

    if not looks_html(html):
        result["status"] = "empty"
        result["note"] = "非 HTML 原页" if not html.strip() else "纯文本简介，无设定区块"
        return result

    parser = _Extractor()
    try:
        parser.feed(html)
        parser.close()
    except Exception as e:  # 解析失败保守留空
        result["status"] = "unknown"
        result["note"] = f"HTML 解析失败: {type(e).__name__}"
        return result

    if not existing_pre:
        pre, pre_n = _dedupe_join(parser.persona_lines, MAX_PRE)
        if pre.strip() in PLACEHOLDER_BODY:
            pre = ""
        result["prePrompt"], result["preLen"], result["preSource"] = pre, len(pre), parser.persona_src
    if not existing_wb:
        wb, wb_n = _dedupe_join(parser.world_lines, MAX_WB)
        if wb.strip() in PLACEHOLDER_BODY:
            wb = ""
        result["worldBook"], result["worldLen"], result["worldSource"] = wb, len(wb), parser.world_src

    total_hit = result["preLen"] + result["worldLen"]
    if total_hit >= MIN_HIT_CHARS:
        result["status"] = "ok"
    elif parser.noise_blocks > 0 and total_hit == 0:
        result["status"] = "noise"
        result["note"] = "命中区块以玩法/表单/对话等噪音为主，未抽取设定"
    else:
        result["status"] = "unknown"
        result["note"] = "无明确设定区块标题或标签，保守留空"
    return result
