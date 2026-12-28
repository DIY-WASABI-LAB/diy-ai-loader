# ---------- 已连接信息页：刷新 / 拉黑 / 解除拉黑 / 踢出 ----------
function Get-SelectedPeerIP {
    $it = ''
    try { if ($lstConn.SelectedItem) { $it = [string]$lstConn.SelectedItem } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $it) {
        Set-Status '先在左边「当前连接」里点选一条，再点这个按钮。' $C_WARN
        return ''
    }
    $s = $it.Trim()
    # 列表里的写法是「远端地址:端口」，IPv6 带方括号：[2408:...]:5678。
    # 以前只做一次 -replace ':\d+$'，去掉端口后剩「[::1]」，后面的 IPv4 校验必然失败，
    # 于是 IPv6 模式下「拉黑」整条功能用不了
    if ($s -match '^\[(.+)\]:\d{1,5}$') { return [string]$Matches[1] }
    if ($s -match '^(.+):\d{1,5}$') {
        $hostOnly = [string]$Matches[1]
        $ipTry = $null
        if ([Net.IPAddress]::TryParse($hostOnly, [ref]$ipTry)) { return $hostOnly }
    }
    return $s
}
# 防火墙规则名：只留字母数字（冒号、方括号、点都换成下划线）。
# 以前只保留数字和点，IPv6 地址会被清成空串，所有 IPv6 都撞成同一条 LocalAI_Block_
function Get-BlockRuleName([string]$ip) {
    # C-14：非字母数字字符按「_+两位十六进制」可逆编码，避免 IPv6 的 ':'、点号在规则名上被压成同一个下划线而碰撞；
    # 还原时按 _xx 两位十六进制解回原字符即可（规则名仍只含 [0-9A-Za-z_]）。
    $sb = New-Object Text.StringBuilder
    foreach ($ch in ([string]$ip).ToCharArray()) {
        if ($ch -match '[0-9A-Za-z]') { [void]$sb.Append($ch) }
        else { [void]$sb.Append('_'); [void]$sb.Append(('{0:x2}' -f [int][char]$ch)) }
    }
    $safe = $sb.ToString()
    if (-not $safe) { $safe = 'unknown' }
    return 'LocalAI_Block_' + $safe
}

$btnConnRefresh.add_Click({
    $script:LastConn = 0
    Update-ConnInfo
})

$btnConnBlock.add_Click({
    $ip = ([string](Get-SelectedPeerIP)).Trim()
    if (-not $ip) { return }
    # 本机回环（IPv4 127.x / IPv6 ::1）拦不了，先提示
    # （原正则 '^\s*(127\.|::1|localhost)$' 只匹配字面 "127."，IPv4 回环实际靠别处补救，这里补正确）
    if ($ip -eq 'localhost' -or $ip -eq '::1' -or $ip -match '^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$' -or $ip -match '^::ffff:127\.') {
        [void][Windows.Forms.MessageBox]::Show((DlgOwner), "$ip 是本机回环地址（这台电脑上的软件在连），防火墙拦不住它；要断就点「停当前服务」。", '已连接信息')
        return
    }
    # IPv4 / IPv6 都认：以前只认 IPv4 正则，IPv6 模式下这个按钮永远不工作
    $ipOk = $null
    if (-not [Net.IPAddress]::TryParse($ip, [ref]$ipOk)) {
        Set-Status ('没拿到有效 IP（' + $ip + '），先点「刷新列表」再选中一条。') $C_WARN
        return
    }
    if ([Net.IPAddress]::IsLoopback($ipOk)) {
        [void][Windows.Forms.MessageBox]::Show((DlgOwner), "$ip 是本机回环地址（这台电脑上的软件在连），防火墙拦不住它；要断就点「停当前服务」。", '已连接信息')
        return
    }
    $name = Get-BlockRuleName $ip
    try {
        try { Remove-BlockRule $name } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        Add-BlockRule $name $ip
        [void][Windows.Forms.MessageBox]::Show((DlgOwner), ("已拉黑 $ip：防火墙加了入站阻止规则「$name」，它之后的新连接都会被拒（右侧列表里能看到）。" +
            "

已经挂着的连接不一定会立刻断，要彻底断开点「停当前服务」。"), '已连接信息')
        $script:LastConn = 0
        Update-ConnInfo
    } catch {
        [void][Windows.Forms.MessageBox]::Show((DlgOwner), ("拉黑失败：" + $_.Exception.Message + "

加防火墙规则需要管理员权限。可以管理员身份启动装载器，或手工执行：
" +
            "netsh advfirewall firewall add rule name=`"$name`" dir=in action=block remoteip=$ip"), '已连接信息')
    }
})

$btnConnUnblock.add_Click({
    $ip = ''
    try { if ($lstBlock.SelectedItem) { $ip = ([string]$lstBlock.SelectedItem).Trim() } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $ip) {
        Set-Status '先在右边「已拉黑的 IP」里点选一条，再点「解除拉黑」。' $C_WARN
        return
    }
    $name = Get-BlockRuleName $ip
    try {
        Remove-BlockRule $name
        [void][Windows.Forms.MessageBox]::Show((DlgOwner), "已解除对 $ip 的拉黑（防火墙规则已删）。", '已连接信息')
        $script:LastConn = 0
        Update-ConnInfo
    } catch {
        [void][Windows.Forms.MessageBox]::Show((DlgOwner), ("解除失败：" + $_.Exception.Message + "

可能没有管理员权限。手工执行：
" +
            "netsh advfirewall firewall delete rule name=`"$name`""), '已连接信息')
    }
})

$btnConnKick.add_Click({
    # 装载中不许停：btnLoad 正在等引擎就绪（最长 900 秒），这时杀引擎会让它抛「引擎自己退出了」
    if ($script:IsBusy) {
        Set-Status '正在装载/停止，等这一步完成再停服务。' $C_WARN
        return
    }
    # 这个按钮只会停「当前槽位」的引擎：别的槽位在跑的模型不受影响，文案要说清，别写成“踢出全部”
    $nmK = $(if ($script:Cur) { $script:Cur.Name } else { '当前槽位' })
    $r = [Windows.Forms.MessageBox]::Show((DlgOwner), ('只会停掉「' + $nmK + '」这一个推理服务：连它的正在生成的请求一起断开，要重新点「装载并切换」才能再起来（冷加载通常 1–15 分钟，视模型大小）。其它槽位的模型不受影响。' + "

确定停掉？"), '停当前服务', 'YesNo', 'Warning')
    if ($r -ne 'Yes') { return }
    $k0 = Stop-Engine
    if ($k0) { Set-Status ('停止失败：' + [string]$k0 + "
进程可能还占着端口，可管理员身份重试或手动结束。") $C_WARN; return }
    try { $lstConn.Items.Clear(); $lstConn.SelectedIndex = -1 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    Set-Status ('已停掉「' + $nmK + '」：连它的连接已断开。' + "
要恢复就点「装载并切换」。") $C_TEXT
    $script:LastConn = 0
    Update-ConnInfo
})

