# ---------- 网络地址探测 ----------
function Get-LanIP {
    # 先走兼容层（纯 .NET DNS，Win7 的 PS2 也能用）
    $ip = Get-LanIPv4
    if ($ip) { return $ip }
    # 取不到就如实返回空：以前返回假的 192.168.1.2，用户会照抄进手机，必然连不上
    return ''
}
# 公网 IPv4 只在用户主动点提示时联网取：超时 2 秒、最多 3 个源，失败后 10 分钟内不再重试。
# 以前是启动/每次切部署方式都同步去试 5 个站点（每个 8 秒），联网不畅时开窗要等半分钟。
$script:PubIPFailAt = [DateTime]::MinValue
function Get-PubIP([switch]$Force) {
    if (-not $Force -and $script:PubIPFailAt -ne [DateTime]::MinValue -and
        ((Get-Date) - $script:PubIPFailAt).TotalSeconds -lt 600) { return '' }
    # R5-W4-N11：第三方回显仅为可选兜底（本机网卡无法直接给出公网出口地址）；仅在用户主动点提示时联网，
    # 失败 10 分钟内不重试；界面提示已说明该操作会访问第三方公网 IP 回显服务。
    foreach ($u in @('https://api.ipify.org','https://icanhazip.com','https://ipinfo.io/ip')) {
        try {
            $ip = (Get-HttpText $u $null 2).Trim()
            if ($ip -match '^\d+\.\d+\.\d+\.\d+$') { $script:PubIPFailAt = [DateTime]::MinValue; return $ip }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $script:PubIPFailAt = Get-Date
    return ''
}
# 本机公网 IPv6：优先读网卡上的全球地址（不走外部服务，离线也能取）
# 过滤规则：去掉回环/链路本地/组播/Teredo(2001:0::)/6to4(2002::)/ULA(fc00::/7)，
# 并且优先选「非临时地址」——Windows 隐私扩展会随机轮换后缀，抓它第二天就失效。
function Get-V6IP([switch]$Online) {
    try {
        $best = ''; $bestScore = -1
        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne 'Up') { continue }
            if ($ni.NetworkInterfaceType -eq 'Loopback') { continue }
            if ($ni.Name -like 'et_*') { continue }          # 排除遗留的虚拟网卡（例如卸载过的组网工具留下的 et_*）
            # 组网/虚拟网卡一律跳过：Tailscale(100.x / fd7a:)、ZeroTier、vEthernet(WSL/Hyper-V)、
            # VMware/VirtualBox 宿主网卡、WireGuard/TAP。以前只排 et_*，选中的多半是这些，出门就失效
            if ($ni.Name -match 'Tailscale|ZeroTier|vEthernet|WSL|VMware|VirtualBox|Hyper-V|TAP-|TUN|WireGuard|VPN|Radmin|Npcap' -or
                $ni.Description -match 'Tailscale|ZeroTier|Hyper-V|VMware|VirtualBox|WireGuard|TAP-Windows|Npcap') { continue }
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                $a = $ua.Address
                if ($a.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetworkV6) { continue }
                if ($a.IsIPv6LinkLocal -or $a.IsIPv6Loopback -or $a.IsIPv6Multicast) { continue }
                $s = $a.ToString()
                if ($s -like '2001:0:*') { continue }        # Teredo
                if ($s -like '2002:*')   { continue }        # 6to4
                if ($s -match '^f[cd]')  { continue }        # fc00::/7 唯一本地地址
                $score = 0
                $isTmpV6 = $false
                try { if ($ua.SuffixOrigin -eq 'Random') { $isTmpV6 = $true } else { $score += 2 } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                try { if ($ua.PrefixOrigin -eq 'Router') { $score += 1 } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                if ($score -gt $bestScore) { $bestScore = $score; $best = $s; $script:V6Temporary = $isTmpV6 }
            }
        }
        if ($best) { return $best }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 兜底：问外部 IPv6-only 回显（系统强制走 IPv4 时这一步会失败，属正常）
    # 只有 -Online（用户主动点提示）才走这里：启动时联网会让窗口晚几十秒才出来
    if (-not $Online) { return '' }
    # R5-W4-N11：第三方 IPv6 回显为可选兜底；网卡枚举优先，仅 -Online（用户主动点提示）时才外联。
    foreach ($u in @('https://api6.ipify.org','https://v6.ident.me')) {
        try {
            $ip = (Get-HttpText $u $null 2).Trim()
            if ($ip -match '^[0-9a-fA-F]{1,4}:[0-9a-fA-F:]{2,}$') { return $ip }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    return ''
}

