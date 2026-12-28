# ---------- 远程互联（芥末链路插件 · WebView2 承载） ----------
# 装载器当 PC 端：本地页面加载 wasabi-link-pc.js，经网页信令加入房间，
# 与手机 / 平板 App 端点两两直连（数据走 WebRTC DataChannel，不经过服务器）。
# 页面 ↔ 脚本只走 WebView2 的 WebMessage：不新开本地端口，也不依赖外部浏览器进程。
$script:RemoteDir = Join-Path $script:AppDir '远程互联'
$script:RemotePage = Join-Path $script:RemoteDir 'index.html'
# 信令线路表（RC-04）：接入点唯一来源是服务端 /api/link-endpoints，本地不再手抄任何线路清单、
# 也不保留公网 IP 兜底。成功结果缓存 60 秒；任一次失败立即失效并重新拉取，禁止把失败结果钉成备用线。
$script:RemoteLines = @()
$script:RemoteLinesRemote = @()
$script:RemoteLinesAt = [DateTime]::MinValue
$script:RemoteLinesCachedOk = $false

# ---------- 契约常量（RC-02 / RC-03，三端同源，只在本处定义一次） ----------
# 请求/单条消息体上限 8 MiB；分片 16 KiB（双向统一）；重组缓冲 32 MiB；本地代理响应上限 20 MiB。
$script:ContractReqBytes     = [long]::MaxValue   # v5：取消应用层大小限制
$script:ContractChunkBytes   = 16384
$script:ContractReassemblyMiB = 1048576          # v5：取消应用层大小限制（1 TB 等效无限）
$script:ContractProxyMaxMiB  = 1048576            # v5：取消应用层大小限制
# 超时（秒）：握手 15、挂起/首包 45、空闲 90、上游 fetch 60、WS 判死 75（心跳 20）。
$script:ContractHandshakeSec = 15
$script:ContractHangSec      = 45
$script:ContractIdleSec       = 90
$script:ContractUpstreamSec  = 60
$script:ContractWsDeadSec    = 75
# 端点清单成功缓存 60 秒；失败不缓存（立即失效）。
$script:EndpointCacheSec      = 60
# 页面伪装地址固定不变：只为了拿服务端放行的 Origin，请求由 WebView2 内部拦截、就地作答，
# 换线路时不重载页面，也就不会因为 Origin 变了被服务端白名单拒掉。
$script:RemoteServerNow = [pscustomobject]@{ Name = '芥末AI'; Host = 'jiemoai.work'; Scheme = 'wss' }
$script:RemoteServers = @($script:RemoteServerNow)
$script:RemoteServersReady = $false
$script:RemoteLoaderUrl = 'https://jiemoai.work/loader/index.html'
$script:WebViewOk = $false
$script:WebViewError = ''
$script:RemoteInited = $false
$script:WV = $null
$script:RemoteRoom = ''
$script:RemoteScheme = 'ws'
# '' = 自动（按线上清单顺序探测）；l1 = 指定线路。只存代号，不存地址。
$script:RemoteLineId = ''
$script:RemoteEndpoint = ''
# L3-165：peerId 初值留空，下方主机名哈希口径才是最终取值；不再残留可被识别的主机名前缀。
$script:RemotePeerId = ''

# ---- 预留广告位：开关 / 文案 / 跳转链接由 jiemoai.work 控制台远程下发，客户端不内置任何广告素材 ----
$script:AdConfigUrl  = 'https://jiemoai.work/api/loader-ad'  # 2026-12-16 恢复：从线上控制台拉取广告位配置，失败静默隐藏
$script:AdSdkConfig  = $null
$script:AdSdkConfigB = $null
$script:AdCacheFile  = Join-Path $script:AppDir 'ad-config-cache.json'
$script:AdNextRefresh = [DateTime]::MinValue
$script:AdConfig     = $null
$script:AdTargetUrlA = ''
$script:AdTargetUrlB = ''
$script:AdMode       = 'one'
# 统一图片广告 imageBanner（2026-12-25）：幻灯片、按钮与轮转状态。
$script:AdImageBannerActive = $false
$script:AdImageBannerKey = ''
$script:AdImageBannerBitmaps = @()
$script:AdImageBannerTargets = @()
$script:AdImageBannerIndex = 0
$script:AdImageBannerIntervalMs = 8000
$script:AdImageBannerNext = [DateTime]::MinValue
$script:AdImageBannerButtonText = ''
# 广告位一律以线上 /api/loader-ad 为准（后台改完，客户端下次刷新即生效）；
# 远程不可达只回落到本机上次成功缓存，连缓存都没有就隐藏——不内置任何占位素材。

# 代号 ↔ 线路：只认线上清单里的代号，历史值（含以前的完整地址）一律收敛成 ''（自动），
# 这样即使用户配置里残留过地址，也不会再被当成自定义线路打通。
function Get-RemoteLine {
    param([string]$Id)
    $Id = ([string]$Id).Trim().ToLowerInvariant()
    foreach ($ln in $script:RemoteLines) {
        if ($ln.Id -eq $Id) { return $ln }
    }
    return $null
}
# 线上清单里的 name 只该是代号；万一带了「主信令·xxx.work」这种，这里统一洗成「主信令」，
# 保证下拉、状态行、日志三处都不出现域名/IP（地址只活在线上清单与请求里）。
function ConvertTo-LineCodeName([string]$name, [string]$id, [int]$i) {
    $s = ([string]$name).Trim()
    if ($s) {
        $p = $s.IndexOf('·')
        if ($p -gt 0) { $s = $s.Substring(0, $p).Trim() }
        $s = Strip-EpAddr $s
        $s = $s.Replace('信令线路', '')
        $s = [regex]::Replace($s, '[（(]\s*[）)]', '')
        $s = $s.Trim(' ', '·', '-', '/')
    }
    if (-not $s) {
        switch ($id) {
            'l1' { $s = '主信令' }
            'l2' { $s = '副信令' }
            'l3' { $s = '备信令' }
            default { $s = '线路' + $i }
        }
    }
    if ($s.Length -gt 16) { $s = $s.Substring(0, 16) }
    return $s
}
function Get-RemoteLineLabel {
    param([string]$Id)
    $ln = Get-RemoteLine $Id
    if ($ln) { return [string]$ln.Label }
    return '自动（线上清单）'
}
# 错误文案脱敏：把 scheme://host[:port] 抹成「信令线路」，任何界面都不出现地址。
function Strip-EpAddr([string]$s) {
    # 裸域名（不带 scheme）也要抹：线上清单和页面回执里可能直接写 host，容易出现「主信令·xxx.work」这种漏地址
    $s = [regex]::Replace($s, '(?i)\b(?:[a-z0-9-]+\.)*(?:jiemoai\.work|jiemoai\.bond)\b', '信令线路')
    $s = [string]$s
    if (-not $s) { return '' }
    $s = [regex]::Replace($s, '(?i)\b(?:wss?|https?)://[^\s/?#]+(?:/[^\s]*)?', '信令线路')
    $s = [regex]::Replace($s, '(?i)\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?', '信令线路')
    # R6-D-07：补 IPv6 字面量掩码（含 [::1]、[2408:...] 方括号形态与裸 v6 地址），与 Get-V6IP 回显口径对齐。
    # R7-D-N04：补 v4-mapped v6 形态 [::ffff:1.2.3.4]（方括号内嵌点分段）与裸 ::ffff:a.b.c.d 掩码；既有 v4/scheme/v6/::1 规则保留。
    $s = [regex]::Replace($s, '(?i)\b\[(?:[0-9A-Fa-f:]+:)?(?:\d{1,3}\.){3}\d{1,3}\](?::\d+)?', '信令线路')
    $s = [regex]::Replace($s, '(?i)\b::ffff:(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?', '信令线路')
    $s = [regex]::Replace($s, '(?i)\b\[[0-9A-Fa-f:]+\](?::\d+)?', '信令线路')
    $s = [regex]::Replace($s, '(?i)\b::1(?::\d+)?', '信令线路')
    $s = [regex]::Replace($s, '(?i)\b(?:[0-9A-Fa-f]{1,4}:){2,7}[0-9A-Fa-f]{1,4}(?::\d+)?', '信令线路')
    return $s
}
try {
    # 不再把主机名直接暴露给房间里的其他设备；peerId 只用于同房间内区分。
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$env:COMPUTERNAME))
    $hex = ([BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
    $script:RemotePeerId = 'PC-' + $hex.Substring(0, 10)
} catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
$script:RemotePeers = @()
# 在线对端 ID → 它自己报上来的名字（页面 P2P 互传得到，掉线不清也行，重连会再报一次）
$script:RemotePeerNames = @{}
# peerId → 经服务端核验的设备号（仅 joined verified:true 分支写入；peer-open 自报 did 不入此表）
$script:RemotePeerDevices = @{}
$script:RemoteState = ''
$script:RemoteLastPush = [DateTime]::MinValue
# 页面就绪时会主动下发一次 config；只有用户点过「连接」才把真房间号发下去，
# 否则仅仅打开这个页签就会去连公网信令，属于用户没要求的网络行为。
$script:RemoteWanted = $false
# v5：create / join（创建时由信令服务器分配房间号与 key）
$script:RemoteAction = 'join'
# 本次启动自动生成的房间号；用户没改动它就不算「自定义」，下次启动重新随机
$script:RemoteGen = ''

# 把 WebView2 失败的原始异常收敛成三档通用提示：面板只给用户可理解的结论，原始细节只进启动日志。
function Get-WebViewFriendlyHint {
    param([string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return 'WebView2 启动失败，详细原因已写入启动日志' }
    if ($Raw -match '超时|timeout|TimedOut') { return 'WebView2 初始化超时：运行时可能缺失或被安全软件拦截，请检查后重试' }
    if ($Raw -match '缺少|组件|Runtime|0x80070002|找不到|无法加载|CoreWebView2Environment|Loader') { return '缺少 WebView2 运行时或随包组件，请确认远程互联\lib 下组件完整后重试' }
    return 'WebView2 启动失败，详细原因已写入启动日志'
}

function Initialize-WebView2 {
    if ($script:WebViewOk) { return $true }
    if ($script:PSMajor -lt 3) { $script:WebViewError = 'PowerShell 2 加载不了 WebView2'; return $false }
    # R5-W4-N28：随目录分发的 WebView2 DLL 不联网自动更新，需随版本跟踪补丁；优先依赖系统安装的 Evergreen Runtime，
    # 发行说明里记录本次随包 DLL 版本，漏洞修复后及时升级。
    $lib  = Join-Path $script:RemoteDir 'lib'
    $core = Join-Path $lib 'Microsoft.Web.WebView2.Core.dll'
    $wf   = Join-Path $lib 'Microsoft.Web.WebView2.WinForms.dll'
    $native = Join-Path $lib 'WebView2Loader.dll'
    if (-not (Test-Path -LiteralPath $core) -or -not (Test-Path -LiteralPath $wf) -or -not (Test-Path -LiteralPath $native)) {
        $script:WebViewError = '缺少 远程互联\lib 下的 WebView2 组件（Core / WinForms / Loader）'
        return $false
    }
    try {
        # lib 目录可写时，PATH 前置会被替换 DLL 劫持；加载前逐个验证 Authenticode 签名。
        # 不先做 Get-Command 预检：某些被裁剪/锁定模块的 PowerShell 会误报命令不存在，
        # 直接调用并让真正的异常落到 catch，避免把可用的 WebView2 挡在外面。
        try {
            # 先按模块名导入：上面的模块路径归一已把本机 PowerShell 的模块目录放到最前。
            $secReady = $false
            try { Import-Module Microsoft.PowerShell.Security -Force -ErrorAction Stop; $secReady = $true } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if (-not $secReady) {
                # 兜底再按当前 PowerShell 的模块目录全路径找，适配非标准安装/被改过路径的机器。
                $secCandidates = @()
                if ($PSHOME) { $secCandidates += (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') }
                if ($env:SystemRoot) {
                    $secCandidates += (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1')
                    $secCandidates += (Join-Path $env:SystemRoot 'SysWOW64\WindowsPowerShell\v1.0\Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1')
                }
                foreach ($secCand in $secCandidates) {
                    if ($secCand -and (Test-Path -LiteralPath $secCand)) {
                        try { Import-Module $secCand -Force -ErrorAction Stop; $secReady = $true; break } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    }
                }
            }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        foreach ($p in @($core, $wf, $native)) {
            $sig = Get-AuthenticodeSignature -LiteralPath $p
            if ($sig.Status -ne 'Valid') { throw ('WebView2 DLL 签名无效：' + $p + ' / ' + $sig.Status) }
            $subject = ''
            try { $subject = [string]$sig.SignerCertificate.Subject } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if ($subject -notmatch 'CN=Microsoft Corporation') { throw ('WebView2 DLL 不是 Microsoft 签名：' + $p) }
        }
        # R7-WV2：包内固定版运行时（runtime\webview2\msedgewebview2.exe）存在则校验签名；
        # 不存在时允许继续走系统 Evergreen 运行时兜底。
        $rtExe = Join-Path $script:AppDir 'runtime\webview2\msedgewebview2.exe'
        if (Test-Path -LiteralPath $rtExe) {
            $rtSig = Get-AuthenticodeSignature -LiteralPath $rtExe
            if ($rtSig.Status -ne 'Valid') { throw ('包内 WebView2 运行时签名无效：' + $rtExe + ' / ' + $rtSig.Status) }
            $rtSubject = ''
            try { $rtSubject = [string]$rtSig.SignerCertificate.Subject } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if ($rtSubject -notmatch 'CN=Microsoft Corporation') { throw ('包内 WebView2 运行时不是 Microsoft 签名：' + $rtExe) }
        }
        # WebView2Loader.dll 是 DllImport 按进程 PATH 找的：把 lib 目录放到 PATH 最前。
        # 已在上面验证签名；运行期仍保留 PATH，保证 WebView2 初始化能找到 Loader。
        $env:PATH = $lib + ';' + $env:PATH
        Add-Type -Path $core
        Add-Type -Path $wf
        $script:WebViewOk = $true
        $script:WebViewError = ''
        return $true
    } catch {
        $script:WebViewError = $_.Exception.Message
        $script:WebViewOk = $false
        return $false
    }
}

function Get-SysExe([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { throw '系统命令名为空' }
    $sys = [Environment]::SystemDirectory
    $p = Join-Path $sys $name
    if (Test-Path -LiteralPath $p) { return $p }
    # 找不到就报错；不能回退裸命令名，否则 PATH 被改写时会执行到别的同名程序。
    throw ('系统命令不存在：' + $p)
}

# JSON → 对象（PS2 用 .NET 自带 JavaScriptSerializer，递归转成 PSObject）
function ConvertTo-PSObjectDeep($o) {
    if ($null -eq $o) { return $null }
    if ($o -is [System.Collections.IDictionary]) {
        $p = New-Object PSObject
        foreach ($k in $o.Keys) {
            Add-Member -InputObject $p -MemberType NoteProperty -Name ([string]$k) -Value (ConvertTo-PSObjectDeep $o[$k])
        }
        return $p
    }
    if (($o -is [System.Collections.IEnumerable]) -and (-not ($o -is [string]))) {
        $arr = @()
        foreach ($e in $o) { $arr += ,(ConvertTo-PSObjectDeep $e) }
        return ,$arr
    }
    return $o
}
function ConvertFrom-JsonCompat([string]$text) {
    if ($script:IsOldPS) {
        Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
        $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $ser.MaxJsonLength = 67108864
        return (ConvertTo-PSObjectDeep $ser.DeserializeObject($text))
    }
    return ($text | ConvertFrom-Json)
}

# HTTP GET（统一走 .NET，PS2 也没有 Invoke-WebRequest）
function Get-HttpText([string]$url, $headers, [int]$timeoutSec, [switch]$Quiet) {
    # 外部 HTTPS 请求（公网 IP 探测等）走 TLS1.2：PS5.1 默认不协商，直接请求会失败
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $timeoutSec) { $timeoutSec = 5 }
    $req = [System.Net.HttpWebRequest]::Create($url)
    # 只有本机/局域网探测才绕过系统代理；公网请求继续走用户代理，
    # 否则 Clash/V2Ray 开着时直连公网会失败（体检、更新检查都会误报）。
    try {
        $h = ([Uri]$url).Host.ToLowerInvariant()
        $isLocal = ($h -eq 'localhost' -or $h -eq '127.0.0.1' -or $h -eq '::1' -or
            $h -match '^10\.' -or $h -match '^192\.168\.' -or $h -match '^172\.(1[6-9]|2[0-9]|3[0-1])\.')
        if ($isLocal) { $req.Proxy = $null }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 限制自动跳转与响应体，避免恶意/故障端点把装载器拖死或读进超大内容。
    try { $req.MaximumAutomaticRedirections = 3 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { $req.MaximumResponseHeadersLength = 64 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # PS2 里 [HttpWebRequest]::Create 返回的是 WebRequest，ReadTimeout 不一定存在，统一只设 Timeout
    try { $req.Timeout = $timeoutSec * 1000 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { $req.ReadWriteTimeout = $timeoutSec * 1000 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { $req.UserAgent = 'DIY-AI-Loader' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($headers) {
        foreach ($k in $headers.Keys) {
            try { $req.Headers.Set([string]$k, [string]$headers[$k]) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    }
    $resp = $null
    try { $resp = $req.GetResponse() }
    catch { if (-not $Quiet) { try { Write-StartLog ('HTTP 请求失败：' + $url + ' / ' + $_.Exception.Message) } catch {} }; throw }
    try {
        $maxBytes = $script:ContractReqBytes
        if ($resp.ContentLength -gt $maxBytes) { throw ('响应体过大：' + $resp.ContentLength + ' 字节') }
        # C-27：按原始字节口径读取并截断（字符口径在多字节 UTF-8 下会少算字节），读完再统一解码。
        $stream = $resp.GetResponseStream()
        $ms = New-Object IO.MemoryStream
        $bufB = New-Object byte[] 8192
        $totalB = 0
        while ($true) {
            $n = $stream.Read($bufB, 0, $bufB.Length)
            if ($n -le 0) { break }
            $totalB += $n
            if ($totalB -gt $maxBytes) { throw '响应体超过 8MB，已中止' }
            $ms.Write($bufB, 0, $n)
        }
        return (New-Object Text.UTF8Encoding($false)).GetString($ms.ToArray())
    } finally { $resp.Close() }
}
function Get-ApiJson([string]$url, $headers, [int]$timeoutSec, [switch]$Quiet) {
    try {
        return (ConvertFrom-JsonCompat (Get-HttpText $url $headers $timeoutSec -Quiet:$Quiet))
    } catch {
        if (-not $Quiet) { try { Write-StartLog ('接口 JSON 解析失败：' + $url + ' / ' + $_.Exception.Message) } catch { } }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        throw
    }
}

# 广告位：拉取控制台配置并落到界面。远程不可用 / 解析失败时沿用本机上一次成功缓存；
# 连缓存也没有则 fail-closed（隐藏），绝不内置广告素材。
# 控制台下发 JSON 约定：{ "enabled": bool, "mode": "one"|"two", "slots": [{ "text": "文案", "url": "https://…" }, ...] }（兼容旧版单槽 text/url）
# 把当前生效的槽位与 SDK 位 ID 映射写一份 ad-sdk.json 到安装目录：
# WebView2 页面 / 外部广告 SDK 外壳直接读这个文件即可，不用自己解析 /api/loader-ad。
# 单槽时只输出槽位一（unitId 用 A），双槽时输出两条（A、B 各一），随 60 秒刷新一起变。
function Export-AdSdkConfig {
    try {
        $c = $script:AdConfig
        $sdk = $script:AdSdkConfig
        $on = ($null -ne $c) -and [bool]$c.enabled
        $mode = 'one'
        if ($c -and -not [string]::IsNullOrWhiteSpace([string]$c.mode)) { $mode = [string]$c.mode }
        if ($mode -ne 'two') { $mode = 'one' }
        $sdkB = $script:AdSdkConfigB
        $ownB = $false
        if ($sdkB) {
            $ownB = (-not [string]::IsNullOrWhiteSpace([string]$sdkB.sdk)) -or (-not [string]::IsNullOrWhiteSpace([string]$sdkB.appId)) -or (-not [string]::IsNullOrWhiteSpace([string]$sdkB.adUnitId))
        }
        $unitA = ''
        $unitB = ''
        if ($sdk) {
            $unitA = [string]$sdk.adUnitIdA
            if ([string]::IsNullOrWhiteSpace($unitA)) { $unitA = [string]$sdk.adUnitId }
            $unitB = [string]$sdk.adUnitIdB
        }
        if ($ownB) { $unitB = [string]$sdkB.adUnitId }
        $slotList = @()
        if ($on -and ($c.slots -is [System.Collections.IList])) {
            $i = 0
            foreach ($s in $c.slots) {
                if ($i -ge 2) { break }
                if ($i -eq 1 -and $mode -ne 'two') { break }
                $u = ''
                $slotSdk = $null
                if ($i -eq 0) { $u = $unitA } else { $u = $unitB }
                if (($i -eq 1) -and $ownB) {
                    $slotSdk = [pscustomobject]@{
                        enabled = [bool]$sdkB.enabled
                        name = [string]$sdkB.sdk
                        version = [string]$sdkB.sdkVersion
                        appId = [string]$sdkB.appId
                        initClass = [string]$sdkB.initClass
                        sdkUrl = [string]$sdkB.sdkUrl
                        testMode = [bool]$sdkB.testMode
                        unitId = $u
                        source = 'own'
                    }
                } else {
                    $slotSdk = [pscustomobject]@{
                        enabled = [bool]($sdk -and $sdk.enabled)
                        name = $(if ($sdk) { [string]$sdk.sdk } else { '' })
                        version = $(if ($sdk) { [string]$sdk.sdkVersion } else { '' })
                        appId = $(if ($sdk) { [string]$sdk.appId } else { '' })
                        initClass = $(if ($sdk) { [string]$sdk.initClass } else { '' })
                        sdkUrl = $(if ($sdk) { [string]$sdk.sdkUrl } else { '' })
                        testMode = [bool]($sdk -and $sdk.testMode)
                        unitId = $u
                        source = 'inherit'
                    }
                }
                $slotList += [pscustomobject]@{ index = ($i + 1); text = [string]$s.text; url = [string]$s.url; webUrl = [string]$s.webUrl; unitId = $u; sdk = $slotSdk }
                $i++
            }
        }
        $out = [pscustomobject]@{
            enabled = $on
            mode = $mode
            slots = $slotList
            sdk = [pscustomobject]@{
                enabled = [bool]($sdk -and $sdk.enabled)
                name = $(if ($sdk) { [string]$sdk.sdk } else { '' })
                version = $(if ($sdk) { [string]$sdk.sdkVersion } else { '' })
                appId = $(if ($sdk) { [string]$sdk.appId } else { '' })
                initClass = $(if ($sdk) { [string]$sdk.initClass } else { '' })
                sdkUrl = $(if ($sdk) { [string]$sdk.sdkUrl } else { '' })
                testMode = [bool]($sdk -and $sdk.testMode)
                units = @(
                    [pscustomobject]@{ index = 1; unitId = $unitA },
                    [pscustomobject]@{ index = 2; unitId = $unitB }
                )
            }
            slotTwoOwnSdk = $ownB
            updatedAt = (Get-Date).ToString('s')
        }
        $json = $out | ConvertTo-Json -Depth 8
        [System.IO.File]::WriteAllText((Join-Path $script:AppDir 'ad-sdk.json'), $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

function Update-AdSlot {
    param([string]$PreloadedJson = $null, [switch]$UsePreloaded)
    try {
        if ($UsePreloaded) {
            # 启动预热：网络拉取已在后台任务完成，这里只解析并落界面（空/非法响应走下方缓存兜底）
            if ([string]::IsNullOrWhiteSpace($PreloadedJson)) { throw '空响应' }
            $cfg = ConvertFrom-JsonCompat $PreloadedJson
            if ($null -eq $cfg) { throw '空响应' }
        } else {
            # 20261216（第八轮）：加时间戳 cache-buster + no-cache 头 —— 后台改完图片/链接后，下一次 60 秒轮询必定拿新配置，
            # 避免 CDN/代理/本机任何一层把旧 /api/loader-ad 缓存住导致「后台更新了装载器不更新」
            $adUrlNow = $script:AdConfigUrl + $(if ($script:AdConfigUrl -match '\?') { '&' } else { '?' }) + 't=' + [string][DateTime]::Now.Ticks
            $cfg = Get-ApiJson $adUrlNow @{ 'Cache-Control' = 'no-cache'; 'Pragma' = 'no-cache' } 6
            if ($null -eq $cfg) { throw '空响应' }
        }
        $script:AdConfig = $cfg
        # 广告流 SDK 参数（供应商 / 版本 / 应用 ID / 初始化类 / 位 ID）随配置下发：
        # 内置层仍是原生文案槽位，插件层拿到这段即可初始化第三方广告 SDK。
        try {
            $script:AdSdkConfigB = $cfg.sdkB
            if ($cfg.sdk) {
                $script:AdSdkConfig = $cfg.sdk
                $unitA = [string]$cfg.sdk.adUnitIdA
                if ([string]::IsNullOrWhiteSpace($unitA)) { $unitA = [string]$cfg.sdk.adUnitId }
                $unitB = [string]$cfg.sdk.adUnitIdB
                $modeTxt = [string]$cfg.mode
                if ([string]::IsNullOrWhiteSpace($modeTxt)) { $modeTxt = 'one' }
                $bName = ''
                if ($cfg.sdkB) { $bName = [string]$cfg.sdkB.sdk }
                $bTxt = ''
                if ($bName) { $bTxt = '（槽位二独立 ' + $bName + ' · 位 ID=' + [string]$cfg.sdkB.adUnitId + '）' }
                $unitTxt = if ($modeTxt -eq 'two') { ('位 ID A=' + $unitA + ' · B=' + $unitB + $bTxt) } else { ('位 ID=' + $unitA) }
                Write-StartLog ('广告流 SDK：' + [string]$cfg.sdk.sdk + ' ' + [string]$cfg.sdk.sdkVersion + ' · 启用=' + [string]$cfg.sdk.enabled + ' · ' + $modeTxt + ' · ' + $unitTxt)
            }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { $cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:AdCacheFile -Encoding UTF8 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    } catch {
        # 远程不可达：读最后一次成功缓存兜底；都没有则清空配置
        $fallback = $null
        try {
            if (Test-Path -LiteralPath $script:AdCacheFile) {
                $fallback = ConvertFrom-JsonCompat (Get-Content -LiteralPath $script:AdCacheFile -Raw -Encoding UTF8)
            }
        } catch { $fallback = $null }
        if ($null -ne $fallback) { $script:AdConfig = $fallback } else { $script:AdConfig = $null }
        # 远程不可达一律静默：不弹窗、不写日志噪音，落到界面后按 fail-closed 隐藏
    }
    # 无论远程成败都落到界面（预览分支优先；非预览按配置 fail-closed）
    Apply-AdSlot
    Export-AdSdkConfig
    # 状态只在变化时写一条：下次「不显示广告」能直接从日志判断是后台关了还是槽位空
    try {
        $cc = $script:AdConfig
        $sum = '广告位：启用=' + [string][bool]($cc -and $cc.enabled)
        $sum += ' · 模式=' + [string]($(if ($cc) { $cc.mode } else { '' }))
        $n = 0
        $web = 0
        if ($cc -and ($cc.slots -is [System.Collections.IList])) {
            foreach ($s in $cc.slots) {
                $n++
                if (-not [string]::IsNullOrWhiteSpace([string]$s.webUrl)) { $web++ }
            }
        }
        try {
            if ($cc -and $cc.PSObject.Properties['imageBanner'] -and $cc.imageBanner) {
                $ibx = $cc.imageBanner
                $sum += ' · imageBanner=' + [string][bool]$ibx.enabled + '(' + [string]@($ibx.slides).Count + ')'
            }
        } catch { }
        $sum += (' · 槽位=' + $n + '（H5 广告位 ' + $web + '）')

        if ($script:AdLogState -ne $sum) {
            $script:AdLogState = $sum
            Write-StartLog $sum
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
