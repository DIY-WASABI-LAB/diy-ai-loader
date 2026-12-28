# ---------- 1.0.83 四页自适应：按当前客户区把四页所有控件一次算好位置 ----------
# 只在 Resize / 首次显示 / 切换页面时调用，不做整窗 Refresh（低配机上会闪）。
# $script:LayBusy 防重入：改 Size 会再触发 Resize，不拦住就会自己叫自己。
# 所有数值都从 $form.ClientSize 现算，DPI / 多显示器缩放不同也不会跑偏；字号一律不动。
$script:LayBusy = $false
$script:SlotX = 640          # 右侧槽位栏左边（Layout-SlotSidebar 读）
$script:SlotW = 206          # 槽位栏宽度固定：卡片是按这个宽度画的

# 1.00：TTS 栏底部两段说明按「实际宽度量出来的行高」摆位再定高度。
# WinForms 的 Label 在 AutoSize=false 时并不会裁字：框给 34px、文本要三行 51px，
# 第三行会照画不误，直接盖在下面「装载并切换」那一行按钮上（用户反馈的字体重叠就是这个）。
function Get-TextBlockHeight([string]$text, $font, [int]$width) {
    if ($width -lt 80) { $width = 80 }
    $flags = [Windows.Forms.TextFormatFlags]::WordBreak -bor [Windows.Forms.TextFormatFlags]::TextBoxControl
    $sz = [Windows.Forms.TextRenderer]::MeasureText($text, $font, [Drawing.Size]::new($width, 4000), $flags)
    $h = $sz.Height
    if ($h -lt 18) { $h = 18 }
    return $h
}

function Set-TtsDetailLayout {
    if (-not $lblTtsNote -or -not $lblStepsHint -or -not $lblAddrHint -or -not $btnLoad) { return }
    if (-not $lblTtsNote.Visible) { return }
    if (-not (Is-TtsSlot $script:Cur)) { return }
    $colW = $lblAddrHint.Width
    if ($colW -lt 240) { $colW = 240 }
    # 完整连接地址的说明窄窗下也会顶出 34px 的框，这里一起量（TTS 视图下它下面没有别的控件）
    $hAddr = Get-TextBlockHeight $lblAddrHint.Text $lblAddrHint.Font $colW
    if ($hAddr -gt $lblAddrHint.Height) { $lblAddrHint.Height = $hAddr }
    $top = $lblAddrHint.Location.Y + $lblAddrHint.Height + 4
    $hStep = Get-TextBlockHeight $lblStepsHint.Text $lblStepsHint.Font $colW
    $lblStepsHint.Location = [Drawing.Point]::new(26, $top)
    $lblStepsHint.Size = [Drawing.Size]::new($colW, $hStep)
    $noteTop = $top + $hStep + 6
    $limit = $btnLoad.Location.Y - 8          # 按钮行上沿再留 8px
    $avail = $limit - $noteTop
    if ($avail -lt 24) { $avail = 24 }
    $noteW = $colW - 8
    $picked = $false
    foreach ($fs in @(8.5, 8.0, 7.5, 7.0)) {
        if (-not $picked) {
            # MeasureText 比实际画出来的少几个像素：留 3px 余量，多的那点由 TextBox 自己裁掉
            $need = (Get-TextBlockHeight $lblTtsNote.Text (Get-UIFont $fs $false) $noteW) + 3
            if ($need -le $avail) {
                if ([Math]::Abs($lblTtsNote.Font.Size - $fs) -gt 0.01) { $lblTtsNote.Font = Get-UIFont $fs $false }
                $lblTtsNote.Size = [Drawing.Size]::new($noteW, $need)
                $picked = $true
            }
        }
    }
    if (-not $picked) {
        if ([Math]::Abs($lblTtsNote.Font.Size - 7.0) -gt 0.01) { $lblTtsNote.Font = Get-UIFont 7.0 $false }
        $lblTtsNote.Size = [Drawing.Size]::new($noteW, $avail)
    }
    $lblTtsNote.Location = [Drawing.Point]::new(26, $noteTop)
}

# 20261216（第十轮）：API转发 面板纵向重排 —— 按控件 PreferredSize 实测行高往下堆，不再写死互相打架的坐标。
# 96dpi 实测：title 23 / sub 19 / note 18 / header 18 → 行 94/135/176 → 聚合 208 → 路由/暴露 236/256 →
# 预览 284/304 → 文本框 332..376 → 提示 380..406 → 面板高 410（y=100..510；按钮行 514 起，净空 4px）。
function Update-HubPanelLayout {
    if (-not $pnlHub) { return }
    try {
        $hubW = 600
        try { if ($script:HubHostW) { $hubW = [int]$script:HubHostW } } catch { }
        if ($hubW -lt 600) { $hubW = 600 }

        # 名称列已隐藏：宽屏多出的宽度给 Base URL/Key/模型名，右侧操作按钮保持固定宽度并贴右。
        $extra = [Math]::Max(0, $hubW - 600)
        $addBase = [int]($extra * 0.46)
        $addKey  = [int]($extra * 0.12)
        $addModel = $extra - $addBase - $addKey
        $ws = @(20, 0, (146 + $addBase), (58 + $addKey), (118 + $addModel), 56, 32, 42, 40, 24, 24)
        $xs = New-Object int[] 11
        $x = 8
        for ($ci = 0; $ci -lt 11; $ci++) {
            $xs[$ci] = $x
            if ($ci -eq 0) { $gapAfter = 8 }
            elseif ([int]$ws[$ci] -le 0) { $gapAfter = 0 }
            else { $gapAfter = 2 }
            $x += [int]$ws[$ci] + $gapAfter
        }
        $hws = @(34, 0, [int]$ws[2], 28, ([int]$ws[4] + 4), 56, 32, 42, 40, 24, 24)
        $hxs = @(2, [int]$xs[1], [int]$xs[2], [int]$xs[3], ([int]$xs[4] - 2), [int]$xs[5], [int]$xs[6], [int]$xs[7], [int]$xs[8], [int]$xs[9], [int]$xs[10])
        $dynCols = @()
        for ($ci = 0; $ci -lt 11; $ci++) {
            $dynCols += @{ X = [int]$xs[$ci]; W = [int]$ws[$ci]; HX = [int]$hxs[$ci]; HW = [int]$hws[$ci] }
        }
        $script:HubCols = $dynCols

        $y = 2
        $hubTitle.Location = [Drawing.Point]::new(2, $y); $hubTitle.Width = $hubW - 12; $y += $hubTitle.PreferredSize.Height + 3
        $hubSub.Location = [Drawing.Point]::new(2, $y);   $hubSub.Width = $hubW - 12; $y += $hubSub.PreferredSize.Height + 3
        $hubNote.Location = [Drawing.Point]::new(2, $y);  $hubNote.MaximumSize = [Drawing.Size]::new(($hubW - 12), 0); $hubNote.Width = $hubW - 12; $y += $hubNote.PreferredSize.Height + 4
        # 表头行固定在 $y（与创建时 72 一致）；行区起点 = 表头底 + 4
        $hdrBase = 72
        $rowTop = $hdrBase + 18 + 4
        if ($rowTop -lt ($y + 2)) { $rowTop = $y + 2 }
        if ($script:HubHeaders) {
            for ($hi2 = 0; $hi2 -lt $script:HubHeaders.Count; $hi2++) {
                $hc2 = $dynCols[$hi2]
                $script:HubHeaders[$hi2].Location = [Drawing.Point]::new([int]$hc2.HX, $hdrBase)
                $script:HubHeaders[$hi2].Size = [Drawing.Size]::new([int]$hc2.HW, 18)
            }
        }
        for ($ri2 = 0; $ri2 -lt 3; $ri2++) {
            $r2 = $script:HubRows[$ri2]
            $ry2 = $rowTop + $ri2 * 41
            try {
                $cc = $script:HubCols
                $r2.Chk.Location = [Drawing.Point]::new([int]$cc[0].X, ($ry2 + 7))
                $r2.Name.Location = [Drawing.Point]::new([int]$cc[1].X, ($ry2 + 2)); $r2.Name.Width = [int]$cc[1].W
                $r2.Base.Location = [Drawing.Point]::new([int]$cc[2].X, ($ry2 + 2)); $r2.Base.Width = [int]$cc[2].W
                $r2.Key.Location = [Drawing.Point]::new([int]$cc[3].X, ($ry2 + 2)); $r2.Key.Width = [int]$cc[3].W
                $r2.Model.Location = [Drawing.Point]::new([int]$cc[4].X, ($ry2 + 2)); $r2.Model.Width = [int]$cc[4].W
                $r2.Cnt.Location = [Drawing.Point]::new([int]$cc[5].X, ($ry2 + 6)); $r2.Cnt.Width = [int]$cc[5].W
                $r2.To.Location = [Drawing.Point]::new([int]$cc[6].X, ($ry2 + 2)); $r2.To.Width = [int]$cc[6].W
                $r2.Pull.Location = [Drawing.Point]::new([int]$cc[7].X, ($ry2 + 4)); $r2.Pull.Width = [int]$cc[7].W
                $r2.Test.Location = [Drawing.Point]::new([int]$cc[8].X, ($ry2 + 4)); $r2.Test.Width = [int]$cc[8].W
                $r2.Up.Location = [Drawing.Point]::new([int]$cc[9].X, ($ry2 + 4))
                $r2.Dn.Location = [Drawing.Point]::new([int]$cc[10].X, ($ry2 + 4))
            } catch { }
        }
        $y = $rowTop + 2 * 41 + 2 + 28 + 2          # 第 3 行控件底（ry+2+28） + 2 → 整体压回 510 以内
        $chkHubAgg.Location = [Drawing.Point]::new(2, $y); $chkHubAgg.Width = $hubW - 12; $y += 24 + 2
        $capHubRoute.Location = [Drawing.Point]::new(2, $y)
        $capHubBind.Location = [Drawing.Point]::new(280, $y)
        $y += [Math]::Max($capHubRoute.PreferredSize.Height, $capHubBind.PreferredSize.Height) + 2
        $cmbHubRoute.Location = [Drawing.Point]::new(2, $y); $cmbHubRoute.Width = 252
        $tokenBtnX = $hubW - 112
        $bindW = [Math]::Max(150, $tokenBtnX - 286)
        $cmbHubBind.Location = [Drawing.Point]::new(280, $y); $cmbHubBind.Width = $bindW
        if ($btnHubToken) { $btnHubToken.Location = [Drawing.Point]::new($tokenBtnX, $y + 2); $btnHubToken.Width = 104; $btnHubToken.Height = 24 }
        $y += 28 + 3
        $capHubPrev.Location = [Drawing.Point]::new(2, $y); $y += $capHubPrev.PreferredSize.Height + 2
        $btnHubPrev.Location = [Drawing.Point]::new(2, $y)
        $lblHubPrevHint.Location = [Drawing.Point]::new(64, $y + 3); $lblHubPrevHint.MaximumSize = [Drawing.Size]::new([Math]::Max(180, $hubW - 76), 0)
        $y += 24 + 3
        $txtHubPrev.Location = [Drawing.Point]::new(2, $y); $txtHubPrev.Width = $hubW - 12; $y += 44 + 4
        $lblHubMsg.Location = [Drawing.Point]::new(2, $y); $lblHubMsg.MaximumSize = [Drawing.Size]::new(($hubW - 12), 0); $lblHubMsg.Width = $hubW - 12; $y += 26 + 2
        $pnlHub.Location = [Drawing.Point]::new(20, 100)
        $pnlHub.Size = [Drawing.Size]::new($hubW, $y)
        # 面板底不能压到「装载并切换」按钮行（514）；超高时从提示行往下收（保持顶部对齐）
        $maxBottom = 510
        if (($pnlHub.Top + $pnlHub.Height) -gt $maxBottom) { $pnlHub.Height = [Math]::Max(300, $maxBottom - $pnlHub.Top) }
    } catch { }
}

# 模型路径行：图像/视频槽位右侧并排「高级参数...」+「自识别」，其余槽位只留「自识别」；
# 切换槽位、下拉改类型与窗口缩放后都按当前按钮位置重算，避免路径框盖住「高级参数...」按钮。
function Update-ModelRowLayout {
    if (-not $txtModel -or -not $btnPickModel) { return }
    $k = ''
    if ($script:Cur) { $k = [string]$script:Cur.Kind }
    $isSd = ($k -eq 'image' -or $k -eq 'video')
    $pickX = $btnPickModel.Location.X
    if ($isSd -and $btnSdAdv) {
        $advX = [int]($pickX - 8 - 96)
        $btnSdAdv.Location = [Drawing.Point]::new($advX, [int]($btnPickModel.Location.Y + 2))
        $txtModel.Width = [Math]::Max(120, [int]($advX - 8 - $txtModel.Location.X))
    } else {
        $txtModel.Width = [Math]::Max(120, [int]($pickX - 8 - $txtModel.Location.X))
    }
}

function Update-ViewLayout {
    if ($script:LayBusy) { return }
    $script:LayBusy = $true
    try {
        $cs = $form.ClientSize
        $W = [int]$cs.Width
        $chromeH = 0
        try { if ($script:ChromeInstalled) { $chromeH = [int]$script:UiTitleH } } catch { }
        $H = [int]$cs.Height - $chromeH
        # 设计下限 856×790：真到不了这个尺寸（启动瞬间/异常）就按它算，至少不会算出一堆负数
        if ($W -lt 856) { $W = 856 }
        if ($H -lt 790) { $H = 790 }

        $m = 14                       # 窗口内边距
        $padL = 26                    # 左列内容左边界
        $bandR = $W - $m              # 底部行右边界

        # ---- 右侧槽位栏：贴右边缘，左侧参数区宽度跟着算 ----
        $slotW = 206
        $slotX = $W - 10 - $slotW
        $leftW = $slotX - 46 - $padL  # 左列宽（与槽位栏留 46 的空隙，和 1.0.82 的观感一致）
        if ($leftW -lt 400) { $leftW = 400 }
        if ($leftW -gt 1320) { $leftW = 1320 }   # 宽屏可多容纳 API 列，但避免超宽输入横幅
        $right = $padL + $leftW                # 左列右边界
        $script:SlotX = $slotX
        $script:SlotW = $slotW
        # API 转发面板比普通参数行更宽：856 设计宽度下保持 600，宽屏跟随到 1400 上限。
        $script:HubHostW = [Math]::Max(600, [Math]::Min(1400, ($slotX - 40)))

        # ---- 底部三段（所有页面共用，永远贴底）----
        # 20261216（第十轮）：广告带改成「布局里的独立槽位」——禁止再用 BringToFront/置顶 z-order 盖内容。
        #   竖直方向自上而下：内容区 [0 .. contentBottom] → 8px → 广告带 [adY .. adY+80] → 8px → 标签栏 [navY .. navY+28] → 4px → 统计带 [statsY .. statsY+40] → 14px 底边。
        #   广告带隐藏：adH=0，contentBottom 直接回到标签栏上沿-8，上方内容自动占满（同一公式，不打补丁）。
        $statsH = 40
        $navH = 28
        $statsY = $H - $m - $statsH
        $navY = $statsY - 4 - $navH
        $adVis = [bool](Test-OwnVisible $pnlAd)   # 20261216（第十轮）：读「自身」Visible，-LayoutCheck 不显示窗体时也能算对
        if ($adVis) {
            $adH = 80
            $adY = $navY - 8 - $adH
        } else {
            $adH = 0; $adY = $navY - 8
        }
        $contentBottom = $(if ($adVis) { $adY - 8 } else { $navY - 8 })
        $script:ContentBottom = $contentBottom
        $script:AdBandTop = $(if ($adVis) { $adY } else { -1 })
        $statusTop = 556                       # 操作页按钮行（514..548）下面留 8
        $statusH = $contentBottom - $statusTop
        if ($statusH -lt 40) { $statusH = 40 }

        $lblStats.Location = [Drawing.Point]::new($padL, $statsY)
        $lblStats.Size = [Drawing.Size]::new($bandR - $padL, $statsH)
        $capView.Location = [Drawing.Point]::new($padL, $navY + 5)
        $pnlView.Location = [Drawing.Point]::new(70, $navY)
        $pnlView.Size = [Drawing.Size]::new($bandR - 70, $navH)
        $lblStatus.Location = [Drawing.Point]::new($padL, $statusTop)
        $lblStatus.Size = [Drawing.Size]::new($leftW, $statusH)

        # 广告流带：仅控制台下发启用时占位；它占自己这一行（adY..adY+adH），内容区在 contentBottom 结束
        if ($adVis) {
            $bandW = $bandR - $padL
            $pnlAd.Location = [Drawing.Point]::new($padL, $adY)
            $pnlAd.Size = [Drawing.Size]::new($bandW, $adH)
            $pad = 8
            $boxH = $adH - $pad * 2
            if (Test-OwnVisible $pnlAdB) {
                $gap = 8
                $boxW = [int](($bandW - $pad * 2 - $gap) / 2)
                $pnlAdA.Location = [Drawing.Point]::new($pad, $pad)
                $pnlAdA.Size = [Drawing.Size]::new($boxW, $boxH)
                $pnlAdB.Location = [Drawing.Point]::new($pad + $boxW + $gap, $pad)
                $pnlAdB.Size = [Drawing.Size]::new($boxW, $boxH)
            } else {
                $pnlAdA.Location = [Drawing.Point]::new($pad, $pad)
                $pnlAdA.Size = [Drawing.Size]::new($bandW - $pad * 2, $boxH)
            }
            # 20261222: link label removed; text label fills the whole box (left 6 / right 6, vertically centered), no overlap.
            $lblAdAText.Location = [Drawing.Point]::new(6, [int](($boxH - 18) / 2))
            $lblAdAText.Size = [Drawing.Size]::new([Math]::Max(40, $pnlAdA.Width - 12), 18)
            $lblAdBText.Location = [Drawing.Point]::new(6, [int](($boxH - 18) / 2))
            $lblAdBText.Size = [Drawing.Size]::new([Math]::Max(40, $pnlAdB.Width - 12), 18)
            if ($script:AdImageBannerActive) { try { Position-AdCta } catch { } }
        }
        try { Update-HubPanelLayout } catch { }  # 20261216（第十轮）：API转发 面板按实测行高重排（位置固定，不随窗口宽度变）

        # ---- 视图 0 · 操作界面：左列按新宽度拉伸；单行输入统一 28 高，控件中线与标签中线对齐 ----
        $cmbModel.Size = [Drawing.Size]::new($leftW, 28)
        $lblDetail.Location = [Drawing.Point]::new(26,127)
        $lblDetail.Size = [Drawing.Size]::new($leftW, 34)
        $txtModel.Location = [Drawing.Point]::new(26,164)
        $btnPickModel.Location = [Drawing.Point]::new($right - 98, 161)
        Update-ModelRowLayout
        # 「槽位类型」「API KEY」两处靠右对齐，和「装载源」同一行时右边缘齐平；槽位类型加宽到 205，完整显示「大模型（文本 / 多模态）」
        $capKind.Location = [Drawing.Point]::new($right - 268, 74)
        $cmbKind.Location = [Drawing.Point]::new($right - 205, 70)
        $cmbKind.Size = [Drawing.Size]::new(205, 28)
        $capKey.Location = [Drawing.Point]::new($right - 298, 201)
        $txtKey.Location = [Drawing.Point]::new($right - 238, 196)
        $txtKey.Size = [Drawing.Size]::new(238, 28)
        $txtAddr.Location = [Drawing.Point]::new(140, 354)
        $txtAddr.Size = [Drawing.Size]::new($right - 140, 28)
        $lblAddrHint.Location = [Drawing.Point]::new(26, 386)
        $lblAddrHint.Size = [Drawing.Size]::new($leftW, 34)
        $lblCalc.Size = [Drawing.Size]::new($right - 178, 22)
        $lblMoeHint.Size = [Drawing.Size]::new($right - 178, 22)
        if ($script:Cur -and (Is-AuxSlot $script:Cur) -and $lblTtsNote -and $lblTtsNote.Visible) {
            $topNA = $lblAddrHint.Location.Y + $lblAddrHint.Height + 6
            $hNA = [Math]::Max(34, ($btnLoad.Location.Y - 8) - $topNA)
            $lblTtsNote.Location = [Drawing.Point]::new(26, $topNA)
            $lblTtsNote.Size = [Drawing.Size]::new($leftW - 8, $hNA)
        } else {
            $lblTtsNote.Size = [Drawing.Size]::new($leftW - 8, 34)
        }
        try { Set-TtsDetailLayout } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）

        # ---- 视图 1 · 流监控：上面一行工具（说明 + 最新），日志吃满剩余高度 ----
        $toolY = 14
        $toolH = 34
        $btnLatest.Location = [Drawing.Point]::new($bandR - 90, $toolY)
        $lblLogHint.Location = [Drawing.Point]::new(14, $toolY + 8)
        $lblLogHint.Size = [Drawing.Size]::new([Math]::Max(80, ($bandR - 104) - 14), 20)
        $logTop = $toolY + $toolH + 8
        $txtLog.Location = [Drawing.Point]::new(14, $logTop)
        $txtLog.Size = [Drawing.Size]::new($W - 28, [Math]::Max(120, $contentBottom - $logTop))

        # ---- 视图 2 · 已连接信息：左边正文吃满，右列贴右，按钮 2×2 压在列底 ----
        $colW = 222
        $colX = $W - 14 - $colW
        $txtConn.Location = [Drawing.Point]::new(14, 14)
        $txtConn.Size = [Drawing.Size]::new([Math]::Max(200, $colX - 32 - 14), [Math]::Max(120, $contentBottom - 14))
        $gridBottom = $contentBottom
        $gridTop = $gridBottom - 76            # 两行按钮：34 + 8 + 34
        $listsBottom = $gridTop - 10
        $listH = [int](($listsBottom - 68) / 2)
        if ($listH -lt 80) { $listH = 80 }
        $lblConnTitle.Location = [Drawing.Point]::new($colX, 14)
        $lstConn.Location = [Drawing.Point]::new($colX, 34)
        $lstConn.Size = [Drawing.Size]::new($colW, $listH)
        $lblBlockTitle.Location = [Drawing.Point]::new($colX, 34 + $listH + 12)
        $lstBlock.Location = [Drawing.Point]::new($colX, 34 + $listH + 12 + 20)
        $lstBlock.Size = [Drawing.Size]::new($colW, $listH)
        $bw = [int](($colW - 8) / 2)
        $btnConnRefresh.Location = [Drawing.Point]::new($colX, $gridTop)
        $btnConnBlock.Location = [Drawing.Point]::new($colX + $bw + 8, $gridTop)
        $btnConnUnblock.Location = [Drawing.Point]::new($colX, $gridTop + 42)
        $btnConnKick.Location = [Drawing.Point]::new($colX + $bw + 8, $gridTop + 42)
        foreach ($b in @($btnConnRefresh, $btnConnBlock, $btnConnUnblock, $btnConnKick)) { $b.Size = [Drawing.Size]::new($bw, 34) }

# ---- 视图 3 · 远程互联：v2 版式（20261227 用户确认）——
        # 全页统一 Microsoft YaHei UI 10pt；行高 32、控件高 28；每行只认「行中线 = 行顶 + 16」一个基准：
        #   标签/提示（高 32、顶 = 行顶）按自身中线居中；输入框外框/下拉/按钮（高 28、顶 = 行顶 + 2）中线 = 行顶 + 16；
        #   不再逐控件补偏移量，DPI 或字体变化时中线规则不变。
        $panelW = $W - 28
        $panelH = [Math]::Max(300, $contentBottom - 14)
        $pnlRemote.Location = [Drawing.Point]::new(14, 14)
        $pnlRemote.Size = [Drawing.Size]::new($panelW, $panelH)
        $rm = 16                                     # 面板内左右白边（对称）
        $rLabW = 80                                  # 标签列宽（右对齐，x=16..96）
        $rFieldX = $rm + $rLabW + 8                  # 字段列 x=104
        $rFieldW = 320                               # 四个输入/下拉等宽等高
        $rHintX = $rFieldX + $rFieldW + 16           # 提示列 x=440
        $rRight = $panelW - $rm                      # 右内边界
        $rHintW = [Math]::Max(80, $rRight - $rHintX)
        $rPeerW = [Math]::Max(120, $rRight - $rFieldX)
        $rCtlH = 28                                  # 输入框/下拉/按钮统一高度
        # 纵向节奏：行高 32，组内行距 6，分组标题高 20（上留 12~14、下留 6），状态子行高 20
        $yCapA = 8
        $yR1 = 34                                    # 我的名字
        $yR2 = 72                                    # 房间号 + 三个按钮
        $yState = 104                                # 连接状态（房间号行下方子行）
        $yR3 = 130                                   # 房间 Key
        $yCapB = 174
        $yR4 = 200                                   # 信令线路
        $yR5 = 238                                   # 已连接对端（框高 60）
        $yCapC = 310
        $yR6 = 336                                   # 离线库站点
        $capRemoteA.Location = [Drawing.Point]::new($rm, $yCapA); $capRemoteA.Size = [Drawing.Size]::new(200, 20)
        $capRemoteB.Location = [Drawing.Point]::new($rm, $yCapB); $capRemoteB.Size = [Drawing.Size]::new(200, 20)
        $capRemoteC.Location = [Drawing.Point]::new($rm, $yCapC); $capRemoteC.Size = [Drawing.Size]::new(200, 20)
        # 第 1 行：我的名字
        $capName.Location = [Drawing.Point]::new($rm, $yR1); $capName.Size = [Drawing.Size]::new($rLabW, 32)
        $boxName.Location = [Drawing.Point]::new($rFieldX, $yR1 + 2); $boxName.Size = [Drawing.Size]::new($rFieldW, $rCtlH)
        $lblNameHint.Location = [Drawing.Point]::new($rHintX, $yR1); $lblNameHint.Size = [Drawing.Size]::new($rHintW, 32)
        # 第 2 行：房间号 + 创建/加入/断开（按钮与输入框同高、同中线，从提示列起排）
        $lblRoomCap.Location = [Drawing.Point]::new($rm, $yR2); $lblRoomCap.Size = [Drawing.Size]::new($rLabW, 32)
        $boxRoom.Location = [Drawing.Point]::new($rFieldX, $yR2 + 2); $boxRoom.Size = [Drawing.Size]::new($rFieldW, $rCtlH)
        $rBtnX = $rHintX
        $btnRoomNew.Location = [Drawing.Point]::new($rBtnX, $yR2 + 2); $btnRoomNew.Size = [Drawing.Size]::new(88, $rCtlH)
        $btnRemoteConn.Location = [Drawing.Point]::new($rBtnX + 96, $yR2 + 2); $btnRemoteConn.Size = [Drawing.Size]::new(88, $rCtlH)
        $btnRemoteOff.Location = [Drawing.Point]::new($rBtnX + 192, $yR2 + 2); $btnRemoteOff.Size = [Drawing.Size]::new(64, $rCtlH)
        $lblRemoteState.Location = [Drawing.Point]::new($rFieldX, $yState)
        $lblRemoteState.Size = [Drawing.Size]::new([Math]::Max(120, $rRight - $rFieldX), 20)
        # 第 3 行：房间 Key（20261227 22:52 C1 口径更正：撤回界面打码，恢复原输入框 + 提示布局）
        $capWl.Location = [Drawing.Point]::new($rm, $yR3); $capWl.Size = [Drawing.Size]::new($rLabW, 32)
        $boxKey.Location = [Drawing.Point]::new($rFieldX, $yR3 + 2); $boxKey.Size = [Drawing.Size]::new($rFieldW, $rCtlH)
        $lblRemoteKeyHint.Location = [Drawing.Point]::new($rHintX, $yR3); $lblRemoteKeyHint.Size = [Drawing.Size]::new($rHintW, 32)
        # 第 4 行：信令线路（下拉高 28，与输入框同中线）
        $lblSrvCap.Location = [Drawing.Point]::new($rm, $yR4); $lblSrvCap.Size = [Drawing.Size]::new($rLabW, 32)
        $cmbRemoteLine.Location = [Drawing.Point]::new($rFieldX, $yR4 + 2); $cmbRemoteLine.Size = [Drawing.Size]::new($rFieldW, $rCtlH)
        $lblSrvHint.Location = [Drawing.Point]::new($rHintX, $yR4); $lblSrvHint.Size = [Drawing.Size]::new($rHintW, 32)
        # 第 5 行：已连接对端（通栏框高 60；标签高 32 顶 = 框顶，与框内首行文字同一中线）
        $capPeer.Location = [Drawing.Point]::new($rm, $yR5); $capPeer.Size = [Drawing.Size]::new($rLabW, 32)
        $pnlPeers.Location = [Drawing.Point]::new($rFieldX, $yR5)
        $pnlPeers.Size = [Drawing.Size]::new($rPeerW, 60)
        # 第 6 行：离线库站点（两行：站点/入口/预览 + 目录路径；「更改」贴右内边距）
        $lblLibSite.Location = [Drawing.Point]::new($rFieldX, $yR6)
        $lblLibSite.Size = [Drawing.Size]::new([Math]::Max(120, $rRight - $rFieldX - 88), 20)
        $lblLibDir.Location = [Drawing.Point]::new($rFieldX, $yR6 + 21)
        $lblLibDir.Size = [Drawing.Size]::new([Math]::Max(120, $rRight - $rFieldX - 88), 18)
        $btnLibSite.Location = [Drawing.Point]::new($rRight - 76, $yR6 + 2); $btnLibSite.Size = [Drawing.Size]::new(76, $rCtlH)
        # 正文（内嵌 WebView）吃满剩余高度
        $bodyY = $yR6 + 48
        $pnlRemoteBody.Location = [Drawing.Point]::new($rm, $bodyY)
        $pnlRemoteBody.Size = [Drawing.Size]::new([Math]::Max(200, $panelW - 2 * $rm), [Math]::Max(120, $panelH - $bodyY - $rm))

        # ---- 视图 4 · 本地书库：整块吃满，状态条 / 日志随宽度拉伸 ----
        $pnlLib.Location = [Drawing.Point]::new(14, 14)
        $pnlLib.Size = [Drawing.Size]::new($panelW, $panelH)
        $libInnerW = $panelW - 48
        $pnlLibStatus.Size = [Drawing.Size]::new($libInnerW, 116)
        $lblLibUrl.Size = [Drawing.Size]::new($libInnerW - 30, 20)
        $txtLibLog.Size = [Drawing.Size]::new($libInnerW, [Math]::Max(120, $panelH - 292))

        # ---- 右侧槽位栏：跟着新宽度重排（卡片下界取「界面」页签上方）----
        Layout-SlotSidebar
    } catch {
        try { Write-StartLog ('界面重排失败：' + $_.Exception.Message) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    } finally { $script:LayBusy = $false }
}

$btnAllStart.add_Click({
    $n = 0; $fail = 0
    foreach ($sl in @($script:Slots)) {
        try {
            if ((Get-SlotPhase $sl) -eq 'stop') {
                $n++
                $er = Start-SlotQuick $sl
                if ($er) { $fail++; try { Write-StartLog ('批量启动失败：' + $sl.Name + ' → ' + $er) } catch {} }
            }
        } catch { $fail++ }
    }
    if ($n -eq 0) { Set-Status '所有槽位都已经在运行或正在加载。' $C_TEXT }
    elseif ($fail) { Set-Status ('已发起 ' + $n + ' 个启动，其中 ' + $fail + ' 个失败，详见启动日志。') $C_WARN }
    else { Set-Status ('已依次启动 ' + $n + ' 个槽位；全部就绪前别重复点（会抢端口）。') $C_TEXT }
    Update-SlotUI
})
$btnAllStop.add_Click({
    $r = [Windows.Forms.MessageBox]::Show((DlgOwner), '停止全部槽位？正在生成的请求会一起断开。', 'DIY-AI模型装载', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    $n = 0
    foreach ($sl in @($script:Slots)) {
        try { if ((Get-SlotPhase $sl) -ne 'stop') { [void](Stop-SlotEngine $sl); $n++ } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    Set-Status ('已停止 ' + $n + ' 个槽位。') $C_TEXT
    Update-SlotUI
})

# 本模型部署方式：模型1 的部署方式是基准，模型2–4 默认跟随它，也可以各自单独选
# 「跟随模型1」就是服务地址栏里那一项，不再另设下拉框

function Set-Status([string]$text,[Drawing.Color]$color) {
    $lblStatus.ForeColor = $color
    $lblStatus.Text = $text
    $lblStatus.Refresh()          # 只重绘状态那一行，别整窗 Refresh（整窗重绘是卡顿来源）
    [Windows.Forms.Application]::DoEvents()
}
function Set-Busy([bool]$busy) {
    foreach ($c in @($btnLoad,$btnStop,$cmbModel,$txtCtx,$txtAddr,$txtPct,$txtMoe,$txtLimit,$txtKey)) { $c.Enabled = -not $busy }
    $cmbAlloc.Enabled = -not $busy
    # 右半「其它槽位」的启动/停止也能在装载过程中被点到：以前只锁左半，会并发起两个引擎抢端口
    foreach ($c in @($cmbGpu,$cmbCodec,$cmbDevice,$txtSteps,$rdoLocal,$rdoLan,$rdoWan,$rdoV6,$rdoRemote,$chkFollow)) {
        if ($c) { $c.Enabled = -not $busy }
    }
    if ($script:SlotUI) {
        foreach ($ui in $script:SlotUI) {
            foreach ($b in @($ui.BtnSel,$ui.BtnStart,$ui.BtnStop)) {
                if ($b) { $b.Enabled = -not $busy }
            }
        }
    }
    if (-not $busy -and $script:AllocMode -ne 1) { $txtPct.Enabled = $false; $txtMoe.Enabled = $false }
    $script:IsBusy = $busy
    Update-ModeEnable
    if (-not $busy) { Update-SlotUI }   # 解锁后按真实状态重算「正在使用/启动/停止」按钮
    [Windows.Forms.Application]::DoEvents()
}

