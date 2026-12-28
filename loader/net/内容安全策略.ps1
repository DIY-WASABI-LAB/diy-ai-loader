# ---------- PC 侧 A3-229：运行期拼精确 CSP ----------
function Get-RemoteIngressPorts {
    $ports = New-Object Collections.Generic.List[int]
    $bad = New-Object Collections.Generic.List[string]
    $libPort = 0
    try { $libPort = [int](Get-LibEffectivePort) } catch { $libPort = 0 }
    if ($libPort -ge 1 -and $libPort -le 65535) { $ports.Add($libPort) }
    elseif ($libPort -ne 0) { $bad.Add('lib=' + [string]$libPort) }
    try {
        foreach ($s in @($script:Slots)) {
            if (-not $s) { continue }
            $p = 0
            try { $p = [int](Get-SlotPortOf $s) } catch { $p = 0 }
            if ($p -ge 1 -and $p -le 65535) { if (-not $ports.Contains($p)) { $ports.Add($p) } }
            elseif ($p -ne 0) { $bad.Add('slot=' + [string]$p) }
        }
    } catch { }
    if ($bad.Count -gt 0) {
        try { Write-LibLog ('[csp] 忽略非法端口，回退只允许 self：' + ($bad -join ',')) } catch { }
    }
    return $ports.ToArray()
}

function Get-RemoteCsp([string]$meta, [int[]]$ports) {
    $csp = [string]$meta
    if (-not $csp) { $csp = "default-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'self'" }
    $m = [regex]::Match($csp, '(?i)connect-src([^;]*)')
    if (-not $m.Success) { return ($csp.TrimEnd(';', ' ') + "; connect-src 'self'") }
    $tokens = @($m.Groups[1].Value.Trim() -split '\s+' | Where-Object { $_ })
    $kept = @($tokens | Where-Object { $_ -notmatch ':\*$' })
    if (-not ($kept -contains "'self'")) { $kept = @("'self'") + $kept }
    $extra = @()
    foreach ($p in @($ports)) {
        if ($p -lt 1 -or $p -gt 65535) { continue }
        # 20261227 信令自查：线上只允许 wss/https；本机仅保留回环 http（本地书库/模型端口），不再放开任何 ws:// 明文
        $extra += ('http://127.0.0.1:' + $p)
    }
    $final = (@($kept) + @($extra | Select-Object -Unique)) -join ' '
    return [regex]::Replace($csp, '(?i)connect-src([^;]*)', ('connect-src ' + $final))
}

# 站点标题：ini 键「站点标题」可覆盖，读不到/为空用默认；不抛异常
function Get-LibTitle {
    $t = ''
    try { $t = ([string](Get-IniValue '站点标题')).Trim() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $t) { $t = '本地书库' }
    return $t
}
# 离线库本地 HTTP 端口：只读 <库根>\离线库设置.ini 的「端口」，缺省/非法返回 0（不上来写死 8765）
function Get-LibPort {
    $lr = Get-LibRoot
    if (-not $lr) { return 0 }
    $ini = Join-Path $lr '离线库设置.ini'
    $n = 0
    try {
        foreach ($ln in [IO.File]::ReadAllLines($ini, [Text.Encoding]::UTF8)) {
            $s = $ln.TrimStart([char]0xFEFF).Trim()
            if (-not $s -or $s[0] -eq '#' -or $s[0] -eq ';') { continue }
            $i = $s.IndexOf('=')
            if ($i -lt 1) { continue }
            if ($s.Substring(0, $i).Trim().ToLowerInvariant() -notin @('端口', 'port')) { continue }
            $v = $s.Substring($i + 1).Trim()
            if ($v -match '^\s*\d{1,5}\s*$') { $n = [int]$v.Trim(); break }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($n -lt 1 -or $n -gt 65535) { return 0 }
    return $n
}
# 本地预览地址：根目录或端口读不到就返回空串，不展示、不拼写死端口
function Get-LibLocalUrl {
    $lr = Get-LibRoot
    $p = Get-LibPort
    if (-not $lr -or $p -lt 1) { return '' }
    return ('http://127.0.0.1:' + [string]$p + '/site/index.html')
}

