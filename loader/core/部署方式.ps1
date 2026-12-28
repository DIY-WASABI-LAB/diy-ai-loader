# ---------- 每个模型自己的部署方式（模型2–4 默认跟随模型1） ----------
function Get-SlotModeOf([object]$slot) {
    if (-not $slot) { return -1 }
    $v = Get-SlotIni $slot '服务模式'
    if ($v -match '^\d$') { $m = [int]$v; if ($m -eq 3) { $m = 0 }; return $m }   # 3 = 已删除的组网，历史配置归一到本地
    return -1     # -1 = 跟随模型1
}
function Get-EffMode([object]$slot) {
    $m = Get-SlotModeOf $slot
    if ($m -ge 0) { return $m }
    $g = Get-IniValue '服务模式'
    if ($g -match '^\d+$' -and [int]$g -le 5) {
        $m2 = [int]$g
        if ($m2 -eq 3) { $m2 = 0 }   # 3 = 已删除的组网，历史配置归一到本地
        return $m2
    }
    return 0
}
function Update-ModeEnable {
    # 模型1 是基准：跟随项不可用；模型2–4 勾了跟随就把这五种部署方式一起变灰
    if (-not $chkFollow) { return }
    $busy = [bool]$script:IsBusy
    $isBase = ($script:Cur -and $script:Cur.Idx -eq 1)
    $follow = ($chkFollow.Checked -and -not $isBase)
    $chkFollow.Enabled = (-not $isBase) -and (-not $busy)
    $grey = $(if ($isBase) { $C_TEXT } else { $C_DISABLED })
    foreach ($c in @($rdoLocal,$rdoLan,$rdoWan,$rdoV6,$rdoRemote)) {
        $c.Enabled = (-not $busy) -and (-not $follow)
        $c.ForeColor = $grey
    }
    $lblFollowHint.Enabled = -not $isBase
}
function Set-SlotModeChoice([int]$m) {
    if (-not $script:Cur) { return }
    if ($script:Cur.Idx -ne 1) { Set-SlotIni $script:Cur '服务模式' ([string]$m) }
    if ($chkFollow -and $chkFollow.Checked) {
        $script:ModeSyncing = $true
        $chkFollow.Checked = $false
        $script:ModeSyncing = $false
    }
    Update-ModeEnable
    Apply-Mode $m
}

