本地书库
================

位置：本目录（随装载器分发）

打开方式
--------
启动「模型装载器」后会自动拉起本地书库服务；也可在底部页签「本地书库」里点「启动服务」。
状态区会显示服务地址和 PID，「打开主页 / 打开后台」按钮可直接打开电脑版与后台；
停止服务、检测状态也在这里，不需要另开独立程序。
服务启动后打开：
http://127.0.0.1:8765/         电脑版
http://127.0.0.1:8765/m        手机版
手机浏览器打开根地址时会按 User-Agent 自动跳到手机版；电脑版顶部和手机版首页都有“电脑版 / 手机版”互切入口。
手机版包含与电脑版一致的角色卡、分区、小说、作者榜、搜索筛选、详情还原、小说阅读器和下载进度；后台管理仍走电脑版后台。
角色卡标签可多选，多选时按“同时满足”筛选；分区组和小说分类也可多选，按“显示任一”合并。角色卡标签中，使用量超过 1000 张的标签会自动收录为「检索标签」，电脑版左侧标签栏和手机版角色卡页的「标签」横向条会直接展示，点标签即可筛选；手机版点「全部标签」进入完整筛选。
角色卡和小说默认按“随机”排序，刷新页面会换一批；同一轮翻页使用固定 seed，不会重复或漏卡。排序下拉仍可切回最新、评分、热度、设定长度/字数、名称。

端口可改（默认 8765，除信令外整套软件都不写死端口）
------------------------------------------------
改端口只需一处：本地书库\离线库设置.ini 里的 `端口=8765` 改成想要的值，然后在装载器「本地书库」页停止再启动服务即可。
也可以用环境变量临时覆盖（优先级高于 ini）：set OFFLINE_LIB_PORT=9000
或命令行（在 本地书库 目录下执行）：..\runtime\python\python.exe scripts\serve.py --port 9000
注意：改了端口后，按新端口访问主页 / 后台；装载器「本地书库」页的「打开主页 / 打开后台」会自动跟随 ini，不用管。

不要直接双击 site\index.html，因为浏览器会拦截本地 JSON 读取。

后台管理
--------
打开：http://127.0.0.1:8765/site/admin.html（或装载器「本地书库」页点「打开后台」；使用前先点「启动服务」）
（端口改成非 8765 时，按实际端口访问；装载器内按钮会自动跟随 `离线库设置.ini`。）
- 修改原站卡片的标签、检索词、类型/分类、简介、隐藏状态；改动保存在 data\overrides.json，不改原索引。
- 制作本地角色卡：填写名称、标签、设定、开场白、封面，保存后立即出现在主页。
- 支持导入 JSON（兼容原站复制格式）后再编辑保存；导入时保留 `descriptionRaw`，后台也可单独填写/修改原始页面 HTML。
- 本地角色卡保存在 data\custom-apps.json，详情 JSON 保存在 apps 目录。主页角色卡详情优先按 `descriptionRaw`/`description` 的原始 HTML 在沙箱 iframe 中还原成页面，也可点“在新窗口打开还原页”；只有纯文本时才按文本显示。
- 若详情 JSON 的 `description` 本身就是“无”、`pre_prompt` 为空，说明原站接口没有下发正文，本地无法凭空生成；可在后台补 `descriptionRaw` 后保存。
- 无正文角色卡（description、descriptionRaw、opening 全空）已清理；data\apps-no-raw.json 保留为空清单，主页不再有“无正文”隐藏项。
- 探索页顶部的「分区」按原站 /sections 的标签组浏览角色卡（全部、主流XP、自定义、小众XP、幻想世界、科幻、女频、同人、历史、军事、游戏、悬疑、二游专区），数据在 data\section-groups.json；论坛帖子另存 data\sections-index.json，不再混进分区。
- 「作者榜」按原站 /explore/starauthor 抓取，数据在 data\authors-index.json；点作者可回角色卡页筛作品。
- 角色卡索引用内存汇总：抓完全部入口后在内存中去重、补齐分类和 hasRaw 状态，最后只写一次 data\apps-index.json；不再逐页落下 apps-pages 页面文件（旧目录仅作兼容缓存）。
- 封面按原始格式保存：GIF/APNG/动画 WebP 原样保留，不再统一转静态 JPEG；主页通过 /api/cover/<id> 自动找实际扩展名。
- 后台只监听 127.0.0.1，不对外开放。
- 主页和后台不再把 data\apps-index.json（约 144MB）或 books-index.json 整包读进浏览器：服务端新增 /api/meta、/api/apps、/api/books 分页接口，每页最多 120 条，单次响应约几十 KB；搜索、标签、分区、榜单、作者筛选都在服务端完成。这样不会再触发 8MB 单次读取上限，也避免浏览器内存被十万级索引撑爆。
- 小说章节改为流式队列：不再把 371 万章一次性装进内存排序，而是先补每本第一章，再逐本提交后续章节；内存从 4GB 级降到 200MB 以内，默认 48 线程，章节补齐用 96 线程。
- 后台「下载完整度」打开时先显示快速统计（只读进度文件，秒出）；需要统计配图时再点「重新统计（完整，较慢）」。
- 「下载进度」现在包含探索页全部入口、角色卡封面/详情、小说全部入口/详情/封面/章节和作者榜；网络速度按实际下载字节统计，条目速度按页/条变化统计。旧进程没有字节计数时显示“测量中”，重启对应抓取进程后生效。
- 「下载进度」新增「缺口扫描」：按钮会对照索引检查本地详情、封面和章节文件，扫描在后台线程执行，页面显示进度和每类缺口数量；接口为 `POST /api/scan-missing` 启动扫描、`GET /api/scan-missing` 读取进度/结果。扫描只检查文件是否存在，不读取章节正文，也不会自动重新抓取。

已清理内容
----------
2026-12-07 执行一次安全清理，只删除真正无内容的数据：
- 小说：本地章节正文合计不足 1000 字才删除；索引 words=0 但实际正文完整的书保留，并在前台恢复显示。
- 角色卡：description、descriptionRaw、opening 全空且无 custom/override 的卡才删除。
- 本次删除 23,930 张角色卡、627 本短篇，释放约 0.89GB；明细在 data\cleanup-manifests\cleanup-filtered-20261207-150506.json。
- 章节图片缓存 images\chapters 未删除，避免误删被其他书共享的图片。
- 清理脚本：python scripts\clean_filtered.py（默认只试运行），加 --apply 才实际删除。

下载进度里的爬虫控制
--------------------
- 电脑版和手机版的「下载进度」页都可以直接控制爬虫，不必再手敲 crawl.py 命令。
- 可添加、修改、删除抓取站点根地址（只填 https://域名，不要带 /zh 等路径），并选择当前使用哪一个。
- 可设置并发数：范围 1–96；角色卡/小说详情、封面、章节共用这个并发数，保存后点击重启生效。
- 「启用爬虫」是总开关；关闭会停止当前任务。启动/继续会按内置阶段顺序补齐角色卡和小说素材，重启会从当前任务断点继续。
- 每张任务卡也有「继续此项」「重启此项」，适合只补小说章节或某个停滞任务；重启会先终止旧子进程，再启动对应阶段。
- 配置保存在 `data\crawler-config.json`，当前运行状态保存在 `data\crawler-state.json`；实际抓取进程仍是 `scripts\crawl.py`，断点续跑逻辑不变。
- 进度文件改成唯一临时名加重试写入；Windows 杀软短暂占用进度文件时不会再让章节任务直接退出。
- 控制接口：`GET /api/crawler` 读取状态，`POST /api/crawler` 传入 `action`（save/add_url/update_url/delete_url/set_active/start/stop/restart/set_enabled）。

每日增量更新
------------
每次启动本地书库服务（在装载器「本地书库」页点「启动服务」）都会检查一次：
- 只读后台「抓取网址」：activeUrl 优先、其余按顺序兜底，逐个测试角色卡和小说接口选可用节点；
  一条网址都没配就跳过本次更新，不会自己去别处找站；
- 「最近发布」抓前 20 页，推荐/纯聊/日榜/周榜/月榜/总榜/自定义/工具/活动各抓前 2 页，
  每个顶部入口分别增量，不再只更新一个库；
- 新角色卡先合并进索引，再补详情并重建一次索引，避免列表有卡、点开 404；
- 同一天只执行一次，已经检查过会直接跳过。
日志在 logs\daily-update.log。

侧栏与入口
----------
电脑版左侧栏不再重复放「分区」；分区、作者榜和各榜单统一从页面顶部的横向入口进入，
避免侧栏和顶部两套入口指向同一个页面。

继续补齐素材
------------
在「下载进度」页对相应任务点「继续此项 / 重启此项」，即可按阶段补齐角色卡详情、角色卡封面、小说详情、小说封面和小说章节；详情默认 20 线程，其余 16 线程（也可按下方「常用抓取命令」手动执行）。
小说章节共约 371 万章，先补每本的第一章（保证每本都能打开），再补后续章节；可在「下载进度」看实际章节数与网络速度，随时中断，下次断点续跑。
封面动态修复请用下面的 `apps-covers --only-animated`。

目录说明
--------
data\apps-index.json      角色卡索引（内存汇总后一次写入）
data\apps-no-raw.json     无正文卡清单（清理后为空）
data\sections-index.json  原站论坛帖子归档（不再作为顶部分区）
data\section-groups.json  原站 /sections 标签组分区
data\authors-index.json   作者榜
data\books-index.json     小说索引
apps\                     角色卡详情 JSON（按分片存放）
books\                    小说详情与章节 JSON
covers\apps\              角色卡封面
covers\books\             小说封面
site\                     本地网页
scripts\crawl.py          抓取脚本，支持断点续跑
scripts\video_optimizer.py 视频无损重封装/解码校验、HLS 清晰度选择、FFmpeg 探测与内嵌字幕提取
scripts\video_subtitles.py 本地外挂字幕发现、语言识别与 SRT/VTT 转换

常用抓取命令
------------
（未装 Python 的机器请把 `python` 换成 `..\runtime\python\python.exe`；下列命令都在 本地书库 目录下执行。）
python scripts\crawl.py apps-index
python scripts\crawl.py sections
python scripts\crawl.py authors
python scripts\crawl.py ranking-plan
python scripts\crawl.py apps-covers
python scripts\crawl.py apps-covers --only-animated
python scripts\crawl.py apps-details
python scripts\crawl.py books-index
python scripts\crawl.py books-covers
python scripts\crawl.py books-details
python scripts\crawl.py books-chapters
python scripts\crawl.py build-index

并发与多进程
------------
- 角色卡详情默认 20 线程，封面默认 16 线程，索引默认 8 线程；命令后加 `--workers N` 可临时改。
- 多进程分片只处理自己那一份 id，不会重复抓同一张卡。示例（4 个封面进程）：
  python scripts\crawl.py apps-covers --only-animated --workers 12 --shard-count 4 --shard-index 0
  python scripts\crawl.py apps-covers --only-animated --workers 12 --shard-count 4 --shard-index 1
  python scripts\crawl.py apps-covers --only-animated --workers 12 --shard-count 4 --shard-index 2
  python scripts\crawl.py apps-covers --only-animated --workers 12 --shard-count 4 --shard-index 3
- 同一个阶段要么只开一个进程，要么所有进程都带同一组 `--shard-count/--shard-index`；不要一个进程分片、另一个进程不分片同时跑。
- 进度页会把 `progress-apps_covers-0.json` 这类分片进度自动加总。

抓取来源
--------
只认后台「下载进度 → 管理抓取网站」里配置的「抓取网址」：
- 每日首次打开、缺口扫描、手动爬虫都用这份网址列表，activeUrl 优先，其余按顺序兜底；
- 一条网址都不配时不会自动找站，每日更新直接跳过；
- 站点需要登录时，在同一个窗口里填 Cookie / 请求头即可。

说明
----
- 仅归档原站公开可访问接口；登录/私有内容不会被绕过。
- 抓取是断点续跑的，已下载文件不会重复覆盖。
- 全站角色卡索引已收约 13.79 万张（接口总数约 13.98 万，差额为重复/已删除条目）；小说索引约 1.16 万本。
- 封面、角色卡详情、小说详情和章节正文会继续后台补齐；「下载进度」页可查看当前落盘数量。
- 网页优先加载本地封面，缺图时自动回退原站图片；未落盘的详情显示索引摘要，并提供原站页面入口。

已读小说书架
------------
- 电脑版左侧「已读小说」、手机版小说页「已读小说」按钮进入。
- 打开小说或切换章节时，前端自动把书名、最后章节、章节序号和总章数写入 `data/read-books.json`；同一本书只保留一条，按最近阅读时间倒序。
- 书架接口：`GET /api/read-books`、`POST /api/read-books`、`DELETE /api/read-books?id=...`。
- 记录只保存阅读进度，不复制小说正文；换浏览器访问同一台服务时仍能继续。

小说分类
--------
- 分类以原站 `/console/api/categories` 为准：玄幻、都市、历史、网游、女频、其它，保存在 `data/book-categories.json`。
- 原站书籍列表里的 `category` 字段会统一显示成旧文案「时政小说」，本地归档按 `categoryId` 映射到上面的真实分类；旧索引已批量修正。
- 小说页按分类筛选仍可多选；默认排序保持随机，翻页由 `seed` 保证稳定。

小说插图本地化
--------------
- 电脑版和手机版阅读器会把章节正文里的 Markdown 图片渲染成真实图片，不再显示 `![文件名](地址)` 文本。
- 图片首次阅读时由本地服务 `/api/chapter-image` 抓取，并缓存到 `images\chapters\`；之后再读同一张图直接读本地文件，断网也能显示。
- 只代理 `catai.wiki` 及其子域名的插图地址，避免本地服务变成任意网址代理。

短篇过滤
--------
- 小说列表、分类计数、已读小说书架默认过滤 `words < 1000` 的条目，避免空正文和测试条目混入。
- 过滤在服务端统一执行，前端显示「已过滤 1000 字以下」；抓取进度页仍按全量书目统计。

视频显示放大、无损存储与架构级合规
----------------------------------
- 播放页可选「FSR 超分」：按当前播放区域的物理尺寸，用 WebGL2 做 AMD FidelityFX FSR 1.0（EASU + RCAS）本地 GPU 实时超分，让低分辨率视频在小窗口/全屏下更清晰。只影响本机显示，不写出新文件、不改原视频；源分辨率足够时保持原生播放，失败自动回退原生。这是空间超分，不是 AI 超分，也不是 DLSS/XeSS/FSR 2/3。
- 许可：播放器的 FSR 1.0 GLSL 移植参考 Three.js FSR1Node 与 AMD FidelityFX FSR 1；两者均以 MIT License 授权。完整许可与来源见本地书库根目录 `FSR1-许可说明.txt`，分发时随包保留。
- 明确不包含 NVIDIA DLSS、Intel XeSS、NVIDIA RTX Video SDK：这些不是浏览器视频可调用的接口。NVIDIA RTX Video Super Resolution / AMD 驱动级视频升频仍可由用户在自己的显卡驱动/兼容浏览器中开启，但不由播放页控制，也不保证对 WebView2 生效。
- 无损存储**默认**只做严格流复制重封装（FFmpeg `-c copy`，例如 HLS 的 MPEG-TS → MP4 faststart），保留全部音视频/字幕/章节/元数据；重封装前后对视频帧、音频 PCM 做解码哈希校验，任一不符即失败并保留原文件；只有新文件严格小于原文件且校验通过才替换。转码、缩放、HLS 多档/高分辨率变体都不属于这里的无损；已压缩的 H.264/HEVC 在严格无损下通常无法大幅缩小，这是格式限制。HLS 归档只从源清单选最高分辨率/码率变体作为原流，不做有损转码。
- 极致无损重编码（可选，默认关闭）：仅当源含未压缩视频（rawvideo/v210）或 PCM 音频时，才把未压缩流用 FFV1/FLAC 无损重编码，其余流复制，输出 MKV；重编码后仍对视频帧/音频 PCM 做完整解码哈希校验，失败/取消/体积未减小都保留原文件。它明确属于“无损重编码”，不是流复制；输出 MKV 通常不能在浏览器直接播放，压缩过的源会被跳过。使用方式：admin「极致无损重编码（仅未压缩源）」复选框，或 `POST /api/video-optimize` 带 `mode:"max-lossless"`；后台任务同样支持进度/取消，作业返回 `mode`。默认仍为 `lossless` 流复制。
- FFmpeg 是可选外部工具：不可用则「无损优化」禁用，原播放/归档不受影响；查找顺序固定为 环境变量 `DIYAI_FFMPEG`（兼容旧别名 `VIDEO_OPTIMIZER_FFMPEG`，主名优先） > `data\video-optimizer.json` 的 `ffmpegPath`（相对路径相对书库根） > `tools\ffmpeg\ffmpeg.exe`（若安装包提供），找不到或 `-version` 启动失败即判不可用；不扫描 PATH、不依赖其他产品目录。`ffprobePath`/`DIYAI_FFPROBE`（兼容 `VIDEO_OPTIMIZER_FFPROBE`）可选，缺省时用 FFmpeg 输入信息探测；Windows 7 若缺少 UCRT 导致 FFmpeg 启动失败，会按不可用降级，不影响书库主流程。`/api/video-optimizer` 返回实际 `source`、`ffmpegError` 与可用性。本安装包已在本地书库的 tools\ffmpeg\ 内随附 GPLv3 的 FFmpeg 9.0.2 essentials（含 ffmpeg.exe、COPYING.GPLv3.txt 与 FFmpeg-许可说明.txt），默认无需配置即可使用；仍可用上述环境变量或配置覆盖。配置示例：`{"ffmpegPath":"D:\\Tools\\ffmpeg.exe","commercialUse":true,"personalUseLocal":true,"adaptivePlayback":true,"sharpenStrength":0.35,"maxConcurrentJobs":1}`。
- 无损优化改为后台任务（不阻塞 HTTP）：`POST /api/video-optimize` 提交（`mode` 默认 `lossless`，可选 `max-lossless` 仅用于未压缩源）、`GET /api/video-optimize?job=...` 查进度、`POST /api/video-optimize/cancel` 取消；进度按阶段/百分比显示，并发上限由 `maxConcurrentJobs`（1–4，默认 1）控制，取消/失败会清理临时文件并保留原文件。后台页显示进度条与取消按钮。
- 字幕与语言选择：
  - 本地视频支持与视频同目录（或同目录 subs/subtitles 子目录）的同名外挂字幕：`movie.srt`、`movie.zh.srt`、`movie.en.vtt`、`movie.ass`、`movie.ssa` 等；语言从后缀识别（zh/zh-CN/chs/en/eng/ja/ko 等），播放页“字幕”下拉框可选择语言或关闭。格式 VTT 直接使用，SRT 在内存转 WebVTT，ASS/SSA 需 FFmpeg 转换。
  - 本地视频的内嵌文本字幕（mov_text/subrip/ass/webvtt 等）由 FFmpeg 枚举并按需转 WebVTT；需要 FFmpeg，缺失时只影响内嵌/ASS 字幕，外挂 VTT/SRT 仍可用。
  - 本地书库重新扫描时会把视频同名外挂字幕复制到归档（不写索引字段，按归档目录即时发现）；旧条目重新扫描一次即可补齐同目录字幕。
  - HLS 在线播放如清单含 `#EXT-X-MEDIA:TYPE=SUBTITLES`，播放页会列出 hls.js 的字幕轨供选择（原生字幕显示；启用 FSR 实时超分后改为页面覆盖层显示）。独立 HLS 字幕轨归档下载暂未实现；归档视频的内嵌字幕和随后放入同名外挂字幕可用。
  - 播放页选中的字幕语言会保存在浏览器本地，下次优先使用；没有记录时优先浏览器语言/中文，再回退第一条字幕。接口：`GET /api/video-subtitles?kind=movies&id=...&ep=...` 列出本地字幕，`GET /api/video-subtitle?...&track=...` 返回 WebVTT。
- 版权口径（按用户要求）：版权只针对架构，不在内容层对用户视频或操作做审查/拦截。未登记版权、已登记 CC/过期信息、审计写入失败，都不会阻止播放、下载、存储、优化、归档或导出；后台“版权信息”仅作可选记录，接口仍返回 `rightsGate`/`rightsLabel` 供展示。内容版权责任由用户与来源自行确认。
- 架构级合规：不绕过 DRM/访问控制——HLS `#EXT-X-KEY` 非 NONE 直接拒绝存储；MP4 加密标签会由后台探测拒绝优化；保留水印/版权元数据，不提供去水印。FFmpeg/codec 许可与分发说明由安装包提供并遵守；不得用本项目协助规避技术保护措施。
- 审计：`data\video-rights-audit.jsonl` 追加版权登记、归档、优化、导出事件（不含密钥/密码）；`data\media-rights.json` 保存可选记录。审计写入失败只记本地日志，不阻断用户操作；已落盘的旧视频仍可播放。

AI 超分播放（临时缓存，2026-12-26）
------------------------------------
- 定位：播放增强，不是存储压缩、也不是归档/下载；与「无损优化 / max-lossless / 字幕 / 版权记录」完全独立，不修改原片、不写 archive 与 localFiles 索引。
- 模型配置：把 RealESRGAN x4 模型（如 `RealESRGAN_x4plus.pth`）放到 `引擎\sd\models\` 下（文件名含 esrgan/upscale 自动发现）；也可在 `data\video-optimizer.json` 设置 `upscaleModelPath`（模型）、`sdCliPath`（sd-cli.exe）、`upscaleModelScale`（默认 4）、`upscaleBackend`（默认 auto，自动选 Vulkan；可填 `vulkan0`）、`upscaleFrameTimeoutSeconds`（默认 300）。环境变量 `DIYAI_UPSCALE_MODEL` / `DIYAI_SD_CLI` / `DIYAI_UPSCALE_MODEL_SCALE` / `DIYAI_UPSCALE_BACKEND` / `DIYAI_UPSCALE_FRAME_TIMEOUT` 可覆盖。没有模型时播放页按钮禁用并显示「未配置超分模型」，原片播放不受影响、不报错。
- 目标档位：按播放区域的物理像素（CSS 像素 × devicePixelRatio，窗口/全屏/退出全屏/DPR 变化约 500ms 防抖重算）计算，按源画面比例换算后取短边档；短边档 480/720/1080/1440/2160/2880/4320 全开放，不封顶到 4K（4K=2160p，显示标识「AI 超分版（临时·4K）」）。源分辨率已满足当前显示时不需要生成。缓存命名 `local-files\_upscale-temp\<itemId>\<分集>\<tier>_<W>x<H>.mp4`，清单 `_upscale-temp\<itemId>.json` 记录 createdAt/expiresAt/目标宽高/源文件指纹/输出路径。
- 后台流程（流式、不落全片帧）：FFmpeg 把源片解帧经 image2pipe 输出 PNG → sd-cli 逐帧 `--mode upscale --upscale-model <模型>`（单帧一批、每帧独立进程，进程退出即释放显存）→ Python 只把当前 1 帧写临时文件，再把模型输出帧经 stdin 送入 FFmpeg 合成。音频先 `-c:a copy` 抽到 audio.mka；合成 `libx264 -preset veryfast -crf 20 -pix_fmt yuv420p`，音频始终 `-c:a copy`。全流水线模块锁保证同时只跑 1 条（默认 `maxConcurrentJobs` 也为 1），不抢显存；成功只保留临时 mp4，失败/取消清掉工作目录。说明：随包 sd-server 目前没有独立 upscale 的 HTTP/任务接口（只有 img_gen/vid_gen 与 upscalers 列表），所以仍按 sd-cli 单帧调用；显存随进程退出释放，空闲驻留不超过单帧运行时长，无需常驻服务，也未启用 sd-server 的 `--weight-residency-ttl 60`。
- 缓存 24h TTL：同片同分集同档 24 小时内直接复用；过期在查询/进入目录时自动清理；关闭播放页不删除；失败/取消不写缓存。
- 播放器：进入播放页先按当前物理显示目标查缓存；有 <24h 同档缓存则直接播临时版并标识「AI 超分版（临时·档）」；没有则先播原片，按钮显示「AI 超分（档）」手工发起后台任务；任务期间原片继续播放，状态条显示「后台 AI 超分 档 · n%」，按钮可取消。窗口/全屏/DPR 变化后：同档缓存自动切入；无缓存且已开启 AI 时先切回原片垫场，后台生成新档，完成后自动无缝切入（保持原播放进度比例）；手动关闭回退原片。状态条实时显示当前在播档（原生 / FSR 1.0 实时超分（非 AI）/ AI 超分版（临时·档））与后台进度；切档时只保留原片垫场、不显示空白等待页。已有 WebGL FSR 1.0 实时超分、字幕语言选择与覆盖层逻辑保留。
- 接口：`GET /api/video-upscale?kind=movies&id=...&ep=...&width=<物理宽>&height=<物理高>` 返回 `model/source/target/cache/job`；`POST /api/video-upscale`（同参 + episode）返回 202 与 job，进度/取消复用 `GET /api/video-optimize?job=...` 与 `POST /api/video-optimize/cancel`；`GET /api/video-upscale/file?kind=&id=&epk=&tier=&v=` 只在 temp 内提供 Range 播放。缓存 URL 带 `v=createdAt`，过期重建后不会命中浏览器旧的 immutable 缓存。

视频优化配置项（`data\video-optimizer.json`）
-----------------------------------------------
- `ffmpegPath` / `ffprobePath`：FFmpeg / 可选 ffprobe 可执行文件路径（相对书库根或绝对路径）。
- `commercialUse`：版权信息展示时是否按商业场景推导限制（仅展示，不拦截），默认 `true`。
- `personalUseLocal`：本地视频个人使用标签开关（仅展示，不拦截），默认 `true`。
- `adaptivePlayback`：播放页是否自动开启 FSR 1.0 实时超分，默认 `true`。
- `sharpenStrength`：FSR 1.0 RCAS 锐化强度 0–1，默认 `0.35`（0 最锐，1 较弱）。
- `maxConcurrentJobs`：后台 FFmpeg 任务并发上限 1–4，默认 `1`。
- `timeoutSeconds`：单次 FFmpeg 处理和完整解码校验的超时，默认 3600。大文件/慢机器可调大。
- `upscaleModelPath` / `sdCliPath` / `upscaleModelScale` / `upscaleBackend` / `upscaleFrameTimeoutSeconds`：AI 超分播放的模型、sd-cli、模型倍率（默认 4）、运行时后端（默认 auto）、单帧超时（默认 300）；这些键不影响无损优化/字幕。
