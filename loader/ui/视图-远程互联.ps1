# ---------- 远程互联页：我的名字 + 房间号 + 连接按钮 + WebView2 容器 ----------
# WebView2 只在第一次切到这页时才创建（约 60 MB 工作集，没必要开机就背着）
$pnlRemote = [Windows.Forms.Panel]::new()
$pnlRemote.Location = [Drawing.Point]::new(14,14)
$pnlRemote.Size = [Drawing.Size]::new(828,616)
$pnlRemote.BackColor = [Drawing.Color]::White
$pnlRemote.Visible = $false

# 分组小标题（仅排版用，不挂事件）：房间与身份 / 线路与对端 / 离线库站点
# 20261227 重排 v2（用户确认版式）：全页统一 Microsoft YaHei UI 10pt；行高 32、控件高 28；
#   每行只认一个基准「行中线 = 行顶 + 16」——标签/提示用 32 高按中线居中，输入框/下拉/按钮用 28 高、顶 = 行顶 + 2；
#   输入框 = 自绘圆角外框（320×28）+ 内嵌无边框 TextBox（按外框中线居中），不再让系统 TextBox 自己决定高度与文字落点。
function New-RemoteInputBox($txt,[int]$w,[int]$h) {
    $txt.Font = Get-UiFontRole 'Body'
    $txt.BorderStyle = 'None'
    $txt.BackColor = $C_INPUT
    $txt.ForeColor = $C_TEXT
    $tbH = [int]$txt.Height
    if ($tbH -lt 10 -or $tbH -gt ($h - 2)) { $tbH = [Math]::Max(12, $h - 10) }
    $box = [Windows.Forms.Panel]::new()
    $box.Location = [Drawing.Point]::new(0,0)
    $box.Size = [Drawing.Size]::new($w,$h)
    $box.BackColor = [Drawing.Color]::White
    $box.Tag = @{ RemoteField = $true; Focus = $false; Radius = 6; Fill = $C_INPUT; Border = $C_BTN_BORDER; FocusBorder = $C_ACCENT }
    Set-RoundedWithResize $box 6
    $box.add_Paint({
        param($s,$e)
        try {
            $st = $s.Tag
            if (-not ($st -is [hashtable]) -or -not $st.RemoteField) { return }
            $g = $e.Graphics
            $wd = [int]$s.Width; $ht = [int]$s.Height
            if ($wd -lt 4 -or $ht -lt 4) { return }
            $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $path = New-RoundedPath $wd $ht ([int]$st.Radius)
            $fill = [Drawing.SolidBrush]::new([Drawing.Color]$st.Fill)
            $g.FillPath($fill, $path); $fill.Dispose()
            if ($st.Focus) { $pen = [Drawing.Pen]::new([Drawing.Color]$st.FocusBorder, 1) } else { $pen = [Drawing.Pen]::new([Drawing.Color]$st.Border, 1) }
            $g.DrawPath($pen, $path); $pen.Dispose(); $path.Dispose()
        } catch { }
    }.GetNewClosure())
    $txt.Location = [Drawing.Point]::new(10, [int][Math]::Round(($h - $tbH) / 2.0))
    $txt.Size = [Drawing.Size]::new([Math]::Max(20, $w - 20), $tbH)
    $txt.Tag = @{ NoLoaderTheme = $true }
    $txt.add_Enter({ param($s,$e) try { $bx = $s.Parent; if ($bx -and ($bx.Tag -is [hashtable]) -and $bx.Tag.RemoteField) { $bx.Tag.Focus = $true; $bx.Invalidate() } } catch { } })
    $txt.add_Leave({ param($s,$e) try { $bx = $s.Parent; if ($bx -and ($bx.Tag -is [hashtable]) -and $bx.Tag.RemoteField) { $bx.Tag.Focus = $false; $bx.Invalidate() } } catch { } })
    $box.Controls.Add($txt)
    return $box
}

$capRemoteA = New-Label '房间与身份' 16 8 200 20 $script:UiTokens.FontSizes.Section $true $C_CAP
$capRemoteB = New-Label '线路与对端' 16 174 200 20 $script:UiTokens.FontSizes.Section $true $C_CAP
$capRemoteC = New-Label '离线库站点' 16 310 200 20 $script:UiTokens.FontSizes.Section $true $C_CAP
$capRemoteA.TextAlign = [Drawing.ContentAlignment]::MiddleLeft
$capRemoteB.TextAlign = [Drawing.ContentAlignment]::MiddleLeft
$capRemoteC.TextAlign = [Drawing.ContentAlignment]::MiddleLeft

# 第一组 · 房间与身份：我的名字 / 房间号（+ 三个按钮，状态单独一行） / 房间 Key
# 名字只在端点之间互传（P2P 数据通道），信令服务器不认名字，所以中文、空格都能用
$capName = New-Label '我的名字' 16 34 80 32 $script:UiTokens.FontSizes.Body $false $C_TEXT
$capName.TextAlign = [Drawing.ContentAlignment]::MiddleRight
$txtName = [Windows.Forms.TextBox]::new()
$txtName.MaxLength = 20
$boxName = New-RemoteInputBox $txtName 320 28
$lblNameHint = New-Label '别人在房间里看到的名字；留空就用设备 ID' 440 34 372 32 $script:UiTokens.FontSizes.Hint $false $C_CAP
$lblNameHint.AutoSize = $false
$lblNameHint.AutoEllipsis = $true
$lblNameHint.TextAlign = [Drawing.ContentAlignment]::MiddleLeft

$lblRoomCap = New-Label '房间号' 16 72 80 32 $script:UiTokens.FontSizes.Body $false $C_TEXT
$lblRoomCap.TextAlign = [Drawing.ContentAlignment]::MiddleRight
$txtRoom = [Windows.Forms.TextBox]::new()
# 5.0 房间号：由服务器分配 8 位字母+数字（A-Z0-9）；输入框也卡 8 位
$txtRoom.MaxLength = 8
$txtRoom.CharacterCasing = 'Upper'
$boxRoom = New-RemoteInputBox $txtRoom 320 28
$btnRoomNew = New-SmallButton '创建房间' 440 74 88 $false
$btnRemoteConn = New-SmallButton '加入房间' 536 74 88 $true
$btnRemoteOff  = New-SmallButton '断开' 632 74 64 $false
foreach ($rb in @($btnRoomNew,$btnRemoteConn,$btnRemoteOff)) { $rb.Font = Get-UiFontRole 'Button'; $rb.Size = [Drawing.Size]::new($rb.Width, 28) }
# 状态文字独占房间号行下方一子行（与字段列左对齐、通到右内边距），不再挤在按钮右侧被截断
$lblRemoteState = New-Label '未连接' 104 104 692 20 $script:UiTokens.FontSizes.Hint $false $C_CAP
$lblRemoteState.AutoSize = $false
$lblRemoteState.TextAlign = [Drawing.ContentAlignment]::MiddleLeft

# 第二组 · 线路与对端：信令线路只给代号，不给地址。切换即重连，主/副都由线上清单决定
$lblSrvCap = New-Label '信令线路' 16 200 80 32 $script:UiTokens.FontSizes.Body $false $C_TEXT
$lblSrvCap.TextAlign = [Drawing.ContentAlignment]::MiddleRight
$cmbRemoteLine = [TechCombo]::new()
$cmbRemoteLine.DropDownStyle = 'DropDownList'
$cmbRemoteLine.Font = Get-UiFontRole 'Body'
$cmbRemoteLine.Location = [Drawing.Point]::new(104,202)
$cmbRemoteLine.Size = [Drawing.Size]::new(320,28)
$cmbRemoteLine.ItemHeight = 22
[void]$cmbRemoteLine.Items.Add('自动（线上清单）')
foreach ($ln in $script:RemoteLines) { [void]$cmbRemoteLine.Items.Add([string]$ln.Label) }
$cmbRemoteLine.SelectedIndex = 0
$lblSrvHint = New-Label '只切换，不显示地址，也不支持手填' 440 200 372 32 $script:UiTokens.FontSizes.Hint $false $C_CAP
$lblSrvHint.AutoSize = $false
$lblSrvHint.AutoEllipsis = $true
$lblSrvHint.TextAlign = [Drawing.ContentAlignment]::MiddleLeft

# 房间 Key（沿用旧变量名 $capWl）：归在「房间与身份」组，排在房间号（含状态行）下方
$capWl = New-Label '房间 Key' 16 130 80 32 $script:UiTokens.FontSizes.Body $false $C_TEXT
$capWl.TextAlign = [Drawing.ContentAlignment]::MiddleRight
# 设备白名单（v5 起同房间自动互通，名单已不参与准入；旧的白名单输入/列表控件已删除，界面不再提供白名单管理）

# 对端区 · 已连接对端：单独一行，标签右对齐与其它行一致，框从字段列通到右内边距（高 60，首行文字中线与标签同一中线）
$capPeer = New-Label '已连接对端' 16 238 80 32 $script:UiTokens.FontSizes.Body $false $C_TEXT
$capPeer.TextAlign = [Drawing.ContentAlignment]::MiddleRight
$pnlPeers = [Windows.Forms.Panel]::new()
$pnlPeers.Location = [Drawing.Point]::new(104,238)
$pnlPeers.Size = [Drawing.Size]::new(692,60)
$pnlPeers.BackColor = [Drawing.Color]::White
$pnlPeers.BorderStyle = 'FixedSingle'
$pnlPeers.AutoScroll = $true
$script:pnlPeers = $pnlPeers

# v5：房间 Key 输入框（创建可留空，加入必填）——20261227 v2：与其它输入框同为 320×28 自绘圆角框
$txtRemoteKey = [Windows.Forms.TextBox]::new()
$txtRemoteKey.MaxLength = 32
$txtRemoteKey.CharacterCasing = 'Upper'
# 20261227 22:52 C1 口径更正：房间 Key 界面恢复明文可见、可复制，不做密码框打码
$boxKey = New-RemoteInputBox $txtRemoteKey 320 28
$lblRemoteKeyHint = New-Label 'Key 4–32 位字母/数字；创建可留空，加入必填' 440 130 372 32 $script:UiTokens.FontSizes.Hint $false $C_CAP
$lblRemoteKeyHint.AutoSize = $false
$lblRemoteKeyHint.AutoEllipsis = $true
$lblRemoteKeyHint.TextAlign = [Drawing.ContentAlignment]::MiddleLeft

# 第三组 · 离线库附带站点目录：第一行站点/入口/预览，第二行目录路径（避免长路径把「本地预览」挤成省略号）
$lblLibSite = New-Label '' 104 336 620 20 $script:UiTokens.FontSizes.Body $false $C_CAP
$lblLibSite.AutoSize = $false
$lblLibSite.AutoEllipsis = $true
$lblLibSite.TextAlign = [Drawing.ContentAlignment]::MiddleLeft
$script:lblLibSite = $lblLibSite
$lblLibDir = New-Label '' 104 357 620 18 $script:UiTokens.FontSizes.Hint $false $C_HINT
$lblLibDir.AutoSize = $false
$lblLibDir.AutoEllipsis = $true
$lblLibDir.TextAlign = [Drawing.ContentAlignment]::MiddleLeft
$script:lblLibDir = $lblLibDir
$btnLibSite = New-SmallButton '更改' 736 338 76 $false
$btnLibSite.Font = Get-UiFontRole 'Button'
$btnLibSite.Size = [Drawing.Size]::new(76, 28)
$btnLibSite.add_Click({ Change-LibSiteFolder })
$script:btnLibSite = $btnLibSite

$pnlRemoteBody = [Windows.Forms.Panel]::new()
$pnlRemoteBody.Location = [Drawing.Point]::new(16,378)
$pnlRemoteBody.Size = [Drawing.Size]::new(796,200)
$pnlRemoteBody.Anchor = 'Top, Bottom, Left, Right'
$pnlRemoteBody.BackColor = [Drawing.Color]::White

$pnlRemote.Controls.AddRange(@($capRemoteA,$capRemoteB,$capRemoteC,$capName,$boxName,$lblNameHint,$lblRoomCap,$boxRoom,$btnRoomNew,$btnRemoteConn,$btnRemoteOff,$lblRemoteState,$lblSrvCap,$cmbRemoteLine,$lblSrvHint,$capWl,$boxKey,$lblRemoteKeyHint,$capPeer,$pnlPeers,$lblLibSite,$lblLibDir,$btnLibSite,$pnlRemoteBody))

