# ---------- 地址模式 ----------
$script:LanIP = ''
$script:PubIP = ''
$script:PubV6 = ''
$script:AddrByMode = @('', '', '', '', '', '')
$script:AllocMode = 1   # 0=GPU 全权 1=共同 2=CPU 全权
$script:Mode = 0
$script:Ready = $false

function Get-SlotPort {
    try { if ($script:Cur -and [int]$script:Cur.Port -gt 0) { return [int]$script:Cur.Port } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 没有当前槽位时的兜底：按当前槽位序号的默认端口，不再写死 1234
    try { return (Get-SlotPortDefault ([int]$script:CurIdx)) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return 1234
}
function Get-DefaultAddr([int]$mode) {
    $port = Get-SlotPort
    switch ($mode) {
        0 { return ('http://127.0.0.1:' + $port + '/v1') }
        1 {
            if (-not $script:LanIP) { $script:LanIP = Get-LanIP }
            if ($script:LanIP) { return ('http://' + $script:LanIP + ':' + $port + '/v1') }
            # L3-168：取不到局域网 IP 时返回空，由界面提示手填；不再把中文占位文案拼进 URL 主机位。
            return ''
        }
        5 {
            # 远程互联：手机端 AGENT 最终还是连这台机器的地址，按局域网 IP 监听最省事；
            # 不在同一个网络时，靠路由器端口映射进来也是走这张网卡，不用另外绑 0.0.0.0
            if (-not $script:LanIP) { $script:LanIP = Get-LanIP }
            if ($script:LanIP) { return ('http://' + $script:LanIP + ':' + $port + '/v1') }
            return ('http://（没取到局域网IP，请手填）:' + $port + '/v1')
        }
        4 {
            if (-not $script:PubV6) { $script:PubV6 = Get-V6IP }
            if ($script:PubV6) { return ('http://[' + $script:PubV6 + ']:' + $port + '/v1') }
            return ('http://（填你的 IPv6 地址）:' + $port + '/v1')
        }
        default {
            if ($script:PubIP) { return ('http://' + $script:PubIP + ':' + $port + '/v1') }
            # 不在启动/切模式时联网：没取到就留占位，用户点下面那行提示可自动重取
            return ('http://（填你的公网IP）:' + $port + '/v1')
        }
    }
}

function Parse-Addr([string]$text) {
    # 支持两种主机写法：IPv4/域名（1.2.3.4、host）和 IPv6（必须带方括号，如 [2408:8234::1]:1234）
    # 端口限 1–5 位：以前不限位数，粘进 10 位数字时 [int] 溢出，定时器每 6 秒抛一次异常
    $isTls = ([string]$text) -match '^(?i)\s*https://'
    $m = [regex]::Match($text.Trim(), '^(?:https?://)?(\[[0-9a-fA-F:\.]+\]|[^/\s:]+)(?::(\d{1,5}))?')
    $hostPart = '127.0.0.1'; $port = 0
    try { $port = Get-SlotPort } catch { $port = 1234 }
    if ($port -lt 1 -or $port -gt 65535) { $port = 1234 }
    if ($m.Success) {
        $hostPart = $m.Groups[1].Value
        if ($m.Groups[2].Success) {
            $p0 = 0
            if ([int]::TryParse($m.Groups[2].Value, [ref]$p0) -and $p0 -ge 1 -and $p0 -le 65535) { $port = $p0 }
        }
    }
    # 方括号是 IPv6 的语法标记，内部统一存裸地址
    if ($hostPart.StartsWith('[') -and $hostPart.EndsWith(']')) { $hostPart = $hostPart.Substring(1, $hostPart.Length - 2) }
    if (-not $hostPart -or $hostPart -match '（') { $hostPart = '127.0.0.1' }
    return New-Object PSObject -Property @{ Host = $hostPart; Port = $port; Tls = $isTls }
}
# 拼「主机:端口」：IPv6 必须包进方括号，否则 URL 里的冒号会被当端口分隔
function Format-Endpoint([string]$hostPart, [int]$port) {
    if ($hostPart -match ':') { return ('[' + $hostPart + ']:' + [string]$port) }
    return ($hostPart + ':' + [string]$port)
}
function Get-BindHost([string]$hostPart) {
    $hp = ([string]$hostPart).Trim()
    if ($hp -eq '127.0.0.1' -or $hp -eq 'localhost') { return '127.0.0.1' }
    # 空配置默认只绑回环（L-133）；0.0.0.0/[::] 属显式选择开放全网卡，需用户在界面二次确认，不在此处静默兜底成全接口。
    if ($hp -eq '') { return '127.0.0.1' }
    if ($hp -eq '0.0.0.0') { return '0.0.0.0' }
    # IPv6 用 ::1 回环；显式 :: 才监听双栈全接口。
    if ($hp -eq '::') { return '::' }
    if ($hp -match ':') { return '::1' }
    # 写的是具体网卡 IP 就只绑这一张网卡（以前一律 0.0.0.0，等于把内网其它网卡也暴露出去）
    $ipa = $null
    if ([Net.IPAddress]::TryParse($hp, [ref]$ipa)) { return $hp }
    # 域名引擎绑不了，退回回环
    return '127.0.0.1'
}
function Get-ClientHost([string]$hostPart) {
    if ($hostPart -eq '0.0.0.0' -or $hostPart -match '（') { return '127.0.0.1' }
    if ($hostPart -eq 'localhost') { return '127.0.0.1' }
    if ($hostPart -eq $script:LanIP) { return $hostPart }
    if ($hostPart -eq $script:PubIP) { return '127.0.0.1' }
    if ($script:PubV6 -and $hostPart -eq $script:PubV6) { return '::1' }
    return $hostPart
}
function Get-ApiBase {
    $p = Parse-Addr $txtAddr.Text
    return 'http://' + (Format-Endpoint (Get-ClientHost $p.Host) $p.Port)
}

function Update-AddrHint {
    # 只有「外网 IPv4 / IPv6」这两种才需要联网取 IP：提示做成可点的，点一下才联网（超时 2 秒×2~3 个源）
    $canPick = ($script:Mode -eq 2 -or $script:Mode -eq 4)
    try {
        $lblAddrHint.Cursor = $(if ($canPick) { [Windows.Forms.Cursors]::Hand } else { [Windows.Forms.Cursors]::Default })
        $tipAddr.SetToolTip($lblAddrHint, $(if ($canPick) { '点这一行可以自动重新获取公网 IP（会联网，最多几秒）' } else { '' }))
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    switch ($script:Mode) {
        0 {
            $lblAddrHint.Text = ('本机自己用。想换端口：改地址里的数字（如 http://127.0.0.1:8080/v1），或改 ini 的 端口' + [string]$script:CurIdx + '=8080 再重启本程序')
            $lblAddrHint.ForeColor = $C_HINT
        }
        1 {
            $lan = if ($script:LanIP) { $script:LanIP } else { '（未取到本机局域网 IP）' }
            $lblAddrHint.Text = "本机局域网 IP：$lan。同一路由器/WiFi 下的手机、电脑把上面这整串填进软件即可（防火墙要放行该端口）。"
            $lblAddrHint.ForeColor = $C_HINT
        }
        4 {
            $pp = Parse-Addr $txtAddr.Text
            $ip = $script:PubV6
            if (-not $ip) {
                if ($pp.Host -ne '127.0.0.1' -and $pp.Host -notmatch '（') { $ip = $pp.Host }
            }
            if ($ip) {
                $lblAddrHint.Text = "本机 IPv6：$ip。" + $(if ($script:V6Temporary) { '这是网卡的「临时地址」（隐私扩展），系统会定期换后缀，过几天就可能连不上——建议在网卡上关掉 IPv6 临时地址（netsh int ipv6 set privacy state=disabled）或用固定后缀。' } else { '地址会随重拨变化，连不上先怀疑它；可配 DDNS 或让对方主动发起。' }) + "对端要有公网 IPv6 并放行该端口。引擎监听 ::（双栈）。"
                if ($script:V6Temporary) { $lblAddrHint.ForeColor = $C_WARN } else { $lblAddrHint.ForeColor = $C_HINT }
            } else {
                $lblAddrHint.Text = '没取到本机 IPv6（这台机器可能没有 IPv6 线路）：点这一行可联网重取，或手填 [IPv6地址]:端口。'
                $lblAddrHint.ForeColor = $C_HINT
            }
        }
        5 {
            $lan = if ($script:LanIP) { $script:LanIP } else { '（未取到本机局域网 IP）' }
            $lblAddrHint.Text = "远程互联：本机首次使用先按页面提示让手机授权这台电脑；授权后手机/平板在「连接模型 → P2P 模型网关 → 组网」填同一个 8 位字母+数字房间号和 Key 就能 P2P 接进来（无需端口映射）；引擎仍按本机局域网 IP（$lan）监听，同 WiFi 设备也可直连 IP:端口。"
            $lblAddrHint.ForeColor = $C_HINT
        }
        default {
            $pp = Parse-Addr $txtAddr.Text
            $ip = $script:PubIP
            if (-not $ip) {
                if ($pp.Host -ne '127.0.0.1' -and $pp.Host -notmatch '（') { $ip = $pp.Host }
            }
            if ($ip) {
                $lblAddrHint.Text = "本机公网 IP：$ip。外网直连还需：路由器上把该端口映射到本机 + 防火墙放行。"
            } else {
                $lblAddrHint.Text = '还没拿到公网 IP：点这一行可自动获取（会访问第三方公网 IP 回显服务），也可以直接手填公网 IP，再在路由器上做端口映射。'
            }
            $lblAddrHint.ForeColor = $C_HINT
        }
    }
}

# 用户点地址提示时，才联网取公网 IP，取到就回填并落盘
function Update-PublicIp {
    $modeNow = $script:Mode
    $newIp = ''
    if ($modeNow -eq 2) {
        $newIp = Get-PubIP -Force
        if ($newIp) { $script:PubIP = $newIp }
    } elseif ($modeNow -eq 4) {
        $newIp = Get-V6IP -Online
        if ($newIp) { $script:PubV6 = $newIp }
    } else {
        return
    }
    if (-not $newIp) {
        Set-Status $(if ($modeNow -eq 4) { '没取到公网 IPv6（这台机器可能没有 IPv6 线路，或系统只走 IPv4），请手填。' } else { '没取到公网 IPv4（可能没联网，或被代理/防火墙拦了），请手填。' }) $C_WARN
        Update-AddrHint
        return
    }
    $portNow = Get-SlotPort
    $hostTxt = $(if ($modeNow -eq 4) { $script:PubV6 } else { $script:PubIP })
    $addrNow = 'http://' + (Format-Endpoint $hostTxt $portNow) + '/v1'
    $script:AddrSyncing = $true
    $txtAddr.Text = $addrNow
    $script:AddrSyncing = $false
    $script:AddrByMode[$modeNow] = $addrNow
    if ($script:Ready -and $script:Cur) {
        Set-SlotIni $script:Cur ('地址' + $modeNow) $addrNow
        if ($script:Cur.Idx -eq 1) { Set-IniValue ('地址' + $modeNow) $addrNow }
        Set-SlotIni $script:Cur '端口' ([string]$portNow)
    }
    Set-Status ('地址已更新：' + $addrNow) $C_OK
    Update-AddrHint
}
$lblAddrHint.add_Click({ if ($script:Mode -eq 2 -or $script:Mode -eq 4) { Update-PublicIp } })

function Apply-Mode([int]$mode, [switch]$fromSlot) {
    # 模型2–4 勾了「跟随模型1」时，地址也必须跟全局走：否则槽位 ini 里留下的旧 IPv6/旧 IP
    # 会一直显示在地址框里，跟部署方式对不上（换网/换前缀后尤其明显）
    $followGlobal = ($script:Cur -and $script:Cur.Idx -ne 1 -and $chkFollow -and $chkFollow.Checked)
    # 只在「模式真的变了」时把当前地址存回旧槽；初始化/切槽位时不能存：
    # 切槽位那一刻 $script:Cur 已经是新槽位，把上一个槽位的地址写进来就串了
    if (-not $fromSlot -and $script:Mode -ne $mode -and $script:Mode -ge 0 -and $script:Mode -le 5) {
        $oldTxt = $txtAddr.Text.Trim()
        # 半截地址（http://、[2408:）不能落盘：下一次切回这个模式，地址框就是坏的
        if ((Test-CompleteAddr $oldTxt) -gt 0) {
            $script:AddrByMode[$script:Mode] = $oldTxt
            if ($script:Ready -and $script:Cur -and -not $followGlobal) {
                # 地址按槽位 + 部署方式各存一份，别都塞进全局 ini 互相覆盖
                Set-SlotIni $script:Cur ('地址' + $script:Mode) $oldTxt
            }
            if ($script:Ready -and (-not $script:Cur -or $script:Cur.Idx -eq 1)) { Set-IniValue ('地址' + $script:Mode) $oldTxt }
        }
    }
    $script:Mode = $mode
    $newAddr = ''
    if ($followGlobal) {
        $newAddr = Get-IniValue ('地址' + $mode)
        if (-not $newAddr) { $newAddr = Get-DefaultAddr $mode }
    } elseif ($script:AddrByMode[$mode]) { $newAddr = $script:AddrByMode[$mode] }
    else { $newAddr = Get-DefaultAddr $mode }
    # 端口按槽位走：切部署方式只换 IP/主机部分，端口还是这个槽位自己的
    $tmpP = Parse-Addr $newAddr
    $script:AddrSyncing = $true
    if ($newAddr -match '（' -and $tmpP.Host -eq '127.0.0.1') {
        # 「还没取到 IP」的占位提示：原样保留中文说明，只把端口换成这个槽位的，
        # 不要被 Parse-Addr 悄悄改成 127.0.0.1（那会让用户以为地址已经配好了
        $lblTxt = [regex]::Match($newAddr, '（[^）]*）').Value
        if (-not $lblTxt) { $lblTxt = '（请手填地址）' }
        $txtAddr.Text = 'http://' + $lblTxt + ':' + [string](Get-SlotPort) + '/v1'
    } else {
        $txtAddr.Text = 'http://' + (Format-Endpoint $tmpP.Host (Get-SlotPort)) + '/v1'
    }
    $script:AddrSyncing = $false
    # 模型1 的部署方式是基准（存全局 ini）；模型2–4 各存自己那份 槽位设置.ini
    if (-not $script:Cur -or $script:Cur.Idx -eq 1) { Set-IniValue '服务模式' ([string]$mode) }
    Update-AddrHint
}

# 选其它部署方式时把界面拉回操作页，免得停在远程页看不到地址/状态
$rdoLocal.add_CheckedChanged({
    if ($script:Ready -and -not $script:ModeSyncing -and $rdoLocal.Checked) {
        Set-SlotModeChoice 0
        if ($rdoViewRemote -and $rdoViewRemote.Checked) { $rdoViewOps.Checked = $true }
    }
})
$rdoLan.add_CheckedChanged({
    if ($script:Ready -and -not $script:ModeSyncing -and $rdoLan.Checked) {
        Set-SlotModeChoice 1
        if ($rdoViewRemote -and $rdoViewRemote.Checked) { $rdoViewOps.Checked = $true }
    }
})
$rdoWan.add_CheckedChanged({
    if ($script:Ready -and -not $script:ModeSyncing -and $rdoWan.Checked) {
        Set-SlotModeChoice 2
        if ($rdoViewRemote -and $rdoViewRemote.Checked) { $rdoViewOps.Checked = $true }
    }
})
$rdoV6.add_CheckedChanged({
    if ($script:Ready -and -not $script:ModeSyncing -and $rdoV6.Checked) {
        Set-SlotModeChoice 4
        if ($rdoViewRemote -and $rdoViewRemote.Checked) { $rdoViewOps.Checked = $true }
    }
})
# 远程互联是第五种部署方式：换模式 + 直接翻到远程互联页
$rdoRemote.add_CheckedChanged({
    if ($script:Ready -and -not $script:ModeSyncing -and $rdoRemote.Checked) {
        Set-SlotModeChoice 5
        if ($rdoViewRemote -and -not $rdoViewRemote.Checked) { $rdoViewRemote.Checked = $true }
    }
})
# 上次用的就是远程互联时，启动只恢复了勾选、界面停在操作页；再点这个已勾选的单选
# 不会再触发 CheckedChanged，用 Click 兜底，点一下就把远程互联页翻出来
$rdoRemote.add_Click({
    if ($script:Ready -and -not $script:ModeSyncing -and $rdoViewRemote -and -not $rdoViewRemote.Checked) { $rdoViewRemote.Checked = $true }
})
$chkFollow.add_CheckedChanged({
    if (-not $script:Ready -or $script:ModeSyncing) { return }
    if (-not $script:Cur -or $script:Cur.Idx -eq 1) { return }
    if ($chkFollow.Checked) {
        Set-SlotIni $script:Cur '服务模式' ''
        $eff = Get-EffMode $script:Cur
        $script:ModeSyncing = $true
        switch ($eff) { 0 { $rdoLocal.Checked = $true } 1 { $rdoLan.Checked = $true } 2 { $rdoWan.Checked = $true } 4 { $rdoV6.Checked = $true } 5 { $rdoRemote.Checked = $true } }
        $script:ModeSyncing = $false
        Apply-Mode $eff
    }
    Update-ModeEnable
})
# 地址框里是不是「完整可用」的地址：返回端口（1–65535），半截文本/中文占位提示返回 0。
# 落盘端口一律先过这里，避免 Parse-Addr 把半截地址当 127.0.0.1:当前槽位端口
function Test-CompleteAddr([string]$a) {
    if (-not $a) { return 0 }
    $m = [regex]::Match($a.Trim(), '^(?:https?://)(\[[0-9a-fA-F:\.]+\]|[^/\s:：]+):(\d{1,5})(?:/\S*)?$')
    if (-not $m.Success) { return 0 }
    $p = 0
    if (-not [int]::TryParse($m.Groups[2].Value, [ref]$p)) { return 0 }
    if ($p -lt 1 -or $p -gt 65535) { return 0 }
    return $p
}
$txtAddr.add_TextChanged({
    # 切槽位/切部署方式时由程序回填地址，不能把「别人的地址」写进当前槽位的 ini
    if ($script:AddrSyncing -or $script:SlotLoading) { return }
    if ($script:Ready) {
        $aNow = $txtAddr.Text.Trim()
        # 只有「http(s)://主机:端口」这种完整地址才落盘：用户删到一半、只敲了 "http://" 或
        # "[2408:...]" 没写完时，Parse-Addr 会回落 127.0.0.1:当前槽位端口，把槽位真实端口改成默认值
        $portNew = Test-CompleteAddr $aNow
        if ($portNew -le 0) { Update-AddrHint; return }
        $script:AddrByMode[$script:Mode] = $aNow
        $followNow = ($script:Cur -and $script:Cur.Idx -ne 1 -and (Get-SlotModeOf $script:Cur) -lt 0)
        if ($script:Cur -and -not $followNow) { Set-SlotIniSoon $script:Cur ('地址' + $script:Mode) $aNow }
        if (-not $script:Cur -or $script:Cur.Idx -eq 1) { Set-IniValueSoon ('地址' + $script:Mode) $aNow }
        # 每敲一个字符写两次盘（地址+端口）会拖慢输入：端口也走 300ms 防抖
        if ($script:Cur) {
            $script:Cur.Port = $portNew
            Set-SlotIniSoon $script:Cur '端口' ([string]$portNew)
            # 端口权威键在「装载器设置.ini 的 端口N」：手改地址框等于改这个槽位端口，两处一起写，
            # 否则下次刷新会按 ini 的旧值把地址框拉回去
            Set-IniValueSoon ('端口' + [string]$script:Cur.Idx) ([string]$portNew)
        }
        Update-AddrHint
    }
})


