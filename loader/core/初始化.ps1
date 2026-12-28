# ---------- 初始化 ----------
# R5-W4-N09/N31：ini 未配置密钥时，界面仅回显弱占位供本地参考，不再把弱默认值回写落盘；对外/联调请由服务端票据或显式强密钥注入。
$v = Get-IniValue 'API密钥'; if ($v) { $txtKey.Text = $v } else { $txtKey.Text = $script:DefaultApiKey }

$v = Get-IniValue '连接上限'
$n0 = ConvertTo-IntSafe $v 0
if ($n0 -ge 1) { $txtLimit.Text = [string][math]::Min(16, $n0) } else { $txtLimit.Text = '1' }

$script:LanIP = Get-LanIP
$mode = 0
$v = Get-IniValue '服务模式'
$m0 = ConvertTo-IntSafe $v -1
if ($m0 -ge 0 -and $m0 -le 5) { $mode = $m0; if ($mode -eq 3) { $mode = 0 } }   # 3 = 已删除的组网，历史配置归一到本地
for ($i = 0; $i -le 5; $i++) {
    $t = Get-IniValue ('地址' + $i)
    if ($t) { $script:AddrByMode[$i] = $t }
}
$script:Mode = $mode

# 打开界面一律从「模型1」开始（不记忆上次用的那个，免得一开就在模型2 上）
$curSlot = 1
if ($script:Ready -eq $false) { Set-IniValue '当前槽位' '1' }
Select-Slot $curSlot $false

# 当前模型可能自己选了别的部署方式（模型2–4），这里以它的实际设置为准
$mode = Get-EffMode $script:Cur
# 这里不要提前改 $script:Mode：Apply-Mode 内部要先按旧值把「当前地址」存回旧模式槽，
# 提前改会把旧地址（比如 127.0.0.1）写进新模式槽，切到 IPv6 时地址栏就不再自动填 IPv6 了

$script:ModeSyncing = $true
if ($chkFollow -and $script:Cur) { $chkFollow.Checked = ((Get-SlotModeOf $script:Cur) -lt 0 -and $script:Cur.Idx -ne 1) }
switch ($mode) {
    0 { $rdoLocal.Checked = $true }
    1 { $rdoLan.Checked   = $true }
    2 { $rdoWan.Checked   = $true }
    4 { $rdoV6.Checked    = $true }
    5 { $rdoRemote.Checked = $true }
}
$script:ModeSyncing = $false
$script:IsBusy = $false
Update-ModeEnable
Apply-Mode $mode
$script:Ready = $true   # 初始化期间的控件事件一律忽略，从这之后才开始响应
Update-CtxHint

# 首屏不再写「当前：推理服务…」汇总行；状态标签仅用于操作过程中的即时反馈（启动/停止/装载报错等）

