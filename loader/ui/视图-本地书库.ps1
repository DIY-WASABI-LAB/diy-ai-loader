# ---------- 视图 4 · 本地书库控制器（原独立 本地书库.exe 界面并入装载器） ----------
$pnlLib = [Windows.Forms.Panel]::new()
$pnlLib.Location = [Drawing.Point]::new(14,14)
$pnlLib.Size = [Drawing.Size]::new(800, 620)
$pnlLib.BackColor = [Drawing.Color]::FromArgb(248,249,251)
$pnlLib.Visible = $false

$lblLibTitleHead = New-Label '本地书库' 24 14 0 0 $script:UiTokens.FontSizes.PageTitle $true $C_TITLE
$lblLibSub = New-Label '本地服务控制器 · 启动 / 停止 / 打开站点，状态实时检测' 26 46 0 0 $script:UiTokens.FontSizes.Hint $false $C_HINT

$pnlLibStatus = [Windows.Forms.Panel]::new()
$pnlLibStatus.BackColor = [Drawing.Color]::White
$pnlLibStatus.BorderStyle = 'FixedSingle'
$pnlLibStatus.Location = [Drawing.Point]::new(24, 78)
$pnlLibStatus.Size = [Drawing.Size]::new(760, 116)
$pnlLibStatus.Anchor = 'Top, Left, Right'

$lblLibDot = New-Label '●' 16 12 30 42 22 $false $C_HINT
$lblLibTitle = New-Label '本地服务：正在检测…' 52 14 620 28 $script:UiTokens.FontSizes.Hero $true $C_TEXT
$lblLibUrl = New-Label '' 54 45 700 20 $script:UiTokens.FontSizes.Hint $false $C_HINT
$lblLibPid = New-Label 'PID：—' 54 73 260 20 $script:UiTokens.FontSizes.Body $false $C_TEXT
$lblLibUpdate = New-Label '每日更新：未启动' 330 73 340 20 $script:UiTokens.FontSizes.Body $false $C_TEXT
$pnlLibStatus.Controls.AddRange(@($lblLibDot,$lblLibTitle,$lblLibUrl,$lblLibPid,$lblLibUpdate))

$btnLibStart = New-Button '启动服务' 24 210 105 $true
$btnLibStop  = New-Button '停止服务' 137 210 105 $false
$btnLibHome  = New-Button '打开主页' 250 210 100 $false
$btnLibAdmin = New-Button '打开后台' 358 210 100 $false
$btnLibCheck = New-Button '检测状态' 466 210 90 $false

$lblLibLogCap = New-Label '运行记录' 24 256 120 20 $script:UiTokens.FontSizes.Section $true $C_CAP
$txtLibLog = New-UiTextBox -Multiline -ReadOnly -Mono
$txtLibLog.ScrollBars = 'Vertical'
$txtLibLog.Location = [Drawing.Point]::new(24, 278)
$txtLibLog.Size = [Drawing.Size]::new(760, 150)
$txtLibLog.Anchor = 'Top, Bottom, Left, Right'

$pnlLib.Controls.AddRange(@($lblLibTitleHead,$lblLibSub,$pnlLibStatus,$btnLibStart,$btnLibStop,$btnLibHome,$btnLibAdmin,$btnLibCheck,$lblLibLogCap,$txtLibLog))
$script:LibLogBox = $txtLibLog
$script:btnLibStart = $btnLibStart
$script:btnLibStop = $btnLibStop
$script:lblLibUpdate = $lblLibUpdate

$btnLibStart.add_Click({ Start-LibAll })
$btnLibStop.add_Click({ Stop-LibAll $true })
$btnLibHome.add_Click({ Open-LibUrl (Get-LibHomeUrl) })
$btnLibAdmin.add_Click({ Open-LibUrl (Get-LibAdminUrl) })
$btnLibCheck.add_Click({ Refresh-LibStatus $true })

# 预留广告流面板：默认隐藏；内容/开关/跳转由控制台下发，布局随 Update-ViewLayout 现算
$pnlAd = [Windows.Forms.Panel]::new()
$pnlAd.BackColor = [Drawing.Color]::FromArgb(245,247,250)
$pnlAd.BorderStyle = 'FixedSingle'
$pnlAd.Visible = $false

# 左广告框（独占或双框其一）
$pnlAdA = [Windows.Forms.Panel]::new()
$pnlAdA.BackColor = [Drawing.Color]::White
$pnlAdA.BorderStyle = 'FixedSingle'
$picAdA = [Windows.Forms.PictureBox]::new()
$picAdA.Dock = [Windows.Forms.DockStyle]::Fill
$picAdA.SizeMode = [Windows.Forms.PictureBoxSizeMode]::Zoom
$picAdA.Visible = $false
$picAdA.Cursor = [Windows.Forms.Cursors]::Hand
$picAdA.add_Click({ Start-AdTargetUrl $script:AdTargetUrlA })
$lblAdAText  = New-Label '' 0 0 100 20 $script:UiTokens.FontSizes.Hint $false $C_TEXT
$lblAdAText.TextAlign = [Drawing.ContentAlignment]::MiddleCenter
$lblAdAText.AutoEllipsis = $true  # 20261222: long text ellipsized; link label removed, text fills the band
$lblAdAText.Cursor = [Windows.Forms.Cursors]::Hand
# 20261222: whole band (picture + text + panel) clickable; the old right-side link label was removed.
$pnlAdA.add_Click({ Start-AdTargetUrl $script:AdTargetUrlA })
$lblAdAText.add_Click({ Start-AdTargetUrl $script:AdTargetUrlA })
$pnlAdA.Controls.AddRange(@($picAdA, $lblAdAText))
$picAdA.add_Paint({ param($s,$e) try { Draw-AdImageBannerDots $e.Graphics $s.Width $s.Height } catch { } })

# 统一图片广告 CTA（2026-12-25 规范）：owner-drawn 胶囊，后台 buttonText；无文案/无链接时隐藏。
Ensure-LoaderNative
$btnAdCta = [AdCtaButton]::new()
$btnAdCta.Text = ''
$btnAdCta.Size = [Drawing.Size]::new(88, 30)
try { $btnAdCta.Font = Get-UIFont ([double]$script:UiTokens.FontSizes.SmallButton) $true } catch { }
$btnAdCta.Cursor = 'Hand'
$btnAdCta.TabStop = $true
$btnAdCta.Visible = $false
$btnAdCta.add_Click({ Start-AdTargetUrl $script:AdTargetUrlA })
$pnlAdA.Controls.Add($btnAdCta)
Set-RoundedWithResize $btnAdCta 99


# 右广告框（双框模式下使用）
$pnlAdB = [Windows.Forms.Panel]::new()
$pnlAdB.BackColor = [Drawing.Color]::White
$pnlAdB.BorderStyle = 'FixedSingle'
$picAdB = [Windows.Forms.PictureBox]::new()
$picAdB.Dock = [Windows.Forms.DockStyle]::Fill
$picAdB.SizeMode = [Windows.Forms.PictureBoxSizeMode]::Zoom
$picAdB.Visible = $false
$picAdB.Cursor = [Windows.Forms.Cursors]::Hand
$picAdB.add_Click({ Start-AdTargetUrl $script:AdTargetUrlB })
$lblAdBText  = New-Label '' 0 0 100 20 $script:UiTokens.FontSizes.Hint $false $C_TEXT
$lblAdBText.TextAlign = [Drawing.ContentAlignment]::MiddleCenter
$lblAdBText.AutoEllipsis = $true  # 20261222: same as slot A
$lblAdBText.Cursor = [Windows.Forms.Cursors]::Hand
# 20261222: whole band clickable (same as slot A); link label removed.
$pnlAdB.add_Click({ Start-AdTargetUrl $script:AdTargetUrlB })
$lblAdBText.add_Click({ Start-AdTargetUrl $script:AdTargetUrlB })
$pnlAdB.Controls.AddRange(@($picAdB, $lblAdBText))

$pnlAd.Controls.AddRange(@($pnlAdA, $pnlAdB))

