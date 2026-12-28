# ---------- 显卡下拉：显示 / 读取 / 回填 ----------
# 界面上的值统一用「Vulkan 设备号字符串」（'' = 自动，'0'/'1' = 钉死某张卡）
function Update-GpuHint {
    if (-not $cmbGpu) { return }
    $devs0 = @($script:GpuDevices)
    $i = $cmbGpu.SelectedIndex
    if ($i -le 0) {
        if ($devs0.Count -eq 0) {
            $lblGpuName.Text = '未检测到'
            $lblGpuName.ForeColor = $C_ERR
            $whyG = [string]$script:GpuProbeError
            if (-not $whyG) { $whyG = '引擎不在、驱动不支持 Vulkan，或显卡被禁用' }
            if ($tipGpu) { $tipGpu.SetToolTip($cmbGpu, $whyG + '。此时只能「自动」；装好引擎/驱动后再点「切换到此」会重新枚举') }
        } else {
            $lblGpuName.Text = '全部卡'
            $lblGpuName.ForeColor = $C_HINT
            if ($tipGpu) { $tipGpu.SetToolTip($cmbGpu, '自动：模型可以铺到所有可见显卡上（按显存占比分配）') }
        }
        return
    }
    $devs = @($script:GpuDevices)
    if (($i - 1) -lt $devs.Count) {
        $d = $devs[$i - 1]
        $lblGpuName.Text = ('{0:N0}G' -f ([math]::Round($d.TotalMiB / 1024)))
        $lblGpuName.ForeColor = $C_OK
        if ($tipGpu) {
            $tipGpu.SetToolTip($cmbGpu, ('Vulkan' + $d.Index + '：' + $d.Name + "
显存 " + [math]::Round($d.TotalMiB/1024,1) + ' GB，空闲 ' + [math]::Round($d.FreeMiB/1024,1) + ' GB'))
        }
    } else {
        $lblGpuName.Text = ''
        if ($tipGpu) { $tipGpu.SetToolTip($cmbGpu, ('Vulkan' + ($i - 1))) }
    }
}

function Fill-GpuCombo {
    if (-not $cmbGpu) { return }
    $devs = @(Get-GpuDevices)
    $want = [string]$script:GpuSel
    $script:GpuSyncing = $true
    try {
        $cmbGpu.Items.Clear()
        [void]$cmbGpu.Items.Add('自动（全部）')
        foreach ($d in $devs) { [void]$cmbGpu.Items.Add(('Vulkan' + $d.Index + '·' + (Get-GpuShortName $d.Name))) }
        $idx = 0
        if ($want -match '^\d+$') {
            if ($devs.Count -gt 0) {
                for ($k = 0; $k -lt $devs.Count; $k++) {
                    if ([int]$devs[$k].Index -eq [int]$want) { $idx = $k + 1; break }
                }
                if ($idx -eq 0 -and $devs.Count -gt 0 -and $devs.Count -ge $script:GpuDevCountMax) {
                    # 只有在「这次枚举的设备数不少于历史最多」时才认定卡真的没了：
                    # 换驱动/热插拔只枚举到部分卡时清 ini，会把用户钉死的 Vulkan1 永久抹掉
                    $script:GpuSel = ''
                    if ($script:Cur) { try { Set-SlotIni $script:Cur '显卡' '' } catch {} }
                } elseif ($idx -eq 0) {
                    # 枚举不完整 / 一张都没探到：保留设置，用占位条目显示，
                    # 否则下拉只能选「自动」，Save-CurSlot 会把 ini 里的显卡号写成空
                    [void]$cmbGpu.Items.Add('Vulkan' + $want + '·（本次未枚举到，装载时按已存设置）')
                    $idx = $cmbGpu.Items.Count - 1
                    $script:GpuSel = [string]$want
                }
            } elseif ($idx -eq 0) {
                [void]$cmbGpu.Items.Add('Vulkan' + $want + '·（本次未枚举到，装载时按已存设置）')
                $idx = $cmbGpu.Items.Count - 1
                $script:GpuSel = [string]$want
            }
        }
        $cmbGpu.SelectedIndex = $idx
    } finally { $script:GpuSyncing = $false }
    Update-GpuHint
}

function Get-GpuFromUi {
    if (-not $cmbGpu) { return '' }
    $i = $cmbGpu.SelectedIndex
    if ($i -le 0) { return '' }
    # 占位条目（"Vulkan1·（本次未枚举到…）"）没有对应设备对象，按下标回落即可
    $devs = @($script:GpuDevices)
    if (($i - 1) -lt $devs.Count) { return [string]$devs[$i - 1].Index }
    return [string]($i - 1)
}
# ini 里的显卡号可能是 "0" / "Vulkan0" / "Vulkan 0" 混着写：统一取数字，别再让引擎吃 "Vulkan0" 报 invalid index
function ConvertTo-GpuIndex([string]$v) {
    if (-not $v) { return '' }
    $m = [regex]::Match($v.Trim(), '^(?:[Vv]ulkan)?\s*(\d+)$')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Set-GpuUi([string]$v) {
    $script:GpuSel = $(if ($v) { [string]$v } else { '' })
    Fill-GpuCombo
}

function Clear-SlotSwitchResidue {
    # 切换槽位后旧输入框/下拉框的焦点框或插入符有时仍残留在自绘卡片上；
    # 主动收起下拉、移走焦点并强制内容容器重绘，等价于用户按一次 Tab，但不改变槽位数据。
    try {
        if ($form -and -not $form.IsDisposed -and $form.ActiveControl) {
            $ac = $form.ActiveControl
            try { if ($ac -is [Windows.Forms.ComboBox]) { $ac.DroppedDown = $false } } catch { }
            $form.ActiveControl = $null
        }
    } catch { }
    try {
        $host = $(if ($script:TitleContent) { $script:TitleContent } else { $form })
        if ($host -and -not $host.IsDisposed) { $host.Invalidate($true); $host.Update() }
    } catch { }
}

# 按当前槽位的类型（大模型 / 语音合成）切换左边这一整列的可见控件
function Apply-SlotKindUI {
    if (-not $script:Cur) { return }
    $k = [string]$script:Cur.Kind
    $isLlm = ($k -eq 'llm')
    $isTts = ($k -eq 'tts')
    $isAsr = ($k -in @('asr','ocr','music','vc'))
    $isSd  = ($k -eq 'image' -or $k -eq 'video')
    # 20261215（模型4·API接入口）：API转发 是第五类，本机不加载任何模型文件
    $isHub = ($k -eq 'apihub')
    foreach ($c in (Get-LlmOnlyControls)) { if ($c) { $c.Visible = ($isLlm -and -not $isHub) } }
    # 语音识别支持 API KEY（经环境变量 ASR_API_KEY 传给 asr 服务），单独把密钥这一项露出来
    if ($isAsr -and -not $isHub) {
        if ($capKey) { $capKey.Visible = $true }
        if ($txtKey) { $txtKey.Visible = $true }
    }
    foreach ($c in (Get-TtsControls))      { if ($c) { $c.Visible = ($isTts -and -not $isHub) } }
    foreach ($c in (Get-TtsOmniControls))  { if ($c) { $c.Visible = $false } }
    # 语音识别只复用说明框（lblTtsNote）；编解码器/设备/步数仍是仅 TTS 显示
    if ($lblTtsNote) { $lblTtsNote.Visible = (($isTts -or $isAsr) -and -not $isHub) }
    # 服务地址那一整块（部署方式 + 地址框）对 API转发 没有意义：端口固定 1237，
    # 监听地址由面板里的「对外暴露」决定。切到 apihub 时整块隐藏，切回立即恢复，不留残留。
    foreach ($c in (Get-NetControls))      { if ($c) { $c.Visible = (-not $isHub) } }
    if ($pnlHub) { $pnlHub.Visible = $isHub }
    # 类型下拉同步到当前槽位（拖动手动改时不要再触发一次写盘）。
    # 必须放在 hub 分支 return 之前：否则 apihub 槽位下面板已切到 API转发，
    # 上面的「槽位类型」下拉还停留在上一类的文案（如「大模型（文本 / 多模态）」）。
    if ($cmbKind) {
        try {
            $kU = [string]$script:Cur.Kind
            # 20261216（第八轮）：槽位4 的槽位类型不可选 —— 下拉只留「API转发（书库、P2P同用）」一项并禁用；
            # 其它槽位只给 8 项可选（20261227：apihub 已不在可选列表里，槽位1-3 不能再选成 API转发）。
            $lockHubKind = ([int]$script:Cur.Idx -eq 4)
            $script:SyncKind = $true
            $cmbKind.Items.Clear()
            if ($lockHubKind) {
                # 20261227：KindKeys/KindNames 已不含 apihub，槽位4 的显示名改从唯一真源 Get-SlotKindLabel 取
                [void]$cmbKind.Items.Add([string](Get-SlotKindLabel 'apihub'))
                $cmbKind.SelectedIndex = 0
                $cmbKind.Enabled = $false
            } else {
                for ($ki = 0; $ki -lt $script:KindNames.Count; $ki++) { [void]$cmbKind.Items.Add([string]$script:KindNames[$ki]) }
                $iU = [array]::IndexOf($script:KindKeys, $kU)
                if ($iU -lt 0) { $iU = 0 }
                $cmbKind.SelectedIndex = $iU
                $cmbKind.Enabled = $true
            }
        } catch {} finally { $script:SyncKind = $false }
    }
    if ($isHub) {
        if ($capModel) { $capModel.Visible = $false }
        if ($cmbModel) { $cmbModel.Visible = $false }
        if ($txtModel) { $txtModel.Visible = $false }
        if ($btnPickModel) { $btnPickModel.Visible = $false }
        if ($btnSdAdv) { $btnSdAdv.Visible = $false }  # 20261224: 从图像/视频槽切到 Hub 时必须隐藏，否则旧“高级参数”按钮浮在 API转发面板上压住表头
        if ($lblDetail) {
            $lblDetail.Visible = $false
        }
        # 面板内容是 ini 的实时镜像：切进来就同步一次，避免显示上一个槽位的旧值
        try { Sync-HubPanel } catch { }
        # 20261216（第十轮）：不再 BringToFront —— 面板与上方「槽位类型」行(72..96)、右栏卡片(x≥640)、
        # 广告带(y≥616)均不重叠（见 -LayoutCheck 自检），层级置顶不再是必需。
        return
    }
    if ($lblDetail) { $lblDetail.Visible = $true }
    if ($capModel) {
        switch ($k) {
            'asr'   { $capModel.Text = '装载源（ASR 模型目录）' }
            'ocr'   { $capModel.Text = '装载源（OCR 模型目录）' }
            'music' { $capModel.Text = '装载源（音乐/音频生成模型目录）' }
            'vc'    { $capModel.Text = '装载源（VC 模型目录：MeanVC2 / Seed-VC / RVC 音色）' }
            'tts'   { $capModel.Text = '装载源（Piper 声音 .onnx）' }
            'image' { $capModel.Text = '装载源（图像模型 .gguf / .safetensors）' }
            'video' { $capModel.Text = '装载源（视频模型 .gguf）' }
            default { $capModel.Text = '装载源（大模型）' }
        }
    }
    # 大模型用顶部「装载源」下拉；语音/图像/视频直接用文件选择框，免得列表里全是 gguf 文本模型
    $isCustomK = $false
    try { $isCustomK = (Test-CustomModelRow) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($cmbModel) { $cmbModel.Visible = $isLlm }
    $showPick = ($isLlm -and $isCustomK) -or (-not $isLlm)
    if ($txtModel) { $txtModel.Visible = $showPick }
    if ($btnPickModel) {
        $btnPickModel.Visible = $showPick
        $btnPickModel.Text = '自识别'
    }
    if ($btnSdAdv) { $btnSdAdv.Visible = ($showPick -and $isSd) }
    if ($isTts) {
        if ($lblTtsNote) { $lblTtsNote.Text = '声音模型 = Piper 的 .onnx + 同名 .onnx.json（本机合成，不联网）' }
        Update-TtsRow
    }
    if ($isAsr) {
        Update-AsrRow
    }
    if ($isSd -and $lblDetail) {
        if ($k -eq 'video') { $lblDetail.Text = '视频走 sd.cpp：VAE / 文本编码器默认用 引擎\sd\models 下的 wan-vae.safetensors 与 umt5-q4km.gguf' }
        else { $lblDetail.Text = '图像走 sd.cpp：/v1/images/generations，手机端 /api/image 直接可用' }
    }
    try { Update-ModelRowLayout } catch { }
}

$script:SetControls = @($lblTitle,$lblSub,$capModel,$cmbModel,$capKind,$cmbKind,$lblDetail,$txtModel,$btnPickModel,$btnSdAdv,
  $capCtx,$txtCtx,$lblCtxHint,$capKey,$txtKey,$capNet,$rdoLocal,$rdoLan,$rdoWan,$rdoV6,$rdoRemote,$chkFollow,$lblFollowHint,$capConn,$txtLimit,$lblConnHint,$lblAddr,$txtAddr,$lblAddrHint,
  $capMem,$cmbAlloc,$cmbGpu,$lblGpuName,$lblPct,$txtPct,$lblPctUnit,$lblCalc,$lblMoe,$txtMoe,$lblMoeUnit,$lblMoeHint,
  $btnLoad,$btnStop,$btnFolder,$btnHelp,$btnAbout,$lblStatus,$lblStats)

function Switch-View([int]$view) {
    $logView  = ($view -eq 1)
    $connView = ($view -eq 2)
    $remoteView = ($view -eq 3)
    $libView  = ($view -eq 4)
    # 「界面」那一排固定在底部同一位，永远不参与隐藏/移动，切页面时不会乱窜
    foreach ($c in $script:SetControls) { $c.Visible = ($view -eq 0) }
    # 右侧槽位栏（标题/提示/一键按钮/卡片面板）只属于「操作界面」，切到别的页一并隐藏，避免与右列列表叠压
    foreach ($c in $script:SlotSidebarControls) { try { $c.Visible = ($view -eq 0) } catch {} }
    # 声音模型专属控件只属于「操作界面」，并且只在声音模型这个槽位下出现
    foreach ($c in (Get-TtsControls)) { if ($c) { $c.Visible = $false } }
    if ($view -eq 0) { Apply-SlotKindUI }
    # 20261215（模型4·API接入口）：API转发 面板是独立浮在表单上的，切到别的页必须收起来，
    # 否则会跟「流监控 / 已连接信息 / 远程互联 / 本地书库」叠在一起。
    if ($pnlHub) { $pnlHub.Visible = (($view -eq 0) -and $script:Cur -and (Is-ApiHubSlot $script:Cur)) }
    $txtLog.Visible  = $logView
    $txtConn.Visible = $connView
    $btnLatest.Visible = $logView
    $lblLogHint.Visible = $logView
    $lstConn.Visible  = $connView
    $lblConnTitle.Visible = $connView
    $lstBlock.Visible = $connView
    $lblBlockTitle.Visible = $connView
    foreach ($b in @($btnConnRefresh,$btnConnBlock,$btnConnUnblock,$btnConnKick)) { $b.Visible = $connView }
    $pnlRemote.Visible = $remoteView
    $pnlLib.Visible = $libView
    if ($logView) {
        Read-NewLog
        # 不再把 DrawnLen 清零：那等于每次切页都整块重画最多 3 万字。
        # 保留已画位置，Sync-LogBox 自己会按增量追加
        Sync-LogBox
    } elseif ($connView) {
        $script:LastConn = 0
        Update-ConnInfo
    } elseif ($remoteView) {
        # 第一次进这页时先定下唯一的服务地址，再建 WebView，伪装 Origin 才对得上
        if (-not $script:RemoteServersReady) {
            try { Update-RemoteServers } catch { try { Write-StartLog ('远程服务地址初始化失败：' + $_.Exception.Message + ' @' + [string]$_.ScriptStackTrace) } catch {} }
            $script:RemoteServersReady = $true
        }
        Open-RemoteView
        Update-Remote
    } elseif ($libView) {
        try { $lblLibUrl.Text = Get-LibHomeUrl } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        Refresh-LibStatus $false
        if (-not (Get-LibRoot)) { Write-LibLog '离线库目录未配置：请先在「远程互联」页的离线库站点一行点「更改」选择库目录。' }
    } else {
        # 切回来时「选 gguf...」那行要按是否真的选了其他模型来定，别一律显示
        # 20261216（第八轮）：API转发 槽位（槽位4）下这行控件必须保持隐藏，不能把「选模型...」又亮出来
        $isHub0 = $false
        try { $isHub0 = ($script:Cur -and (Is-ApiHubSlot $script:Cur)) } catch { }
        if (-not $isHub0) {
            $isCustom = (Test-CustomModelRow)
            $txtModel.Visible = $isCustom
            $btnPickModel.Visible = $isCustom
        } else {
            $txtModel.Visible = $false
            $btnPickModel.Visible = $false
        }
        # 切回操作页时不再整窗 Refresh：WinForms 自己会重绘失效区域，
        # 整窗刷新在低配机上是可见闪烁（这条注释自己以前就写着"整窗 Refresh 是卡顿来源"）
    }
    [Windows.Forms.Application]::DoEvents()
}
$rdoViewOps.add_CheckedChanged({ if ($rdoViewOps.Checked) { Switch-View 0 } })
$rdoViewLog.add_CheckedChanged({ if ($rdoViewLog.Checked) { Switch-View 1 } })
$rdoViewConn.add_CheckedChanged({ if ($rdoViewConn.Checked) { Switch-View 2 } })
$rdoViewRemote.add_CheckedChanged({ if ($rdoViewRemote.Checked) { Switch-View 3 } })
$rdoViewLib.add_CheckedChanged({ if ($rdoViewLib.Checked) { Switch-View 4 } })

