# ---------- 模型行 ----------
$script:Layers = -1
function Get-CurrentPath {
    $it = Get-SelectedModelItem
    if ($it -and -not $it.Custom) { return $it.Path }
    return $txtModel.Text.Trim()
}
function Update-Layers {
    $path = Get-CurrentPath
    $script:Layers = if ($path -and (Test-Path -LiteralPath $path)) { Get-GgufBlockCount $path } else { -1 }
    Update-Calc
}
function Get-ModelGB {
    $path = Get-CurrentPath
    if ($path -and (Test-Path -LiteralPath $path)) {
        try { return [math]::Round((Get-Item -LiteralPath $path).Length / 1GB, 2) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    return 0
}
# 上下文提示：连接上限 > 1 时上下文是按路均分的，提示里要写清每路能拿多少
function Update-CtxHint {
    $ctx = 0; [void][int64]::TryParse($txtCtx.Text.Trim(), [ref]$ctx)
    $n = Get-ConnLimit
    $bad = ($txtCtx.Text.Trim() -ne '' -and $ctx -lt 512)
    if ($bad) { $lblCtxHint.Text = '上下文至少要 512（当前这串不接受，不会存进设置）'; $lblCtxHint.ForeColor = $C_ERR }
    elseif ($n -gt 1 -and $ctx -gt 0) { $lblCtxHint.Text = '每路 ' + [string][math]::Floor($ctx / $n); $lblCtxHint.ForeColor = $C_HINT }
    else { $lblCtxHint.Text = '越大越吃显存'; $lblCtxHint.ForeColor = $C_HINT }
}
function Update-Calc {
    $pct = 0; [void][int]::TryParse($txtPct.Text.Trim(), [ref]$pct)
    if ($pct -lt 0) { $pct = 0 }; if ($pct -gt 100) { $pct = 100 }
    $mpct = 100 - $pct
    $isMoe = $false
    try { $isMoe = (Test-MoeName (Get-CurrentPath)) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($script:Layers -gt 0) {
        $ngl = [int][Math]::Round($script:Layers * $pct / 100)
        $total = Get-ModelGB
        $per = 0
        if ($total -gt 0) { $per = [math]::Round($total / $script:Layers, 2) }
        if ($script:AllocMode -eq 0) {
            $lblCalc.Text = "→ 全部 $($script:Layers) 层上卡（GPU 全权），约 $([math]::Round($per * $script:Layers, 2)) GB；CPU 不参与跑模型"
            $lblMoeHint.Text = '→ 内存占比用不上（纯 GPU 跑，最快，显存占用最高）'
        } elseif ($script:AllocMode -eq 2) {
            $lblCalc.Text = "→ 0 层上卡（GPU 不参与）"
            $lblMoeHint.Text = "→ 全部 $($script:Layers) 层留在内存，约 $([math]::Round($per * $script:Layers, 2)) GB；纯 CPU 跑，慢但显存零占用"
        } elseif ($total -gt 0) {
            if ($isMoe -and $mpct -gt 0) {
                # MoE：-ngl 全部层，-ncmoe 控制「前 N 层专家权重」留内存。
                # 两个百分比不是把层切开，别按 dense 的「留内存 N 层」去理解
                $nMoe = [int][Math]::Round($script:Layers * $mpct / 100)
                if ($nMoe -lt 1) { $nMoe = 1 }
                if ($nMoe -gt $script:Layers) { $nMoe = $script:Layers }
                $lblCalc.Text = "→ 全部 $($script:Layers) 层上卡（attention/KV 在显存），前 $nMoe 层的专家权重留内存（-ncmoe $nMoe）"
                $lblMoeHint.Text = "→ 内存占比 $mpct% ≈ 前 $nMoe 层专家权重放内存；越大越省显存、越慢"
            } else {
                $on  = [math]::Round($per * $ngl, 2)
                $lblCalc.Text = "→ 上卡 $ngl / $($script:Layers) 层，每层约 $per GB，合计约 $on GB"
                $nMoe = [int][Math]::Round($script:Layers * $mpct / 100)
                if ($mpct -gt 0) {
                    $inMem = [math]::Round($per * $nMoe, 2)
                    $lblMoeHint.Text = "→ 留内存 $nMoe / $($script:Layers) 层，约 $inMem GB；越大越省显存、越慢"
                } else {
                    $lblMoeHint.Text = '→ 0 层留内存（全部上卡）'
                }
            }
        } else {
            $lblCalc.Text = "→ 上卡 $ngl / $($script:Layers) 层（读不到模型大小，每层 GB 无法估算）"
            $lblMoeHint.Text = ''
        }
        $lblCalc.ForeColor = $C_HINT
        $lblMoeHint.ForeColor = $C_HINT
    } else {
        $lblCalc.Text = '→ 读不到层数（模型没选或文件不存在），这里没法估算'
        $lblCalc.ForeColor = $C_ERR
        $lblMoeHint.Text = ''
    }
    # 这行是长句，面板宽度放不下：鼠标悬停看全文（AutoEllipsis 只会显示省略号）
    try { $tipCalc.SetToolTip($lblCalc, $lblCalc.Text) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
function Apply-Alloc([int]$mode) {
    $script:AllocMode = $mode
    # 声音模型没有「显存/内存占比」这个概念：以前切到声音槽位点一下分配方式，
    # 会把 分配方式/显存占比/内存占比 写进声音模型 ini，变成脏键
    $isTts0 = ($script:Cur -and (Is-TtsSlot $script:Cur))
    $script:SyncPct = $true
    switch ($mode) {
        0 { $txtPct.Text = '100'; $txtMoe.Text = '0' }
        2 { $txtPct.Text = '0';   $txtMoe.Text = '100' }
        default {
            $p = Get-SlotIni $script:Cur '显存占比'; if (-not $p) { $p = '100' }
            $pN = ConvertTo-IntSafe $p 100
            if ($pN -lt 0) { $pN = 0 }; if ($pN -gt 100) { $pN = 100 }
            $mN = ConvertTo-IntSafe (Get-SlotIni $script:Cur '内存占比') (100 - $pN)
            if ($mN -lt 0 -or $mN -gt 100 -or ($pN + $mN) -ne 100) { $mN = 100 - $pN }
            $txtPct.Text = [string]$pN; $txtMoe.Text = [string]$mN
        }
    }
    $script:SyncPct = $false
    $txtPct.Enabled = ($mode -eq 1)
    $txtMoe.Enabled = ($mode -eq 1)
    if (-not $isTts0 -and $script:Cur) { Set-SlotIni $script:Cur '分配方式' ([string]$mode) }
    # 只有「共同」时才把百分比存进槽位设置；全权模式不改，切回来还能拿回上次的比例
    if ($mode -eq 1 -and -not $isTts0 -and $script:Cur) {
        Set-SlotIni $script:Cur '显存占比' $txtPct.Text
        Set-SlotIni $script:Cur '内存占比' $txtMoe.Text
    }
    Update-Calc
}
# 声音模型那一栏：编解码器 / 设备 / 步数
