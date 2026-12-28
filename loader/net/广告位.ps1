# ---------- 广告位：每槽可挂一家 H5/JS 广告位（WebView2 承载） ----------
# 原生窗只能画文案条；双槽要挂两家 SDK 时，用各家广告位的 H5/JS 版各自加载，
# 两个槽 = 两个独立 WebView2，互不影响。没填地址 / 环境不可用 / 加载失败 → 回退文案条。
$script:AdWebEnv      = $null
$script:AdWebEnvTried = $false
$script:AdWebViews    = @{}
$script:AdWebCurUrl   = @{ 1 = ''; 2 = '' }
$script:AdWebBusy     = $false
$script:AdLogState    = ''
$script:AdUnitA       = ''
$script:AdUnitB       = ''

function Initialize-AdWebEnv {
    if ($script:AdWebEnvTried) { return ($null -ne $script:AdWebEnv) }
    $script:AdWebEnvTried = $true
    if (-not (Initialize-WebView2)) { return $false }
    try {
        $udDir = Join-Path $script:RuntimeDataDir 'webview2-userdata-ads'
        New-Item -ItemType Directory -Force -Path $udDir | Out-Null
        $rtExe = Join-Path $script:AppDir 'runtime\webview2\msedgewebview2.exe'
        if (Test-Path -LiteralPath $rtExe) {
            $task = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync((Split-Path -Parent $rtExe), $udDir, $null)
        } else {
            $task = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $udDir, $null)
        }
        $deadline = (Get-Date).AddSeconds(8)
        while (-not $task.IsCompleted -and (Get-Date) -lt $deadline) {
            [Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 50
        }
        if (-not $task.IsCompleted) { throw '广告位 WebView2 环境创建超时' }
        $task.Wait()
        $script:AdWebEnv = $task.Result
        # 记一行「这次到底用的哪份运行时」：H5 广告位出问题（黑屏/白屏）先看这行，
        # 包内固定版和系统 Evergreen 的版本可能不一样，不记下来根本分不清。
        try {
            $rtTag = $(if (Test-Path -LiteralPath $rtExe) { '包内 runtime\webview2' } else { '系统 Evergreen' })
            Write-StartLog ('广告 H5 运行时：' + $rtTag + ' · ' + $script:AdWebEnv.BrowserVersionString)
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return $true
    } catch {
        try { Write-StartLog ('广告位 WebView2 不可用，回退文案条：' + $_.Exception.Message) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $script:AdWebEnv = $null
        return $false
    }
}

function Get-AdWebViewSlot([int]$i) {
    if ($script:AdWebViews.ContainsKey($i)) { return $script:AdWebViews[$i] }
    if ($null -eq $form -or -not $form.IsHandleCreated) { return $null }
    if (-not (Initialize-AdWebEnv)) { return $null }
    $slotPanel = if ($i -eq 1) { $pnlAdA } else { $pnlAdB }
    $wv = $null
    try {
        $wv = New-Object Microsoft.Web.WebView2.WinForms.WebView2
        $wv.Dock = [Windows.Forms.DockStyle]::Fill
        $wv.BackColor = $C_BG
        $wv.Visible = $false
        $slotPanel.Controls.Add($wv)
        $task = $wv.EnsureCoreWebView2Async($script:AdWebEnv)
        $deadline = (Get-Date).AddSeconds(15)
        while (-not $task.IsCompleted -and (Get-Date) -lt $deadline) {
            [Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 50
        }
        if (-not $task.IsCompleted) { throw '广告位 WebView2 初始化超时' }
        $task.Wait()
        $core = $wv.CoreWebView2
        if ($null -eq $core) { throw '广告位 WebView2 Core 为空' }
        $core.Settings.AreDefaultContextMenusEnabled = $false
        $core.Settings.IsStatusBarEnabled = $false
        $core.Settings.AreDevToolsEnabled = $false
        $core.Settings.AreDefaultScriptDialogsEnabled = $false
        try { $core.Settings.IsSwipeNavigationEnabled = $false } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        # 顶层只允许当前广告位地址；其它跳转拦下交系统浏览器，避免广告页把整个槽带走
        $core.add_NavigationStarting({
            param($sender, $e)
            $u = [string]$e.Uri
            $allow = $false
            foreach ($k in @(1, 2)) {
                $cur = [string]$script:AdWebCurUrl[$k]
                if ($cur -and $u -eq $cur) { $allow = $true; break }
            }
            if (-not $allow -and $u -match '^(about|data|blob|chrome-error)') { $allow = $true }
            if (-not $allow) {
                $e.Cancel = $true
                try { if ($u -match '^(https?)://') { [Diagnostics.Process]::Start($u) | Out-Null } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
        })
        $core.add_NewWindowRequested({
            param($sender, $e)
            $e.Handled = $true
            try { if ($e.Uri -match '^(https?)://') { [Diagnostics.Process]::Start($e.Uri) | Out-Null } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        })
        $script:AdWebViews[$i] = $wv
        return $wv
    } catch {
        try { Write-StartLog ('广告位 WebView2 创建失败：' + $_.Exception.Message) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { if ($null -ne $wv -and $null -ne $slotPanel) { $slotPanel.Controls.Remove($wv) } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return $null
    }
}

# 位 ID 占位：后台地址里写 {unit} 会换成该槽的位 ID，{slot} 换成槽位序号
function Expand-AdWebUrl([string]$u, [int]$i) {
    $unit = if ($i -eq 1) { [string]$script:AdUnitA } else { [string]$script:AdUnitB }
    $out = [string]$u
    $out = $out.Replace('{unit}', [Uri]::EscapeDataString($unit))
    $out = $out.Replace('{slot}', [string]$i)
    return $out
}

function Show-AdWebSlot([int]$i, [string]$url) {
    if ([string]::IsNullOrWhiteSpace($url)) { return $false }
    if ($script:AdWebBusy) { return $false }
    $script:AdWebBusy = $true
    try {
        $wv = Get-AdWebViewSlot $i
        if ($null -eq $wv) { return $false }
        if ([string]$script:AdWebCurUrl[$i] -ne $url) {
            $script:AdWebCurUrl[$i] = $url
            $wv.CoreWebView2.Navigate($url)
        }
        $wv.Visible = $true
        $wv.BringToFront()
        return $true
    } catch {
        try { Write-StartLog ('广告位加载失败：' + $_.Exception.Message) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return $false
    } finally {
        $script:AdWebBusy = $false
    }
}

function Hide-AdWebSlot([int]$i) {
    try {
        $script:AdWebCurUrl[$i] = ''
        if ($script:AdWebViews.ContainsKey($i)) {
            $wv = $script:AdWebViews[$i]
            try { $wv.Visible = $false } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

# 兼容读取槽位字段：image/img/imageUrl/imgUrl 任一存在即用；url/link/webUrl 同理
function Get-AdField($s, [string[]]$Names) {
    if (-not $s) { return '' }
    foreach ($n in $Names) {
        try {
            $p = $s.PSObject.Properties[$n]
            if ($p) { $v = [string]$p.Value; if (-not [string]::IsNullOrWhiteSpace($v)) { return $v } }
        } catch { }
    }
    return ''
}

# 后台给的绝对图片 URL → 图片框。失败返回 $false（调用方整条隐藏，不留破图 / 白条）
function Load-AdPicture {
    param($pic, [string]$Url)
    if (-not $pic) { return $false }
    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }
    try {
        # 20261216（第八轮）：图片请求也带 cache-buster + no-cache，避免同 URL 被缓存导致换图后画面不变
        $imgUrlNow = $Url + $(if ($Url -match '\?') { '&' } else { '?' }) + 't=' + [string][DateTime]::Now.Ticks
        $resp = Invoke-WebRequest -Uri $imgUrlNow -Method Get -TimeoutSec 6 -UseBasicParsing -ErrorAction Stop -Headers @{ 'Cache-Control' = 'no-cache'; 'Pragma' = 'no-cache' }
        $bytes = $resp.Content
        if ($bytes -is [string]) { $bytes = [Text.Encoding]::UTF8.GetBytes($bytes) }
        $ms = New-Object IO.MemoryStream(,$bytes)
        $bmp = New-Object Drawing.Bitmap($ms)
        $ms.Dispose()
        if ($pic.Image) { try { $pic.Image.Dispose() } catch { } }
        $pic.Image = $bmp
        $pic.SizeMode = [Windows.Forms.PictureBoxSizeMode]::Zoom
        return $true
    } catch {
        try { if ($pic.Image) { $pic.Image.Dispose() }; $pic.Image = $null } catch { }
        return $false
    }
}

# 广告域名白名单（安全 P2-2 / 功能 P2-3）：可选配置 ini `AdAllowedHosts` 或环境变量 `DIYAI_AD_ALLOWED_HOSTS`
# （逗号/分号/空白分隔，主机名或域名后缀）。配置存在时强制校验；未配置时保持现有 http(s) 行为，
# 只记一次性「未配置白名单」警告，不阻断当前已运行逻辑。正式域名取值属外部决策，代码不硬猜。
$script:AdWhitelistWarned = $false
function Get-AdAllowedHosts {
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($src in @((Get-IniValue 'AdAllowedHosts'), [string]$env:DIYAI_AD_ALLOWED_HOSTS)) {
        if ([string]::IsNullOrWhiteSpace($src)) { continue }
        foreach ($tok in ($src -split '[,;\s]+')) {
            $h = $tok.Trim().ToLowerInvariant()
            if ($h -and -not $list.Contains($h)) { $list.Add($h) }
        }
    }
    return $list
}
function Test-AdUrlAllowed([string]$url) {
    $hosts = Get-AdAllowedHosts
    if ($hosts.Count -eq 0) {
        if (-not $script:AdWhitelistWarned) {
            $script:AdWhitelistWarned = $true
            try { Write-StartLog '【广告安全】未配置广告域名白名单（AdAllowedHosts / DIYAI_AD_ALLOWED_HOSTS）：当前按 http(s) 协议放行，请尽快与产品确认正式域名后配置。' } catch { }
        }
        return $true
    }
    if ([string]::IsNullOrWhiteSpace($url)) { return $false }
    try { $uri = [Uri]$url } catch { return $false }
    $uh = $uri.Host.ToLowerInvariant()
    foreach ($h in $hosts) { if ($uh -eq $h -or $uh.EndsWith('.' + $h)) { return $true } }
    return $false
}
function Start-AdTargetUrl([string]$url) {
    if ([string]::IsNullOrWhiteSpace($url)) { return }
    if ($url -notmatch '^https?://') { return }
    if (-not (Test-AdUrlAllowed $url)) {
        try { Write-StartLog ('【广告安全】链接域名不在白名单，已拦截：' + $url) } catch { }
        return
    }
    try { Start-Process $url } catch { }
}

function Get-AdBitmap([string]$Url) {
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    try {
        $imgUrlNow = $Url + $(if ($Url -match '\?') { '&' } else { '?' }) + 't=' + [string][DateTime]::Now.Ticks
        $resp = Invoke-WebRequest -Uri $imgUrlNow -Method Get -TimeoutSec 6 -UseBasicParsing -ErrorAction Stop -Headers @{ 'Cache-Control' = 'no-cache'; 'Pragma' = 'no-cache' }
        $bytes = $resp.Content
        if ($bytes -is [string]) { $bytes = [Text.Encoding]::UTF8.GetBytes($bytes) }
        $ms = New-Object IO.MemoryStream(,$bytes)
        try { $bmp = New-Object Drawing.Bitmap($ms) } finally { $ms.Dispose() }
        return $bmp
    } catch {
        try { Write-StartLog ('广告图片加载失败：' + $Url + ' / ' + $_.Exception.Message) } catch { }
        return $null
    }
}

function Stop-AdImageBanner {
    $script:AdImageBannerActive = $false
    $script:AdImageBannerNext = [DateTime]::MinValue
    if ($btnAdCta) { try { $btnAdCta.Visible = $false } catch { } }
    if ($picAdA) {
        try {
            $cur = $picAdA.Image
            if ($cur) {
                $inList = $false
                foreach ($b in @($script:AdImageBannerBitmaps)) { if ([object]::ReferenceEquals($b, $cur)) { $inList = $true; break } }
                if (-not $inList) { $cur.Dispose() }
            }
            $picAdA.Image = $null
            $picAdA.Visible = $false
        } catch { }
    }
    foreach ($b in @($script:AdImageBannerBitmaps)) { try { if ($b) { $b.Dispose() } } catch { } }
    $script:AdImageBannerBitmaps = @()
    $script:AdImageBannerTargets = @()
    $script:AdImageBannerIndex = 0
    $script:AdImageBannerKey = ''
}

function Position-AdCta {
    try {
        if (-not $btnAdCta -or -not $pnlAdA) { return }
        $text = [string]$btnAdCta.Text
        if ([string]::IsNullOrWhiteSpace($text)) { return }
        $tw = 80
        try { $tw = [System.Windows.Forms.TextRenderer]::MeasureText($text, $btnAdCta.Font).Width } catch { }
        $bw = [Math]::Max(80, [Math]::Min(240, $tw + 28))
        $btnAdCta.Size = [Drawing.Size]::new([int]$bw, 30)
        $x = [Math]::Max(4, ($pnlAdA.ClientSize.Width - [int]$bw - 8))
        $y = [Math]::Max(4, ($pnlAdA.ClientSize.Height - 30 - 8))
        $btnAdCta.Location = [Drawing.Point]::new([int]$x, [int]$y)
    } catch { }
}

function Show-AdImageBannerSlide([int]$Index) {
    try {
        $count = @($script:AdImageBannerBitmaps).Count
        if ($count -le 0) { return }
        if ($Index -lt 0 -or $Index -ge $count) { $Index = 0 }
        $script:AdImageBannerIndex = $Index
        if ($picAdA) {
            $picAdA.Image = $script:AdImageBannerBitmaps[$Index]
            $picAdA.SizeMode = [Windows.Forms.PictureBoxSizeMode]::Zoom
            $picAdA.Visible = $true
        }
        $url = ''
        if (@($script:AdImageBannerTargets).Count -gt $Index) { $url = [string]$script:AdImageBannerTargets[$Index] }
        $script:AdTargetUrlA = $url
        if ($picAdA) { try { $picAdA.Cursor = $(if ($url) { [Windows.Forms.Cursors]::Hand } else { [Windows.Forms.Cursors]::Default }) } catch { } }
        if ($btnAdCta) {
            $btnAdCta.Text = [string]$script:AdImageBannerButtonText
            $btnAdCta.Visible = [bool]($script:AdImageBannerButtonText -and $url)
            if ($btnAdCta.Visible) { try { $btnAdCta.BringToFront() } catch { }; Position-AdCta }
        }
        if ($picAdA) { try { $picAdA.Invalidate() } catch { } }
    } catch { }
}

function Show-AdImageBanner($ib) {
    try {
        if (-not $ib -or -not [bool]$ib.enabled) { return $false }
        $slides = @()
        try { if ($ib.slides -is [System.Collections.IList]) { foreach ($s in $ib.slides) { $slides += ,$s } } } catch { }
        $norm = @()
        foreach ($s in $slides) {
            $img = [string](Get-AdField $s @('image','img','imageUrl','imgUrl'))
            $img = $img.Trim()
            if (-not $img) { continue }
            if ($img -match '^/') {
                # 2026-12-25: 后台新图片走公开 /files/images/ads/；不要再拼旧的受守卫 /files/images/ 直链。
                if ($img -notmatch '^/(files/images/ads|diyai-assets)/') { continue }
                $img = 'https://jiemoai.work' + $img
            }
            if ($img -notmatch '^https://') { continue }
            $url = [string](Get-AdField $s @('url','link'))
            $url = $url.Trim()
            if ($url -and $url -notmatch '^https?://') { $url = '' }
            if ($url -and -not (Test-AdUrlAllowed $url)) { $url = '' }
            $norm += [pscustomobject]@{ Image = $img; Url = $url }
            if ($norm.Count -ge 10) { break }
        }
        if ($norm.Count -eq 0) { return $false }
        $version = [string]$ib.version
        $updated = [string]$ib.updatedAt
        $key = $version + '|' + $updated + '|' + (($norm | ForEach-Object { $_.Image + '|' + $_.Url }) -join ';')
        $newIntervalMs = 8000
        $hasIntervalMs = $false
        try {
            if ($ib.PSObject.Properties['intervalMs'] -and $null -ne $ib.intervalMs -and [string]$ib.intervalMs -ne '') {
                $im = [int]$ib.intervalMs
                if ($im -ge 1000 -and $im -le 3600000) { $newIntervalMs = $im; $hasIntervalMs = $true }
            }
        } catch { }
        if (-not $hasIntervalMs) {
            try { $iv = [int]$ib.intervalSeconds; if ($iv -ge 1 -and $iv -le 3600) { $newIntervalMs = $iv * 1000 } } catch { }
        }
        $buttonText = [string]$ib.buttonText
        $buttonText = $buttonText.Trim()
        if ($buttonText.Length -gt 12) { $buttonText = $buttonText.Substring(0, 12) }
        $same = $script:AdImageBannerActive -and ($script:AdImageBannerKey -eq $key) -and (@($script:AdImageBannerBitmaps).Count -gt 0)
        if (-not $same) {
            $newBitmaps = @()
            $newTargets = @()
            foreach ($sl in $norm) {
                $bmp = Get-AdBitmap $sl.Image
                if ($bmp) { $newBitmaps += $bmp; $newTargets += [string]$sl.Url }
            }
            if (@($newBitmaps).Count -eq 0) {
                foreach ($b in @($newBitmaps)) { try { if ($b) { $b.Dispose() } } catch { } }
                return $false
            }
            $oldBitmaps = @($script:AdImageBannerBitmaps)
            $oldPic = $null
            if ($picAdA) { try { $oldPic = $picAdA.Image; $picAdA.Image = $null } catch { } }
            $script:AdImageBannerBitmaps = @($newBitmaps)
            $script:AdImageBannerTargets = @($newTargets)
            $script:AdImageBannerIndex = 0
            $script:AdImageBannerKey = $key
            $script:AdImageBannerIntervalMs = $newIntervalMs
            $script:AdImageBannerNext = (Get-Date).AddMilliseconds($newIntervalMs)
            foreach ($b in @($oldBitmaps)) { try { if ($b) { $b.Dispose() } } catch { } }
            if ($oldPic) {
                $oldPicInList = $false
                foreach ($b in @($oldBitmaps)) { if ([object]::ReferenceEquals($b, $oldPic)) { $oldPicInList = $true; break } }
                if (-not $oldPicInList) { try { $oldPic.Dispose() } catch { } }
            }
            $script:AdImageBannerButtonText = $buttonText
            try { Write-StartLog ('广告 imageBanner：启用 · 图片=' + [string]@($newBitmaps).Count + ' · 间隔=' + [string]$newIntervalMs + 'ms · 按钮=' + $buttonText) } catch { }
        } else {
            if ($script:AdImageBannerIntervalMs -ne $newIntervalMs) {
                $script:AdImageBannerIntervalMs = $newIntervalMs
                $script:AdImageBannerNext = (Get-Date).AddMilliseconds($newIntervalMs)
            }
            $script:AdImageBannerButtonText = $buttonText
        }
        $script:AdImageBannerActive = $true
        try { Hide-AdWebSlot 1; Hide-AdWebSlot 2 } catch { }
        if ($pnlAdB) { try { $pnlAdB.Visible = $false } catch { } }
        if ($pnlAdA) { try { $pnlAdA.Visible = $true } catch { } }
        if ($lblAdAText) { try { $lblAdAText.Visible = $false } catch { } }
        if ($lblAdBText) { try { $lblAdBText.Visible = $false } catch { } }
        if ($picAdB) { try { $picAdB.Visible = $false } catch { } }
        if ($pnlAd) { try { $pnlAd.Visible = $true } catch { } }
        Show-AdImageBannerSlide $script:AdImageBannerIndex
        return $true
    } catch { return $false }
}

function Draw-AdImageBannerDots([Drawing.Graphics]$Graphics, [int]$Width, [int]$Height) {
    try {
        if (-not $Graphics -or -not $script:AdImageBannerActive) { return }
        $count = @($script:AdImageBannerBitmaps).Count
        if ($count -le 1) { return }
        $dot = 6
        $gap = 4
        $total = $count * $dot + ($count - 1) * $gap
        $x0 = [int](($Width - $total) / 2)
        $y = [int]($Height - $dot - 4)
        $Graphics.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
        for ($i = 0; $i -lt $count; $i++) {
            if ($i -eq [int]$script:AdImageBannerIndex) { $col = [Drawing.Color]::FromArgb(107, 138, 26) }
            else { $col = [Drawing.Color]::FromArgb(56, 16, 26, 6) }
            $brush = New-Object Drawing.SolidBrush($col)
            try { $Graphics.FillEllipse($brush, [int]($x0 + $i * ($dot + $gap)), $y, $dot, $dot) } finally { $brush.Dispose() }
        }
    } catch { }
}

function Apply-AdSlot {
    try {
        $c = $script:AdConfig
        $hasIb = $false
        $ib = $null
        try {
            if ($c -and $c.PSObject.Properties['imageBanner']) {
                $ib = $c.imageBanner
                $hasIb = $true
            }
        } catch { }
        # 2026-12-25：只要响应存在 imageBanner 字段，就只以图片位为准；enabled=false、slides 空、图片加载失败都隐藏。
        # 仅当 imageBanner 字段完全不存在（老服务器/老接口）时才回退旧 loaderAds（webUrl H5 → image 单图 → text）。
        if ($hasIb) {
            $shownIb = $false
            try { $shownIb = Show-AdImageBanner $ib } catch { $shownIb = $false }
            if ($shownIb) {
                try { Update-ViewLayout } catch { }
                return
            }
            try { Stop-AdImageBanner } catch { }
            Hide-AdWebSlot 1; Hide-AdWebSlot 2
            if ($picAdA) { try { $picAdA.Image = $null; $picAdA.Visible = $false } catch { } }
            if ($picAdB) { try { $picAdB.Image = $null; $picAdB.Visible = $false } catch { } }
            foreach ($l in @($lblAdAText, $lblAdBText)) { if ($l) { try { $l.Visible = $false } catch { } } }
            if ($pnlAd) { $pnlAd.Visible = $false }
            if ($btnAdCta) { try { $btnAdCta.Visible = $false } catch { } }
            try { Update-ViewLayout } catch { }
            return
        }
        if ($script:AdImageBannerActive) { try { Stop-AdImageBanner } catch { } }
        if ($btnAdCta) { try { $btnAdCta.Visible = $false } catch { } }
        if ($null -eq $c -or -not [bool]$c.enabled) {
            Hide-AdWebSlot 1; Hide-AdWebSlot 2
            if ($picAdA) { try { $picAdA.Image = $null; $picAdA.Visible = $false } catch { } }
            if ($picAdB) { try { $picAdB.Image = $null; $picAdB.Visible = $false } catch { } }
            foreach ($l in @($lblAdAText, $lblAdBText)) { if ($l) { try { $l.Visible = $false } catch { } } }
            if ($pnlAd) { $pnlAd.Visible = $false }
            try { Update-ViewLayout } catch { }
            return
        }

        # 解析槽位：优先 slots 数组；兼容旧版单槽 text/url 字段
        $slots = @()
        if ($c.slots -is [System.Collections.IList]) { foreach ($s in $c.slots) { $slots += ,$s } }
        else { $slots += [pscustomobject]@{ text = [string]$c.text; url = [string]$c.url; webUrl = [string]$c.web } }

        $tA = if ($slots.Count -ge 1) { [string]$slots[0].text } else { '' }
        $uA = if ($slots.Count -ge 1) { Get-AdField $slots[0] @('url','link','webUrl') } else { '' }
        $wA = if ($slots.Count -ge 1) { [string]$slots[0].webUrl } else { '' }
        $imgA = if ($slots.Count -ge 1) { Get-AdField $slots[0] @('image','img','imageUrl','imgUrl') } else { '' }
        $tB = if ($slots.Count -ge 2) { [string]$slots[1].text } else { '' }
        $uB = if ($slots.Count -ge 2) { Get-AdField $slots[1] @('url','link','webUrl') } else { '' }
        $wB = if ($slots.Count -ge 2) { [string]$slots[1].webUrl } else { '' }
        $imgB = if ($slots.Count -ge 2) { Get-AdField $slots[1] @('image','img','imageUrl','imgUrl') } else { '' }
        # 只放行 http/https，避免控制台外的协议被系统拉起
        if ($uA -and $uA -notmatch '^https?://') { $uA = '' }
        if ($uB -and $uB -notmatch '^https?://') { $uB = '' }
        if ($wA -and $wA -notmatch '^https?://') { $wA = '' }
        if ($wB -and $wB -notmatch '^https?://') { $wB = '' }
        # 域名白名单闸门（安全 P2-2 / 功能 P2-3）：未配置白名单时保持现有行为；配置后非白名单链接/H5/图片地址丢弃。
        if ($uA -and -not (Test-AdUrlAllowed $uA)) { $uA = '' }
        if ($uB -and -not (Test-AdUrlAllowed $uB)) { $uB = '' }
        if ($wA -and -not (Test-AdUrlAllowed $wA)) { $wA = '' }
        if ($wB -and -not (Test-AdUrlAllowed $wB)) { $wB = '' }
        # 20261216（第八轮）：后台「上传图片」返回的是站内相对路径 /files/images/xxx.png —— 这里补成绝对地址，
        # 否则会被下面的 http(s) 校验直接丢掉（这正是「后台上传了图片、装载器还是旧文案」的根因）。
        if ($imgA -match '^/') { $imgA = 'https://jiemoai.work' + $imgA }
        if ($imgB -match '^/') { $imgB = 'https://jiemoai.work' + $imgB }
        if ($imgA -and $imgA -notmatch '^https?://') { $imgA = '' }
        if ($imgB -and $imgB -notmatch '^https?://') { $imgB = '' }

        $mode = [string]$c.mode
        if ([string]::IsNullOrWhiteSpace($mode)) { $mode = 'one' }
        $script:AdMode = $mode
        # 单槽独占：即使后台下发了第二条，也只展示第一个广告位
        if ($mode -ne 'two') { $tB = ''; $uB = ''; $wB = ''; $imgB = '' }

        # 位 ID 供 {unit} 占位
        try {
            if ($script:AdSdkConfig) { $script:AdUnitA = [string]$script:AdSdkConfig.adUnitIdA }
            if ($script:AdSdkConfigB) { $script:AdUnitB = [string]$script:AdSdkConfigB.adUnitId }
            if ([string]::IsNullOrWhiteSpace($script:AdUnitB) -and $script:AdSdkConfig) { $script:AdUnitB = [string]$script:AdSdkConfig.adUnitIdB }
        } catch { }

        # 槽位一：H5 地址优先交给 WebView2；否则有图片字段按图片显示（失败整条隐藏）；都没有再回退文案条
        $shownA = $false
        if ($wA) { $shownA = Show-AdWebSlot 1 (Expand-AdWebUrl $wA 1) }
        if ($shownA) {
            if ($picAdA) { $picAdA.Visible = $false }
            $lblAdAText.Visible = $false
            $script:AdTargetUrlA = $uA
        } elseif ($imgA) {
            Hide-AdWebSlot 1  # 20261216（第八轮）：图片模式下也别让旧的 WebView2 广告位叠在图片上
            if (Load-AdPicture $picAdA $imgA) {
                $picAdA.Visible = $true
                $lblAdAText.Visible = $false
                $script:AdTargetUrlA = $uA
                $picAdA.Cursor = $(if ($uA) { [Windows.Forms.Cursors]::Hand } else { [Windows.Forms.Cursors]::Default })
                $shownA = $true
            } else {
                # 图片加载失败：整条隐藏，不留白条、不回退文案
                $picAdA.Visible = $false
                $lblAdAText.Visible = $false
                $script:AdTargetUrlA = ''
            }
        } else {
            Hide-AdWebSlot 1
            if ($picAdA) { $picAdA.Visible = $false }
            if (-not [string]::IsNullOrWhiteSpace($tA)) {
                $script:AdTargetUrlA = $uA
                $lblAdAText.Visible = $true
                $lblAdAText.Text = $tA.Trim()
            } else {
                $lblAdAText.Visible = $false
            }
        }

        # 槽位二：规则同一槽
        $shownB = $false
        if ($wB) { $shownB = Show-AdWebSlot 2 (Expand-AdWebUrl $wB 2) }
        if ($shownB) {
            if ($picAdB) { $picAdB.Visible = $false }
            $lblAdBText.Visible = $false
            $script:AdTargetUrlB = $uB
            $pnlAdB.Visible = $true
        } elseif ($imgB) {
            Hide-AdWebSlot 2  # 20261216（第八轮）：同槽位一
            if (Load-AdPicture $picAdB $imgB) {
                $picAdB.Visible = $true
                $lblAdBText.Visible = $false
                $script:AdTargetUrlB = $uB
                $picAdB.Cursor = $(if ($uB) { [Windows.Forms.Cursors]::Hand } else { [Windows.Forms.Cursors]::Default })
                $shownB = $true
                $pnlAdB.Visible = $true
            } else {
                $picAdB.Visible = $false
                $lblAdBText.Visible = $false
                $script:AdTargetUrlB = ''
                $pnlAdB.Visible = $false
            }
        } elseif (-not [string]::IsNullOrWhiteSpace($tB)) {
            Hide-AdWebSlot 2
            if ($picAdB) { $picAdB.Visible = $false }
            $lblAdBText.Visible = $true
            $lblAdBText.Text = $tB.Trim()
            $script:AdTargetUrlB = $uB
            $pnlAdB.Visible = $true
        } else {
            Hide-AdWebSlot 2
            if ($picAdB) { $picAdB.Visible = $false }
            $pnlAdB.Visible = $false
        }

        $hasA = $shownA -or (-not [string]::IsNullOrWhiteSpace($tA) -and [string]::IsNullOrWhiteSpace($imgA))
        $hasB = $pnlAdB.Visible
        if (-not $hasA -and -not $hasB) {
            $pnlAd.Visible = $false
            try { Update-ViewLayout } catch { }
            return
        }
        $pnlAd.Visible = $true
        try { Update-ViewLayout } catch { }
    } catch { }
}

# 本机局域网 IPv4（纯 .NET DNS，PS2 里 Get-NetIPAddress 不存在）
function Get-LanIPv4 {
    # 优先「有默认网关的物理网卡」：以前取 DNS 解析出的第一个非 127/169.254 地址，
    # 装了 VMware / Hyper-V / Tailscale 的机器经常先拿到虚拟网卡（192.168.x.1、100.64.x.x），
    # 手机照着填永远连不上
    $virtual = 'VMware|VirtualBox|Hyper-V|vEthernet|Tailscale|ZeroTier|WSL|Loopback|TAP-|TUN|WireGuard|VPN|Radmin|Npcap'
    try {
        $best = ''; $bestScore = -1
        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne 'Up') { continue }
            if ($ni.NetworkInterfaceType -eq 'Loopback') { continue }
            $pro = $ni.GetIPProperties()
            $hasGw = $false
            try { foreach ($g in $pro.GatewayAddresses) { if ($g.Address -and $g.Address.ToString() -ne '0.0.0.0' -and $g.Address.ToString() -ne '::') { $hasGw = $true; break } } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $score = 0
            if ($hasGw) { $score += 4 }
            if ($ni.Name -match $virtual -or $ni.Description -match $virtual) { $score -= 3 }
            if ($ni.NetworkInterfaceType -eq 'Ethernet' -or $ni.NetworkInterfaceType -eq 'Wireless80211') { $score += 2 }
            foreach ($ua in $pro.UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $s = $ua.Address.ToString()
                if ($s -like '127.*' -or $s -like '169.254*') { continue }
                if ($score -gt $bestScore) { $bestScore = $score; $best = $s }
                break
            }
        }
        if ($best) { return $best }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 兜底：ipconfig 只认「IPv4 地址 / IPv4 Address」后面的值：以前任何 IP 都抓，
    # 于是把「默认网关」当成自己的地址贴给用户
    try {
        $out = & (Get-SysExe 'ipconfig.exe')
        foreach ($l in $out) {
            if ($l -match '(?i)(IPv4\s*(地址|Address))\s*(\.|:)?\s*([0-9]{1,3}\.){3}[0-9]{1,3}') {
                $ip = $matches[0] -replace '(?i)IPv4\s*(地址|Address)\s*(\.|:)?\s*',''
                $ip = $ip.Trim()
                if ($ip -notlike '127.*' -and $ip -notlike '169.254*') { return $ip }
            }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return ''
}

# 已建立的 TCP 连接（PS2 用 netstat 解析）
function Get-TcpEstablished([int]$port) {
    # netstat 几十毫秒就返回；Get-NetTCPConnection 在部分机器上要好几秒，
    # 而这个函数会被「已连接信息」页的定时刷新反复调用，慢一点就拖成「界面卡住」。
    $res = @()
    $parsedOk = $false
    try {
        $out = & (Get-SysExe 'netstat.exe') -ano
        foreach ($line in $out) {
            $f = @($line.Trim() -split ' ' | Where-Object { $_ -ne '' })
            if ($f.Count -ge 5 -and $f[0] -eq 'TCP' -and $f[3] -eq 'ESTABLISHED') {
                $local = $f[1]; $remote = $f[2]
                if ($local -match (':' + $port + '$')) {
                    $rp = $remote.Substring($remote.LastIndexOf(':') + 1)
                    $ra = $remote.Substring(0, $remote.LastIndexOf(':'))
                    $res += (New-Object PSObject -Property @{ RemoteAddress = $ra; RemotePort = [int]$rp })
                }
            }
        }
        $parsedOk = $true
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $parsedOk -and -not $script:IsOldPS) {
        try { $res = @(Get-NetTCPConnection -LocalPort $port -State Established -ErrorAction Stop) } catch { $res = @() }
    }
    return ,$res
}

# 防火墙：我们建的拉黑规则（PS2 / Win7 用 netsh）
$script:BlockCacheTime = [DateTime]::MinValue
$script:BlockCacheNames = @()
function Get-BlockRuleNames {
    # 这个函数原来每次都要把全部防火墙规则翻一遍（没人被拉黑时还会再跑一次 netsh 全量导出），
    # 在规则多的机器上要几十秒，正好卡在「已连接信息」页刷新上。现在加 30 秒缓存 + 只查我们自己的规则。
    # （原来是 8 秒：连接页每 6 秒刷一次，等于每刷一次就可能重查一遍防火墙）
    $now2 = [DateTime]::Now
    if (($now2 - [DateTime]$script:BlockCacheTime).TotalSeconds -lt 30) { return ,$script:BlockCacheNames }
    $script:BlockCacheTime = $now2
    $names = @()
    $hasCmdlet = $false
    try { $hasCmdlet = ((Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) -ne $null) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($hasCmdlet) {
        try {
            $rules = @(Get-NetFirewallRule -DisplayName 'LocalAI_Block_*' -ErrorAction SilentlyContinue)
            foreach ($r in $rules) { $names += [string]$r.DisplayName }
            $script:BlockCacheNames = $names
            return ,$names
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    # 注意：cmdlet 存在但查询抛错（NetSecurity 模块损坏、权限不足）时必须落到下面的 netsh，
    # 不能因为「命令在」就直接返回空表，否则界面会显示成「没有任何拉黑规则」
    try {
        $out = & (Get-SysExe 'netsh.exe') advfirewall firewall show rule name=all dir=in
        foreach ($l in $out) {
            # 名字里的 '_' 也是合法字符：漏掉它会把 IPv6 规则截成「LocalAI_Block_2408」，解除时删不掉
            if ($l -match 'LocalAI_Block_[0-9A-Za-z\.\:_]+') { $names += $matches[0] }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $script:BlockCacheNames = $names
    return ,$names
}
function Test-BlockRuleExists([string]$name) {
    # C-14：回读复核用——规则确实落地才算拉黑成功。
    try {
        if ((Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) -ne $null) {
            return [bool](Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)
        }
        $chk = & (Get-SysExe 'netsh.exe') advfirewall firewall show rule ("name=" + $name) 2>&1
        return ($LASTEXITCODE -eq 0)
    } catch { return $false }
}
function Add-BlockRule([string]$name, [string]$ip) {
    $script:BlockCacheTime = [DateTime]::MinValue
    # 防火墙规则名只能放 [0-9A-Za-z._:]，IPv6 里的 ':' 会被 netsh 截断，
    # 所以另存一份「规则名 → 真实 IP」的映射，列表里才能显示完整地址
    try { Save-BlockMap $name $ip } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # PS3 但 Win7 没装 NetSecurity 模块时 cmdlet 也不存在，所以按「命令在不在」判断，而不是只看版本
    if ((Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue) -ne $null) {
        New-NetFirewallRule -DisplayName $name -Direction Inbound -Action Block -RemoteAddress $ip -Profile Any -ErrorAction Stop | Out-Null
        # C-14：写后回读复核，规则未落地则抛错，避免界面误以为已拉黑。
        Start-Sleep -Milliseconds 150
        if (-not (Test-BlockRuleExists $name)) { throw '防火墙规则回读未找到：' + $name }
        return
    }
    $out = & (Get-SysExe 'netsh.exe') advfirewall firewall add rule ("name=" + $name) dir=in action=block remoteip=$ip 2>&1
    if ($LASTEXITCODE -ne 0) { throw (($out | Out-String).Trim()) }
    Start-Sleep -Milliseconds 150
    if (-not (Test-BlockRuleExists $name)) { throw '防火墙规则回读未找到：' + $name }
}
function Remove-BlockRule([string]$name) {
    $script:BlockCacheTime = [DateTime]::MinValue
    try { Remove-BlockMap $name } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ((Get-Command Remove-NetFirewallRule -ErrorAction SilentlyContinue) -ne $null) {
        Remove-NetFirewallRule -DisplayName $name -ErrorAction Stop
        return
    }
    $out = & (Get-SysExe 'netsh.exe') advfirewall firewall delete rule ("name=" + $name) 2>&1
    if ($LASTEXITCODE -ne 0) { throw (($out | Out-String).Trim()) }
}
# 「防火墙规则名 → 真实 IP」的旁路映射（规则名不允许 ':'，IPv6 会被截断成 LocalAI_Block_2408）
function Get-BlockMapPath { return [IO.Path]::Combine($AppDir, '防火墙拉黑映射.txt') }
function Save-BlockMap([string]$name, [string]$ip) {
    if (-not $name -or -not $ip) { return }
    $p = Get-BlockMapPath
    $lines = @()
    if (Test-Path -LiteralPath $p) { try { $lines = @(Get-Content -LiteralPath $p -Encoding UTF8) } catch {} }
    $lines = @($lines | Where-Object { $_ -and ($_ -split '\|',2)[0] -ne $name })
    $lines += ($name + '|' + $ip)
    try { [IO.File]::WriteAllLines($p, $lines, (New-Object Text.UTF8Encoding($false))) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
function Remove-BlockMap([string]$name) {
    $p = Get-BlockMapPath
    if (-not (Test-Path -LiteralPath $p)) { return }
    $lines = @()
    try { $lines = @(Get-Content -LiteralPath $p -Encoding UTF8) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $lines = @($lines | Where-Object { $_ -and ($_ -split '\|',2)[0] -ne $name })
    try { [IO.File]::WriteAllLines($p, $lines, (New-Object Text.UTF8Encoding($false))) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
function Read-BlockMap {
    $m = @{}
    $p = Get-BlockMapPath
    if (-not (Test-Path -LiteralPath $p)) { return $m }
    try {
        foreach ($l in (Get-Content -LiteralPath $p -Encoding UTF8)) {
            $a = $l -split '\|', 2
            if ($a.Count -eq 2 -and $a[0]) { $m[$a[0]] = $a[1] }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $m
}

