# ---------- 模型切换 / 右侧栏刷新 / 模型单独启动 ----------
function Save-CurSlot {
    if ($script:ReadOnlyCheck) { return }
    Flush-PendIni   # 切槽位前先把防抖队列里没写下去的输入落盘
    $slot = $script:Cur
    if (-not $slot) { return }
    # 密钥 / 并发也属于这个槽位自己的设置（切换槽位时一并保存）
    if ($txtKey) { Set-SlotIniIfChanged $slot 'API密钥' $txtKey.Text.Trim() }
    if ($txtLimit) { Set-SlotIniIfChanged $slot '连接上限' ([string](Get-ConnLimit)) }
    if (Is-AuxSlot $slot) {
        $auxKS = [string]$slot.Kind
        foreach ($dk in @('上下文','显存占比','内存占比','分配方式','别名','显卡','编解码器','设备','步数')) { Remove-SlotIniKey $slot $dk }
        $ppA = Test-CompleteAddr $txtAddr.Text
        if ($ppA -gt 0) {
            Set-SlotIni $slot '端口' ([string]$ppA); $slot.Port = $ppA
            try { Set-IniValue ('端口' + [string]$slot.Idx) ([string]$ppA) } catch { }
        }
        $mpA = ''
        if ($txtModel) { $mpA = $txtModel.Text.Trim() }
        if ($mpA) {
            Set-SlotIni $slot '模型路径' $mpA
            Set-SlotIni $slot ('模型路径·' + $auxKS) $mpA
            Set-SlotIni $slot '装载源名' (Split-Path -Leaf ($mpA.TrimEnd('\','/')))
        }
        return
    }
    if (Is-TtsSlot $slot) {
        # 声音模型 ini 里不该有 LLM 的参数：旧版本/误操作留下的脏键顺手清掉，
        # 否则切回 LRM 槽位时这些值会被当成它自己的设置读出来
        # 第十二轮 B-17：Piper 槽不再保存 OmniVoice 时代旧键（编解码器/设备/步数），并一并清理历史残留。
        foreach ($dk in @('上下文','显存占比','内存占比','分配方式','别名','显卡','编解码器','设备','步数')) { Remove-SlotIniKey $slot $dk }
        $pp0 = Test-CompleteAddr $txtAddr.Text
        # 半截文本/占位提示不写端口：Parse-Addr 会回落当前槽位端口，切一次槽位就把声音模型的 1235 改掉
        if ($pp0 -gt 0) {
            Set-SlotIni $slot '端口' ([string]$pp0); $slot.Port = $pp0
            # 端口权威键在根 ini 的 端口N，这里同步一份，否则重启后又被 ini 默认值盖回去
            try { Set-IniValue ('端口' + [string]$slot.Idx) ([string]$pp0) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        $it0 = Get-SelectedModelItem
        if ($it0) {
            Set-SlotIni $slot '装载源名' ([string]$it0.Title)
            Set-SlotIni $slot '模型路径' $(if ($it0.Custom) { $txtModel.Text.Trim() } else { [string]$it0.Path })
        }
        return
    }
    if (Is-ApiSlot $slot) {
        # 外部接口槽位只存「上游地址 + 密钥」。上下文/显存/端口这些本机参数对它没意义，
        # 顺手清掉，免得以后类型改回大模型时读到一堆陈年数值
        foreach ($dk in @('上下文','显存占比','内存占比','分配方式','别名','显卡','模型路径','装载源名')) { Remove-SlotIniKey $slot $dk }
        $ua = ''
        if ($txtAddr) { $ua = $txtAddr.Text.Trim() }
        $uaOK = $false
        if ($ua) { try { $u0 = [Uri]$ua; $uaOK = ($u0.Scheme -in @('http','https') -and [bool]$u0.Host) } catch {} }
        if ($ua -and $uaOK) {
            Set-SlotIni $slot '外部地址' $ua
            $slot.ExtAddr = $ua
            try { $slot.ProbeAt = $null } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        return
    }
    # 20261215（模型4·API接入口）：API转发 槽位只存 3 条线上配置 + 聚合开关 + 默认路由 + 对外暴露。
    # 模型文件、上下文、显存这些本机参数对它没意义：一并清掉，免得将来改回大模型读到陈年数值。
    if (Is-ApiHubSlot $slot) {
        foreach ($dk in @('上下文','显存占比','内存占比','分配方式','别名','显卡','模型路径','装载源名')) { Remove-SlotIniKey $slot $dk }
        try { Save-HubPanel } catch { }
        # 端口就是根 ini 的 端口4（默认 1237），以 Get-SlotPortOf 为准回写一份，保证重启后不被默认值盖掉
        try {
            $hp0 = Get-SlotPortOf $slot
            if ($hp0 -gt 0) { Set-SlotIni $slot '端口' ([string]$hp0); $slot.Port = [int]$hp0 }
        } catch { }
        return
    }
    Set-SlotIniIfChanged $slot '显存占比' $txtPct.Text.Trim()
    Set-SlotIniIfChanged $slot '内存占比' $txtMoe.Text.Trim()
    Set-SlotIniIfChanged $slot '分配方式' ([string]$script:AllocMode)
    if (-not (Is-TtsSlot $slot)) { Set-SlotIniIfChanged $slot '显卡' (Get-GpuFromUi) }
    $pp = Test-CompleteAddr $txtAddr.Text
    if ($pp -gt 0) { Set-SlotIni $slot '端口' ([string]$pp); $slot.Port = $pp }
    $it = Get-SelectedModelItem
    if ($it) {
        Set-SlotIni $slot '装载源名' ([string]$it.Title)
        if ($it.Custom) { Set-SlotIni $slot '模型路径' $txtModel.Text.Trim(); Set-SlotIni $slot '别名' '' }
        else { Set-SlotIni $slot '模型路径' ([string]$it.Path); Set-SlotIni $slot '别名' ([string]$it.Alias) }
    }
}

function Select-Slot([int]$idx, [bool]$save) {
    if ($idx -lt 1 -or $idx -gt $script:SlotCount) { return }
    # 装载/停止过程中禁止切槽位：否则 $script:Cur 变了，装载记录、列表、参数会写进别的槽位
    if ($save -and $script:IsBusy) {
        Set-Status '正在装载/停止，等这一步完成再切槽位。' $C_WARN
        return
    }
    if ($save -and $script:Ready) { Save-CurSlot }
    $slot = $script:Slots[$idx - 1]
    $script:CurIdx = $idx
    $script:Cur = $slot
    $script:SlotLoading = $true
    try {
    # 日志、装载记录、统计全部切到这个槽位自己的那一份
    $script:LogPath = $slot.LogPath
    $script:HistPath = $slot.RecPath
    $script:LogBuf = [Text.StringBuilder]::new()
    $script:LogPos = 0
    $script:LogPending = @()
    $script:LogCut = $false
    $script:DrawnLen = 0
    $script:DrawnVer = -1
    $script:StatVer = -1
    $script:StatParts = @('首字延迟 —','当前 —','挂载以来平均 —')
    $script:MountAt = $null
    $script:LastStats = 0
    $script:LastConn = 0
    $script:NoSvcTime = $null
    $script:StatDoneTok = 0.0
    $script:StatDoneSec = 0.0
    $script:StatCurTok = 0.0
    $script:StatCurSec = 0.0
    $script:StatLastTok = 0.0
    $script:StatSig = ''
    $script:StatEvalCount = -1
    Set-IniValue '当前槽位' ([string]$idx)

    # 先把槽位自己的设置读出来：Rebuild-ModelList 会重设 cmbModel 选中项并顺手存盘，
    # 所以必须“先读后重建”，否则刚被写进去的默认值会盖掉这个槽位原来的模型
    $title = Get-SlotIni $slot '装载源名'
    if (-not $title -and $slot.Idx -eq 1) { $title = Get-IniValue '装载源名' }
    $mpS = Get-SlotIni $slot '模型路径'
    if (-not $mpS) {
        # 老版本把 LLM 自定义路径存在「自定义模型」：迁移过来，否则升级后这条路径就"丢了"
        $legacyP = Get-SlotIni $slot '自定义模型'
        if ($legacyP) { $mpS = $legacyP; try { Set-SlotIni $slot '模型路径' $legacyP } catch {} }
    }
    if (-not $mpS -and $slot.Idx -eq 1) { $mpS = Get-IniValue '模型路径' }
    # 旧路径失效（换盘/搬目录）：按 \models\ 之后的相对段在真实模型根里找一遍，找到就就地修正 ini
    if ($mpS -and -not (Test-Path -LiteralPath $mpS)) {
        $fixP = Find-ModelPath $mpS
        if ($fixP) { $mpS = $fixP; try { Set-SlotIni $slot '模型路径' $fixP } catch {} }
    }
    if (-not $title -and -not $mpS) {
        # 这个模型还没保存过设置：用它自己的装载记录当默认
        $rc = Get-SlotRecInfo $slot
        if ($rc) { $mpS = $rc.Path; $title = [IO.Path]::GetFileNameWithoutExtension($rc.Path) }
    }
    if (-not $title -and $mpS) { $title = [IO.Path]::GetFileNameWithoutExtension($mpS) }

    # 装载源：这个模型自己的记录 + 预设（不是另一个模型留下的）
    Rebuild-ModelList ''
    $mi = -1
    # 先按 gguf 路径认：装载源名会随「装载记录 vs 预设名」变化，路径才是稳定的身份
    if ($mpS) {
        for ($k = 0; $k -lt $script:ModelItems.Count; $k++) {
            if ([string]::Equals([string]$script:ModelItems[$k].Path, $mpS, [StringComparison]::OrdinalIgnoreCase)) { $mi = $k; break }
        }
    }
    if ($mi -lt 0 -and $title) {
        for ($k = 0; $k -lt $script:ModelItems.Count; $k++) { if ($script:ModelItems[$k].Title -eq $title) { $mi = $k; break } }
    }
    if ($mi -lt 0 -and $mpS) {
        for ($k = 0; $k -lt $script:ModelItems.Count; $k++) { if ($script:ModelItems[$k].Custom) { $mi = $k; break } }
        $script:SyncPct = $true; $txtModel.Text = $mpS; $script:SyncPct = $false
    }
    if ($mi -lt 0) { $mi = 0 }
    $cmbModel.SelectedIndex = $mi

    # 上下文 / 显存内存占比 / 分配方式
    $c = Get-SlotIni $slot '上下文'
    if (-not $c -and $slot.Idx -eq 1) { $c = Get-IniValue '上下文' }
    if ($c) {
        # ini 里可能是 abc / 1 / 20 位数字：直接回填会让「装载」静默回落 65536，界面和实际不一致
        $cN = ConvertTo-IntSafe $c 0
        if ($cN -lt 512 -or $cN -gt 8388608) {
            try { Write-StartLog ('槽位「' + $slot.Name + '」的上下文 ' + [string]$c + ' 不合法，已回落 65536') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $cN = 65536
        }
        $script:SyncCtx = $true; $txtCtx.Text = [string]$cN; $script:SyncCtx = $false
    }
    $pt = Get-SlotIni $slot '显存占比'
    if (-not $pt -and $slot.Idx -eq 1) { $pt = Get-IniValue '显存占比' }
    $mo = Get-SlotIni $slot '内存占比'
    if (-not $mo -and $slot.Idx -eq 1) { $mo = Get-IniValue '内存占比' }
    if (-not $pt) { $pt = '100' }
    $ptN = ConvertTo-IntSafe $pt 100
    if ($ptN -lt 0) { $ptN = 0 }; if ($ptN -gt 100) { $ptN = 100 }
    $moN = ConvertTo-IntSafe $mo (100 - $ptN)
    if ($moN -lt 0 -or $moN -gt 100 -or ($ptN + $moN) -ne 100) { $moN = 100 - $ptN }
    $al = 1
    $v0 = Get-SlotIni $slot '分配方式'
    if (-not $v0 -and $slot.Idx -eq 1) { $v0 = Get-IniValue '分配方式' }
    # 只有 0/1/2 三项：ini 里写了 3、9 之类（旧版本或别处残留）不能直接喂给 ComboBox 会抛异常
    if ($v0 -match '^\d+$') { $al = [int]$v0 }
    if ($al -lt 0 -or $al -gt 2) { $al = 1 }
    $script:SyncPct = $true
    $txtPct.Text = [string]$ptN
    $txtMoe.Text = [string]$moN
    $script:SyncPct = $false
    $script:AllocMode = $al
    $script:SyncPct = $true
    $cmbAlloc.SelectedIndex = $al
    $script:SyncPct = $false
    $txtPct.Enabled = ($al -eq 1)
    $txtMoe.Enabled = ($al -eq 1)
    # 显卡：这个槽位自己钉的卡；没存过就跟随全局（模型1）那份。
    # 以前只给 Idx==1 回落，模型3/4 的「显卡」为空时界面显示 Vulkan0，
    # 快速启动却因为 Gpu='' 不设 GGML_VK_VISIBLE_DEVICES，把全部卡都用上
    $gv = Get-SlotIni $slot '显卡'
    if (-not $gv) { $gv = Get-SlotIni $script:Slots[0] '显卡' }
    Set-GpuUi ([string]$gv)

    # API KEY / 连接上限也按槽位存：右侧栏直接启动别的槽位时，用的是它自己那份，
    # 不会再套上当前界面上那个槽位的密钥和并发数
    $kV = ''
    if (Test-SlotIniKey $slot 'API密钥') { $kV = Get-SlotIni $slot 'API密钥' }
    elseif ($slot.Idx -eq 1 -and (Test-IniKey 'API密钥')) { $kV = Get-IniValue 'API密钥' }
    else { $kV = [string]$script:DefaultApiKey }
    # R5-W4-N09：此处为本地界面回填/本地回环启动兜底，弱占位不对外传播；对外准入以服务端票据/凭证为准。
    $nV = Get-SlotIni $slot '连接上限'
    if (-not $nV -and $slot.Idx -eq 1) { $nV = Get-IniValue '连接上限' }
    $lnV = ConvertTo-IntSafe $nV 1
    if ($lnV -lt 1) { $lnV = 1 }; if ($lnV -gt 16) { $lnV = 16 }
    $script:KeySyncing = $true
    $txtKey.Text = [string]$kV
    $txtLimit.Text = [string]$lnV
    $script:KeySyncing = $false

    # 地址也按「槽位 + 部署方式」各存一份；没存过就回落到全局 ini（模型1 是基准）
    # 这个槽位是「跟随模型1」时，完全用全局那份：槽位 ini 里的旧地址一概不认
    $script:AddrByMode = @('', '', '', '', '', '')
    $followS = ($slot.Idx -ne 1 -and (Get-SlotModeOf $slot) -lt 0)
    foreach ($mi2 in 0..4) {
        $a2 = ''
        if (-not $followS) {
            $a2 = Get-SlotIni $slot ('地址' + $mi2)
            if (-not $a2 -and $slot.Idx -eq 1) { $a2 = Get-IniValue ('地址' + $mi2) }
        } else { $a2 = Get-IniValue ('地址' + $mi2) }
        if ($a2) { $script:AddrByMode[$mi2] = $a2 }
    }

    # 部署方式：模型1 的设定是基准，模型2–4 默认跟随，也可以各自单独选
    if ($script:Ready) {
        $smRaw = Get-SlotModeOf $slot
        $effM = Get-EffMode $slot
        $script:ModeSyncing = $true
        if ($chkFollow) { $chkFollow.Checked = ($smRaw -lt 0 -and $slot.Idx -ne 1) }
        switch ($effM) { 0 { $rdoLocal.Checked = $true } 1 { $rdoLan.Checked = $true } 2 { $rdoWan.Checked = $true } 4 { $rdoV6.Checked = $true } 5 { $rdoRemote.Checked = $true } }
        $script:ModeSyncing = $false
        Update-ModeEnable
        # -fromSlot：切槽位时不要把上一个槽位的地址写进这个槽位的旧模式格子里
        Apply-Mode $effM -fromSlot
    }

    # 地址里的端口跟着模型走
    $port = Get-SlotPortOf $slot
    if (-not (Get-SlotIni $slot '端口')) { Set-SlotIni $slot '端口' ([string]$port) }
    # host 也要按「这个槽位 + 它自己的部署方式」来，不能沿用上一个槽位地址框里的 host：
    # 以前切到只有 127.0.0.1 的槽位会继承上一个的 192.168.x，反之亦然
    $effM2 = Get-EffMode $slot
    $hostPart = ''
    $ownAddr = $script:AddrByMode[$effM2]
    if (-not $ownAddr) { try { $ownAddr = Get-DefaultAddr $effM2 } catch {} }
    if ($ownAddr -and $ownAddr -notmatch '（') { try { $hostPart = (Parse-Addr $ownAddr).Host } catch {} }
    if (-not $hostPart) {
        if ($effM2 -eq 4) { $hostPart = '::1' }
        elseif ($effM2 -eq 0) { $hostPart = '127.0.0.1' }
        elseif ($effM2 -eq 1 -and $script:LanIP) { $hostPart = [string]$script:LanIP }
        elseif ($effM2 -eq 2 -and $script:PubIP) { $hostPart = [string]$script:PubIP }
        else { $hostPart = '127.0.0.1' }
    }
    $script:AddrSyncing = $true
    $txtAddr.Text = ('http://' + (Format-Endpoint $hostPart $port) + '/v1')
    $script:AddrSyncing = $false
    # 外部接口槽位：地址框装的是「上游服务地址」，不是本机监听地址
    if (Is-ApiSlot $slot) {
        $eu0 = ''
        try { $eu0 = [string](Get-SlotIni $slot '外部地址') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $slot.ExtAddr = $eu0
        $script:AddrSyncing = $true
        $txtAddr.Text = $eu0
        $script:AddrSyncing = $false
    }

    Update-ModelRow
    # Update-ModelRow 会把预设/装载记录自带的占比铺进来；这个模型自己保存过的设置优先，
    # 模型1 没保存过就用全局 ini 的默认值，别被上次那条记录的临时数值盖掉
    $sc = Get-SlotIni $slot '上下文'
    if (-not $sc -and $slot.Idx -eq 1) { $sc = Get-IniValue '上下文' }
    $sp = Get-SlotIni $slot '显存占比'
    if (-not $sp -and $slot.Idx -eq 1) { $sp = Get-IniValue '显存占比' }
    $sg = Get-SlotIni $slot '内存占比'
    if (-not $sg -and $slot.Idx -eq 1) { $sg = Get-IniValue '内存占比' }
    if ($sc) { $script:SyncCtx = $true; $txtCtx.Text = [string]$sc; $script:SyncCtx = $false }
    if ($sp -and $script:AllocMode -eq 1) {
        $spN = ConvertTo-IntSafe $sp 100
        if ($spN -lt 0) { $spN = 0 }; if ($spN -gt 100) { $spN = 100 }
        $sgN = ConvertTo-IntSafe $sg (100 - $spN)
        if ($sgN -lt 0 -or $sgN -gt 100 -or ($spN + $sgN) -ne 100) { $sgN = 100 - $spN }
        $script:SyncPct = $true
        $txtPct.Text = [string]$spN
        $txtMoe.Text = [string]$sgN
        $script:SyncPct = $false
    }
    Update-Layers
    Update-Stats
    Update-SlotUI
    Apply-SlotKindUI
    Clear-SlotSwitchResidue
    } finally {
        # 中途任何异常都要复位：卡在 $true 会让之后所有输入静默不落盘（改完以为存了，重启全丢）
        $script:SlotLoading = $false
    }
}

# 第16章：按当前槽位模型的可载入状态，刷新主按钮语义（直接启动 / 选择本地文件后启动 / 打开适配说明·外部引擎设置）。
# 纯 UI 刷新层调用；不在共享 Start-Engine 后台函数内插可重入模态框。
function Update-LoadButtonCaption {
    try {
        if (-not $btnLoad) { return }
        $slot = $script:Cur
        $path = ''
        if ($slot) { $path = Get-SlotModelPathFor $slot }
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { $btnLoad.Text = '装载并切换'; return }
        $det = $null
        try { $det = Get-DetectCached $path } catch { $det = $null }
        if (-not $det) { $btnLoad.Text = '装载并切换'; return }
        $rd = Get-ModelLoadReadiness $det $slot
        $st = Format-ModelLoadStatus $rd
        if ($btnLoad.Text -ne $st.ActionText) { $btnLoad.Text = $st.ActionText }
    } catch { }  # intentionally ignored: 按钮文案容错，不阻断主界面
}

function Update-SlotUI {
    if (-not $script:SlotUI) { return }
    for ($i = 0; $i -lt $script:SlotUI.Count; $i++) {
        $slot = $script:Slots[$i]
        $ui = $script:SlotUI[$i]
        $cur = ($script:CurIdx -eq $slot.Idx)

        # 名字/端口按 ini 的修改时间缓存：ini 没动就不必每 3 秒重新读一遍 ini
        $iniTk = ''
        try { $iniTk = [string](Get-Item -LiteralPath $slot.IniPath -ErrorAction SilentlyContinue).LastWriteTime.Ticks } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $hit = ''
        if ($iniTk) {
            $hit = [string]$script:SlotUicache[[string]$slot.IniPath]
            if ($hit -and $hit.Split('|')[0] -eq $iniTk) {
                $slot.Port = [int]($hit.Split('|')[1])
                $nmFull = $hit.Split('|')[2]
            } else { $hit = '' }
        }
        if (-not $hit) {
            $nmFull = ''
            if (Is-ApiHubSlot $slot) {
                # API转发 槽位没有本机模型文件：模型行固定写「3 条线上大模型 API」，不落「（未配置）」
                $nmFull = '3 条线上大模型 API'
            } elseif (Is-ApiSlot $slot) {
                # 外部接口槽位卡片上显示的应该是「转到哪」，不是 gguf 名
                $nmFull = [string](Get-SlotIni $slot '外部地址')
                if (-not $nmFull) { $nmFull = '（未填上游地址）' }
            } else {
            $nmFull = Get-SlotIni $slot '装载源名'
            if (-not $nmFull) {
                $mp1 = Get-SlotIni $slot '模型路径'
                if (-not $mp1) { $rc0 = Get-SlotRecInfo $slot; if ($rc0) { $mp1 = $rc0.Path } }
                if ($mp1) { $nmFull = [IO.Path]::GetFileNameWithoutExtension($mp1) } else { $nmFull = '（未配置）' }
            }
            }
            [void](Get-SlotPortOf $slot)
            if ($iniTk) { $script:SlotUicache[[string]$slot.IniPath] = ($iniTk + '|' + [string]$slot.Port + '|' + [string]$nmFull) }
        }
        $nm0 = [string]$nmFull
        if ($nm0.Length -gt 24) { $nm0 = $nm0.Substring(0, 24) + '…' }
        if ($ui.Model.Text -ne $nm0) {
            $ui.Model.Text = $nm0
            # 截断后的名字鼠标悬停能看到全文（AutoEllipsis 只是画省略号，不会给全名）
            try {
                if (-not $script:TipSlot) { $script:TipSlot = [Windows.Forms.ToolTip]::new() }
                $script:TipSlot.SetToolTip($ui.Model, [string]$nmFull)
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }

        # 20261215（模型4·API接入口）：标题只留「模型4 · API转发」，副行放「3 条线上 API · 端口 1237」；
        # 20261228（P3 整页统一）：卡片标题统一「模型N · 短类型 [· 端口]」，去掉“端口”字样，避免 180px 标题框裁字和副行与标题重复。
        $shortKind = switch ([string]$slot.Kind) {
            'apihub' { 'API转发' }
            'vc'     { '实时变声' }
            'music'  { '音频生成' }
            default  { Get-SlotKindLabel $slot.Kind }
        }
        if (Is-ApiHubSlot $slot) {
            $cap = $slot.Name + ' · ' + $shortKind
            $subTxt = '3 条线上 API · 端口 ' + [string]$slot.Port
            if ($ui.Sub) { $ui.Sub.Visible = $true; if ($ui.Sub.Text -ne $subTxt) { $ui.Sub.Text = $subTxt } }
        } else {
            $cap = $slot.Name + ' · ' + $shortKind + ' · ' + [string]$slot.Port
            if ($ui.Sub) { $ui.Sub.Visible = $false; $ui.Sub.Text = '' }
        }
        if ($ui.Cap.Text -ne $cap) { $ui.Cap.Text = $cap }

        # 只在“当前用的是哪个模型”变了才重刷外观
        if ($ui.IsCur -ne $cur) {
            $ui.IsCur = $cur
            try {
                $stCard = $ui.Panel.Tag
                if ($stCard -is [hashtable] -and $stCard.TechCard) {
                    $stCard.Glow = $cur
                    $stCard.Border = $(if ($cur) { $C_ACCENT } else { $C_BORDER })
                    $ui.Panel.BackColor = $(if ($cur) { $C_CARD_ACTIVE } else { $C_CARD })
                    $ui.Panel.Invalidate()
                } else {
                    $ui.Panel.BackColor = $(if ($cur) { $C_CARD_ACTIVE } else { $C_CARD })
                }
            } catch { }
            $ui.Cap.ForeColor = $(if ($cur) { $C_PRIMARY } else { $C_TITLE })
            try { $ui.Cap.Font = $(if ($cur) { Get-UiFontRole 'Section' } else { Get-UIFont ([double]$script:UiTokens.FontSizes.Section) $false }) } catch { }
            if ($ui.Bar) { $ui.Bar.Visible = $cur }
            if ($ui.BtnSel) {
                $ui.BtnSel.Text = $(if ($cur) { '正在使用' } else { '切换到此' })
            }
        }
        # 按钮文本/可用状态统一由 Update-SlotButtons 按状态机算一次：
        # 以前文本在 IsCur 分支、Enabled 在末尾各写一遍，忙碌时期容易「文本说切换、按钮却禁用」
        $alive = Test-SlotAliveSoft $slot
        $stTxt = $(if ($cur) { if ($alive) { '● 当前使用 · 运行中' } else { '● 当前使用 · 未运行' } }
                  else { if ($alive) { '运行中 · 可直接调用' } else { '未运行' } })
        if ($ui.State.Text -ne $stTxt) {
            $ui.State.Text = $stTxt
            # 只按最终状态设色（原来先按 cur 设一次、下一行又被 alive 覆盖，第一行是死代码）
            $ui.State.ForeColor = $(if ($alive) { $C_OK } elseif ($cur) { $C_PRIMARY } else { $C_HINT })
        }
        Update-SlotButtons $ui $slot $cur $alive
    }
    Update-LoadButtonCaption
}

# 槽位卡片上三个按钮的唯一状态机：当前/非当前 × 运行/加载/停止 × 忙/闲
function Update-SlotButtons([object]$ui, [object]$slot, [bool]$cur, [bool]$alive) {
    if (-not $ui) { return }
    $busy = [bool]$script:IsBusy
    $phase = 'stop'
    # 外部接口槽位没有进程 pid，「有 pid 才算 run」在这里会把它错判成「加载中」，启动按钮永远灰着
    if (Is-ApiSlot $slot) { $phase = $(if ($alive) { 'run' } else { 'stop' }) }
    elseif ($alive) { $phase = $(if ([int]$slot.Pid -gt 0) { 'run' } else { 'load' }) }
    # 切换按钮：当前槽位不可点；忙时也不可点（切槽要读 4 个 ini，正在装载时切会串状态）
    if ($ui.BtnSel) {
        $tSel = $(if ($cur) { '正在使用' } elseif ($busy) { '请稍候' } else { '切换到此' })
        if ($ui.BtnSel.Text -ne $tSel) { $ui.BtnSel.Text = $tSel }
        $selOn = (-not $cur) -and (-not $busy)
        if ($ui.BtnSel.Enabled -ne $selOn) { $ui.BtnSel.Enabled = $selOn }
    }
    if ($ui.BtnStart) {
        $tStart = $(if ($busy) { '请稍候' } elseif ($phase -eq 'load') { '加载中' } elseif (Is-ApiSlot $slot) { '测试连通' } else { '启动' })
        if ($ui.BtnStart.Text -ne $tStart) { $ui.BtnStart.Text = $tStart }
        $startOn = ($phase -eq 'stop') -and (-not $busy)
        if ($ui.BtnStart.Enabled -ne $startOn) { $ui.BtnStart.Enabled = $startOn }
    }
    if ($ui.BtnStop) {
        # 加载中也能停：用户发现选错模型时不该被迫等几分钟
        $stopOn = ($phase -ne 'stop') -and (-not $busy)
        if ($ui.BtnStop.Enabled -ne $stopOn) { $ui.BtnStop.Enabled = $stopOn }
    }
}

# 直接从某个槽位自己的 槽位设置.ini 拼出启动参数（不用切到那个槽位）
function Build-SpecFromSlot([object]$slot) {
    $path = Get-SlotIni $slot '模型路径'
    if (-not $path) {
        $legacyP2 = Get-SlotIni $slot '自定义模型'
        if ($legacyP2) { $path = $legacyP2; try { Set-SlotIni $slot '模型路径' $legacyP2 } catch {} }
    }
    if ($path -and -not (Test-Path -LiteralPath $path)) {
        $fixP = Find-ModelPath $path
        if ($fixP) { $path = $fixP; try { Set-SlotIni $slot '模型路径' $fixP } catch {} }
    }
    if (Is-SdSlot $slot) {
        if (-not $path) {
            $def = Join-Path $SdModelDir $(if (Is-VideoSlot $slot) { 'wan13-q8.gguf' } else { 'sd15-q8.gguf' })
            if (Test-Path -LiteralPath $def) { $path = $def; try { Set-SlotIni $slot '模型路径' $def } catch {} }
        }
        $vae = [string](Get-SlotIni $slot 'VAE路径')
        if (-not $vae -or -not (Test-Path -LiteralPath $vae)) { $vae = '' }
        $t5 = [string](Get-SlotIni $slot '文本编码器路径')
        if (-not $t5 -or -not (Test-Path -LiteralPath $t5)) { $t5 = '' }
        if (Is-VideoSlot $slot) {
            if (-not $vae -and (Test-Path -LiteralPath $SdVaePath)) { $vae = $SdVaePath }
            if (-not $t5 -and (Test-Path -LiteralPath $SdT5Path)) { $t5 = $SdT5Path }
        }
        # 旁挂资产：存在性校验后才进命令行；CLIP-L / CLIP-G / LoRA 目录 / 控制网 / TAESD。
        $clipL = [string](Get-SlotIni $slot 'CLIP-L路径')
        if (-not $clipL -or -not (Test-Path -LiteralPath $clipL)) { $clipL = '' }
        $clipG = [string](Get-SlotIni $slot 'CLIP-G路径')
        if (-not $clipG -or -not (Test-Path -LiteralPath $clipG)) { $clipG = '' }
        $loraDir = [string](Get-SlotIni $slot 'LoRA目录')
        if (-not $loraDir -or -not (Test-Path -LiteralPath $loraDir)) { $loraDir = '' }
        $cn = [string](Get-SlotIni $slot '控制网路径')
        if (-not $cn -or -not (Test-Path -LiteralPath $cn)) { $cn = '' }
        $taesd = [string](Get-SlotIni $slot 'TAESD路径')
        if (-not $taesd -or -not (Test-Path -LiteralPath $taesd)) { $taesd = '' }
        $extraSdRaw = [string](Get-SlotIni $slot '额外扩散参数')
        $extraSd = @()
        if ($extraSdRaw) { $extraSd = @($extraSdRaw -split '\s+' | Where-Object { $_ }) }
        $extUrl = Get-ExtServiceUrl $slot
        $extKind = [string](Get-SlotIni $slot '外部引擎类型')
        $nmS = ''
        if ($path) { $nmS = [IO.Path]::GetFileNameWithoutExtension($path) }
        $keySd = ''
        try {
            if (Test-SlotIniKey $slot 'API密钥') { $keySd = [string](Get-SlotIni $slot 'API密钥') }
            elseif (Test-IniKey 'API密钥') { $keySd = [string](Get-IniValue 'API密钥') }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return (New-Object PSObject -Property @{
            Kind=[string]$slot.Kind; Title=$nmS; Path=$path; Vae=$vae; T5=$t5; Alias=$nmS
            ClipL=$clipL; ClipG=$clipG; LoraDir=$loraDir; ControlNet=$cn; Taesd=$taesd
            Prediction=[string](Get-SlotIni $slot '预测模式')
            Sampler=[string](Get-SlotIni $slot '采样器'); Scheduler=[string](Get-SlotIni $slot '调度器')
            SdSteps=[string](Get-SlotIni $slot '步数'); SdCfg=[string](Get-SlotIni $slot 'CFG')
            SdWidth=[string](Get-SlotIni $slot '宽度'); SdHeight=[string](Get-SlotIni $slot '高度')
            SdSeed=[string](Get-SlotIni $slot '种子'); SdType=[string](Get-SlotIni $slot '权重类型')
            Backend=[string](Get-SlotIni $slot '后端'); FlowShift=[string](Get-SlotIni $slot 'FlowShift')
            ClipSkip=[string](Get-SlotIni $slot 'CLIP跳过'); ExtraSd=$extraSd
            ExtUrl=$extUrl; ExtKind=$extKind
            ApiKey=[string]$keySd; Gpu=''; Np=1
            Ctx=0; MaxOut=0; Pct=100; Moe=0; Layers=0; Alloc=0; Extra=@(); IsMoe=$false; Device=''; Steps=0; Codec=''
        })
    }
    if (Is-AuxSlot $slot) {
        $kindAS = [string]$slot.Kind
        if (-not $path) {
            $defA = Get-KindDefaultModelPath $kindAS
            if ($defA) { $path = $defA; try { Set-SlotIni $slot '模型路径' $defA } catch { } }
        }
        $nmA = ''
        if ($path) { $nmA = Split-Path -Leaf ($path.TrimEnd('\','/')) }
        $dvA = [string](Get-SlotIni $slot '识别设备')
        if (-not $dvA) { $dvA = 'auto' }
        $keyA = ''
        try {
            if (Test-SlotIniKey $slot 'API密钥') { $keyA = [string](Get-SlotIni $slot 'API密钥') }
            elseif (Test-IniKey 'API密钥') { $keyA = [string](Get-IniValue 'API密钥') }
            else { $keyA = [string]$script:DefaultApiKey }
        } catch { }
        return (New-Object PSObject -Property @{
            Kind=$kindAS; Title=$nmA; Path=$path; Alias=$nmA; Ctx=0; MaxOut=0; Pct=100; Moe=0; Layers=0; Alloc=0; Extra=@(); IsMoe=$false; Gpu=''
            ApiKey=[string]$keyA; Np=1; Device=$dvA; AsrDevice=$dvA; Steps=0; Codec=''
        })
    }
    if (Is-TtsSlot $slot) {
        if (-not $path) {
            $bases = Get-TtsBaseList
            if ($bases.Count -gt 0) { $path = [string]$bases[0].Path }
        }
        $cd = Get-SlotIni $slot '编解码器'
        if (-not $cd) { $cd = Get-TtsCodecFor $path }
        $dv = Get-SlotIni $slot '设备'; if (-not $dv) { $dv = 'Vulkan0' }
        $st = 12; $stRaw = Get-SlotIni $slot '步数'
        if ($stRaw -match '^\d+$') { $st = [int]$stRaw }
        if ($st -lt 1) { $st = 12 }
        $nm0 = ''
        if ($path) { $nm0 = [IO.Path]::GetFileNameWithoutExtension($path) }
        return (New-Object PSObject -Property @{
            Kind='tts'; Title=$nm0; Path=$path; Codec=$cd; Device=$dv; Steps=$st
            Alias=''; Ctx=0; MaxOut=0; Pct=100; Moe=0; Layers=0; Alloc=0; Extra=@(); IsMoe=$false; Gpu=''
            ApiKey=''; Np=1
        })
    }
    $alias = Get-SlotIni $slot '别名'
    $ctxs = Get-SlotIni $slot '上下文'
    $pcts = Get-SlotIni $slot '显存占比'
    $moes = Get-SlotIni $slot '内存占比'
    $als  = Get-SlotIni $slot '分配方式'
    $ctx = 0; [void][int64]::TryParse($ctxs, [ref]$ctx)
    if ($ctx -le 0) {
        # 用户没填上下文时按模型自己的能力给：训练上下文通常 8k~256k，
        # 直接写 65536 会让 8k 模型在加载时就把 KV cache 撑爆，表现为“引擎秒退”。
        $cap = 0
        if ($path -and (Test-Path -LiteralPath $path)) { $cap = Get-GgufContextLength $path }
        if ($cap -gt 0) { $ctx = [int][Math]::Min($cap, 32768) } else { $ctx = 8192 }
    }
    $pct = 100; [void][int]::TryParse($pcts, [ref]$pct)
    $moe = 0;   [void][int]::TryParse($moes, [ref]$moe)
    $am = 1; if ($als -match '^\d$') { $am = [int]$als }
    $nm = ''
    if ($path) { $nm = [IO.Path]::GetFileNameWithoutExtension($path) }
    # 槽位里存成 mmproj 时同样纠回主模型，避免快速启动也踩同一个坑
    if ($path -and $path -match '(?i)\.mmproj.*\.gguf$') {
        $alt = Get-MainGgufForMMproj $path
        if ($alt) {
            $path = $alt; $nm = [IO.Path]::GetFileNameWithoutExtension($path)
            try { Set-SlotIniIfChanged $slot '模型路径' $alt } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    }
    if (-not $alias) {
        $alias = ($nm.ToLower() -replace '[^a-z0-9\-\.]','-').Trim('-')
        if (-not $alias) { $alias = 'custom-model' }
    }
    $nl = 0
    if ($path -and (Test-Path -LiteralPath $path)) { $nl = Get-GgufBlockCount $path }
    $gpuS = Get-SlotIni $slot '显卡'
    # 键不存在才回落槽位 1 的历史默认；键存在但值为空，是用户主动选“全部显卡”，不能再塞回去。
    if (-not $gpuS -and -not (Test-SlotIniKey $slot '显卡')) { $gpuS = Get-SlotIni $script:Slots[0] '显卡' }
    $gpuS = ConvertTo-GpuIndex $gpuS
    # 显卡号必须是引擎此刻真的枚举得到的卡，否则引擎会以 invalid device index 秒退，
    # 界面上只显示「引擎自己退出了」，看不出是显卡号过期（换卡后很容易踩）
    $devsG = @(Get-GpuDevices)
    if ([string]$gpuS -match '^\d+$') {
        $hasG = $false
        foreach ($dg in $devsG) { if ([int]$dg.Index -eq [int]$gpuS) { $hasG = $true; break } }
        # 一张卡都没枚举到（引擎没就绪/命令失败）时不要清 ini：那不是「卡不在了」，
        # 只是这次没探到；设备数比历史最多还少时同样视为枚举不完整，保留用户设置
        if (-not $hasG -and $devsG.Count -ge $script:GpuDevCountMax -and $devsG.Count -gt 0) {
            $gpuS = ''
            try { Set-SlotIni $slot '显卡' '' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    }
    # 快速启动也要用这个槽位自己的密钥/并发；没存过才回落全局默认。
    # 存了空值 = 用户就是要「无密钥」，这时不能再塞默认密钥回去。
    $keyS = ''
    if (Test-SlotIniKey $slot 'API密钥') { $keyS = Get-SlotIni $slot 'API密钥' }
    elseif (Test-IniKey 'API密钥') { $keyS = Get-IniValue 'API密钥' }
    else { $keyS = [string]$script:DefaultApiKey }
    # R5-W4-N09：此处为本地引擎拉起兜底；弱占位仅本机回环 UX 闸门，不构成对外准入凭据。
    $npS = ConvertTo-IntSafe (Get-SlotIni $slot '连接上限') 0
    if ($npS -le 0) { $npS = ConvertTo-IntSafe (Get-IniValue '连接上限') 1 }
    if ($npS -lt 1) { $npS = 1 }; if ($npS -gt 16) { $npS = 16 }
    return New-Object PSObject -Property @{ Title=$nm; Path=$path; Alias=$alias; Ctx=$ctx; MaxOut=8192
        Pct=$pct; Moe=$moe; Layers=$nl; Alloc=$am
        Usage=[string](Get-SlotIni $slot '模型用途')
        Extra=$(
            $exRaw = Get-SlotIni $slot '额外参数'
            if ($exRaw) { @($exRaw -split '\s+' | Where-Object { $_ }) }
            else { @('-fa','on') }
        )
        IsMoe=(Test-MoeName $path); Gpu=[string]$gpuS; ApiKey=[string]$keyS; Np=$npS }
}

function Start-SlotQuick([object]$slot) {
    if (-not $slot) { return '模型不存在' }
    Flush-PendIni
    # 忙锁必须加在任何耗时操作之前：Build-SpecFromSlot 里要枚举显卡、读 gguf 头，可能 1~3 秒，
    # 那段窗口足够用户再点另一张卡的「启动」，最后两个引擎一起抢显存/端口
    if ($script:IsBusy) { return '正在装载/停止，等这一步完成再启动别的槽位。' }
    Set-Busy $true
    try {
        if ((Get-SlotPhase $slot) -ne 'stop') { return ('「' + $slot.Name + '」正在运行或加载中，不用再启动。') }
        # 外部接口槽位不启动本机引擎：只验上游地址可达，验过就算这个槽位可用
        if (Is-ApiSlot $slot) {
            try { $slot.ProbeAt = $null } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if (Test-ApiSlot $slot) {
                $eu = ''
                try { $eu = [string]$slot.ExtAddr } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                if (-not $eu) { try { $eu = [string](Get-SlotIni $slot '外部地址') } catch {} }
                Set-Status ('「' + $slot.Name + '」外部接口已连通：' + $eu) $C_OK
                return ''
            }
            return ('「' + $slot.Name + '」外部接口不通：把「完整连接地址」填成一个 OpenAI 兼容服务的 /v1 地址（例如 https://api.xxx.com/v1），并确认 API KEY。')
        }
        # 20261215（模型4·API接入口）：API转发 的快速启动——没有模型文件，起的就是转发/聚合服务
        if (Is-ApiHubSlot $slot) {
            try { Save-HubPanel } catch { }
            $en2 = @()
            try { $en2 = @((Collect-HubPanel) | Where-Object { $_.Enabled -and $_.Base }) } catch { }
            if (-not (Test-Path -LiteralPath $HubEnginePath)) { return ('找不到转发服务：' + $HubEnginePath + '（需要 引擎\apihub\api-hub.cmd + api_hub.py）') }
            $hport2 = [int](Get-SlotPortOf $slot)
            if ($hport2 -lt 1) { $hport2 = 1237 }
            $script:ListenAt = [DateTime]::MinValue
            if (Test-PortOpen $hport2) {
                $script:PortPidAt = [DateTime]::MinValue
                $ownH = 0
                try { $ownH = [int](Get-PortOwnerPid $hport2) } catch { }
                return ('端口 ' + [string]$hport2 + ' 已经被占用（' + $(if ($ownH -gt 0) { 'PID ' + [string]$ownH } else { '未知进程' }) + '）。先在右边「停止」它。')
            }
            $hbind2 = Get-HubBindHost $slot
            $hs2 = [pscustomobject]@{ Path = ''; Alias = ''; Ctx = 0; Np = [string](ConvertTo-IntSafe $slot.Np 1); ApiKey = '' }
            Set-Status ('正在启动「' + $slot.Name + '」API转发（端口 ' + [string]$hport2 + '，' + [string]$en2.Count + ' 条线上大模型）…') $C_TEXT
            Reset-LogFile $slot
            Start-Engine $hs2 $hbind2 $hport2 $slot
            if ($script:LastStartFailed) { return [string]$script:LastStartError }
            $readyH = $false
            try { $readyH = [bool](Wait-Engine 60 ('http://127.0.0.1:' + [string]$hport2 + '/v1') $hport2 $slot) } catch { $readyH = $false }
            if (-not $readyH) {
                if (Test-SlotAlive $slot) { return '转发服务仍在启动（进程还活着）；稍后看右侧槽位状态，别重复启动抢端口。' }
                $script:LastStartFailed = $true
                return '转发服务在 60 秒内未就绪且进程已退出（详见日志）'
            }
            try { Update-DshLoaderRegistrar } catch { }
            return ''
        }
        $s = Build-SpecFromSlot $slot
        # 外部引擎/服务模式（ComfyUI / Diffusers / 外部 WebUI）：本机不拉起 sd.cpp，只探活外部地址并上报能力；
        # 不在本地伪装成 sd.cpp 已加载。探活失败给出明确缺失依赖提示。
        if (Is-SdSlot $slot -and -not [string]::IsNullOrWhiteSpace($s.ExtUrl)) {
            $probe = Test-ExtServiceAlive $s.ExtUrl 4
            if (-not $probe.Ok) {
                return ('「' + $slot.Name + '」外部引擎不通：' + $s.ExtUrl + '（' + $probe.Message + '）。请确认外部服务已启动并暴露 OpenAI 兼容 /v1/models；本地 sd.cpp 未拉起。')
            }
            try { Set-Status ('外部引擎已连通：' + $s.ExtUrl) $C_OK; Save-RuntimeState } catch { }
            return ''
        }
        if (-not $s.Path -or -not (Test-Path -LiteralPath $s.Path)) {
            if (Is-AuxSlot $slot) { return ('「' + $slot.Name + '」还没选' + (Get-AuxLabel ([string]$slot.Kind)) + '模型：点「选文件夹」选择模型所在文件夹。') }
            if (Is-TtsSlot $slot) { return ('「' + $slot.Name + '」还没选声音模型：点「选 onnx...」挑一个 Piper 的 .onnx（同名 .onnx.json 必须在一起）。') }
            if (Is-VideoSlot $slot) { return ('「' + $slot.Name + '」还没选视频模型：点「选模型...」挑 wan 的 .gguf（VAE / T5 默认在 引擎\sd\models）。') }
            if (Is-SdSlot $slot) { return ('「' + $slot.Name + '」还没选图像模型：点「选模型...」挑 sd / sdxl 的 .gguf 或 .safetensors。') }
            return ('「' + $slot.Name + '」还没选模型文件：先在右边点「切换到此」切过去选一个，再启动。')
        }
        if (Is-AuxSlot $slot) {
            $auxEngQ = Get-AuxEnginePathFor ([string]$slot.Kind)
            if (-not (Test-Path -LiteralPath $auxEngQ)) { return ('找不到' + (Get-AuxLabel ([string]$slot.Kind)) + '引擎：' + $auxEngQ) }
        } elseif (Is-TtsSlot $slot) {
            $jsCheck = ([string]$s.Path) + '.json'
            if (-not (Test-Path -LiteralPath $jsCheck)) { return ('Piper 缺少配置：' + $jsCheck + ' 不存在，把同名 .onnx.json 放到 onnx 旁边。') }
            if (-not (Test-Path -LiteralPath ([string]$slot.Engine))) { return ('找不到语音引擎：' + [string]$slot.Engine + '（需要 引擎\piper\tts-server.cmd + python）') }
        } elseif (Is-SdSlot $slot) {
            if (-not (Test-Path -LiteralPath $SdEnginePath)) { return ('找不到图像/视频引擎：' + $SdEnginePath) }
            if (Is-VideoSlot $slot) {
                if (-not $s.Vae) { return '视频槽位缺少 VAE：把 Wan VAE 放到 引擎\sd\models\wan-vae.safetensors，或在槽位 ini 里写 VAE路径。' }
                if (-not $s.T5)  { return '视频槽位缺少文本编码器：把 umt5 放到 引擎\sd\models\umt5-q4km.gguf，或在槽位 ini 里写 文本编码器路径。' }
            }
        } else {
            if (-not (Resolve-EnginePath)) { return '找不到推理引擎 llama-server.exe：请把 runtime\llamacpp-vulkan 放回 模型装载器\runtime\（旧包上一级 runtime 也兼容）。' }
        }
        # R5-W4-N25：装载前按槽位类型复核主模型后缀；旁挂资产（mmproj / VAE / T5 / tokenizer / .onnx.json）在上方分支逐项校验。
        $ext = [IO.Path]::GetExtension([string]$s.Path)
        $extOk = $true
        if (Is-AuxSlot $slot) { $extOk = $true }
        elseif (Is-TtsSlot $slot) { $extOk = ($ext -ieq '.onnx') }
        elseif (Is-SdSlot $slot) { $extOk = ($ext -ieq '.gguf' -or $ext -ieq '.safetensors') }
        else { $extOk = ($ext -ieq '.gguf') }
        if (-not $extOk) { return ('「' + $slot.Name + '」模型文件后缀不符（当前 ' + $ext + '）：' + $s.Path) }
        # 快速启动用的是「这个槽位」自己的部署方式，不是当前选中模型1 的模式
        $m0 = Get-EffMode $slot
        # 监听地址按这个槽位「地址框里存的那串」来定，而不是只看部署方式：
        # 用户把地址改成 127.0.0.1 后，快速启动也不能绑 0.0.0.0 把端口对局域网敞开
        $bind = '0.0.0.0'
        $addrS = Get-SlotIni $slot ('地址' + $m0)
        if (-not $addrS) {
            # 只有「全局模式 == 本槽模式」时才沿用全局地址；否则拿模型1 的外网/局域网地址
            # 去绑一个从没配过的槽位，会把它敞开在 0.0.0.0 上
            $gm = ConvertTo-IntSafe (Get-IniValue '服务模式') -1
            if ($gm -eq $m0) { $addrS = Get-IniValue ('地址' + $m0) }
        }
        if (-not $addrS -or $addrS -match '（') { $addrS = Get-DefaultAddr $m0 }
        if ($addrS -and $addrS -notmatch '（') {
            try { $bind = Get-BindHost (Parse-Addr $addrS).Host } catch { $bind = '0.0.0.0' }
        } else {
            if ($m0 -eq 0) { $bind = '127.0.0.1' }
            elseif ($m0 -eq 4) { $bind = '::' }
        }
        # 远程互联（P2P）：本机远程页是 https 源，需要从回环访问引擎（配合 WebView2 放宽混合内容）；
        # 绑 0.0.0.0 同时覆盖回环与局域网直连；页面侧 slotBase 会把 0.0.0.0 映射为 127.0.0.1（CSP 已放行）。
        if ($m0 -eq 5 -and $bind -ne '127.0.0.1' -and $bind -ne '::1') { $bind = '0.0.0.0' }
        Reset-LogFile $slot
        # 删了日志就把显示缓冲一起清掉，否则旧内容还在，新日志接在后面会显示成两份
        if ($slot -eq $script:Cur) { Reset-LogBuffer }
        # 端口必须现读这个槽位 ini：以前没切过的槽位会拿着默认 1233+序号 起错端口
        $port0 = [int](Get-SlotPortOf $slot)
        # 端口已经被别的进程占着就先说清楚，别让新引擎 bind 失败后只报「引擎自己退出」
        $script:ListenAt = [DateTime]::MinValue
        if (Test-PortOpen $port0) {
            $script:PortPidAt = [DateTime]::MinValue
            $ownP = 0
            try { $ownP = [int](Get-PortOwnerPid $port0) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $ownN = ''
            if ($ownP -gt 0) { try { $ownN = (Get-Process -Id $ownP -ErrorAction Stop).ProcessName } catch {} }
            return ('端口 ' + [string]$port0 + ' 已经被占用（' + $(if ($ownP -gt 0) { 'PID ' + [string]$ownP + ' ' + $ownN } else { '未知进程' }) +
                    '）。先在右边「停止」它，或给这个槽位换一个端口（端口跟着地址框走）。')
        }
        Set-Status ('正在启动「' + $slot.Name + '」（端口 ' + [string]$port0 + '）…') $C_TEXT
        Start-Engine $s $bind $port0 $slot
        if ($script:LastStartFailed) { return [string]$script:LastStartError }
        # C-15：快速启动就绪探测窗口放宽到 30 秒；进程/命令行还活着算慢启动（不置假失败、不抢端口），
        # 进程已退出才算失败，避免慢机器被误判成启动失败。
        $ready = $false
        $waitQuick = $(if (Is-AuxSlot $slot) { 240 } else { 30 })
        try { $ready = [bool](Wait-Engine $waitQuick '' $port0 $slot) } catch { $ready = $false }
        if (-not $ready) {
            if (Test-SlotAlive $slot) {
                return ('引擎仍在加载（进程还活着，大模型/辅助服务冷加载可能更久）；稍后看右侧槽位状态，别重复点启动抢端口。')
            }
            $script:LastStartFailed = $true
            return ('引擎在 ' + [string]$waitQuick + ' 秒内未就绪且进程已退出（详见日志，可能参数错、依赖缺失或显存/端口冲突）')
        }
        return ''
    } finally {
        Set-Busy $false
        Update-SlotUI
    }
}

