# ---------- 关于：版本 / 联系作者 / 赞助作者（这两栏的文字就在这里改） ----------
$script:AppName     = 'DIY-AI模型装载'
$script:AppVersion  = '1.00'
# 本轮源码构建标记（yyyyMMdd，仅字符串，不代表已打包）；未来发布需同步 bump 此日期。
$script:AppBuild    = '20261230'
$script:ContactInfo = 'QQ：1057787214　邮箱：1057787214@qq.com　哔哩哔哩：454168353'
$script:SponsorInfo = '1057787214@qq.com（邮件联系，标题写「赞助」即可）'
# 产品边界：不自动下载/安装更新包、不替换模型/引擎/Python/运行时、不强制更新；
# 仅在用户点击时用浏览器打开官网下载页；版本与公告信息以官网配置为准。
$script:ProtocolVersion = '3.3.0-aligned'

$btnAbout.add_Click({
  try {
    # 用一个固定宽度的只读文本框承载文字：自动换行、行距统一，不会像 MessageBox 那样乱折行
    $text = @(
        ('{0}   {1}（构建 {2}）' -f $script:AppName, $script:AppVersion, $script:AppBuild),
        ('协议版本：' + $script:ProtocolVersion),
        '',
        '配套：APK 1.00 · MOD 工坊 1.00 · 网站 mobileApp 1.00',
        '',
        '本地大模型的图形装载器：选模型、定部署方式、分配显存/内存，',
        '一键拉起 llama.cpp（Vulkan）推理服务；不弹 CMD 黑框，启动即进托盘。',
        '',
        '【功能】',
        '· 五种部署方式（本地 / 局域网 / 外网 IPv4 / IPv6 / 远程互联 P2P），地址可自己改',
        '· 远程互联：信令线路由线上清单下发（当前 l1/l2，无内置兜底），界面只显示线路名称，',
        '  可切换、不显示地址、不可手填；后台增删改后客户端即时跟随',
        '· 远程互联只走 WebRTC 直连；TURN 中继已删除，打洞失败只提示不保底',
        '· 显存占比与内存占比互补，合计 100%',
        '· CPU/GPU 三档分配：全权 / 共同 / 不参与',
        '· 指定显卡：Vulkan0 / Vulkan1 单卡钉死（也可「自动」用全部卡）',
        '· 连接上限（-np），限制最大并发',
        '· 语音模型：本机 Piper 合成，对外是 OpenAI 兼容接口',
        '· 实时变声（VC）：MeanVC2 ONNX / Seed-VC / RVC 音色，本机 OpenAI 兼容接口',
        '· API KEY 鉴权，本地调用也要带密钥',
        '· 整页流监控：首字延迟 / tok/s / 挂载时长',
        '· 已连接信息：看连接、拉黑 IP、停掉当前服务',
        '',
        '【数据与隐私】',
        '· 聊天记录、设置、收藏、角色卡与站点凭证默认只存本机，不上传开发者服务器；',
        '  API Key 只在你的本机配置里。',
        '· 会离开本机的只有：你配置的接口收到的对话内容与系统提示词、互联标识（PC-计算机名）、',
        '  你主动点击时的公网 IP 查询，以及装载器向官网拉取的广告位、信令线路清单与更新配置',
        '  （这些请求只上行请求，不带任何本机内容）。',
        '· 更新检查：启动后静默访问 jiemoai.work/api/config 比对 PC 版本，仅提示、不自动下载安装；',
        '  是否前往官网下载页由你主动决定，程序不退出、不强制更新。',
        '· 装载器不上报模型文件、聊天内容与 API Key。',
        '',
        '【合规与免责】',
        '· 本软件只做模型装载与参数配置，不提供模型服务、不内置任何模型权重，',
        '  也不提供去除内容限制的功能或方法。',
        '· 模型的选择、获取与使用须遵守模型许可协议与所在地法律法规；',
        '  推荐使用已依法备案的模型服务或官方开源权重。',
        '· 你通过第三方模型生成的内容由你自行判断并承担责任，',
        '  本软件不对其准确性、合法性、可用性作任何担保。',
        '· 内置书库抓取的内容版权归原权利人，仅限个人离线阅读与研究，',
        '  不得传播、售卖或用于其他侵权用途；请遵守来源站点的服务条款与 robots 规则。',
        '· 成人向内容由你自行甄别；未成年人应在监护人陪同下使用，不得向其提供不适合的内容。',
        '· 本软件按「现状」提供，不对因使用造成的直接或间接损失承担责任；',
        '  因违反法律法规或第三方条款产生的后果由使用者自负。',
        '',
        '【主体信息】',
        '· 开发者：芥末（个人开发者）',
        ('· 联系：' + $script:ContactInfo),
        '· 官方网站：jiemoai.work（更新、公告与条款以此为准）',
        '· 本软件免费提供，不销售、不代购任何模型、算力或账号；',
        '  赞助为自愿赠与，与功能、授权、更新无关，不构成购买服务。',
        ('· 赞助联系：' + $script:SponsorInfo),
        '· 反馈与投诉：发到上面的邮箱，标题写「反馈」或「投诉」，7 个工作日内回复。',
        '',
        '【第三方组件】',
        '· llama.cpp（Vulkan 构建）、WebView2、Piper 等开源组件版权归各自权利人，',
        '  许可文本见「第三方与许可」及各运行时目录下的 LICENSE。',
        '',
        '【文件】装载器设置.ini（全局配置，在本程序目录）',
        '        槽位\模型1～模型4\槽位设置.ini（每个槽位自己的参数）',
        '        槽位\同名目录\装载记录.txt（这个模型最近几次装载用的路径/别名/上下文）',
        '        槽位\同名目录\引擎输出.log（每个槽位各自的日志；超过 20MB 会轮转成 .1）',
        '        启动日志.txt（本程序自己的报错记录）',
        '【模型根目录】见 ini 的 模型根目录（分号分隔多个），可在界面「模型目录」里改'
    ) -join "`r`n"

    $dlg = [Windows.Forms.Form]::new()
    $dlg.Text = '关于 ' + $script:AppName
    $dlg.ClientSize = [Drawing.Size]::new(568,608)
    $dlg.FormBorderStyle = 'FixedSingle'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterParent'
    $dlg.BackColor = $C_BG
    $dlg.Font = Get-UiFontRole 'DialogBody'
    Ensure-LoaderNative
    $dlg.add_HandleCreated({ param($s,$e) try { [LoaderUiNative]::EnableDarkTitle($s.Handle) } catch { } })

    $tb = [Windows.Forms.TextBox]::new()
    $tb.Location = [Drawing.Point]::new(16,16)
    $tb.Size = [Drawing.Size]::new(536,514)
    $tb.Multiline = $true
    $tb.ReadOnly = $true
    $tb.WordWrap = $true
    $tb.ScrollBars = 'Vertical'
    $tb.BackColor = $C_INPUT
    $tb.ForeColor = $C_TEXT
    $tb.BorderStyle = 'None'
    $tb.Font = Get-UiFontRole 'DialogBody'
    $tb.Text = $text
    Set-TextInputTheme $tb -UseInputSurface

    $ok = [Windows.Forms.Button]::new()
    $ok.Text = '关闭'
    $ok.Location = [Drawing.Point]::new(440,560)
    $ok.Size = [Drawing.Size]::new(112,34)
    $ok.FlatStyle = 'Flat'
    $ok.FlatAppearance.BorderSize = 1
    $ok.FlatAppearance.BorderColor = $C_BTN_BORDER
    $ok.FlatAppearance.MouseOverBackColor = $C_BTN_HOVER
    $ok.BackColor = $C_BTN
    $ok.ForeColor = $C_TEXT
    $ok.UseVisualStyleBackColor = $false
    $ok.Cursor = 'Hand'
    $ok.Font = Get-UiFontRole 'Button'
    Set-RoundedWithResize $ok 8
    $ok.add_Click({ $dlg.Close() })

    $dlg.Controls.AddRange(@($tb,$ok))
    $tb.SelectionStart = 0
    $tb.SelectionLength = 0
    $tb.add_Enter({ $tb.SelectionLength = 0 })
    $dlg.AcceptButton = $ok
    $dlg.CancelButton = $ok
    $script:AboutForm = $dlg
    $dlg.add_Shown({ try { $dlg.Activate() } catch {} })
    [void]$dlg.ShowDialog((DlgOwner))
  } catch {
    [void][Windows.Forms.MessageBox]::Show((DlgOwner), ("「关于」窗口没打开：" + $_.Exception.Message + "

这一段已经写进 启动日志.txt，可以直接发给作者。"), '关于', 'OK', 'Error')
  }
})

