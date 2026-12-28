# ---------- 软件自身更新检查（仅提示：不自动下载 / 安装 / 强制更新） ----------
# 边界：启动后静默 GET 官网配置比对 PC 版本；发现新版只弹非阻断提示，用户主动点击才打开官网下载页；
# 不下载安装包、不替换模型/引擎/Python/运行时、不退出程序、不强制更新。
$script:UpdateConfigUrl      = 'https://jiemoai.work/api/config'
$script:OfficialDownloadPage  = 'https://jiemoai.work/download'
$script:UpdateCheckTimer      = $null
$script:UpdateCheckDone       = $false
$script:UpdatePrompted        = $false
$script:UpdateDialog          = $null

# 判定配置条目是否为 PC/Windows 桌面端；显式排除 Android/手机/APK/iOS 移动端条目。
function Test-PcReleaseEntry([object]$e) {
    if (-not $e) { return $false }
    $name = [string]$e.name
    $status = [string]$e.status
    $id = ''
    try { $id = [string]$e.id } catch { }
    # 更新检查只认模型装载器本身：站点上还有麦克风美声、录屏工作台等 Windows 产品。
    # 旧实现用 pc/windows 关键词和一串排除词初筛，既会把别的产品当更新，也会因为
    # 装载器说明里出现「手机/APK」等词而把真正的装载器更新排除掉。
    $isLoader = ($id -eq 'dl-diyai-loader') -or ($name -match '装载器') -or ($name -match '(?i)DIY-AI[- ]?Loader')
    if (-not $isLoader) { return $false }
    $off = @('off','disabled','hidden','expired','retired','0','false','关闭','下架','停用')
    if ($off -contains $status.Trim().ToLowerInvariant()) { return $false }
    return $true
}

# 版本字符串 → 数字段数组：兼容 1.00 / 1.0.1 / v1.2.3；非数字段按 0 处理。
function ConvertTo-VersionSegments([string]$ver) {
    if ([string]::IsNullOrWhiteSpace($ver)) { return $null }
    $v = $ver.Trim()
    if ($v.StartsWith('v', [StringComparison]::OrdinalIgnoreCase)) { $v = $v.Substring(1) }
    $parts = $v -split '[\.\-_/ ]+'
    $segs = @()
    $hasDigit = $false
    foreach ($p in $parts) {
        $digits = ($p -replace '[^0-9]', '')
        $n = 0
        if ([int]::TryParse($digits, [ref]$n)) { $segs += $n; $hasDigit = $true }
    }
    if (-not $hasDigit) { return $null }
    return ,$segs
}

# 从合并文本中提取 yyyyMMdd 构建日期（20xx 年，月日合法）；取不到返回 0。
function Get-ReleaseBuildDate([string]$text) {
    if ([string]::IsNullOrWhiteSpace($text)) { return 0 }
    $m = [regex]::Match($text, '\b(20\d{2})(0[1-9]|1[0-2])(0[1-9]|[12]\d|3[01])\b')
    if (-not $m.Success) { return 0 }
    $y = [int]$m.Groups[1].Value; $mo = [int]$m.Groups[2].Value; $d = [int]$m.Groups[3].Value
    try { return [int]($m.Groups[1].Value + $m.Groups[2].Value + $m.Groups[3].Value) } catch { return 0 }
}

# 可选 versionCode/buildCode；未显式标注返回 0。
function Get-ReleaseCode([string]$text) {
    if ([string]::IsNullOrWhiteSpace($text)) { return 0 }
    $m = [regex]::Match($text, '(?i)(?:versionCode|buildCode|version-code|build-code)\s*[:=#]\s*(\d+)')
    if (-not $m.Success) { return 0 }
    $n = 0
    if ([int]::TryParse($m.Groups[1].Value, [ref]$n)) { return $n }
    return 0
}

# 解析一条发布条目：语义版本段 + 构建日期 + 可选 code。
function Parse-ReleaseVersion([string]$version, [string]$name, [string]$hint, [string]$url) {
    $combined = ($version + ' ' + $name + ' ' + $hint + ' ' + $url)
    $date = Get-ReleaseBuildDate $combined
    $code = Get-ReleaseCode $combined
    $work = [string]$version
    if ($date -gt 0) { $work = $work -replace [regex]::Escape(($date.ToString())), '' }
    $semver = ConvertTo-VersionSegments $work
    return [pscustomobject]@{ Semver = $semver; Date = $date; Code = $code }
}

# 比较两条解析结果：语义版本 → 双方都有的构建日期 → 双方都有的 code；无法可靠判断视为相等（fail closed）。
function Compare-Release([object]$rel, [object]$base) {
    if ($null -eq $rel -or $null -eq $base) { return 0 }
    if ($null -eq $rel.Semver -or $null -eq $base.Semver) { return 0 }
    $len = [Math]::Max($rel.Semver.Count, $base.Semver.Count)
    for ($i = 0; $i -lt $len; $i++) {
        $x = if ($i -lt $rel.Semver.Count) { [int]$rel.Semver[$i] } else { 0 }
        $y = if ($i -lt $base.Semver.Count) { [int]$base.Semver[$i] } else { 0 }
        if ($x -gt $y) { return 1 }
        if ($x -lt $y) { return -1 }
    }
    if ($rel.Date -gt 0 -and $base.Date -gt 0) {
        if ($rel.Date -gt $base.Date) { return 1 }
        if ($rel.Date -lt $base.Date) { return -1 }
    }
    if ($rel.Code -gt 0 -and $base.Code -gt 0) {
        if ($rel.Code -gt $base.Code) { return 1 }
        if ($rel.Code -lt $base.Code) { return -1 }
    }
    return 0
}

# 拉取官网配置并挑出高于当前版本的最新 PC 条目；任何异常/缺条目/版本不更高均静默返回 $null。
function Get-LatestPcRelease([string]$currentVersion) {
    try {
        $cfg = Get-ApiJson $script:UpdateConfigUrl $null 6
        if (-not $cfg) { return $null }
        $list = $null
        if ($cfg.PSObject.Properties['downloads']) { $list = $cfg.downloads }
        if ($null -eq $list) { return $null }
        $base = Parse-ReleaseVersion $currentVersion '' '' ([string]$script:AppBuild)
        $latest = $null; $latestRel = $null
        foreach ($e in @($list)) {
            if (-not (Test-PcReleaseEntry $e)) { continue }
            $rel = Parse-ReleaseVersion ([string]$e.version) ([string]$e.name) ([string]$e.hint) ([string]$e.url)
            if ($null -eq $rel.Semver) { continue }
            if ((Compare-Release $rel $base) -le 0) { continue }
            if ($null -eq $latestRel -or (Compare-Release $rel $latestRel) -gt 0) {
                $latest = $e; $latestRel = $rel
            }
        }
        if ($null -eq $latest) { return $null }
        return [pscustomobject]@{
            Version = [string]$latest.version
            Name    = [string]$latest.name
            Note    = [string]$latest.note
            Hint    = [string]$latest.hint
            Url     = [string]$latest.url
        }
    } catch {
        try { Write-StartLog ('更新检查静默跳过：' + $_.Exception.Message) } catch { }
        return $null
    }
}

# 仅允许打开官方下载页：校验 https 与 jiemoai.work 主机；其它地址一律不打开。
function Test-OfficialDownloadHost([string]$url) {
    if ([string]::IsNullOrWhiteSpace($url)) { return $false }
    try {
        $u = [Uri]$url
        if ($u.Scheme -ne 'https') { return $false }
        $h = $u.Host.ToLowerInvariant()
        return ($h -eq 'jiemoai.work' -or $h -eq 'www.jiemoai.work')
    } catch { return $false }
}

# 本轮统一打开固定官方下载页；不下载、不解析配置里的相对路径为本地文件。
function Open-OfficialDownloadPage {
    try {
        if (Test-OfficialDownloadHost $script:OfficialDownloadPage) {
            Start-Process $script:OfficialDownloadPage
        }
    } catch { }
}

# 非阻断更新提示：展示最新版本与 note；按钮只负责打开下载页 / 复制网址 / 稍后再说。
function Show-LoaderUpdateDialog([object]$release) {
    if (-not $release) { return }
    try {
        $dlg = [Windows.Forms.Form]::new()
        $dlg.Text = '发现新版本'
        $dlg.ClientSize = [Drawing.Size]::new(480, 264)
        $dlg.FormBorderStyle = 'FixedSingle'
        $dlg.MaximizeBox = $false
        $dlg.MinimizeBox = $false
        $dlg.StartPosition = 'CenterParent'
        $dlg.BackColor = $C_BG
        $dlg.Font = Get-UiFontRole 'DialogBody'
        Ensure-LoaderNative
        $dlg.add_HandleCreated({ param($s,$e) try { [LoaderUiNative]::EnableDarkTitle($s.Handle) } catch { } })

        $lblTitle = [Windows.Forms.Label]::new()
        $lblTitle.Text = ('当前 ' + $script:AppVersion + '　·　最新 ' + $release.Version)
        $lblTitle.Location = [Drawing.Point]::new(16, 16)
        $lblTitle.Size = [Drawing.Size]::new(448, 26)
        $lblTitle.ForeColor = $C_TITLE
        $lblTitle.Font = Get-UiFontRole 'DialogTitle'

        $txt = [Windows.Forms.TextBox]::new()
        $txt.Location = [Drawing.Point]::new(16, 52)
        $txt.Size = [Drawing.Size]::new(448, 120)
        $txt.Multiline = $true
        $txt.ReadOnly = $true
        $txt.WordWrap = $true
        $txt.ScrollBars = 'Vertical'
        $txt.BackColor = $C_INPUT
        $txt.ForeColor = $C_TEXT
        $txt.BorderStyle = 'None'
        $txt.Font = Get-UiFontRole 'DialogBody'
        $body = [string]$release.Note
        if ([string]::IsNullOrWhiteSpace($body)) { $body = [string]$release.Hint }
        if ([string]::IsNullOrWhiteSpace($body)) { $body = '官网下载页提供最新版本，是否前往查看？' }
        $txt.Text = $body
        Set-TextInputTheme $txt -UseInputSurface

        $btnGo = [Windows.Forms.Button]::new()
        $btnGo.Text = '打开官网下载页'
        $btnGo.Location = [Drawing.Point]::new(16, 192)
        $btnGo.Size = [Drawing.Size]::new(150, 34)
        $btnGo.FlatStyle = 'Flat'
        $btnGo.FlatAppearance.BorderSize = 1
        $btnGo.FlatAppearance.BorderColor = $C_BTN_BORDER
        $btnGo.FlatAppearance.MouseOverBackColor = $C_BTN_HOVER
        $btnGo.BackColor = $C_BTN
        $btnGo.ForeColor = $C_TEXT
        $btnGo.UseVisualStyleBackColor = $false
        $btnGo.Cursor = 'Hand'
        $btnGo.Font = Get-UiFontRole 'Button'
        Set-RoundedWithResize $btnGo 8
        $btnGo.add_Click({ Open-OfficialDownloadPage })

        $btnCopy = [Windows.Forms.Button]::new()
        $btnCopy.Text = '复制网址'
        $btnCopy.Location = [Drawing.Point]::new(178, 192)
        $btnCopy.Size = [Drawing.Size]::new(110, 34)
        $btnCopy.FlatStyle = 'Flat'
        $btnCopy.FlatAppearance.BorderSize = 1
        $btnCopy.FlatAppearance.BorderColor = $C_BTN_BORDER
        $btnCopy.FlatAppearance.MouseOverBackColor = $C_BTN_HOVER
        $btnCopy.BackColor = $C_BTN
        $btnCopy.ForeColor = $C_TEXT
        $btnCopy.UseVisualStyleBackColor = $false
        $btnCopy.Cursor = 'Hand'
        $btnCopy.Font = Get-UiFontRole 'Button'
        Set-RoundedWithResize $btnCopy 8
        $btnCopy.add_Click({
            try { [Windows.Forms.Clipboard]::SetText($script:OfficialDownloadPage) } catch { }
        })

        $btnLater = [Windows.Forms.Button]::new()
        $btnLater.Text = '以后再说'
        $btnLater.Location = [Drawing.Point]::new(300, 192)
        $btnLater.Size = [Drawing.Size]::new(164, 34)
        $btnLater.FlatStyle = 'Flat'
        $btnLater.FlatAppearance.BorderSize = 1
        $btnLater.FlatAppearance.BorderColor = $C_BTN_BORDER
        $btnLater.FlatAppearance.MouseOverBackColor = $C_BTN_HOVER
        $btnLater.BackColor = $C_BTN
        $btnLater.ForeColor = $C_TEXT
        $btnLater.UseVisualStyleBackColor = $false
        $btnLater.Cursor = 'Hand'
        $btnLater.Font = Get-UiFontRole 'Button'
        Set-RoundedWithResize $btnLater 8
        $btnLater.add_Click({
            try { if ($script:UpdateDialog) { $script:UpdateDialog.Close() } } catch { }
        })

        $dlg.Controls.AddRange(@($lblTitle, $txt, $btnGo, $btnCopy, $btnLater))
        $dlg.AcceptButton = $btnLater
        $dlg.CancelButton = $btnLater
        $script:UpdatePrompted = $true
        $script:UpdateDialog = $dlg
        $dlg.add_FormClosed({ $script:UpdateDialog = $null })
        # 非模态展示：用户不处理也能继续使用主界面；“以后再说”仅关闭提示，不做强制门禁。
        [void]$dlg.Show((DlgOwner))
    } catch {
        try { Write-StartLog ('更新提示弹窗失败：' + $_.Exception.Message) } catch { }
    }
}

# 启动后一次性延迟检查；同一最新版本每次运行最多提示一次。
function Invoke-LoaderUpdateCheck {
    if ($script:UpdateCheckDone) { return }
    $script:UpdateCheckDone = $true
    $rel = Get-LatestPcRelease $script:AppVersion
    if ($rel) { Show-LoaderUpdateDialog $rel }
}

# 注册一次性定时器：只注册一次；Tick 内自停并释放，检查在 UI 线程执行。
function Register-StartupUpdateCheck {
    if ($null -ne $script:UpdateCheckTimer) { return }
    $script:UpdateCheckTimer = [Windows.Forms.Timer]::new()
    $script:UpdateCheckTimer.Interval = 8000
    $script:UpdateCheckTimer.add_Tick({
        try { $script:UpdateCheckTimer.Stop(); $script:UpdateCheckTimer.Dispose() } catch { }
        $script:UpdateCheckTimer = $null
        Invoke-LoaderUpdateCheck
    })
    $script:UpdateCheckTimer.Start()
}

