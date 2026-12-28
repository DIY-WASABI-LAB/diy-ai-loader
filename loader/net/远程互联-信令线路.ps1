# ---------- 信令线路：界面只给代号，地址不出界面 ----------
# 线路表来自线上清单 /api/link-endpoints（后台维护，增删改即时跟随）；拉不到即清空，不内置兜底；
# 不显示 host/IP、不让手填；伪装页面地址固定 jiemoai.work，换线路不重载页面。
function ConvertTo-RemoteLineList($j) {
    try {
        if ($null -eq $j -or $j.enabled -eq $false) { return $null }
        $eps = @($j.endpoints)
        if ($eps.Count -eq 0) { return $null }
        $list = @()
        $i = 0
        foreach ($e in $eps) {
            $i++
            $u = ([string]$e.url).Trim()
            # 20261227 信令自查：线上信令只允许 wss://，拒绝 ws:// / http:// 明文下发
            if ($u -notmatch '^wss://[^\s/?#]+') { continue }
            $id = ([string]$e.id).Trim().ToLowerInvariant()
            if (-not $id) { $id = 'l' + $i }
            $nm = [string]$e.name
            if ([string]::IsNullOrWhiteSpace($nm)) { $nm = '线路' + $i }
            $nm = ConvertTo-LineCodeName $nm $id $i
            $list += [pscustomobject]@{ Id = $id; Label = $nm; Url = $u }
        }
        if ($list.Count -eq 0) { return $null }
        return ,$list
    } catch { return $null }
}
function Get-RemoteLineTable {
    param([string]$Url = 'https://jiemoai.work/api/link-endpoints')
    try {
        $j = Get-ApiJson $Url $null 2
        $t0 = ConvertTo-RemoteLineList $j
        if ($null -eq $t0) { return $null }
        return ,$t0
    } catch { try { Write-StartLog ('线路清单拉取失败：' + $_.Exception.Message) } catch {}; return $null }
}
function Refresh-RemoteLines {
    param([switch]$Rebuild)
    $t = $null
    try { $t = Get-RemoteLineTable } catch { $t = $null }
    if ($null -ne $t) {
        $script:RemoteLines = @($t); $script:RemoteLinesRemote = @($t)
        $script:RemoteLinesAt = Get-Date
        $script:RemoteLinesCachedOk = $true
    } else {
        # RC-04：失败立即失效并清空，不缓存失败结果、不留本地兜底线；下一次操作重新拉取。
        $script:RemoteLines = @(); $script:RemoteLinesRemote = @()
        $script:RemoteLinesAt = [DateTime]::MinValue
        $script:RemoteLinesCachedOk = $false
    }
    if ($Rebuild) { try { Sync-RemoteLineCombo } catch {} }
}
function Sync-RemoteLineCombo {
    try {
        if ($null -eq $script:cmbRemoteLine) { return }
        $cur = [string]$script:RemoteLineId
        $script:SyncRemoteLine = $true
        try {
            $script:cmbRemoteLine.Items.Clear()
            [void]$script:cmbRemoteLine.Items.Add('自动（按线上清单顺序）')
            foreach ($ln in $script:RemoteLines) { [void]$script:cmbRemoteLine.Items.Add([string]$ln.Label) }
            $idx = 0
            if ($cur) { $i = 0; foreach ($ln in $script:RemoteLines) { $i++; if ($ln.Id -eq $cur) { $idx = $i } } }
            $script:cmbRemoteLine.SelectedIndex = [int]$idx
        } finally {
            # 1.0.77：同步完必须把闸门放回去。原来只在 catch 里复位，成功时永远是「同步中」，
            # 用户后面每一次选择都被当成程序改动吞掉——表现就是下拉写死、切不了线路。
            $script:SyncRemoteLine = $false
        }
    } catch { $script:SyncRemoteLine = $false }
}
function Apply-RemoteLine {
    param([string]$LineId, [switch]$Silent)
    $id = ([string]$LineId).Trim().ToLowerInvariant()
    if ($id -and -not (Get-RemoteLine $id)) { $id = '' }
    $script:RemoteLineId = $id
    $ln = Get-RemoteLine $id
    $script:RemoteEndpoint = $(if ($ln) { [string]$ln.Url } else { '' })
    try { $script:RemoteLineLabel = Get-RemoteLineLabel $id } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Set-IniValue '远程线路' $id } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $Silent) {
        $lbl = Get-RemoteLineLabel $id
        if ($id) { Set-RemoteState ('信令线路：' + $lbl + '，点「连接」生效') '' }
        else { Set-RemoteState '信令线路：自动（按线上清单探测）' '' }
        try { Write-StartLog ('信令线路切换：' + $lbl + '（' + $(if ($id) { $id } else { 'auto' }) + '）') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        # 已连着就立刻按新线路重连；没连就只更新配置，等用户点「连接」
        try { if ($script:WV -and $script:RemoteWanted) { Send-RemoteConfig } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
}
function Get-RemoteLineIdFromIni {
    $v = ''
    try { $v = [string](Get-IniValue '远程线路') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $v = ([string]$v).Trim().ToLowerInvariant()
    if ($v -and (Get-RemoteLine $v)) { return $v }
    return ''
}
function Update-RemoteServers {
    param($PreloadedLines = $null, [switch]$UsePreloaded)
    # 固定一台伪装主机 + 线路表（只从线上清单 /api/link-endpoints 拉，无本地兜底）；线路代号从 ini 恢复，历史地址值一律收敛成自动。
    $script:RemoteServers = @($script:RemoteServerNow)
    if ($UsePreloaded) {
        $linesIn = @()
        if ($null -ne $PreloadedLines) { $linesIn = @($PreloadedLines) }
        if ($linesIn.Count -gt 0) {
            $script:RemoteLines = $linesIn; $script:RemoteLinesRemote = $linesIn
            $script:RemoteLinesAt = Get-Date
            $script:RemoteLinesCachedOk = $true
        } else {
            # 启动预热：后台拉取失败/为空时与 RC-04 同口径清空，不留旧缓存
            $script:RemoteLines = @(); $script:RemoteLinesRemote = @()
            $script:RemoteLinesAt = [DateTime]::MinValue
            $script:RemoteLinesCachedOk = $false
        }
    } else {
        try { Refresh-RemoteLines } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $id = Get-RemoteLineIdFromIni
    Apply-RemoteLine $id -Silent
    try { Sync-RemoteLineCombo } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Write-StartLog ('信令线路：' + (Get-RemoteLineLabel $id)) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
try {
    if ($null -ne $script:cmbRemoteLine) {
        $script:SyncRemoteLine = $false
        $script:cmbRemoteLine.add_SelectedIndexChanged({
            if ($script:SyncRemoteLine) { return }
            $id = ''
            try {
                $i = [int]$script:cmbRemoteLine.SelectedIndex
                if ($i -gt 0 -and $i -le $script:RemoteLines.Count) { $id = [string]$script:RemoteLines[$i - 1].Id }
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            Apply-RemoteLine $id
        })
    }
} catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）

function Open-RemoteView {

    if ($script:RemoteInited) { return }
    $script:RemoteInited = $true
    if (-not (Initialize-WebView2)) {
        Set-RemoteState (Get-WebViewFriendlyHint $script:WebViewError) 'bad'
        $btnRemoteConn.Enabled = $false
        try { Write-StartLog ('远程互联不可用：' + $script:WebViewError) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return
    }
    try {
        $wv = New-Object Microsoft.Web.WebView2.WinForms.WebView2
        $wv.Dock = [Windows.Forms.DockStyle]::Fill
        $wv.BackColor = $C_BG
        $pnlRemoteBody.Controls.Add($wv)
        $script:WV = $wv
        Set-RemoteState '正在初始化 WebView2…'
        # 运行数据统一落在程序目录内的 运行数据\webview2-userdata；优先用包内固定版运行时（runtime\webview2），
        # 缺包或创建失败再回退系统 Evergreen，两条路径都显式指定同一个 userDataFolder，不写系统用户目录。
        $wvEnv = $null
        # P0 运行时修复：远程页源是 https://jiemoai.work/loader/...，页面 fetch 本机 http 引擎（127.0.0.1/192.168.x）
        # 会被混合内容/私有网络策略拦截，表现为 PC 网关「Failed to fetch」。页面是本地可信内容、导航仍被拦截；
        # 放宽 WebView2 的混合内容/CORS 限制，并保留调用方传入的调试参数（WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS）。
        $wvEnvOpts = $null
        try {
            # 20261216 修复（第十二轮 A-10）：--disable-web-security 会关掉全部同源/CORS 检查，默认不再开启。
            # 混合内容/私有网络访问拦截只需 --allow-running-insecure-content + 三个 --disable-features 即可放行。
            # 如旧环境远程页确实出现 Failed to fetch，需显式设 DIYAI_WV_UNSAFE=1 才临时打开 --disable-web-security（并记日志）。
            $webSecArg = ''
            if ([string]$env:DIYAI_WV_UNSAFE -eq '1') {
                $webSecArg = '--disable-web-security'
                try { Write-StartLog 'DIYAI_WV_UNSAFE=1：WebView2 已显式开启 --disable-web-security（非默认，仅排障用）。' } catch { }
            }
            $extraArgs = ($webSecArg + ' --allow-running-insecure-content --disable-features=BlockInsecurePrivateNetworkRequests,PrivateNetworkAccessRespectPreflightResults,PrivateNetworkAccessSendPreflights').Trim()
            $envArgs = [string]$env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS
            $wvEnvOpts = [Microsoft.Web.WebView2.Core.CoreWebView2EnvironmentOptions]::new(($envArgs + ' ' + $extraArgs).Trim())
        } catch { try { Write-StartLog ('WebView2 附加参数设置失败：' + $_.Exception.Message) } catch { } }
        $udDir = Join-Path $script:RuntimeDataDir 'webview2-userdata'
        New-Item -ItemType Directory -Force -Path $udDir | Out-Null
        $rtExe = Join-Path $script:AppDir 'runtime\webview2\msedgewebview2.exe'
        if (Test-Path -LiteralPath $rtExe) {
            try {
                $rtDir = Split-Path -Parent $rtExe
                $envTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($rtDir, $udDir, $wvEnvOpts)
                # 关键：WebView2 异步回调经 UI 消息循环投递；阻塞式 Wait 不泵消息会一直挂到超时（实测 15s 卡死）。
                # 与广告位同一口径：DoEvents 泵消息 + 8s 上限，超时回退系统 Evergreen 运行时。
                $envDeadline = (Get-Date).AddSeconds(8)
                while (-not $envTask.IsCompleted -and (Get-Date) -lt $envDeadline) {
                    [Windows.Forms.Application]::DoEvents()
                    Start-Sleep -Milliseconds 50
                }
                if ($envTask.IsCompleted) { $envTask.Wait(); $wvEnv = $envTask.Result }
                else { Write-StartLog '内嵌 WebView2 运行环境创建超时，回退系统运行时' }
            } catch {
                Write-StartLog ('内嵌 WebView2 运行环境创建失败，回退系统运行时：' + $_.Exception.Message)
                $wvEnv = $null
            }
        }
        if ($null -eq $wvEnv) {
            # 系统 Evergreen 兜底：同样显式指定 运行数据\webview2-userdata，禁止回落到默认 AppData 数据目录。
            try {
                $envTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $udDir, $wvEnvOpts)
                $envDeadline = (Get-Date).AddSeconds(8)
                while (-not $envTask.IsCompleted -and (Get-Date) -lt $envDeadline) {
                    [Windows.Forms.Application]::DoEvents()
                    Start-Sleep -Milliseconds 50
                }
                if (-not $envTask.IsCompleted) { throw '系统 WebView2 运行环境创建超时' }
                $envTask.Wait()
                $wvEnv = $envTask.Result
            } catch {
                throw ('WebView2 运行环境初始化失败（运行数据目录：' + $udDir + '）：' + $_.Exception.Message)
            }
        }
        $task = $wv.EnsureCoreWebView2Async($wvEnv)
        # 同上：泵消息等待，8s 上限；超时走外层 catch 把明确错误上屏（红态 + 日志），不再停在「等待信令…」。
        $wvDeadline = (Get-Date).AddSeconds(8)
        while (-not $task.IsCompleted -and (Get-Date) -lt $wvDeadline) {
            [Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 50
        }
        if (-not $task.IsCompleted) { throw 'WebView2 初始化超时：8 秒内未完成（运行时缺失/被安全软件拦截/用户数据目录被锁），详见启动日志' }
        $task.Wait()
        $core = $wv.CoreWebView2
        $core.Settings.AreDefaultContextMenusEnabled = $false
        $core.Settings.IsStatusBarEnabled = $false
        $core.Settings.AreDevToolsEnabled = $false
        $core.add_WebMessageReceived({ param($sender, $e) Handle-RemoteMessage $e })
        # 只允许本地伪装地址；页面里的链接/误按 F5 一律不导航，外部 http(s) 交给系统浏览器
        $core.add_NavigationStarting({
            param($sender, $e)
            $u = [string]$e.Uri
            $localPrefix = ($script:RemoteLoaderUrl -replace 'index\.html$', '')
            $ok = ($u.StartsWith($localPrefix, [StringComparison]::OrdinalIgnoreCase)) -or ($u -match '^(about|data|blob):')
            if (-not $ok) {
                $e.Cancel = $true
                # 20261227 信令自查：日志/状态只记 scheme+host，不写路径与查询串，避免 URL 里的凭据进日志
                $safeU = '(地址已省略)'
                try {
                    $uu0 = [Uri]$u
                    if ($uu0.IsAbsoluteUri) { $safeU = $uu0.Scheme + '://' + $uu0.Authority + '/…' }
                } catch { }
                try {
                    if ($u -match '^(https?)://') { [Diagnostics.Process]::Start($u) | Out-Null }
                    Set-RemoteState ('已拦截页面内跳转：' + $safeU) 'wait'
                    Write-StartLog ('WebView2 NavigationStarting 已拦截：' + $safeU)
                } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
        })
        $core.add_NewWindowRequested({
            param($sender, $e)
            $e.Handled = $true
            try { if ($e.Uri -match '^(https?)://') { [Diagnostics.Process]::Start($e.Uri) | Out-Null } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        })
        $wv.add_NavigationCompleted({
            param($sender, $e)
            # 第6条：成功才推配置；失败必须留下「状态 + 日志 + UI 红态」，不许停在「页面加载中…」
            if ($e.IsSuccess) { Send-RemoteConfig; return }
            $errName = 'unknown'
            try { $errName = [string]$e.WebErrorStatus } catch { }
            $failMsg = '远程页面加载失败：' + $errName
            try { Set-RemoteState $failMsg 'bad' } catch { }
            try { Write-StartLog ('WebView2 NavigationCompleted 失败：' + $errName) } catch { }
            try { Write-LibLog ('[远程互联] ' + $failMsg + '；请检查信令地址与网络后重试') } catch { }
        })
        # 信令服务端有 Origin 白名单：只放行自己那一台主机（和当前服务器同域）以及不带 Origin 的请求，
        # file:// 页面发出去的 Origin 是 "null" → 直接被判 origin not allowed（实测）。
        # 所以页面仍从本地文件读，但对外伪装成 http://<当前服务器>/loader/index.html：
        # 请求在 WebView2 内部被拦下、就地用本地内容作答，不真去访问服务器。
        $loaderRoot = ($script:RemoteLoaderUrl -replace 'index\.html$', '')
        $core.AddWebResourceRequestedFilter(($loaderRoot + '*'), [Microsoft.Web.WebView2.Core.CoreWebView2WebResourceContext]::All)
        $core.add_WebResourceRequested({
            param($sender, $e)
            $uri = [string]$e.Request.Uri
            $path = $null
            $ctype = ''
            # L-001 根因修复：按 RemoteDir + 扩展名白名单通用映射，不再逐文件硬编码；
            # 相对路径规范化后禁止 ../ 越界；真正不存在的文件仍走下面的 404 分支。
            try {
                $loaderRoot = ($script:RemoteLoaderUrl -replace 'index\.html$', '')
                $rootPath = ([Uri]$loaderRoot).AbsolutePath.TrimEnd('/')
                $reqUri = [Uri]$uri
                $reqPath = [Uri]::UnescapeDataString($reqUri.AbsolutePath)
                if ($reqPath.StartsWith($rootPath + '/', [StringComparison]::OrdinalIgnoreCase)) {
                    $rel = $reqPath.Substring($rootPath.Length + 1)
                    if ($rel -and ($rel -notmatch '(\.\.|\\)')) {
                        $ext = [IO.Path]::GetExtension($rel).ToLowerInvariant()
                        $ctypeMap = @{
                            '.html'  = 'text/html; charset=utf-8'
                            '.js'    = 'application/javascript; charset=utf-8'
                            '.css'   = 'text/css; charset=utf-8'
                            '.json'  = 'application/json; charset=utf-8'
                            '.map'   = 'application/json; charset=utf-8'
                            '.png'   = 'image/png'
                            '.jpg'   = 'image/jpeg'
                            '.jpeg'  = 'image/jpeg'
                            '.gif'   = 'image/gif'
                            '.ico'   = 'image/x-icon'
                            '.svg'   = 'image/svg+xml'
                            '.woff'  = 'font/woff'
                            '.woff2' = 'font/woff2'
                            '.ttf'   = 'font/ttf'
                        }
                        if ($ctypeMap.ContainsKey($ext)) {
                            $candidate = Join-Path $script:RemoteDir ($rel -replace '/', '\')
                            $fullRoot = [IO.Path]::GetFullPath($script:RemoteDir).TrimEnd('\')
                            $fullCand = [IO.Path]::GetFullPath($candidate)
                            if ($fullCand.StartsWith($fullRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
                                $path = $fullCand
                                $ctype = $ctypeMap[$ext]
                            }
                        }
                    }
                }
            } catch { }
            if (-not $path -or -not (Test-Path -LiteralPath $path)) {
                try { $e.Response = $sender.Environment.CreateWebResourceResponse($null, 404, 'Not Found', '') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                return
            }
            try {
                # CSP 自愈：内联脚本一改、或换行符在 CRLF/LF 之间一变，meta 里的 sha256 就失配，
                # 浏览器会把整段内联脚本拦掉，现象就是远程互联永远停在“等待信令…”，且界面上看不到任何报错。
                # 浏览器是按 HTML 解析后（CRLF 归一为 LF）的脚本文本算哈希，这里同口径重算并改写 CSP 再送出。
                if ($ctype -like 'text/html*') {
                    $htmlText = ([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)) -replace "`r`n", "`n"
                    $inlineHashes = New-Object Collections.Generic.List[string]
                    foreach ($sm in [regex]::Matches($htmlText, '(?is)<script(?<attr>[^>]*)>(?<body>.*?)</script>')) {
                        if ($sm.Groups['attr'].Value -match 'src=') { continue }
                        $sha1 = [Security.Cryptography.SHA256]::Create()
                        try { $inlineHashes.Add('sha256-' + [Convert]::ToBase64String($sha1.ComputeHash([Text.Encoding]::UTF8.GetBytes($sm.Groups['body'].Value)))) } finally { $sha1.Dispose() }
                    }
                    if ($inlineHashes.Count -gt 0 -and $htmlText -match "script-src 'self' 'sha256-") {
                        $listText = ($inlineHashes | ForEach-Object { "'" + $_ + "'" }) -join ' '
                        $htmlText = [regex]::Replace($htmlText, "script-src 'self' 'sha256-[^']*'", ("script-src 'self' " + $listText))
                    }
                    # 20261216：远程互联内嵌页随装载器统一切到阳光浅色风（只在宿主返回 HTML 时注入样式，不改页面源文件与脚本哈希）
                    try {
                        if ($htmlText -notmatch 'id="loader-(?:dark|light)-theme"') {
                            $lightCss = @'
<style id="loader-light-theme">
*{scrollbar-color:#b9cde2 #f4f9ff;scrollbar-width:thin}
::-webkit-scrollbar{width:10px;height:10px}
::-webkit-scrollbar-track{background:#f4f9ff}
::-webkit-scrollbar-thumb{background:#c5d8ec;border-radius:5px;border:2px solid #f4f9ff}
html,body{background:#f3f8fe !important;color:#1f2d3d !important}
#top{background:#ffffff !important;border-bottom:1px solid #c9d8e8 !important;color:#102a43 !important}
#st{color:#1f2d3d !important}
button{background:#eef5fc !important;color:#1f2d3d !important;border:1px solid #c5d8ec !important;border-radius:6px !important}
button:hover{background:#dceeff !important;border-color:#1684f5 !important}
#how{background:#f8fbff !important;color:#526379 !important;border-bottom:1px solid #d6e4f2 !important}
#how summary{color:#526379 !important}
#how summary::before{color:#1684f5 !important}
#how b{color:#102a43 !important}
#how span{color:#b26500 !important}
#log{background:#f8fbff !important;color:#1f2d3d !important}
.t{color:#67798e !important}.in{color:#0b63ce !important}.out{color:#0f8a5a !important}.err{color:#cb3743 !important}.sys{color:#b26500 !important}
#authPanel{background:#ffffff !important;border-bottom:1px solid #d6e4f2 !important;color:#1f2d3d !important}
#authPanel .auth-head{color:#102a43 !important}
.auth-row .k,.auth-code-label{color:#526379 !important}
.auth-code-value{color:#0b63ce !important}
.auth-code-ttl,.auth-res{color:#b26500 !important}
.auth-res.err{color:#cb3743 !important}
.auth-hint{color:#67798e !important}
.auth-btn.danger{border-color:#cb3743 !important;color:#cb3743 !important}
#authDot{background:#93a4b8 !important}#authDot.ok{background:#128a5a !important}#authDot.bad{background:#cb3743 !important}
#dot{background:#93a4b8 !important}#dot.ok{background:#128a5a !important}#dot.wait{background:#b26500 !important}#dot.bad{background:#cb3743 !important}
#relayMask{background:rgba(31,45,61,.28) !important}
#relayBox{background:#ffffff !important;border:1px solid #c9d8e8 !important;color:#1f2d3d !important;box-shadow:0 18px 48px rgba(31,45,61,.18) !important}
#relayBox h4,#relayBox label{color:#102a43 !important}
#relayBox .tip{color:#526379 !important}
#relayBox input,#relayBox select{background:#f7fafe !important;border:1px solid #c5d8ec !important;color:#1f2d3d !important;border-radius:6px !important}
#relayBox input::placeholder{color:#8ca0b5 !important}
#relayBox hr{border:0 !important;border-top:1px solid #d6e4f2 !important}
#relayBox .val{color:#0b63ce !important}
::selection{background:#1684f5;color:#fff}
</style>
'@
                            if ($htmlText -match '(?is)</head>') { $htmlText = [regex]::Replace($htmlText, '(?is)</head>', ($lightCss + "`n" + '</head>'), 1) }
                            else { $htmlText = $lightCss + "`n" + $htmlText }
                        }
                    } catch { }
                    $bytes = [Text.Encoding]::UTF8.GetBytes($htmlText)
                } else {
                    $bytes = [IO.File]::ReadAllBytes($path)
                }
                # 每个请求单独给一条流：复用一个 MemoryStream 第二次读就是空的了
                $ms = New-Object IO.MemoryStream (,$bytes)
                $hdrs = 'Content-Type: ' + $ctype + "`r`nCache-Control: no-store`r`n"
                if ($ctype -like 'text/html*') {
                    try {
                        $metaMatch = [regex]::Match($htmlText, '(?is)<meta[^>]+Content-Security-Policy[^>]+content="(?<c>[^"]*)"')
                        $metaCsp = ''
                        if ($metaMatch.Success) { $metaCsp = $metaMatch.Groups['c'].Value }
                        $cspHeader = Get-RemoteCsp $metaCsp (Get-RemoteIngressPorts)
                        $hdrs += ('Content-Security-Policy: ' + $cspHeader + "`r`n")
                    } catch {
                        try { Write-LibLog ('[csp] 生成响应头失败，回退仅 self：' + $_.Exception.Message) } catch { }
                        $hdrs += ('Content-Security-Policy: ' + "default-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'self'" + "`r`n")
                    }
                }
                $e.Response = $sender.Environment.CreateWebResourceResponse($ms, 200, 'OK', $hdrs)
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        })
        $wv.Source = (New-Object Uri $script:RemoteLoaderUrl)
        # v5：房间号由信令服务器分配；只恢复 8 位字母+数字房号与 Key
        try {
            $r0 = Resolve-StartupRoom
            if ($r0 -match '^[A-Z0-9]{8}$') {
                $script:RemoteRoom = $r0
                $script:RemoteGen = ''
                $txtRoom.Text = $r0
            } else {
                $script:RemoteRoom = ''
                $script:RemoteGen = ''
                $txtRoom.Text = ''
            }
            $k0 = ''
            try { $k0 = ([string](Get-IniValue '远程Key')).Trim().ToUpper() } catch { }
            if ($k0 -match '^[A-Z0-9]{4,32}$') { try { $txtRemoteKey.Text = $k0 } catch { } }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        # 我的名字：ini 里有就填进去；为空则用计算机名兜底（截 20 字）写回 ini，并随配置下发页面
        try {
            $iniName = ''
            try { $iniName = Clean-PeerName ([string](Get-IniValue '我的名字')) } catch { }
            if ($iniName) {
                $script:RemoteName = $iniName
            } else {
                $script:RemoteName = Set-RemoteName (Get-RemoteName)
            }
            $txtName.Text = $script:RemoteName
            $txtName.SelectionStart = $txtName.TextLength
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        Set-RemoteState '页面加载中…'
    } catch {
        $rawMsg = $_.Exception.Message
        Set-RemoteState (Get-WebViewFriendlyHint $rawMsg) 'bad'
        $btnRemoteConn.Enabled = $false
        try { Write-StartLog ('远程互联启动失败：' + $rawMsg) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
}


# ---------- 批次 4.6：旧版信令组件凭据 / 一次性码 / HMAC proof 已物理移除，包内不再保留握手密钥 ----------

function Handle-RemoteMessage($e) {
    # 只接受本机 WebView2 当前页面发来的消息；iframe 跳到外部站点后不能再下发 cmd / 改配置。
    $src = ''
    try { $src = [string]$e.Source } catch { return }
    $expected = ''
    try { $expected = [string]$script:RemoteLoaderUrl } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $sameOrigin = $false
    try {
        if ($src -and $expected) {
            $su = [Uri]$src; $eu = [Uri]$expected
            # 只比较 scheme/host/port/path，忽略 query 与 #fragment；避免页面带锚点后消息全被丢
            $sameOrigin = ($su.Scheme -eq $eu.Scheme) -and ($su.Host -eq $eu.Host) -and ($su.Port -eq $eu.Port) -and ((($su.AbsolutePath.TrimEnd('/')) -eq ($eu.AbsolutePath.TrimEnd('/'))))
        }
    } catch { $sameOrigin = $false }
    if (-not $sameOrigin) {
        try { Write-StartLog ('拒绝来源不明的 WebView 消息：' + $src) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return
    }
    $json = ''
    try { $json = [string]$e.WebMessageAsJson } catch { return }
    if (-not $json) { return }
    $m = $null
    try { $m = ConvertFrom-JsonCompat $json } catch { return }
    if (-not $m) { return }
    $t = ''
    try { $t = [string]$m.type } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    switch ($t) {
        'ready' {
        Send-RemoteConfig
        # 页面还没加载时用户点过「断开」，这里补发一次，确保页面清掉 wslink.last。
        if ($script:RemoteOffPending) {
            $script:RemoteOffPending = $false
            try { Post-RemoteMessage ([pscustomobject]@{ type = 'off' }) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    }
        # 模型网关在页面里跑，需要各槽位的 API 密钥才能打本机 /v1；
        # 页面每次启动/重连后问一次，密钥只在内存里用，不随状态广播出去
        'need-keys' { Send-RemoteKeys }
        # 批次 4.6：页面导入专属号 → 宿主写入权威文件；合法回推页面，非法回推拒绝（页面内联报错，不弹 alert）。
        'device-id-save' {
            $rid = ''; try { $rid = [string]$m.id } catch { }
            $didIn = ''; try { $didIn = [string]$m.id } catch { }
            if (Write-DeviceId $didIn) {
                $didOut = Ensure-DeviceId
                Post-RemoteMessage ([pscustomobject]@{ type = 'device-id'; id = $rid; deviceId = $didOut })
            } else {
                Post-RemoteMessage ([pscustomobject]@{ type = 'device-id-reject'; id = $rid })
            }
        }
        'state' {
            $st = ''
            try { $st = [string]$m.state } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            switch ($st) {
                'open'   { Set-RemoteState '信令已连，等对端…' 'wait' }
                'closed' {
                    $code = ''; try { $code = [string]$m.code } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    $why  = ''; try { $why  = [string]$m.reason } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    $detail = ''
                    if ($code) { $detail = '（' + $code; if ($why) { $detail += ' ' + $why }; $detail += '）' }
                    Set-RemoteState ('信令断开' + $detail + '，会自动重试…') 'bad'
                    try { Write-StartLog ('远程互联已断开' + $detail) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                }
                'replaced' {
                    # 4.6：专属号被另一台设备顶号；页面侧 60 秒冷却，宿主只展示提示。
                    Set-RemoteState '该专属号已在另一台设备登录（60 秒内不自动重连）' 'bad'
                }
                'error'  {
                    Set-RemoteState ('出错：' + [string]$m.error) 'bad'
                }
                'kicked' {
                    # D-sig：4001/4003/1013 终止态，原 PS1 没接 kicked 分支，原因被静默吞掉
                    $kCode = ''; try { $kCode = [string]$m.code } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    $kWhy  = ''; try { $kWhy  = [string]$m.reason } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    $kDetail = ''
                    if ($kCode) { $kDetail = '（' + $kCode; if ($kWhy) { $kDetail += ' ' + $kWhy }; $kDetail += '）' }
                    Set-RemoteState ('信令已终止：' + $kWhy + $kDetail) 'bad'
                    try { Write-StartLog ('远程互联被终止' + $kDetail) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                }
            }
        }
        'peers' {
            $script:RemotePeers = @($m.peers)
            if ($script:RemotePeers.Count -gt 0) {
                $show = @()
                foreach ($x in $script:RemotePeers) {
                    $nm = ''
                    try { $nm = [string]$script:RemotePeerNames[[string]$x] } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    $show += $(if ($nm) { $nm } else { [string]$x })
                }
                Set-RemoteState ('在线：' + [string]$script:RemotePeers.Count + ' 个对端（' + ($show -join '、') + '）') 'ok'
            } else {
                Set-RemoteState '已连信令，等对端加入…' 'wait'
            }
            try { Update-PeerUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        # 契约 §1.3：只接受服务端 joined 帧 verified:true 携带的 did 写入对端设备映射；
        # 未核验的 did 一律丢弃。本机自身 joined 帧通常不带对端 did，对端核验 did 的转发依赖通信面 js 补齐（见 NOTES）。
        'joined' {
            $jp = ''; $jd = ''; $jv = $false
            try { $jp = ([string]$m.peerId).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { $jd = ([string]$m.deviceId).Trim().ToLower() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { $jv = [bool]$m.verified } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if ($jv -and $jp -and $jd -match '^[a-z2-7]{8,64}$') {
                if (-not $script:RemotePeerDevices) { $script:RemotePeerDevices = @{} }
                $script:RemotePeerDevices[$jp] = $jd
            }
        }
        'room-created' {
            $rr = ''; $kk = ''
            try { $rr = ([string]$m.room).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { $kk = ([string]$m.key).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if ($rr -match '^[A-Z0-9]{8}$') {
                $script:RemoteRoom = $rr
                try { $txtRoom.Text = $rr } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                try { Set-IniValue '远程房间' $rr; Set-IniValue '远程房间自定义' '1' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
            if ($kk -match '^[A-Z0-9]{4,32}$') {
                try { $txtRemoteKey.Text = $kk } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                try { Set-IniValue '远程Key' $kk } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
            $script:RemoteAction = 'join'
            $script:RemoteWanted = $true
            Set-RemoteState ('房间已创建：' + $rr + '；Key 已显示在输入框，发给要加入的人') 'ok'
            try { Write-StartLog ('远程房间已创建：' + $rr) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        'peer-open' {
            $idN = [string]$m.peerId
            $didN = ''
            try { $didN = ([string]$m.deviceId).Trim().ToLower() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            # 契约 §1.3：peer-open 中对端自报的 deviceId 仅作状态栏展示，不写入映射/信任表；
            # 可核验 did 只来自上面的 joined（verified:true）分支。
            $nm = ''
            try { if ($idN) { $nm = [string]$script:RemotePeerNames[$idN] } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            # 状态栏以名字为主，peerId 留作核对；不再用 8 位设备号前缀。
            Set-RemoteState ('对端上线：' + $(if ($nm) { $nm + '（' + $idN + '）' } else { $idN })) 'ok'
            try { Update-PeerUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        # 页面学到的对端名字：状态栏和提示里都用名字，ID 只留作核对
        'peer-name' {
            $idN = ''
            try { $idN = ([string]$m.peer).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $nm = ''
            try { $nm = Clean-PeerName ([string]$m.name) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if ($idN) {
                if (-not $script:RemotePeerNames) { $script:RemotePeerNames = @{} }
                if ($nm) { $script:RemotePeerNames[$idN] = $nm } else { $script:RemotePeerNames.Remove($idN) }
                if ($nm) { Set-RemoteState ('对端：' + $nm + '（' + $idN + '）') 'ok' }
                try { Write-StartLog ('对端名字：' + $idN + ' → ' + $(if ($nm) { $nm } else { '(空)' })) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
            try { Update-PeerUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        # L4-101：对端可信身份的唯一写入口。服务端在 peer-list / peer-ready 里对
        # verified:true 的条目才回填 deviceId（值来自验签通过的 scope.bind_did）；
        # 页面原样转发，不推断身份。peer-open 自报的 did 仍只作展示，不进此表。
        'peer-verified' {
            $vp = ''; $vd = ''
            try { $vp = ([string]$m.peer).Trim().ToUpper() } catch { }  # intentionally ignored: 非法条目按不可信丢弃
            try { $vd = ([string]$m.deviceId).Trim().ToLower() } catch { }  # intentionally ignored: 非法条目按不可信丢弃
            if ($vp -match '^[A-Z0-9-]{2,64}$' -and $vd -match '^[a-z2-7]{8,64}$') {
                if (-not $script:RemotePeerDevices) { $script:RemotePeerDevices = @{} }
                if ($script:RemotePeerDevices[$vp] -ne $vd) {
                    $script:RemotePeerDevices[$vp] = $vd
                    $pre = if ($vd.Length -gt 8) { $vd.Substring(0, 8) + '…' } else { $vd }
                    try { Write-StartLog ('对端身份已核验：' + $vp + ' ← 设备 ' + $pre) } catch { }  # intentionally ignored: 日志失败不影响主流程
                }
            } else {
                # 20261227 信令自查：非法 deviceId 也不整串落日志，只记长度与前 8 位
                $vdPre = if ($vd.Length -gt 8) { $vd.Substring(0, 8) + '…' } else { $vd }
                try { Write-StartLog ('丢弃不可信 peer-verified：peer=' + $vp + ' did=' + $vdPre + '（长度 ' + [string]$vd.Length + '）') } catch { }  # intentionally ignored: 日志失败不影响主流程
            }
        }
        'peer-gone' {
            $gp = ''
            try { $gp = ([string]$m.peerId).Trim().ToUpper() } catch { }  # intentionally ignored: 非法条目直接跳过
            if ($gp) { try { $script:RemotePeerDevices.Remove($gp) } catch { } }  # intentionally ignored: 表可能尚未初始化
            Set-RemoteState ('对端离开：' + [string]$m.peerId) 'wait'; try { Update-PeerUI } catch {} }
        'relay-needed' {
            # 20261227：TURN 中继已整体删除（不作为保底）。页面打洞失败只在页面内提示「直连不通」，宿主仅记录一条日志。
            try { Write-StartLog ('远程直连打洞失败（' + [string]$m.reason + '）；TURN 中继已删除，不提供中继保底') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        # 20261227：'relay-config' 分支随 TURN 中继一起删除（不再接收页面回传的中继地址/端口/传输/用户/密码）
        # 页面顶栏点了「信任 / 取消信任」：同步进 ini 白名单，下次启动直接默认信任
        'trust-set' {
            $pidT = ''
            try { $pidT = ([string]$m.peer).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $didT = ''
            try { $didT = ([string]$m.deviceId).Trim().ToLower() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $nameT = ''
            try { $nameT = Clean-PeerName ([string]$m.name) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $on = $true
            try { if ($m.PSObject.Properties['on']) { $on = [bool]$m.on } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            # 第 20 项：白名单只认名字。对端没上报名字就不落名单（旧的 srv-/设备号不再入表）。
            $anchor = $nameT
            $who = $nameT
            if ($anchor) {
                if ($on) { [void](Add-TrustDevice $anchor) } else { [void](Remove-TrustDevice $anchor) }
                try { Update-PeerUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                Send-RemoteConfig
                Set-RemoteState (('白名单' + $(if ($on) { '已加入 ' } else { '已移除 ' }) + $who)) $(if ($on) { 'ok' } else { 'wait' })
                try { Write-StartLog ('白名单同步（页面点信任）：' + $(if ($on) { '加入 ' } else { '移除 ' }) + $who) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            } else {
                Set-RemoteState '白名单只认名字：对端名字还没上报，等它重连后再点「信任」' 'bad'
                try { Write-StartLog ('白名单同步被拒：页面点信任但名字为空（peer=' + $pidT + '）') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
        }
        'cmd' { Invoke-RemoteCommand $m }
        # C-17：普通 msg 正文属敏感对话内容，落日志前只记来源与长度，不直写正文。
        'msg' { try { $msgLen = 0; try { $msgLen = [string]$m.data.Length } catch {}; Write-StartLog ('远程消息 ' + [string]$m.from + '（正文不入库，长度 ' + [string]$msgLen + '）') } catch {} }
        # 离线库只读通道：meta / list / detail / cover，异常兜底 500，不得让消息处理器崩
        'lib-req' {
            $rid = ''; $rroute = ''; $rmethod = ''
            try { $rid = [string]$m.id } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            # R7-E-N02：与页面 validReqId 同口径本地闸门：非空字符串、长度 ≤64（字符集待 R6-E-N01 三端联调统一后同步，本轮不锁字符集）；
            # 非法 id 直接拒绝并记日志，不入关联字典。信任闸门 Test-RemoteTrusted 既有口径不动。
            if ([string]::IsNullOrWhiteSpace($rid) -or $rid.Length -gt 64) {
                try { Write-StartLog ('拒绝非法离线库请求 id（空或超长）：长度=' + [string]$rid.Length) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                try { Send-LibReply $rid 403 '' '请求标识非法' '' 0 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                return
            }
            try { $rroute = [string]$m.route } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { $rmethod = [string]$m.method } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            # C-07：宿主侧复核。页面可带 peer/deviceId/name；名字优先取本机已登记的对端名，
            # 三者并集过白名单；身份缺失时沿用页面网关闸门（宿主侧无法在此复核，记为遗留风险）。
            $peerR = ''; $didR = ''; $nameR = ''
            try { $peerR = ([string]$m.peer).Trim() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { $didR = ([string]$m.deviceId).Trim().ToLower() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { $nameR = Clean-PeerName ([string]$m.name) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if (-not $nameR) { try { $nameR = [string]$script:RemotePeerNames[$peerR.Trim().ToUpper()] } catch { } }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $missingIds = @()
            if (-not $peerR) { $missingIds += 'peer' }
            if (-not $didR) { $missingIds += 'deviceId' }
            if (-not (Test-RemoteTrusted $nameR $peerR $didR)) {
                if ($missingIds.Count -gt 0) {
                    $why = '身份缺失（' + ($missingIds -join '/') + '）'
                } else { $why = '主机未信任此设备' }
                try { Write-StartLog ('拒绝离线库请求：' + $why) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                try { Send-LibReply $rid 403 '' $why '' 0 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                return
            }
            $rbody = ''
            try { if ($m.PSObject.Properties['body']) { $rbody = [string]$m.body } } catch { }  # 254：仅 POST /lib/site/api/card-import 白名单分支会带 body
            try { Serve-LibRequest $rid $rroute $rmethod $rbody }
            catch {
                try { Write-StartLog ('离线库请求异常：' + $_.Exception.Message) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                try { Send-LibReply $rid 500 '' '离线库请求内部错误' '' 0 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
        }
        # 手机端通过 P2P 网关访问装载器本机控制面：只走 /control/v1/*，由本机 PS1 内部调用并注入鉴权，token 不下发页面。
        'ctl-req' {
            $cid = ''; $croute = ''; $cmethod = ''
            try { $cid = [string]$m.id } catch { }
            if ([string]::IsNullOrWhiteSpace($cid) -or $cid.Length -gt 64) {
                try { Send-CtlReply $cid 403 ((New-CtlError 'invalid_request' '请求标识非法' $false) | ConvertTo-Json -Compress) } catch { }
                return
            }
            try { $croute = [string]$m.route } catch { }
            try { $cmethod = [string]$m.method } catch { }
            $peerC = ''; $didC = ''; $nameC = ''
            try { $peerC = ([string]$m.peer).Trim() } catch { }
            try { $didC = ([string]$m.deviceId).Trim().ToLower() } catch { }
            try { $nameC = Clean-PeerName ([string]$m.name) } catch { }
            if (-not $nameC) { try { $nameC = [string]$script:RemotePeerNames[$peerC.Trim().ToUpper()] } catch { } }
            if (-not (Test-RemoteTrusted $nameC $peerC $didC)) {
                try { Write-StartLog ('拒绝控制面请求：主机未信任此设备（' + $peerC + '）') } catch { }
                try { Send-CtlReply $cid 403 ((New-CtlError 'forbidden' '主机未信任此设备' $false) | ConvertTo-Json -Compress) } catch { }
                return
            }
            $cbody = ''
            try { if ($m.PSObject.Properties['body']) { $cbody = [string]$m.body } } catch { }
            try { Serve-CtlRequest $cid $croute $cmethod $cbody }
            catch {
                try { Write-StartLog ('控制面桥请求异常：' + $_.Exception.Message) } catch { }
                try { Send-CtlReply $cid 500 ((New-CtlError 'internal_error' '控制面桥请求内部错误' $true) | ConvertTo-Json -Compress) } catch { }
            }
        }
    }
}

function Invoke-RemoteCommand($m) {
    $id = ''; $from = ''; $action = ''
    try { $id = [string]$m.id } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { $from = [string]$m.from } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { $action = [string]$m.action } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # R7-E-N02：同口径 req id 闸门：非空字符串、长度 ≤64；非法直接拒绝并记日志，不进入指令处理/关联字典。
    if ([string]::IsNullOrWhiteSpace($id) -or $id.Length -gt 64) {
        try { Write-StartLog ('拒绝非法远程指令 id（空或超长）：长度=' + [string]$id.Length) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($from) { Post-RemoteMessage ([pscustomobject]@{ type = 'reply'; id = $id; to = $from; ok = $false; data = '请求标识非法' }) }
        return
    }
    $slotIdx = 0
    try { $slotIdx = [int]$m.slot } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $ok = $false
    $data = ''
    # C-07：宿主侧白名单复核——名字 / peerId / 设备号任一未在信任名单时，拒绝一切远程指令（含只读 status/log）。
    $didCmd = ''; $nameCmd = ''
    try { $didCmd = [string]$script:RemotePeerDevices[$from] } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { $nameCmd = Clean-PeerName ([string]$m.name) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $nameCmd) { try { $nameCmd = [string]$script:RemotePeerNames[$from.Trim().ToUpper()] } catch { } }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not (Test-RemoteTrusted $nameCmd $from $didCmd)) {
        $whoCmd = if ($nameCmd) { $nameCmd } else { $from }
        if ($from) { Post-RemoteMessage ([pscustomobject]@{ type = 'reply'; id = $id; to = $from; ok = $false; data = '主机未信任此设备' }) }
        try { Write-StartLog ('拒绝未信任对端的远程指令：' + $whoCmd) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return
    }
    # 远程 start/stop 会改本机进程，必须本机再确认一次；纯读的 status/log 不弹窗。
    if ($action -eq 'start' -or $action -eq 'stop') {
        $who = if ($from) { $from } else { '未知设备' }
        $ask = '远程设备 ' + $who + ' 请求' + $(if ($action -eq 'start') { '启动' } else { '停止' }) + '槽位 ' + [string]$slotIdx + '。允许吗？'
        $answer = 'No'
        try {
            $answer = [System.Windows.Forms.MessageBox]::Show($ask, '远程控制确认', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($answer -ne 'Yes') {
            if ($from) {
                Post-RemoteMessage ([pscustomobject]@{ type = 'reply'; id = $id; to = $from; ok = $false; data = '本机用户拒绝了这次远程操作' })
                try { Write-StartLog ('远程指令被本机拒绝 ' + $from + ' → ' + $action + ' 槽位=' + [string]$slotIdx) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
            return
        }
    }
    try {
        switch ($action) {
            'status' {
                $ok = $true
                $data = (Get-RemoteStatusObj)
            }
            'start' {
                if ($slotIdx -lt 1 -or $slotIdx -gt $script:SlotCount) { $data = '槽位号超出范围（1-' + [string]$script:SlotCount + '）' }
                elseif ($script:IsBusy) { $data = '本机正在装载/停止，稍后再试' }
                else {
                    $sl = $script:Slots[$slotIdx - 1]
                    if ((Get-SlotPhase $sl) -ne 'stop') { $data = ('「' + $sl.Name + '」不是停止状态，没重复启动') }
                    else {
                        $err = ''
                        try { $err = [string](Start-SlotQuick $sl) } catch { $err = $_.Exception.Message }
                        if ($err) { $data = ('启动失败：' + $err) } else { $ok = $true; $data = ('「' + $sl.Name + '」已开始启动') }
                        try { Update-SlotUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    }
                }
            }
            'stop' {
                if ($slotIdx -lt 1 -or $slotIdx -gt $script:SlotCount) { $data = '槽位号超出范围（1-' + [string]$script:SlotCount + '）' }
                elseif ($script:IsBusy) { $data = '本机正在装载/停止，稍后再试' }
                else {
                    $sl = $script:Slots[$slotIdx - 1]
                    $msg = ''
                    try { $msg = [string](Stop-SlotEngine $sl) } catch { $msg = $_.Exception.Message }
                    if ($msg) { $data = ('停止失败：' + $msg) } else { $ok = $true; $data = ('「' + $sl.Name + '」已停止') }
                    try { Update-SlotUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                }
            }
            'log' {
                $ok = $true
                $data = ''
                try {
                    $logSlot = $null
                    if ($slotIdx -ge 1 -and $slotIdx -le $script:SlotCount) { $logSlot = $script:Slots[$slotIdx - 1] }
                    elseif ($script:Cur) { $logSlot = $script:Cur }
                    if ($logSlot -and (Test-Path -LiteralPath $logSlot.LogPath)) {
                        if ($script:PSMajor -ge 3) { $data = ((Get-Content -LiteralPath $logSlot.LogPath -Tail 20 -Encoding UTF8) -join "`n") }
                        else { $data = ((Get-Content -LiteralPath $logSlot.LogPath -Encoding UTF8 | Select-Object -Last 20) -join "`n") }
                    } else { $data = '这个槽位还没有引擎日志' }
                } catch { $data = $_.Exception.Message }
            }
            default { $data = ('未知指令：' + $action) }
        }
    } catch { $data = $_.Exception.Message; $ok = $false }
    if ($from) {
        Post-RemoteMessage ([pscustomobject]@{ type = 'reply'; id = $id; to = $from; ok = $ok; data = $data })
        try { Write-StartLog ('远程指令 ' + $from + ' → ' + $action + ' 槽位=' + [string]$slotIdx + ' 结果=' + $(if ($ok) { 'ok' } else { 'fail' })) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
}

# 我的名字：回车/离开输入框就落盘并推给页面；对端立刻能看到，不用断开重连
# 名字改完的反馈写在名字行右侧的灰色提示上，2.5 秒后自动还原；
# 不能占用下面的状态标签——那个标签是连接状态，会被「对端上线」等事件覆盖。
function Show-NameHint([string]$msg, [int]$ms = 2500) {
    try {
        $lblNameHint.Text = $msg
        $lblNameHint.ForeColor = $C_WARN
        if (-not $script:NameHintTimer) {
            $script:NameHintTimer = New-Object System.Windows.Forms.Timer
            $script:NameHintTimer.add_Tick({
                $script:NameHintTimer.Stop()
                try {
                    $lblNameHint.Text = '别人在房间里看到的名字；留空就用设备 ID'
                    $lblNameHint.ForeColor = $C_CAP
                } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            })
        }
        $script:NameHintTimer.Stop()
        $script:NameHintTimer.Interval = [Math]::Min(60000, [Math]::Max(500, $ms))
        $script:NameHintTimer.Start()
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

function Commit-RemoteName {
    $n = ''
    try { $n = Clean-PeerName ([string]$txtName.Text) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { if ($txtName.Text -ne $n) { $txtName.Text = $n } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($n -eq [string]$script:RemoteName) { return }
    [void](Set-RemoteName $n)
    if ($n) { Show-NameHint ('名字已改成「' + $n + '」，对端马上能看到') }
    else { Show-NameHint '名字已清空：对端看到的是设备 ID' }
    try { Write-StartLog ('我的名字：' + $(if ($n) { $n } else { '(空，用设备 ID)' })) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
$txtName.add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [Windows.Forms.Keys]::Enter) { Commit-RemoteName; $e.SuppressKeyPress = $true }
})
$txtName.add_Leave({ Commit-RemoteName })

$btnRoomNew.add_Click({
    # v5：房间号由信令服务器分配；本按钮只发起 create，房间号和 Key 由页面回传
    # 页面也会校验 Key；这里先拦一次，避免非法 Key 让状态停在“正在创建房间”。
    $kk = ''
    try { $kk = ([string]$txtRemoteKey.Text).Trim().ToUpper() } catch { }
    if ($kk -and $kk -notmatch '^[A-Z0-9]{4,32}$') {
        Set-RemoteState 'Key 需为 4–32 位字母或数字（可留空，由服务器生成）' 'bad'
        return
    }
    try { if ($txtRemoteKey.Text -ne $kk) { $txtRemoteKey.Text = $kk } } catch { }
    $script:RemoteWanted = $true
    $script:RemoteAction = 'create'
    try { $txtRoom.Text = '' } catch { }
    if (-not $script:RemoteInited) { Open-RemoteView }
    Send-RemoteConfig
    Set-RemoteState '正在创建房间（信令服务器分配房间号）…' 'wait'
    try { Write-StartLog '请求创建远程房间（服务器分配房间号）' } catch { }
})

$txtRoom.add_TextChanged({
    # 边改边校验、边存：名字不点「连接」也能记住，下次启动直接用
    $r = ''
    try { $r = ([string]$txtRoom.Text).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $ok = ($r -match '^[A-Z0-9]{8}$')
    $keyOk = $false
    try { $kk = ([string]$txtRemoteKey.Text).Trim().ToUpper(); $keyOk = ($kk -match '^[A-Z0-9]{4,32}$') } catch { }
    $script:RoomValid = $ok
    try { if ($script:WV) { $btnRemoteConn.Enabled = ($ok -and $keyOk) } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $ok) {
        if ($r -match '[^A-Z0-9]') { Set-RemoteState '房间号只能是 8 位字母+数字（A–Z、0–9；空格、符号、中文都不行）' 'bad' }
        elseif ($r.Length -gt 8) { Set-RemoteState '房间号只能是 8 位字母+数字' 'bad' }
        elseif ($r) { Set-RemoteState ('还差 ' + [string](8 - $r.Length) + ' 个字符（需要 8 位）') 'bad' }
        return
    }
    if ($script:RemoteRoom -ne $r) {
        $script:RemoteRoom = $r
        try { Set-IniValue '远程房间' $r; Set-IniValue '远程房间自定义' '1' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if (-not $script:RemoteGen -or $r -ne $script:RemoteGen) { $script:RemoteGen = '' }
        # 正在连的时候只提示，不偷偷重连：已连的对端不会被踢掉
        if ($script:RemoteWanted) { Set-RemoteState ('房间号已改成 ' + $r + '，点「加入房间」生效（当前连接仍是旧名字）') 'wait' }
        else { Set-RemoteState ('房间号已保存：' + $r + '（点「加入房间」进房间）') '' }
    }
})

$txtRemoteKey.add_TextChanged({
    $kk = ''
    try { $kk = ([string]$txtRemoteKey.Text).Trim().ToUpper() } catch { }
    $keyOk = ($kk -match '^[A-Z0-9]{4,32}$')
    $roomOk = $false
    try { $roomOk = (([string]$txtRoom.Text).Trim().ToUpper() -match '^[A-Z0-9]{8}$') } catch { }
    try { if ($script:WV) { $btnRemoteConn.Enabled = ($roomOk -and $keyOk) } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
})
$txtRemoteKey.add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [Windows.Forms.Keys]::Enter) { $btnRemoteConn.PerformClick() }
})

$btnRemoteConn.add_Click({
    # 点连接时同步一次线上线路表：成功结果缓存 60 秒；上次失败（未缓存成功）则立即重新拉取。
    try {
        $stale = (-not $script:RemoteLinesCachedOk) -or ((Get-Date) - $script:RemoteLinesAt).TotalSeconds -gt $script:EndpointCacheSec
        if ($stale) { Refresh-RemoteLines -Rebuild }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $room = ''
    try { $room = ([string]$txtRoom.Text).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # D3：空房间明确提示且不 join、不静默连信令。
    if ([string]::IsNullOrWhiteSpace($room)) {
        Set-RemoteState '未设置房间号：本次不发起连接。请填写房主给的 8 位字母+数字房间号，或点「创建房间」。' 'bad'
        try { Write-StartLog '空房间：未发起连接（未 join、未静默连信令）' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return
    }
    # 服务器分配 8 位字母+数字房间号；输入框按 8 位校验
    if ($room -notmatch '^[A-Z0-9]{8}$') {
        Set-RemoteState '房间号只能是 8 位字母+数字' 'bad'
        return
    }
    $key = ''
    try { $key = ([string]$txtRemoteKey.Text).Trim().ToUpper() } catch { }
    if ($key -notmatch '^[A-Z0-9]{4,32}$') {
        Set-RemoteState '加入房间需要 4–32 位字母或数字的 Key（向房主索要）' 'bad'
        return
    }
    $script:RemoteRoom = $room
    $txtRoom.Text = $room
    $script:RemoteKey = $key
    $script:RemoteAction = 'join'
    $script:RemoteWanted = $true
    try {
        Set-IniValue '远程房间' $room
        Set-IniValue '远程Key' $key
        # 用的不是本次自动生成的那串 → 记为「自定义」，下次启动不再随机
        if ($script:RemoteGen -and $room -eq $script:RemoteGen) { Set-IniValue '远程房间自定义' '0' }
        else { Set-IniValue '远程房间自定义' '1' }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $script:RemoteInited) { Open-RemoteView }
    Send-RemoteConfig
})
$btnRemoteOff.add_Click({
    $script:RemoteWanted = $false
    $script:RemoteAction = 'join'
    Send-RemoteConfig
    # 明确告知页面「用户点了断开」，让它清掉「上次房间」记录；启动时的空房间不算。
    # 页面还没 ready 时记下来，ready 分支补发；否则这次「断开」会被静默丢弃。
    $script:RemoteOffPending = $true
    try { Post-RemoteMessage ([pscustomobject]@{ type = 'off' }); $script:RemoteOffPending = $false } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $script:RemotePeers = @()
    try { Update-PeerUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    Set-RemoteState '已断开' 'bad'
    try { Write-StartLog '远程互联已断开' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
})
$txtRoom.add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [Windows.Forms.Keys]::Enter) { $btnRemoteConn.PerformClick() }
})

