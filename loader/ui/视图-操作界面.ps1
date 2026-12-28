# ---------- 20261215（模型4·API接入口）槽位4「API转发」面板 ----------
# 语义（用户定稿）：三条配置的上游是【线上大模型服务商】（OpenAI 兼容云 API），不是本机、不是局域网。
# 数据单向出站：本机发请求 → 打线上服务商 → 结果回给调用方（手机端经 P2P 网关 / 本地书库直连 127.0.0.1:1237）。
# 这个面板只在「槽位4 且 槽位类型=apihub」时显示；切回 大模型/语音/图像/视频 立即整体隐藏，不留任何控件。
$pnlHub = [Windows.Forms.Panel]::new()
# 20261216（第十轮）：面板下移到 y=100（「槽位类型」行 72..96，留 4px 净空），尺寸由 Update-HubPanelLayout 按实测行高现算（旧固定 414，标题/副说明/表头互相压字）
$pnlHub.Location = [Drawing.Point]::new(20,100)
$pnlHub.Size = [Drawing.Size]::new(600,410)
$pnlHub.BackColor = [Drawing.Color]::FromArgb(248,249,251)
$pnlHub.Visible = $false

# 20261216（第十轮）：按 PreferredSize 实测行高重排（旧 y=2/26/40 与 10.5b 标题 23、8.5pt 副说明 19 的实际盒高相撞）
$hubTitle = New-Label 'API转发（书库、P2P同用）' 2 2 0 0 $script:UiTokens.FontSizes.Section $true $C_TITLE
$hubSub   = New-Label '线上大模型 → 手机端 / 本地书库（单向出站，本机不对外暴露上游 Key）' 2 28 0 0 $script:UiTokens.FontSizes.Hint $false $C_HINT
$hubNote  = New-Label '本机发出请求打线上服务商，结果回给调用方；不会把本机模型推到线上，也不做反向同步。' 2 50 0 0 $script:UiTokens.FontSizes.Small $false $C_HINT

# 20261216：名称不再单独占界面列（它只读且恒等于模型名）；索引 1 保留为 0 宽兼容槽位，
# 避免重排 HubRows/HubCfgKeys 的数据下标。让出的宽度给 Base URL、Key 和模型名。
# 600 宽基准：启用 8-26 | Base URL 34-180 | Key 182-240 | 模型名 242-362 | 共N个 364-420
#   | 超时 422-454 | 拉取 456-498 | 测试 500-540 | ↑ 542-566 | ↓ 568-592（右留 8）
$script:HubCols = @(
    @{ X=8;   W=18;  HX=2;   HW=30  },
    @{ X=34;  W=0;   HX=34;  HW=0   },
    @{ X=34;  W=146; HX=34;  HW=146 },
    @{ X=182; W=58;  HX=182; HW=28  },
    @{ X=242; W=120; HX=240; HW=124 },
    @{ X=364; W=56;  HX=364; HW=56  },
    @{ X=422; W=32;  HX=422; HW=32  },
    @{ X=456; W=42;  HX=456; HW=42  },
    @{ X=500; W=40;  HX=500; HW=40  },
    @{ X=542; W=24;  HX=542; HW=24  },
    @{ X=568; W=24;  HX=568; HW=24  }
)
$hdrT = @('启用','名称','Base URL','Key','模型名（拉取后选）','共 N 个','超时','拉取','测试','↑','↓')
$script:HubHeaders = @()
for ($hi = 0; $hi -lt $hdrT.Count; $hi++) {
    $hc = $script:HubCols[$hi]
    $hl = New-Label ([string]$hdrT[$hi]) ([int]$hc.HX) 72 ([int]$hc.HW) 18 $script:UiTokens.FontSizes.Small $false $C_CAP
    $hl.Tag = $hi
    if ($hi -eq 1) { $hl.Visible = $false }
    $pnlHub.Controls.Add($hl)
    $script:HubHeaders += $hl
}

$script:HubRows = @()
for ($ri = 0; $ri -lt 3; $ri++) {
    $ry = 94 + ($ri * 41)
    $cChk = $script:HubCols[0]; $cName = $script:HubCols[1]; $cBase = $script:HubCols[2]; $cKey = $script:HubCols[3]
    $cModel = $script:HubCols[4]; $cCnt = $script:HubCols[5]; $cTo = $script:HubCols[6]
    $cPull = $script:HubCols[7]; $cTest = $script:HubCols[8]; $cUp = $script:HubCols[9]; $cDn = $script:HubCols[10]
    $hChk = [TechCheckBox]::new()
    $hChk.Location = [Drawing.Point]::new([int]$cChk.X,($ry + 7)); $hChk.Size = [Drawing.Size]::new(18,18); $hChk.FlatStyle = 'Flat'
    # 名称仅作为隐藏的数据兼容控件保留：界面不再显示只读重复列，Text 仍跟随模型名并供 Collect-HubPanel 落盘。
    $hName = [TechNameLabel]::new()
    $hName.Location = [Drawing.Point]::new([int]$cName.X,($ry + 2)); $hName.Size = [Drawing.Size]::new([int]$cName.W,28)
    $hName.AutoSize = $false
    $hName.AutoEllipsis = $true
    $hName.TextAlign = [Drawing.ContentAlignment]::MiddleLeft
    $hName.UseMnemonic = $false
    $hName.ForeColor = $C_TEXT
    $hName.Font = Get-UiFontRole 'Body'
    $hName.BackColor = [Drawing.Color]::Transparent
    $hName.Visible = $false
    $hBase = New-UiTextBox
    $hBase.Location = [Drawing.Point]::new([int]$cBase.X,($ry + 2)); $hBase.Size = [Drawing.Size]::new([int]$cBase.W,28)
    $hKey  = New-UiTextBox
    $hKey.Location = [Drawing.Point]::new([int]$cKey.X,($ry + 2)); $hKey.Size = [Drawing.Size]::new([int]$cKey.W,28)
    # Key 用密码框：界面上不回显明文；为空时表示「沿用 ini 里已存的那把」，不覆盖
    $hKey.UseSystemPasswordChar = $true
    # 模型名：下拉只选不填（DropDownList）；条目由该行「拉取」请求 {base_url}/v1/models 灌入
    $hModel = [TechCombo]::new()
    $hModel.DropDownStyle = 'DropDownList'
    $hModel.Location = [Drawing.Point]::new([int]$cModel.X,($ry + 2)); $hModel.Size = [Drawing.Size]::new([int]$cModel.W,28)
    $hCnt = New-Label '' ([int]$cCnt.X) ($ry + 6) ([int]$cCnt.W) 20 $script:UiTokens.FontSizes.Small $false $C_HINT
    $hTo = New-UiTextBox
    $hTo.Location = [Drawing.Point]::new([int]$cTo.X,($ry + 2)); $hTo.Size = [Drawing.Size]::new([int]$cTo.W,28); $hTo.Text = '60'
    $hPull = New-SmallButton '拉取' ([int]$cPull.X) ($ry + 4) ([int]$cPull.W) $false
    $hTest = New-SmallButton '测试' ([int]$cTest.X) ($ry + 4) ([int]$cTest.W) $false
    $hUp = New-SmallButton '↑' ([int]$cUp.X) ($ry + 4) ([int]$cUp.W) $false
    $hDn = New-SmallButton '↓' ([int]$cDn.X) ($ry + 4) ([int]$cDn.W) $false
    $hUp.Tag = $ri; $hDn.Tag = $ri; $hTest.Tag = $ri; $hPull.Tag = $ri
    $pnlHub.Controls.AddRange(@($hChk,$hName,$hBase,$hKey,$hModel,$hCnt,$hTo,$hPull,$hTest,$hUp,$hDn))
    $script:HubRows += @{ Chk=$hChk; Name=$hName; Base=$hBase; Key=$hKey; Model=$hModel; Cnt=$hCnt; To=$hTo; Pull=$hPull; Up=$hUp; Dn=$hDn; Test=$hTest; Pulled=$false; History=''; OldName='' }
    # 模型下拉换选 → 名称立即跟随该模型名（=模型名）
    $null = $hModel.add_SelectedIndexChanged({ param($src,$e) try { Update-HubRowName $script:HubRows[$ri] } catch { } }.GetNewClosure())
}

$chkHubAgg = [TechCheckBox]::new()
$chkHubAgg.Text = '聚合本地槽位1–3 的模型（书库可在同一入口调用本地模型与线上 API）'
$chkHubAgg.Location = [Drawing.Point]::new(2,208); $chkHubAgg.Size = [Drawing.Size]::new(590,24)
$chkHubAgg.FlatStyle = 'Flat'; $chkHubAgg.Checked = $true

# 默认路由说明文字实测 265px（8.5pt）：从 x=2 起占到 267 —— 「对外暴露」排到 280（旧 260 与说明文字重叠 5px）
$capHubRoute = New-Label '默认路由（model 名命中不到任何一条时走它）' 2 236 0 0 $script:UiTokens.FontSizes.Hint $false $C_CAP
$cmbHubRoute = [TechCombo]::new()
$cmbHubRoute.DropDownStyle = 'DropDownList'
$cmbHubRoute.Location = [Drawing.Point]::new(2,258); $cmbHubRoute.Size = [Drawing.Size]::new(150,28)
foreach ($rn in @('第1条','第2条','第3条')) { [void]$cmbHubRoute.Items.Add($rn) }
$cmbHubRoute.SelectedIndex = 0

# 对外暴露：默认只绑回环。0.0.0.0 / :: 只在用户显式选择时使用，绝不静默全接口开放。
$capHubBind = New-Label '对外暴露' 280 236 0 0 $script:UiTokens.FontSizes.Hint $false $C_CAP
$cmbHubBind = [TechCombo]::new()
$cmbHubBind.DropDownStyle = 'DropDownList'
$cmbHubBind.Location = [Drawing.Point]::new(280,258); $cmbHubBind.Size = [Drawing.Size]::new(200,28)
$script:HubBindKeys = @('0','1','4','5')
foreach ($bn in @('仅本机 127.0.0.1','局域网可访问 0.0.0.0','IPv6 直连 ::','远程互联 P2P 0.0.0.0')) { [void]$cmbHubBind.Items.Add($bn) }
$cmbHubBind.SelectedIndex = 0
$tipHubBind = [Windows.Forms.ToolTip]::new()
$tipHubBind.InitialDelay = 250
$tipHubBind.AutoPopDelay = 12000
$tipHubBind.ReshowDelay = 120

# 外部直连令牌：本机/P2P 宿主走回环不要求令牌；局域网/IPv6 直连由 api_hub.py 强制校验。
# 只提供复制动作，不在界面上回显明文，避免截图/录屏泄露。
$btnHubToken = New-SmallButton '复制直连密钥' 488 255 104 $false
$tipHubToken = [Windows.Forms.ToolTip]::new()
$tipHubToken.InitialDelay = 250
$tipHubToken.AutoPopDelay = 12000
$tipHubToken.ReshowDelay = 120
$tipHubToken.SetToolTip($btnHubToken, '生成或复制槽位4的外部直连密钥；本机书库和 P2P 宿主转发走回环，不需要填写。')

# 预览区：说明 284 / 刷新按钮 304-328 / 提示同排（实测 339px：64..403，面板内不越界）
$capHubPrev = New-Label '模型列表预览' 2 288 0 0 $script:UiTokens.FontSizes.Hint $false $C_CAP
$btnHubPrev = New-SmallButton '刷新' 2 308 56 $false
$lblHubPrevHint = New-Label '本机预览 GET 127.0.0.1:1237/v1/models?scope=all；局域网/IPv6 直连需点「复制直连密钥」' 64 310 0 0 $script:UiTokens.FontSizes.Small $false $C_HINT

$txtHubPrev = New-UiTextBox -Multiline -ReadOnly -Mono
$txtHubPrev.Location = [Drawing.Point]::new(2,336); $txtHubPrev.Size = [Drawing.Size]::new(592,44)
$txtHubPrev.ScrollBars = 'Vertical'

$lblHubMsg = New-Label '' 2 384 592 26 $script:UiTokens.FontSizes.Hint $false $C_HINT
$lblHubMsg.AutoSize = $false

$pnlHub.Controls.AddRange(@($hubTitle,$hubSub,$hubNote,$chkHubAgg,$capHubRoute,$cmbHubRoute,$capHubBind,$cmbHubBind,$btnHubToken,$capHubPrev,$btnHubPrev,$lblHubPrevHint,$txtHubPrev,$lblHubMsg))

# 面板交互：刷新预览 / 复制外部直连令牌 / 立即落盘 / 单条测试 / 上下移
$btnHubPrev.add_Click({ try { Refresh-HubPreview } catch { } })
$btnHubToken.add_Click({
    try {
        $tokenSlot = $script:Slots[3]
        if (-not $tokenSlot) {
            if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_WARN; $lblHubMsg.Text = '槽位4尚未初始化，暂时无法生成直连密钥。' }
            return
        }
        $hubTokenValue = Get-HubAccessToken $tokenSlot -Create
        if (-not $hubTokenValue) { throw '令牌为空' }
        [Windows.Forms.Clipboard]::SetText([string]$hubTokenValue)
        if ($lblHubMsg) {
            $lblHubMsg.ForeColor = $C_OK
            $lblHubMsg.Text = '已复制；外部客户端填入 API Key。本机/P2P 回环免填，首次生成后重新装载。'
        }
        try { Set-Status '槽位4直连密钥已复制（未在界面显示）' $C_OK } catch { }
    } catch {
        if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_ERR; $lblHubMsg.Text = ('复制直连密钥失败：' + $_.Exception.Message) }
    }
})
$chkHubAgg.add_CheckedChanged({ try { Save-HubPanel } catch { } })
$cmbHubRoute.add_SelectedIndexChanged({ try { Save-HubPanel } catch { } })
$cmbHubBind.add_SelectedIndexChanged({ try { Save-HubPanel } catch { }; try { Update-HubBindTip } catch { } })
for ($rIdx = 0; $rIdx -lt 3; $rIdx++) {
    $hr = $script:HubRows[$rIdx]
    # 行号用闭包捕获，不依赖 sender.Tag（事件里取 Tag 在不同宿主下行为不一致）
    $hr.Test.add_Click(({ param($src,$e) try { Test-HubCfgAt $rIdx } catch { } }).GetNewClosure())
    $hr.Pull.add_Click(({ param($src,$e) try { Pull-HubModelsAt $rIdx } catch { } }).GetNewClosure())
    $hr.Up.add_Click(({ param($src,$e) try { Move-HubCfg $rIdx (-1) } catch { } }).GetNewClosure())
    $hr.Dn.add_Click(({ param($src,$e) try { Move-HubCfg $rIdx 1 } catch { } }).GetNewClosure())
}

# 三条配置的 ini 键名：API1..3 + 聚合开关 + 默认路由；密钥键名（API<n>密钥）由 Test-SecretIniKey 纳入 DPAPI 密封
$script:HubCfgKeys = @('API1','API2','API3')
$script:HubStartAllowSavedModels = $false
$script:HubBootAutoScheduled = $false

function Get-HubCfgAt([int]$i) {
    # 从槽位4 的 ini 读第 i 条（0..2）；任何异常都回落空值，不打断界面
    $slot = $script:Slots[3]
    $p = $script:HubCfgKeys[$i]
    $o = [pscustomobject]@{ Idx = ($i + 1); Enabled = $false; Name = ''; Base = ''; Key = ''; Model = ''; Timeout = 60 }
    if (-not $slot) { return $o }
    try {
        $ev = ([string](Get-SlotIni $slot ($p + '启用'))).Trim().ToLowerInvariant()
        $o.Enabled = ($ev -in @('1','true','yes','on','是'))
        $o.Name  = [string](Get-SlotIni $slot ($p + '名称'))
        $o.Base  = [string](Get-SlotIni $slot ($p + '地址'))
        $o.Key   = [string](Get-SlotIni $slot ($p + '密钥'))
        $o.Model = [string](Get-SlotIni $slot ($p + '模型'))
        $tv = 0
        if ([int]::TryParse(([string](Get-SlotIni $slot ($p + '超时'))).Trim(), [ref]$tv) -and $tv -ge 5 -and $tv -le 600) { $o.Timeout = $tv }
    } catch { }
    return $o
}

# 名称列已从界面隐藏，但兼容数据仍保留：值默认 = 该行模型名；没有模型名时不覆盖旧 ini 名称。
# Sync 时把旧名称记进 OldName，模型为空时由 Collect 原样写回，避免旧配置/导入文件丢字段。
function Update-HubRowName($r) {
    if (-not $r -or -not $r.Name) { return }
    try {
        $m = ''
        if ($r.Model -and $r.Model.SelectedItem) { $m = ([string]$r.Model.SelectedItem).Trim() }
        if (-not $m) { $m = ([string]$r.History).Trim() }
        $r.Name.Text = $m
    } catch { }
}

function Sync-HubPanel {
    # ini → 控件。切到槽位4/切回时都调，保证界面永远等于真实配置
    if (-not $pnlHub) { return }
    for ($i = 0; $i -lt 3; $i++) {
        $c = Get-HubCfgAt $i
        $r = $script:HubRows[$i]
        try {
            $r.Chk.Checked = [bool]$c.Enabled
            $r.OldName = [string]$c.Name
            $r.Base.Text  = [string]$c.Base
            # Key 不回显明文：已配置过就留空，旁边用提示说明「留空=沿用已存密钥」
            $r.Key.Text = ''
            $kb = $(if ($c.Key) { $C_INPUT_OK } else { $C_INPUT })
            try { if ($r.Key.Tag -is [hashtable]) { $r.Key.Tag.Base = $kb } } catch { }
            $r.Key.BackColor = $kb
            # 模型名下拉：ini 里存过的历史值先保留在条目里；本轮未拉取成功前一律按「历史值·未校验」
            $r.Model.Items.Clear()
            $r.History = [string]$c.Model
            $r.Pulled = $false
            if ($r.History) { [void]$r.Model.Items.Add($r.History); $r.Model.SelectedIndex = 0; $r.Cnt.Text = '未校验' } else { $r.Cnt.Text = '' }
            $r.To.Text    = [string]$c.Timeout
            Update-HubRowName $r
        } catch { }
    }
    try {
        $slot = $script:Slots[3]
        $ag = ''
        if ($slot) { $ag = ([string](Get-SlotIni $slot '聚合本地槽位')).Trim() }
        # 默认开：老配置没有这个键时按 1 处理
        $chkHubAgg.Checked = -not ($ag -eq '0' -or $ag -eq 'false' -or $ag -eq 'off' -or $ag -eq '否')
        $dr = 0
        if ($slot) { [void][int]::TryParse(([string](Get-SlotIni $slot 'API默认路由')).Trim(), [ref]$dr) }
        if ($dr -lt 1 -or $dr -gt 3) { $dr = 1 }
        $cmbHubRoute.SelectedIndex = ($dr - 1)
        # 对外暴露：读槽位自己的 服务模式（没写过就按「仅本机」显示，绝不默认敞开）
        $bm = '0'
        if ($slot) { $bm = ([string](Get-SlotIni $slot '服务模式')).Trim() }
        $bx = [array]::IndexOf($script:HubBindKeys, $bm)
        if ($bx -lt 0) { $bx = 0 }
        $cmbHubBind.SelectedIndex = $bx
        Update-HubBindTip
    } catch { }
}

function New-HubAccessToken {
    # 32 字节 CSPRNG → URL-safe Base64；只用于外部网卡直连，不参与上游服务商 Key。
    $rng = $null
    try {
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        $bytes = New-Object byte[] 32
        $rng.GetBytes($bytes)
        return ([Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','-').Replace('/','_'))
    } catch {
        # 极端精简系统没有随机数服务时不允许退化成时间/机器名等可猜字符串；直接失败，由调用方提示。
        throw '系统加密随机数生成器不可用'
    } finally {
        if ($rng) { try { $rng.Dispose() } catch { } }
    }
}

function Get-HubAccessToken([object]$slot, [switch]$Create) {
    # 复用槽位4的「API密钥」键：它已纳入 DPAPI 密封、迁移和 Send-RemoteKeys 既有口径。
    # 该密钥只在非回环入站时由 api_hub.py 校验；本机回环与 P2P 宿主代理不因缺少它中断。
    if (-not $slot) { return '' }
    $token = ''
    try { $token = [string](Get-SlotIni $slot 'API密钥') } catch { $token = '' }
    if ([string]::IsNullOrWhiteSpace($token) -and $Create) {
        $token = New-HubAccessToken
        Set-SlotIni $slot 'API密钥' $token
        try { $slot.ApiKey = $token } catch { }
    }
    return ([string]$token).Trim()
}

function Get-HubBindHost([object]$slot) {
    # hub 的监听地址：只按槽位自己的「服务模式」决定，默认回环。
    # 0 本地 → 127.0.0.1；1 局域网 / 5 远程P2P → 0.0.0.0；4 IPv6 → '::'。绝不静默绑全接口。
    $m = 0
    try { $m = Get-EffMode $slot } catch { $m = 0 }
    if ($m -eq 4) { return '::' }
    if ($m -eq 1 -or $m -eq 2 -or $m -eq 5) {
        # 局域网/P2P/外网直连：绑 0.0.0.0 同时覆盖回环与网卡（页面 https→http 取引擎也走回环）
        return '0.0.0.0'
    }
    return '127.0.0.1'
}

function Update-HubBindTip {
    if (-not $cmbHubBind -or -not $tipHubBind) { return }
    try {
        $key = ''
        $bi = $cmbHubBind.SelectedIndex
        if ($bi -ge 0 -and $bi -lt $script:HubBindKeys.Count) { $key = [string]$script:HubBindKeys[$bi] }
        $port = 1237
        try { if ($script:Slots[3]) { $port = [int](Get-SlotPortOf $script:Slots[3]) } } catch { }
        if ($port -lt 1) { $port = 1237 }
        $tip = switch ($key) {
            '4' {
                $v6 = ''
                try { $v6 = [string](Get-V6IP) } catch { }
                $base = 'IPv6 直连：监听 ::（IPv6/IPv4 双栈）。对端用 http://[IPv6地址]:' + [string]$port + '/v1 连接，数据不经过 P2P 中继；但仍需把地址告诉对端，并放行系统/路由器的 IPv6 入站防火墙。'
                if ($v6) { $base += "`n本机首选 IPv6：$v6" } else { $base += "`n暂未取到全球 IPv6 地址。" }
                $base
            }
            '1' { '局域网可访问：监听 0.0.0.0；同局域网设备通过本机 IPv4 地址和端口 ' + [string]$port + ' 连接，系统防火墙需放行。' }
            '5' { '远程互联/P2P：监听 0.0.0.0 供本机远程页与局域网回环访问；跨网连接走 WebRTC 直连（TURN 中继已删除，不做中继保底）。' }
            default { '仅本机访问：监听 127.0.0.1，手机和其他电脑不能直接连接此端口。' }
        }
        if ($key -eq '1' -or $key -eq '4' -or $key -eq '5') {
            $tip += "`n从局域网/IPv6 网卡直连时需点右侧「复制直连密钥」，并在客户端 API Key/令牌中填写；经 P2P 宿主转发的本机回环请求不受影响。"
        }
        $tipHubBind.SetToolTip($cmbHubBind, $tip)
    } catch { }
}

function Collect-HubPanel {
    # 控件 → 三条配置数组（含 key 原值；空白 key 表示沿用 ini 里已存的，不回传明文给调用方展示）
    $out = @()
    for ($i = 0; $i -lt 3; $i++) {
        $r = $script:HubRows[$i]
        $tv = 60
        [void][int]::TryParse(([string]$r.To.Text).Trim(), [ref]$tv)
        if ($tv -lt 5) { $tv = 5 }; if ($tv -gt 600) { $tv = 600 }
        # 界面不显示名称；落盘名称仍优先取当前模型名，模型为空时保留 ini 旧名称。
        $mdName = ([string]$r.Model.SelectedItem).Trim()
        if (-not $mdName) { $mdName = ([string]$r.History).Trim() }
        $nmOut = $(if ($mdName) { $mdName } else { [string]$r.OldName })
        $out += [pscustomobject]@{
            Idx     = ($i + 1)
            Enabled = [bool]$r.Chk.Checked
            Name    = $nmOut
            Base    = ([string]$r.Base.Text).Trim()
            Key     = [string]$r.Key.Text
            Model   = ([string]$r.Model.SelectedItem).Trim()
            Pulled  = [bool]$r.Pulled
            History = [string]$r.History
            Timeout = $tv
        }
    }
    return $out
}

function Save-HubPanel {
    # 控件 → ini。只写槽位4；空白 Key 不覆盖已存值（避免用户看不到明文就把 Key 清空）
    $slot = $script:Slots[3]
    if (-not $slot) { return }
    $cfgs = Collect-HubPanel
    for ($i = 0; $i -lt 3; $i++) {
        $p = $script:HubCfgKeys[$i]
        $c = $cfgs[$i]
        try {
            Set-SlotIniIfChanged $slot ($p + '启用') $(if ($c.Enabled) { '1' } else { '0' })
            Set-SlotIniIfChanged $slot ($p + '名称') $c.Name
            Set-SlotIniIfChanged $slot ($p + '地址') $c.Base
            Set-SlotIniIfChanged $slot ($p + '模型') $c.Model
            Set-SlotIniIfChanged $slot ($p + '超时') ([string]$c.Timeout)
            if ($c.Key) { Set-SlotIni $slot ($p + '密钥') $c.Key }
        } catch { }
    }
    try { Set-SlotIniIfChanged $slot '聚合本地槽位' $(if ($chkHubAgg.Checked) { '1' } else { '0' }) } catch { }
    try { Set-SlotIniIfChanged $slot 'API默认路由' ([string]($cmbHubRoute.SelectedIndex + 1)) } catch { }
    # 对外暴露 → 槽位自己的 服务模式（0 本机 / 1 局域网 / 4 IPv6 / 5 P2P）
    try {
        $bk = '0'
        $bi = $cmbHubBind.SelectedIndex
        if ($bi -ge 0 -and $bi -lt $script:HubBindKeys.Count) { $bk = [string]$script:HubBindKeys[$bi] }
        Set-SlotIniIfChanged $slot '服务模式' $bk
    } catch { }
    # 未拉取成功的行按「未配置」处理：环境变量 JSON 里不带 model（见 Get-HubEnvPairs），
    # 这里只在界面上提示，不把历史值从 ini 里抹掉。
    $unverified = @()
    for ($i = 0; $i -lt 3; $i++) { if (-not $cfgs[$i].Pulled) { $unverified += ('第' + ($i + 1) + '条') } }
    if ($unverified.Count -gt 0) {
        $msg = ($unverified -join '、') + ' 本轮未拉取校验，启动时沿用已存模型（建议点「拉取」校验）'
        if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_WARN; $lblHubMsg.Text = $msg }
        try { Set-Status $msg $C_WARN } catch { }
    }
    try { Update-DshLoaderRegistrar } catch { }
}

function Move-HubCfg([int]$i, [int]$dir) {
    # 上下移一条配置。不能只挪界面控件：Key 框空白表示「沿用 ini 已存值」，
    # 光换文字会把 A 的 Key 留在第1条、B 的 Key 留在第2条，越挪越乱。
    # 所以按 ini 的真实值整体读出来 → 对调 → 整体写回 → 再回刷界面。
    $j = $i + $dir
    if ($i -lt 0 -or $i -gt 2 -or $j -lt 0 -or $j -gt 2) { return }
    $slot = $script:Slots[3]
    if (-not $slot) { return }
    try { Save-HubPanel } catch { }
    $all = @()
    for ($k = 0; $k -lt 3; $k++) { $all += (Get-HubCfgAt $k) }
    $tmp = $all[$i]; $all[$i] = $all[$j]; $all[$j] = $tmp
    for ($k = 0; $k -lt 3; $k++) {
        $p = $script:HubCfgKeys[$k]
        $c = $all[$k]
        try {
            Set-SlotIniIfChanged $slot ($p + '启用') $(if ($c.Enabled) { '1' } else { '0' })
            Set-SlotIniIfChanged $slot ($p + '名称') ([string]$c.Name)
            Set-SlotIniIfChanged $slot ($p + '地址') ([string]$c.Base)
            Set-SlotIniIfChanged $slot ($p + '模型') ([string]$c.Model)
            Set-SlotIniIfChanged $slot ($p + '超时') ([string]$c.Timeout)
            # 密钥即使为空也写一次：对调后空位必须真的清掉，否则会串到另一条上
            Set-SlotIni $slot ($p + '密钥') ([string]$c.Key)
        } catch { }
    }
    try { Sync-HubPanel } catch { }
    try { Update-DshLoaderRegistrar } catch { }
    if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_TEXT; $lblHubMsg.Text = ('已把第' + [string]($i + 1) + '条与第' + [string]($j + 1) + '条对调。') }
}

function Get-HubEnvPairs {
    # 启动 hub 子进程时注入：配置 JSON（不含 Key）+ 三条 Key 各自独立环境变量
    # Key 只经环境变量传给子进程，不进命令行、不进日志
    $cfgs = Collect-HubPanel
    $arr = @()
    $dflt = $cmbHubRoute.SelectedIndex + 1
    for ($i = 0; $i -lt 3; $i++) {
        $c = $cfgs[$i]
        $k = [string]$c.Key
        if (-not $k) { try { $k = [string](Get-SlotIni $script:Slots[3] ($script:HubCfgKeys[$i] + '密钥')) } catch { } }
        # 未拉取成功（Pulled=$false）的行按未配置处理：model 留空，hub 侧 load_configs 会丢弃该条目
        # 20261228：手动停止后再点启动也要沿用 ini 已存模型；原先仅自动启动放行 HubStartAllowSavedModels，会导致 API1 被静默丢弃
        $modelOut = $(if ($c.Pulled) { $c.Model } elseif ($c.History) { $c.History } else { $c.Model })
        $arr += [pscustomobject]@{
            idx     = $c.Idx
            name    = $(if ($c.Name) { $c.Name } else { '第' + [string]$c.Idx + '条' })
            base_url = $c.Base
            model   = $modelOut
            timeout = $c.Timeout
            enabled = [bool]$c.Enabled
            default = ([bool]$c.Enabled -and $c.Idx -eq $dflt)
            keyEnv  = 'DIYAI_APIKEY_' + [string]$c.Idx
        }
    }
    return $arr
}

# 纯逻辑：请求上游 {base_url}/v1/models，返回模型 id 列表。不碰 UI，可单独自测。
# 返回 @{ ok=[bool]; ids=[string[]]; reason=[string]; count=[int] }
function Get-UpstreamModelIds {
    param(
        [string]$BaseUrl,
        [string]$Key,
        [int]$TimeoutMs
    )
    $result = @{ ok = $false; ids = @(); reason = ''; count = 0 }
    $base = ([string]$BaseUrl).Trim().TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($base)) { $result.reason = '未填 Base URL（线上服务商的 /v1 地址）'; return $result }
    # 口径对齐 Test-HubCfgAt：Base URL 通常已带 /v1（hub 侧也是直接拼 /chat/completions），
    # 这里只在末尾没有 /v1 时才补，避免拼成 /v1/v1/models 导致一律 404。
    $u = $(if ($base -match '/v1$') { $base + '/models' } else { $base + '/v1/models' })
    $headers = @{ 'Accept' = 'application/json' }
    if (-not [string]::IsNullOrWhiteSpace($Key)) { $headers['Authorization'] = 'Bearer ' + $Key }
    $timeoutSec = [Math]::Max(3, [Math]::Min(600, [int]([Math]::Round($TimeoutMs / 1000.0))))
    $body = ''
    $code = 0
    $wstatus = ''
    try {
        $body = Get-HttpText $u $headers $timeoutSec
    } catch {
        # PS7 会把 WebException 包成 MethodInvocationException，状态码 / Status 要下钻到 InnerException 取
        $ex = $_.Exception
        while ($ex.InnerException) { $ex = $ex.InnerException }
        try { if ($ex.Response) { $code = [int]$ex.Response.StatusCode } } catch { }
        try { $wstatus = [string]$ex.Status } catch { }
        $msg = [string]$_.Exception.Message
        if ($code -eq 401 -or $code -eq 403) {
            $result.reason = "HTTP $code：Key 无效或无访问权限（请检查密钥是否填对、额度是否充足）"
        } elseif ($wstatus -eq 'NameResolutionFailure' -or $msg -match '无法解析|未能解析|UnknownHost|Name or service not known|No such host|不知道这样的主机|没有这样的主机|DNS') {
            $result.reason = 'DNS 解析失败：域名无法解析，请检查 Base URL 是否正确'
        } elseif ($wstatus -eq 'Timeout' -or $msg -match '超时|timed out|Timeout|operation timed out') {
            $result.reason = '连接 / 读取超时：上游不可达或响应过慢'
        } elseif ($code -gt 0) {
            $result.reason = "HTTP $code：上游返回错误状态码"
        } else {
            $result.reason = '请求失败：' + $msg
        }
        return $result
    }
    $j = $null
    try { $j = ConvertFrom-JsonCompat $body } catch { $j = $null }
    $ids = @()
    if ($null -ne $j) {
        $src = $null
        if ($j.data -is [System.Collections.IList]) { $src = $j.data }
        elseif ($j.models -is [System.Collections.IList]) { $src = $j.models }
        if ($null -ne $src) {
            foreach ($d in $src) {
                $id = [string]$d.id
                if (-not [string]::IsNullOrWhiteSpace($id)) { $ids += $id }
            }
        }
    }
    if ($ids.Count -eq 0) {
        $result.reason = '返回体不是 OpenAI 格式：缺少 data 模型数组'
        return $result
    }
    $result.ok = $true
    $result.ids = $ids
    $result.count = $ids.Count
    return $result
}

# 把一条配置的模型名回写到该行下拉（保留历史值标注）
function Set-HubRowModel {
    param($r, [string]$Model, [bool]$Pulled)
    $r.Model.Items.Clear()
    $r.History = $Model
    if ($Model) { [void]$r.Model.Items.Add($Model); $r.Model.SelectedIndex = 0 }
    $r.Pulled = [bool]$Pulled
    if ($Pulled) { $r.Cnt.Text = '' } elseif ($Model) { $r.Cnt.Text = '未校验' } else { $r.Cnt.Text = '' }
    Update-HubRowName $r   # 20261216（第十轮）：名称跟随模型名
}

function Pull-HubModelsAt([int]$i) {
    $r = $script:HubRows[$i]
    if (-not $r) { return }
    $name = $(if ($r.Name.Text) { $r.Name.Text } else { '第' + ($i + 1) + '条' })
    $base = ([string]$r.Base.Text).Trim()
    if ([string]::IsNullOrWhiteSpace($base)) {
        if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_ERR; $lblHubMsg.Text = ('「' + $name + '」没填 Base URL（线上服务商的 /v1 地址，例如 https://api.xxx.com/v1）') }
        return
    }
    $k = [string]$r.Key.Text
    if (-not $k) { try { $k = [string](Get-SlotIni $script:Slots[3] ($script:HubCfgKeys[$i] + '密钥')) } catch { } }
    $tv = 60
    [void][int]::TryParse(([string]$r.To.Text).Trim(), [ref]$tv)
    if ($tv -lt 5) { $tv = 5 }; if ($tv -gt 600) { $tv = 600 }
    if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_TEXT; $lblHubMsg.Text = ('正在拉取「' + $name + '」的模型列表…'); $lblHubMsg.Refresh(); [Windows.Forms.Application]::DoEvents() }
    $res = Get-UpstreamModelIds $base $k ($tv * 1000)
    if ($res.ok) {
        $r.Model.Items.Clear()
        foreach ($id in $res.ids) { [void]$r.Model.Items.Add($id) }
        $r.Model.SelectedIndex = 0
        $r.Pulled = $true
        $r.History = [string]$res.ids[0]
        $r.Cnt.Text = '共 ' + [string]$res.count + ' 个'
        Update-HubRowName $r   # 20261216（第十轮）：拉取并选中模型后名称自动 = 该模型名
        if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_OK; $lblHubMsg.Text = ('「' + $name + '」拉取成功：共 ' + [string]$res.count + ' 个模型，已选中「' + [string]$res.ids[0] + '」') }
    } else {
        # 保留旧历史值并标注未校验；下拉不清空用户已有配置
        Set-HubRowModel $r $r.History $false
        if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_ERR; $lblHubMsg.Text = ('「' + $name + '」拉取失败：' + $res.reason) }
    }
}

function Test-HubCfgAt([int]$i) {
    # 单条「测试连接」：GET 上游 /models，回显状态码与首包延迟（不打印 Key）
    $c = (Collect-HubPanel)[$i]
    $name = $(if ($c.Name) { $c.Name } else { '第' + [string]($i + 1) + '条' })
    if (-not $c.Base) { if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_ERR; $lblHubMsg.Text = ('「' + $name + '」没填 Base URL（线上服务商的 /v1 地址，例如 https://api.xxx.com/v1）') }; return }
    if ($c.Base -match '（') { if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_ERR; $lblHubMsg.Text = ('「' + $name + '」填的是占位提示，不是真实地址') }; return }
    $k = [string]$c.Key
    if (-not $k) { try { $k = [string](Get-SlotIni $script:Slots[3] ($script:HubCfgKeys[$i] + '密钥')) } catch { } }
    $h = @{ 'Accept' = 'application/json' }
    if ($k) { $h['Authorization'] = 'Bearer ' + $k }
    $u = $c.Base.TrimEnd('/') + '/models'
    if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_TEXT; $lblHubMsg.Text = ('正在测试「' + $name + '」…'); $lblHubMsg.Refresh(); [Windows.Forms.Application]::DoEvents() }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $code = 0; $cnt = -1; $why = ''
    try {
        $resp = Invoke-WebRequest -Uri $u -Headers $h -Method Get -TimeoutSec ([Math]::Min(20, [Math]::Max(5, $c.Timeout))) -UseBasicParsing -ErrorAction Stop
        $sw.Stop()
        $code = [int]$resp.StatusCode
        try {
            $j = ConvertFrom-JsonCompat ([string]$resp.Content)
            if ($j -and $j.data) { $cnt = @($j.data).Count } elseif ($j -and $j.models) { $cnt = @($j.models).Count }
        } catch { }
    } catch {
        $sw.Stop()
        try { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } } catch { }
        $why = $_.Exception.Message
        # 异常里可能带上完整 URL，但不会带 Authorization；再兜一层把 Bearer 字样剔掉
        $why = ([string]$why) -replace '(?i)bearer\s+\S+', 'Bearer ***'
    }
    if ($lblHubMsg) {
        if ($code -ge 200 -and $code -lt 300) {
            $lblHubMsg.ForeColor = $C_OK
            $lblHubMsg.Text = ('「' + $name + '」连接正常：HTTP ' + [string]$code + '，首包 ' + [string]$sw.ElapsedMilliseconds + 'ms' + $(if ($cnt -ge 0) { '，模型 ' + [string]$cnt + ' 个' } else { '' }))
        } else {
            $lblHubMsg.ForeColor = $C_ERR
            $t = ('「' + $name + '」连接失败：' + $(if ($code -gt 0) { 'HTTP ' + [string]$code + '，' } else { '' }) + [string]$sw.ElapsedMilliseconds + 'ms')
            if ($why) { $t += ('；' + $why) }
            $lblHubMsg.Text = $t
        }
    }
}

function Refresh-HubPreview {
    # 实时打本机 1237 的聚合模型列表，展示「归属 + 模型名」，线上/本地分开标注
    if (-not $txtHubPrev) { return }
    $slot = $script:Slots[3]
    $port = 1237
    try { if ($slot) { $port = [int](Get-SlotPortOf $slot) } } catch { }
    $txtHubPrev.Text = '正在读取 127.0.0.1:' + [string]$port + '/v1/models?scope=all …'
    try { $txtHubPrev.Refresh(); [Windows.Forms.Application]::DoEvents() } catch { }
    $u = 'http://127.0.0.1:' + [string]$port + '/v1/models?scope=all'
    $j = $null
    try { $j = Get-ApiJson $u $null 6 } catch { $j = $null }
    if ($null -eq $j) {
        $txtHubPrev.Text = ('读不到：127.0.0.1:' + [string]$port + ' 没有响应。' + [Environment]::NewLine +
            '先在下方点「装载并切换」把 API转发 服务启动起来（或点右侧模型4 卡片上的「启动」）。')
        if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_ERR; $lblHubMsg.Text = 'API转发 服务未启动或端口不通' }
        return
    }
    if ($j.PSObject.Properties['error'] -and $j.error) {
        $em = ''
        try { $em = [string]$j.error.message } catch { $em = [string]$j.error }
        $txtHubPrev.Text = '服务端返回错误：' + $em
        if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_ERR; $lblHubMsg.Text = $em }
        return
    }
    $sb = [Text.StringBuilder]::new()
    $lw = 0; $lc = 0
    try {
        foreach ($m in @($j.data)) {
            if (-not $m) { continue }
            $ob = ''
            try { $ob = [string]$m.owned_by } catch { }
            $id = ''
            try { $id = [string]$m.id } catch { }
            if (-not $id) { continue }
            $tag = $(if ($ob -like 'local*') { '本地' } else { '线上' })
            if ($ob -like 'local*') { $lc++ } else { $lw++ }
            [void]$sb.AppendLine(('[' + $tag + '] ' + $id + $(if ($ob) { '   （' + $ob + '）' } else { '' })))
        }
    } catch { }
    $warn = ''
    try { if ($j.PSObject.Properties['localWarning'] -and $j.localWarning) { $warn = [string]$j.localWarning } } catch { }
    $head = '合计 ' + [string]($lw + $lc) + ' 个：线上 ' + [string]$lw + '，本地 ' + [string]$lc
    if ($warn) { $head += ('；本地部分不可用：' + $warn) }
    $txtHubPrev.Text = ($head + [Environment]::NewLine + $sb.ToString())
    if ($lblHubMsg) { $lblHubMsg.ForeColor = $C_OK; $lblHubMsg.Text = $head }
}

# 20261216（第十轮）：这里原来又给 测试/拉取/↑/↓/刷新 各绑了一遍 add_Click（$this.Tag 版）——
# 与上面 3963-3966/3956 的闭包版重复，点一次会执行两遍（测试/拉取打两次网络，↑/↓ 连移两格）。已删除重复块，只留闭包版。

$form.Controls.AddRange(@($lblTitle,$lblSub,$capModel,$cmbModel,$capKind,$cmbKind,$lblDetail,$txtModel,$btnPickModel,$btnSdAdv,
  $capCtx,$txtCtx,$lblCtxHint,$capKey,$txtKey,$capNet,$rdoLocal,$rdoLan,$rdoWan,$rdoV6,$rdoRemote,$chkFollow,$lblFollowHint,$capConn,$txtLimit,$lblConnHint,$lblAddr,$txtAddr,$lblAddrHint,
  $capMem,$cmbAlloc,$cmbGpu,$lblGpuName,$lblPct,$txtPct,$lblPctUnit,$lblCalc,$lblMoe,$txtMoe,$lblMoeUnit,$lblMoeHint,
  $lblCodecCap,$cmbCodec,$lblCodecHint,$lblDevCap,$cmbDevice,$lblDevHint,$lblStepsCap,$txtSteps,$lblStepsHint,$lblTtsNote,
  $btnLoad,$btnStop,$btnFolder,$btnHelp,$btnAbout,$capView,$pnlView,$lblStatus,$lblStats,$btnLatest,$lblLogHint,$txtLog,$txtConn,
  $lstConn,$lblConnTitle,$lstBlock,$lblBlockTitle,$btnConnRefresh,$btnConnBlock,$btnConnUnblock,$btnConnKick,$pnlRemote,$pnlLib,$pnlAd,$pnlHub))
# 20261216（第十轮）：广告带不再是「浮层」——它占布局里专属的一行（见 Update-ViewLayout 的 adY / contentBottom），
# 所有视图在它上方结束，所以这里不再 BringToFront 置顶；API转发 面板也和别的控件互不重叠，同样不用提层。

# ---------- 右侧多模型槽位栏：最多 4 个模型同时挂，各自端口 / 目录 / 日志 ----------
# 标题/提示/按钮/卡片的位置不写死：提示会换行（不同字号、不同 DPI 行数不一样），
# 写死坐标就会出现「一行提示被按钮压住」「第一张卡片顶到按钮上」这种叠字。
# 统一由 Layout-SlotSidebar 按实际测量高度往下排。
$lblSlotCap  = New-Label '多模型并行（最多 4 个）' 646 10 206 20 $script:UiTokens.FontSizes.Section $true $C_TITLE
$lblSlotCap.AutoSize = $true
$lblSlotHint = New-Label '点「切换到此」用那个模型；每个模型独立端口、目录、日志，可以同时各跑一个' 646 30 206 18 $script:UiTokens.FontSizes.Small $false $C_HINT
$lblSlotHint.AutoSize = $true
$lblSlotHint.MaximumSize = [Drawing.Size]::new(206, 0)
$btnAllStart = New-SmallButton '一键启动全部' 646 48 100 $true
$btnAllStop  = New-SmallButton '全部停止' 752 48 94 $false
$form.Controls.AddRange(@($lblSlotCap,$lblSlotHint,$btnAllStart,$btnAllStop))

$script:SlotUI = @()
$script:SlotUicache = @{}     # 槽位 ini 路径 → "修改时间|端口|模型名"（卡片每 3 秒刷新不必重读 ini）
$script:NextSlotUI = $null
for ($si = 1; $si -le $script:SlotCount; $si++) {
    $pnlS = [Windows.Forms.Panel]::new()
    $pnlS.Location = [Drawing.Point]::new(640, 0)
    $pnlS.Size = [Drawing.Size]::new(206,148)
    $pnlS.BackColor = $C_CARD
    $pnlS.BorderStyle = 'None'

    $cBar = [Windows.Forms.Panel]::new()
    $cBar.Location = [Drawing.Point]::new(1,1)
    $cBar.Size = [Drawing.Size]::new(4,144)
    $cBar.BackColor = [Drawing.Color]::FromArgb(20,86,220)
    $cBar.Visible = $false

    $cCap = New-Label ($script:Slots[$si - 1].Name + ' · 端口 ' + [string]$script:Slots[$si - 1].Port) 14 8 180 18 $script:UiTokens.FontSizes.Section $true $C_TITLE
    # 20261216（第十轮）：9pt 下「模型1 · 大模型 · 端口 1234」「模型4 · API转发（书库、P2P同用）」实测 184/204px > 180 框宽，
    # 原来直接溢出画到卡片边缘被硬切；改单行省略号（悬停 ToolTip 在 Update-SlotUI 里另有全名）
    $cCap.AutoEllipsis = $true
    $cCap.AutoSize = $false
    $cMod = New-Label '（未配置）' 14 28 180 34 $script:UiTokens.FontSizes.Small $false $C_TEXT
    $cMod.AutoSize = $false
    # 名字太长时用省略号，而不是把 24 个全角汉字硬塞进 180px 的标签（以前右边直接被裁掉）
    $cMod.AutoEllipsis = $true
    $cSub = New-Label '' 14 46 180 17 $script:UiTokens.FontSizes.Small $false $C_HINT
    $cSub.Visible = $false
    $cSta = New-Label '未运行' 14 66 180 16 $script:UiTokens.FontSizes.Small $false $C_HINT

    $cSel   = New-SmallButton '切换到此' 10 96 74 $false
    $cStart = New-SmallButton '启动' 88 96 56 $true
    $cStop  = New-SmallButton '停止' 148 96 48 $false
    $cSel.Tag = $si; $cStart.Tag = $si; $cStop.Tag = $si

    $pnlS.Controls.AddRange(@($cBar,$cCap,$cMod,$cSub,$cSta,$cSel,$cStart,$cStop))
    $cBar.BringToFront()
    $form.Controls.Add($pnlS)
    $script:SlotUI += @{ Panel=$pnlS; Cap=$cCap; Model=$cMod; Sub=$cSub; State=$cSta; BtnSel=$cSel; BtnStart=$cStart; BtnStop=$cStop; Bar=$cBar; IsCur=$false }

    $cSel.add_Click({ Select-Slot ([int]$this.Tag) $true })
    $cStart.add_Click({
        $n = [int]$this.Tag
        $sl = $script:Slots[$n - 1]
        $ph = Get-SlotPhase $sl
        if ($ph -ne 'stop') {
            Set-Status ('「' + $sl.Name + '」' + $(if ($ph -eq 'run') { '正在运行，不用再启动。' } else { '正在加载，别重复点启动（会抢端口）。' })) $C_TEXT
            Update-SlotUI
            return
        }
        Set-Status ('正在启动「' + $sl.Name + '」...') $C_TEXT
        $err = Start-SlotQuick $sl
        if ($err) { Set-Status $err $C_ERR }
        else {
            # 别再说「约 5–10 秒」：大模型冷加载 1–15 分钟，写死 5–10 秒会让人以为失败了又点一次
            $szTxt = ''
            try {
                $mpQ = Get-SlotIni $sl '模型路径'
                if (-not $mpQ) { $rcQ = Get-SlotRecInfo $sl; if ($rcQ) { $mpQ = $rcQ.Path } }
                if ($mpQ -and (Test-Path -LiteralPath $mpQ)) { $szTxt = '（模型约 ' + [string]([math]::Round((Get-Item -LiteralPath $mpQ).Length / 1GB, 1)) + ' GB，冷加载可能几分钟）' }
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            Set-Status ('「' + $sl.Name + '」正在启动' + $szTxt + '，端口就绪后卡片会变成「运行中」。') $C_TEXT
        }
        Update-SlotUI
    })
    $cStop.add_Click({
        $n = [int]$this.Tag
        $sl = $script:Slots[$n - 1]
        $msg = Stop-SlotEngine $sl
        if ($msg) { Set-Status ('没能停止「' + $sl.Name + '」：' + $msg) $C_ERR }
        else { Set-Status ('已停止「' + $sl.Name + '」。') $C_TEXT }
        Update-SlotUI
    })
}

# 槽位栏整体随页面切换显隐：标题 / 提示 / 两个一键按钮 + 四张卡片面板
$script:SlotSidebarControls = @($lblSlotCap, $lblSlotHint, $btnAllStart, $btnAllStop)
foreach ($u in $script:SlotUI) { if ($u.Panel) { $script:SlotSidebarControls += $u.Panel } }

# 20261216（第十轮）：读控件「自己」的 Visible 标志。Control.Visible 在窗体还没显示时（-LayoutCheck 自检不显示窗体）
# 会连带父链返回 false，布局代码必须读自身标志才能和运行时一致。
function Test-OwnVisible($c) {
    if ($null -eq $c) { return $false }
    try {
        $m = [Windows.Forms.Control].GetMethod('GetState', [System.Reflection.BindingFlags]'NonPublic,Instance')
        return [bool]$m.Invoke($c, @([int]2))
    } catch { return [bool]$c.Visible }
}

# 右侧槽位栏统一排版：标题 → 提示（自动换行，按实测高度）→ 按钮 → 四张卡片，谁都不压谁
# 1.0.83 起 x 由 Update-ViewLayout 按客户区宽度算好放进 $script:SlotX（栏宽恒为 206，贴右边缘）
function Layout-SlotSidebar {
    $x = 640; $w = 206
    try { if ($script:SlotX) { $x = [int]$script:SlotX } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { if ($script:SlotW) { $w = [int]$script:SlotW } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $lblSlotHint.MaximumSize = [Drawing.Size]::new($w, 0)
    $lblSlotCap.Location = [Drawing.Point]::new($x, 8)
    $lblSlotHint.Location = [Drawing.Point]::new($x, $lblSlotCap.Bottom + 3)
    $btnTop = $lblSlotHint.Bottom + 6
    $btnAllStart.Location = [Drawing.Point]::new($x, $btnTop)
    $btnAllStop.Location = [Drawing.Point]::new($x + 106, $btnTop)
    $cardTop = $btnTop + $btnAllStart.Height + 8

    # 20261216（第十轮）：下界取「内容区底」（Update-ViewLayout 里算好的 $script:ContentBottom = 广告带上沿-8 或 标签栏上沿-8）——
    # 旧写法取 capView.Top-12（标签栏上沿附近），广告带一出现，第 4 张卡片就被广告带盖掉下半截。
    $limit = 658
    try {
        if ($script:ContentBottom) { $limit = [int]$script:ContentBottom - 2 } else { $limit = $capView.Top - 12 }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $n = [Math]::Max(1, $script:SlotCount)
    $pitch = [int][Math]::Floor(($limit - $cardTop) / $n)
    if ($pitch -gt 158) { $pitch = 158 }
    if ($pitch -lt 122) { $pitch = 122 }        # 再小按钮就放不下，宁可略微超出也先保证不叠字
    $gap = [Math]::Min(8, [Math]::Max(4, $pitch - 148))
    $cardH = $pitch - $gap
    if ($cardH -gt 148) { $cardH = 148 }
    for ($i = 0; $i -lt $script:SlotUI.Count; $i++) {
        $u = $script:SlotUI[$i]
        $u.Panel.Location = [Drawing.Point]::new($x, $cardTop + $i * $pitch)
        $u.Panel.Size = [Drawing.Size]::new($w, $cardH)
        try {
            $u.Bar.Size = [Drawing.Size]::new(4, $cardH - 4)
            $u.Cap.Location = [Drawing.Point]::new(14, 8)
            # 20261216（第十轮）：API转发 卡片有副行（「3 条线上 API · 端口 1237」）——旧布局 Model(28..58) 与 Sub(48..62)、
            # Sub(48..62) 与 State(60..76) 互相压 10px/2px；有副行时 Model 收成单行 26..46，State 下移到 64。
            $hasSubLine = $false
            try { $hasSubLine = ($i -lt $script:Slots.Count) -and (Is-ApiHubSlot $script:Slots[$i]) } catch { }
            if ($hasSubLine) {
                $u.Model.Location = [Drawing.Point]::new(14, 26)
                $u.Model.Size = [Drawing.Size]::new($w - 26, 20)
                if ($u.Sub) { $u.Sub.Location = [Drawing.Point]::new(14, 46); $u.Sub.Size = [Drawing.Size]::new($w - 26, 17) }
                $u.State.Location = [Drawing.Point]::new(14, 64)
                $u.State.Size = [Drawing.Size]::new($w - 26, 16)
            } else {
                $u.Model.Location = [Drawing.Point]::new(14, 28)
                $u.Model.Size = [Drawing.Size]::new($w - 26, 30)
                if ($u.Sub) { $u.Sub.Location = [Drawing.Point]::new(14, 48); $u.Sub.Size = [Drawing.Size]::new($w - 26, 17) }
                $u.State.Location = [Drawing.Point]::new(14, 66)
                $u.State.Size = [Drawing.Size]::new($w - 26, 16)
            }
            # 三个按钮贴卡片下沿：卡片矮了也不会压到「未运行」那行
            $bt = [Math]::Min(96, $cardH - 35)
            foreach ($b in @($u.BtnSel, $u.BtnStart, $u.BtnStop)) { $b.Top = $bt }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
}
Layout-SlotSidebar

