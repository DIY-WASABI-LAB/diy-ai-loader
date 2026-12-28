# ---------- 批次 4.6：设备专属号（24 位 base32，CSPRNG；本机持久化，包内无共享密钥） ----------
# 算法与手机网页端一致：15 字节（120 bit）密码学随机数，按 5 bit 一组编码为 base32（A-Z2-7）取前 24 字符。
function Get-DeviceIdPath {
    return (Join-Path $script:RuntimeDataDir 'device_id.json')
}

function New-DeviceId {
    $cs = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'
    $rng = $null
    try { $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider } catch { $rng = $null }
    if (-not $rng) { throw '无法初始化密码学随机数生成器' }
    $buf = New-Object byte[] 15
    try { $rng.GetBytes($buf) } finally { try { $rng.Dispose() } catch {} }
    $out = New-Object System.Text.StringBuilder 24
    $bitBuf = 0
    $bits = 0
    foreach ($b in $buf) {
        $bitBuf = ($bitBuf -shl 8) -bor $b
        $bits += 8
        while ($bits -ge 5) {
            $bits -= 5
            $idx = ($bitBuf -shr $bits) -band 31
            [void]$out.Append($cs[$idx])
        }
    }
    return $out.ToString().Substring(0, 24)
}

function Ensure-DeviceId {
    $dir = $script:RuntimeDataDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $path = Get-DeviceIdPath
    if (Test-Path -LiteralPath $path) {
        try {
            $old = ConvertFrom-JsonCompat ([IO.File]::ReadAllText($path))
            $did = [string]$old.deviceId
            if (($null -ne $old.schema) -and ([int]$old.schema -eq 1) -and $did -match '^[A-Z2-7]{24}$') { return $did }
        } catch { }
    }
    $did = New-DeviceId
    $created = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    $obj = [ordered]@{ deviceId = $did; created = $created; schema = 1 }
    try {
        [IO.File]::WriteAllText($path, (ConvertTo-Json $obj -Compress -Depth 4), (New-Object Text.UTF8Encoding($false)))
    } catch {
        try { Write-StartLog ('专属号落盘失败：' + $_.Exception.Message) } catch { }
    }
    return $did
}

function Write-DeviceId([string]$did) {
    $did = ([string]$did).Trim().ToUpper()
    if ($did -notmatch '^[A-Z2-7]{24}$') { return $false }
    $dir = $script:RuntimeDataDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $created = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    # 覆盖导入时保留原 created：号是身份，不因重新写入而重置生成时间。
    $path = Get-DeviceIdPath
    if (Test-Path -LiteralPath $path) {
        try {
            $old = ConvertFrom-JsonCompat ([IO.File]::ReadAllText($path))
            if ($old.created) { $created = [int64]$old.created }
        } catch { }
    }
    $obj = [ordered]@{ deviceId = $did; created = $created; schema = 1 }
    [IO.File]::WriteAllText($path, (ConvertTo-Json $obj -Compress -Depth 4), (New-Object Text.UTF8Encoding($false)))
    return $true
}

# ---------- 本机配置密钥密封（DPAPI）：API 密钥等敏感值 ----------
# 20261227：按用户口径 TURN 中继已整体删除（不作为保底），不再读写「中继地址/端口/传输/用户/密码」这些 ini 键，也不再向页面下发 relay 配置。
$script:SecretFallbackWarned = $false
function Protect-Secret([string]$s) {
    if (-not $s) { return '' }
    # 幂等保护：已是密封前缀（dpapi:/plain:）直接原样返回，避免通用写入路径对显式密封值二次加密。
    if ($s.StartsWith('dpapi:') -or $s.StartsWith('plain:')) { return $s }
    try {
        Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
        $bytes = [Text.Encoding]::UTF8.GetBytes($s)
        $enc = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        return ('dpapi:' + [Convert]::ToBase64String($enc))
    } catch {
        # 极少数精简系统没有 DPAPI：退回带前缀的明文，至少不丢用户配置；
        # 读取端同时兼容旧的无前缀明文。告警不写密钥值，仅记异常类别与降级事实。
        if (-not $script:SecretFallbackWarned) {
            $script:SecretFallbackWarned = $true
            try { Write-StartLog ('【降级风险警告】当前用户环境 DPAPI 不可用，API 密钥等敏感值将以明文降级写入本机配置与备份；请勿将配置或备份随包分发，并在支持 DPAPI 的用户环境登录后重设凭据。异常类别：' + $_.Exception.GetType().Name) } catch { }
        }
        return ('plain:' + $s)
    }
}
function Unprotect-Secret([string]$s) {
    if (-not $s) { return '' }
    if ($s.StartsWith('dpapi:')) {
        try {
            Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
            $enc = [Convert]::FromBase64String($s.Substring(6))
            $bytes = [Security.Cryptography.ProtectedData]::Unprotect($enc, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
            return [Text.Encoding]::UTF8.GetString($bytes)
        } catch {
            # C-30：DPAPI 解密失败给降级告警，不静默返回空值。
            try { Write-StartLog '密钥 DPAPI 解密失败：已按空值降级，请在界面重新填写该密钥' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            return ''
        }
    }
    if ($s.StartsWith('plain:')) { return $s.Substring(6) }
    return $s
}
function Get-RelayConfig {
    # 20261227：TURN 中继已整体删除（用户口径：删除中继、不作为保底），保留空函数名仅防旧调用点误报，恒返回 $null。
    return $null
}

# 20261227 信令自查：配置备份（配置备份\*.bak 及根目录旧 .bak）里的明文敏感值同样要密封，
# 否则迁移前自动生成的历史备份会把房间 Key/API 密钥以明文留在磁盘上。
function Protect-IniBackupSecrets([string]$path, [string[]]$keys) {
    if ($script:ReadOnlyCheck) { return }
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    try {
        $txt = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        if ($txt.Length -gt 0 -and [int][char]$txt[0] -eq 0xFEFF) { $txt = $txt.Substring(1) }
        $nl = if ($txt -match "`r`n") { "`r`n" } else { "`n" }
        $lines = $txt -split "`r?`n"
        $changed = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $l = [string]$lines[$i]
            $j = $l.IndexOf('=')
            if ($j -le 0) { continue }
            $k = $l.Substring(0, $j).Trim()
            if ($keys -notcontains $k) { continue }
            $v = $l.Substring($j + 1).Trim()
            if (-not $v -or $v.StartsWith('dpapi:') -or $v.StartsWith('plain:')) { continue }
            $lines[$i] = $k + '=' + (Protect-Secret $v)
            $changed = $true
        }
        if ($changed) {
            [IO.File]::WriteAllText($path, ($lines -join $nl), (New-Object Text.UTF8Encoding($false)))
            try { Write-StartLog ('配置备份中的明文敏感值已迁移为密封形式：' + [IO.Path]::GetFileName($path)) } catch { }
        }
    } catch {
        try { Write-StartLog ('配置备份密封迁移失败：' + [IO.Path]::GetFileName($path) + '；' + $_.Exception.Message) } catch { }
    }
}

# 20261215 修复（P2）：一次性迁移——老 ini 里写明文 API密钥 的，启动时自动改写成密封形式（dpapi:；DPAPI 不可用时 plain:）。
# 只在能写回时改写；写失败保持明文并记日志，不阻断启动。密封形式（dpapi:/plain:）与空值不重复处理。
function Migrate-ApiKeySeal {
    $targets = @()
    if (Test-Path -LiteralPath $IniPath) { $targets += [pscustomobject]@{ Path = $IniPath; Slot = $null } }
    foreach ($s0 in @($script:Slots)) {
        if ($s0 -and (Test-Path -LiteralPath $s0.IniPath)) { $targets += [pscustomobject]@{ Path = $s0.IniPath; Slot = $s0 } }
    }
    # 20261215（模型4·API接入口）：迁移面从单键「API密钥」扩到「API密钥 + API1..3密钥」。
    # 不扩的话槽位4 里 3 条线上大模型 API 的 Key 会以明文躺在 槽位设置.ini 里。
    $sealKeys = @('API密钥','API1密钥','API2密钥','API3密钥','远程Key')   # 20261227：中继已删除，不再迁移密封 中继密码；信令自查把房间 Key 纳入 DPAPI 密封
    foreach ($t in $targets) {
        foreach ($sk in $sealKeys) {
        try {
            $map = Get-IniMap $t.Path
            if (-not $map.ContainsKey($sk)) { continue }
            $raw = [string]$map[$sk]
            if ($raw.StartsWith('dpapi:') -or $raw.StartsWith('plain:') -or [string]::IsNullOrWhiteSpace($raw)) { continue }
            if ($t.Slot) { Set-SlotIni $t.Slot $sk $raw } else { Set-IniValue $sk $raw }
            try { Write-StartLog ($sk + ' 已由明文迁移为密封形式：' + [IO.Path]::GetFileName($t.Path)) } catch { }
        } catch {
            try { Write-StartLog ($sk + ' 明文迁移失败，保持明文：' + $t.Path + '；' + $_.Exception.Message) } catch { }
        }
        }
    }
    # 20261227 信令自查：同步清洗历史配置备份（配置备份\*.bak、根/槽位 ini 的 .bak），明文统一改密封
    try {
        $bakTargets = New-Object Collections.Generic.List[string]
        $bakTargets.Add($IniPath + '.bak')
        foreach ($s0 in @($script:Slots)) {
            if ($s0 -and $s0.IniPath) { $bakTargets.Add([string]$s0.IniPath + '.bak') }
        }
        $bd = Join-Path $script:AppDir '配置备份'
        if (Test-Path -LiteralPath $bd) {
            foreach ($bf in @(Get-ChildItem -LiteralPath $bd -Filter '*.bak' -File -ErrorAction SilentlyContinue)) { $bakTargets.Add($bf.FullName) }
        }
        foreach ($bt in @($bakTargets | Select-Object -Unique)) { Protect-IniBackupSecrets $bt $sealKeys }
    } catch { try { Write-StartLog ('配置备份清洗异常：' + $_.Exception.Message) } catch { } }
}
Migrate-ApiKeySeal

# ---------- 我在房间里的名字（显示名） ----------
# 名字不进信令、不受 ROOM_RE 限制：只在端点之间走 P2P 数据通道互传，所以中文/空格都行。
# 留空 = 对端看到的就是设备 ID / peerId（仅作展示，不作信任依据；信任只认名字）。
function Clean-PeerName([string]$n) {
    $n = ([string]$n).Trim()
    if ($n) { $n = [regex]::Replace($n, '[\x00-\x1F\x7F]', '') }
    if ($n.Length -gt 20) { $n = $n.Substring(0, 20) }
    return $n
}
function Get-RemoteName {
    $v = ''
    try { $v = [string](Get-IniValue '我的名字') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $v = Clean-PeerName $v
    # ini 留空时兜底用计算机名（截 20 字），保证对端能看到一个可识别的名字；
    # 首次启动的写回落在 Open-RemoteView 初始化分支里（Set-RemoteName 同步落 ini 并下发页面）。
    if (-not $v) { $v = Clean-PeerName ([string]$env:COMPUTERNAME) }
    return $v
}
function Set-RemoteName([string]$n) {
    $n = Clean-PeerName $n
    $script:RemoteName = $n
    try { Set-IniValue '我的名字' $n } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Post-RemoteMessage ([pscustomobject]@{ type = 'name'; name = $n }) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $n
}

function Send-RemoteConfig {
    if (-not $script:WV) { return }
    $action = 'join'
    try { if ($script:RemoteAction) { $action = ([string]$script:RemoteAction).ToLower() } } catch { }
    if ($action -ne 'create') { $action = 'join' }
    $room = ''
    $key = ''
    # 没点「加入房间/创建房间」就不下发房间：页面收到空房间只会断开/待机，不会去打公网信令
    if ($script:RemoteWanted) {
        if ($action -eq 'join') {
            try { $room = ([string]$txtRoom.Text).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        try { $key = ([string]$txtRemoteKey.Text).Trim().ToUpper() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $relayCfg = $null   # 20261227：TURN 中继已整体删除，配置消息不再携带 relay
    Post-RemoteMessage ([pscustomobject]@{
        type     = 'config'
        action   = $action
        room     = $room
        key      = $key
        # 只下代号（''=自动 / l1）；endpoint 留给页面按代号取，不在界面出现
        epLine   = [string]$script:RemoteLineId
        peerId   = [string]$script:RemotePeerId
        name     = (Get-RemoteName)
        # 4.6：权威专属号由宿主生成并持久化；页面 localStorage 仅作缓存镜像，不是第二权威。
        deviceId = (Ensure-DeviceId)
        libRoot  = (Get-LibRoot)
        libTitle = (Get-LibTitle)
        libEntry = '/lib/'
        libLocalUrl = (Get-LibLocalUrl)
    })
    try { Update-LibSiteLabel } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($action -eq 'create') { Set-RemoteState '正在创建房间（信令服务器分配房间号）…' 'wait' }
    elseif ($room) { Set-RemoteState ('已下发房间 ' + $room + '（' + (Get-RemoteLineLabel $script:RemoteLineId) + '），等待信令…') 'wait' }
    elseif ($script:RemoteWanted) { Set-RemoteState '房间号为空，未连接' 'bad' }
    else { Set-RemoteState '未连接（创建房间或加入房间后连接）' '' }
}

# ---------- 设备信任白名单（v5 起同房间自动互通，以下仅保留对旧页面 trust-set 指令的落盘兼容） ----------
# 界面已不再提供白名单输入框和列表；对端列表由 Update-PeerUI 直接渲染。
# 历史 ini 里的 srv- 会话号 / 设备号条目原样保留不删（便于回滚与人工核对），不参与任何放行判定。
# peerId 公开可见、可被同房间对端自称，从不用作身份凭据。
# 右侧已连接对端：按 RemotePeers / 名字回填展示（v5 起同房间自动互通，不提供逐台信任按键）
function Update-PeerUI {
    try {
        if (-not $script:pnlPeers) { return }
        $pnl = $script:pnlPeers
        $pnl.SuspendLayout()
        foreach ($c in @($pnl.Controls)) { try { $c.Dispose() } catch {} }
        $pnl.Controls.Clear()
        $peers = @($script:RemotePeers)
        if ($peers.Count -eq 0) {
            $empty = [Windows.Forms.Label]::new()
            $empty.Text = '暂无已连接对端'
            $empty.Location = [Drawing.Point]::new(10, 0)
            $empty.Size = [Drawing.Size]::new(240, 32)
            $empty.ForeColor = $C_HINT
            $empty.TextAlign = [Drawing.ContentAlignment]::MiddleLeft
            $empty.BackColor = [Drawing.Color]::Transparent
            $empty.Font = Get-UiFontRole 'Body'
            $pnl.Controls.Add($empty)
        }
        foreach ($pid0 in $peers) {
            $pid0 = ([string]$pid0).Trim().ToUpper()
            if (-not $pid0) { continue }
            $nm = ''; try { $nm = [string]$script:RemotePeerNames[$pid0] } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $did = ''; try { $did = [string]$script:RemotePeerDevices[$pid0] } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            # 行文案以名字为主，peerId 留作核对；不再用 8 位设备号前缀占主文案。
            $label = $(if ($nm) { $nm + ' · ' + $pid0 } else { $pid0 })

            $row = [Windows.Forms.Panel]::new()
            $row.Dock = [Windows.Forms.DockStyle]::Top
            $row.Height = 32
            $row.Width = $pnl.ClientSize.Width
            $row.BackColor = [Drawing.Color]::Transparent

            $lbl = [Windows.Forms.Label]::new()
            $lbl.Text = $label
            $lbl.Location = [Drawing.Point]::new(10, 0)
            $lbl.Size = [Drawing.Size]::new([Math]::Max(60, $row.Width - 20), 32)
            $lbl.Font = Get-UiFontRole 'Body'
            $lbl.ForeColor = $C_TEXT
            $lbl.TextAlign = [Drawing.ContentAlignment]::MiddleLeft
            $lbl.BackColor = [Drawing.Color]::Transparent

            $row.Controls.Add($lbl)
            $pnl.Controls.Add($row)
            $row.BringToFront()
        }
        $pnl.ResumeLayout()
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
function Get-DeviceTrustList {
    $v = ''
    try { $v = [string](Get-IniValue '设备白名单') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $out = @()
    # 条目之间只用逗号/分号分隔；不能按空白切分，否则带空格的对端名字（如 UA 机型名）会被切断成多条。
    foreach ($x in ($v -split '[,;，；]+')) {
        $u = $x.Trim().ToLower()
        if ($u -match '^[a-z0-9\-_. \u4e00-\u9fa5]{1,64}$') { $out += $u }
    }
    return @($out | Sort-Object -Unique)
}
function Set-DeviceTrustList($list) {
    $u = @($list | ForEach-Object { ([string]$_).Trim().ToLower() } | Where-Object { $_ -match '^[a-z0-9\-_. \u4e00-\u9fa5]{1,64}$' } | Sort-Object -Unique)
    try { Set-IniValue '设备白名单' ($u -join ',') } catch { try { Write-StartLog ('设备白名单落盘失败：' + $_.Exception.Message) } catch {} }
    return $u
}
# L-089：白名单读-改-写串行化锁。页面信任回调、托盘/界面按钮、远程指令可能并发改同一名单，
# 未加锁时两次 Get 拿到同一旧表、各自写回，后写覆盖先写（静默丢条目）。所有 Add/Remove 在同一把锁内完成。
$script:TrustLock = [Object]::new()
function Add-TrustDevice([string]$did) {
    $did = ([string]$did).Trim().ToLower()
    if ($did -notmatch '^[a-z0-9\-_. \u4e00-\u9fa5]{1,64}$') { return $false }
    [Threading.Monitor]::Enter($script:TrustLock)
    try {
        $l = @(Get-DeviceTrustList)
        if ($l -contains $did) { return $false }
        $l += $did
        [void](Set-DeviceTrustList $l)
        return $true
    } finally { [Threading.Monitor]::Exit($script:TrustLock) }
}
function Remove-TrustDevice([string]$did) {
    $did = ([string]$did).Trim().ToLower()
    if (-not $did) { return $false }
    [Threading.Monitor]::Enter($script:TrustLock)
    try {
        $l = @(Get-DeviceTrustList)
        if ($l -notcontains $did) { return $false }
        [void](Set-DeviceTrustList @($l | Where-Object { $_ -ne $did }))
        return $true
    } finally { [Threading.Monitor]::Exit($script:TrustLock) }
}
# 已废弃（契约 §1.1）：peerId 不再是信任锚，不再读写 peer 名单。保留空壳仅为兼容遗留调用点，恒返回 $false。
# C-07：cmd / lib-req 入口的宿主侧白名单复核。
# 第 20 项（v193）：只认名字——准入锚 = 对端显示名（名字唯一入名单）。
# peerId 公开可见、可被同房间对端自称；deviceId 属旧编号戳 —— 二者都不再作为放行依据。
# 保留入参只为兼容既有调用点，不再参与判定；名字不在名单一律拒绝。
function Test-RemoteTrusted([string]$peerName, [string]$peerId, [string]$deviceId) {
    # v5：取消信任模式——同房间设备一律互通
    return $true
}

