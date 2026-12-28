# ---------- 设置读写 ----------
# ini 用「文件时间戳 + 内存里那份哈希表」缓存：原来每读一个键就 Get-Content 整个文件，
# 右侧 4 张卡片每轮要读十几次，是界面发卡的主要原因之一。
$script:IniCache = @{}
$script:IniWarned = @{}
function Get-IniMap([string]$path) {
    $stamp = 'x'
    $txt = ''
    try {
        # 用内容 SHA256 做缓存键：只比长度+mtime 时，同长度改写且时间戳被保留会读到旧配置。
        $bytes = [IO.File]::ReadAllBytes($path)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stamp = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
        $txt = (New-Object Text.UTF8Encoding($false)).GetString($bytes)
    } catch { return @{} }
    $c = $script:IniCache[$path]
    if ($c -and $c.Stamp -eq $stamp) { return $c.Map }
    $map = @{}
    $badLines = @()
    $dupKeys = @()
    try {
        # BOM 必须剥掉：显式传编码的 ReadAllText 不会去掉 U+FEFF，老版本写盘带了 BOM，
        # 第一行的键名就变成「﻿地址0」，Get-IniValue 永远读不到（地址0/显存占比/装载源 全中招）
        if ($txt.Length -gt 0 -and [int][char]$txt[0] -eq 65279) { $txt = $txt.Substring(1) }
        $ln = 0
        foreach ($l in ($txt -split "`r?`n")) {
            $ln++
            if (-not $l.Trim()) { continue }
            # R5-W4-N08：允许 ini 里以 # / ; 开头的注释行（ benign 跳过，不计入格式问题告警）。
            if ($l.TrimStart().StartsWith('#') -or $l.TrimStart().StartsWith(';')) { continue }
            $i = $l.IndexOf('=')
            if ($i -gt 0) {
                $k = $l.Substring(0,$i).Trim()
                if ($map.ContainsKey($k)) { $dupKeys += $k; continue }   # 重复键保留第一次出现的值
                # C-12：值统一首尾去空白（原来只 TrimStart，尾部空白/回车会带进去）；不剥行内注释，避免误伤含 # 的 URL/密钥。
                $map[$k] = $l.Substring($i+1).Trim()
            } else {
                $badLines += $ln
            }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (($badLines.Count -gt 0 -or $dupKeys.Count -gt 0) -and -not $script:IniWarned.ContainsKey($path)) {
        $script:IniWarned[$path] = $true
        $msg = '配置文件格式问题：' + [IO.Path]::GetFileName($path)
        if ($badLines.Count) { $msg += '；第 ' + (($badLines | Select-Object -First 5) -join '、') + ' 行没有等号，已跳过' }
        if ($dupKeys.Count) { $msg += '；重复键 ' + (($dupKeys | Select-Object -First 5) -join '、') + ' 保留第一次的值' }
        try { Write-StartLog $msg } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $script:IniCache[$path] = [pscustomobject]@{ Stamp = $stamp; Map = $map }
    return $map
}
# 20261215（模型4·API接入口）：密封键名判定收在一处。
# 以前只有字面量「API密钥」走 DPAPI；槽位4 的三条 API 配置各有自己的 Key（API1密钥…API3密钥），
# 不一起纳入就会明文落盘，与「Key 不得明文落盘、不得进日志」直接冲突。
# 认 API密钥、API1..API9密钥、中继密码、远程Key 四种形态，其它键一律按普通文本处理（不密封、不解密）。
# 20261227 信令自查：房间 Key（远程Key）不得明文落盘，与 API 密钥同一套 DPAPI 密封。
function Test-SecretIniKey([string]$key) {
    if ([string]::IsNullOrEmpty($key)) { return $false }
    return ($key -match '^API密钥$' -or $key -match '^API[1-9]密钥$' -or $key -match '^中继密码$' -or $key -match '^远程Key$')
}
function Get-IniValue([string]$key) {
    if (-not (Test-Path -LiteralPath $IniPath)) { return '' }
    $map = Get-IniMap $IniPath
    if ($map.ContainsKey($key)) {
        # 20261215 修复（P2）：密钥类键走 DPAPI 密封读取；dpapi:/plain: 前缀按 Unprotect-Secret 解，无前缀按明文（老配置兼容）。
        # 20261215（模型4·API接入口）：判定从字面量「API密钥」扩到 Test-SecretIniKey，覆盖 API1..3密钥。
        if (Test-SecretIniKey $key) { return Unprotect-Secret ([string]$map[$key]) }
        return $map[$key]
    }
    return ''
}
# 离线库根目录：ini 键「离线库目录」可覆盖默认路径；未配置或目录不存在一律返回空串，不抛异常
function Get-LibRoot {
    $root = ''
    try { $root = ([string](Get-IniValue '离线库目录')).Trim() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($root) { try { if (Test-Path -LiteralPath $root) { return $root } } catch {} }
    # 未配置时默认只指向装载器自身目录下的 本地书库\（一体打包）；不兜底任何外部固定目录。都不存在返回空串。
    $cand = Join-Path $script:AppDir '本地书库'
    try { if (Test-Path -LiteralPath $cand) { return $cand } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return ''
}
# A3-171：对端转发读库开关（ini 键「允许对端读离线库」，默认开）。只影响转发入口，不影响本机页面直连。
function Get-LibForwardAllowed {
    $v = ''
    try { $v = ([string](Get-IniValue '允许对端读离线库')).Trim().ToLowerInvariant() } catch { }
    if (-not $v) { return $true }
    if ($v -in @('0', 'false', 'off', 'no', '否', '关闭')) { return $false }
    return $true
}
