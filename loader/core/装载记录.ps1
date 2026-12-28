# ---------- 装载记录（自己选过的 gguf 会记在这里，下次能直接从「装载源」里选） ----------
$script:HistPath = $script:Slots[0].RecPath
# 升级兼容：以前单一目录下的「装载记录.txt」搬进 槽位\槽1
$oldRec = Join-Path $script:AppDir '装载记录.txt'
if (-not $script:ReadOnlyCheck -and (Test-Path -LiteralPath $oldRec) -and -not (Test-Path -LiteralPath $script:HistPath)) {
    try { Copy-Item -LiteralPath $oldRec -Destination $script:HistPath -Force } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
function Get-HistoryModels {
    $list = @()
    if (-not (Test-Path -LiteralPath $script:HistPath)) { return $list }
    if (Is-AuxSlot $script:Cur) { return $list }
    $ttsSlot = Is-TtsSlot $script:Cur
    $lines = @()
    try { $lines = @(Get-Content -LiteralPath $script:HistPath -Encoding UTF8) } catch { return $list }
    foreach ($l in $lines) {
        if (-not $l.Trim()) { continue }
        $parts = $l -split '\|'
        if ($parts.Count -lt 3) { continue }
        $path = $parts[0].Trim()
        if (-not $path) { continue }
        if (-not (Test-Path -LiteralPath $path)) {
            # 换盘/搬目录后记录里的绝对路径会失效：和预设一样按 \models\ 之后的相对段在模型根里找回来。
            # 以前直接 continue，整条记录无声消失，用户以为「装载记录丢了」
            $fixPath = Find-ModelPath $path
            if (-not $fixPath) { continue }
            $path = $fixPath
        }
        $title = [IO.Path]::GetFileNameWithoutExtension($path)
        if ($ttsSlot) {
            # 声音模型的记录格式：路径|名字|设备|步数|编解码器
            $device = 'Vulkan0'; $steps = 12; $codec = ''
            if ($parts.Count -gt 2 -and $parts[2].Trim()) { $device = $parts[2].Trim() }
            if ($parts.Count -gt 3) { [void][int]::TryParse($parts[3].Trim(), [ref]$steps) }
            if ($parts.Count -gt 4) { $codec = $parts[4].Trim() }
            if ($steps -lt 1) { $steps = 12 }
            if (-not $codec) { $codec = Get-TtsCodecFor $path }
            $list += (New-Object PSObject -Property @{
                Title = $title; Detail = (Format-TtsDetail $path $codec $device $steps); Path = $path; Alias = ''
                Ctx = 0; MaxOut = 0; Pct = 100; Moe = 0; Extra = @(); IsMoe = $false; Custom = $false; Hist = $true
                Kind = 'tts'; Codec = $codec; Device = $device; Steps = $steps
            })
            continue
        }
        $alias = if ($parts[1].Trim()) { $parts[1].Trim() } else { 'custom-model' }
        $ctx = 0; if ($parts.Count -gt 2) { [void][int]::TryParse($parts[2].Trim(), [ref]$ctx) }
        $pct = 100; if ($parts.Count -gt 3) { [void][int]::TryParse($parts[3].Trim(), [ref]$pct) }
        $moe = 0; if ($parts.Count -gt 4) { [void][int]::TryParse($parts[4].Trim(), [ref]$moe) }
        if ($ctx -le 0) { $ctx = 65536 }
        if ($pct -lt 0 -or $pct -gt 100) { $pct = 100 }
        if ($moe -lt 0 -or $moe -gt 100) { $moe = 0 }
        $detail = Format-ModelDetail $path $alias $ctx
        $list += (New-Object PSObject -Property @{
            Title = $title; Detail = $detail; Path = $path; Alias = $alias; Ctx = $ctx; MaxOut = 8192
            Pct = $pct; Moe = $moe; Extra = @('-fa','on','-ctk','q8_0','-ctv','q8_0')
            IsMoe = ($title -match 'A\d+B|MoE|moe|MOE'); Custom = $false; Hist = $true
        })
    }
    return $list
}
function Add-LoadRecord($s, [object]$slot = $null) {
    # 装载成功后把这次用的模型记下来；预设里的不记（它们本来就在列表里）
    if (-not $s -or -not $s.Path) { return }
    if ($s.PSObject.Properties['Kind'] -and [string]$s.Kind -eq 'asr') { return }
    # 明确写「这次装载的那个槽位」的记录文件：装载过程里用户切走槽位时，$script:HistPath 已经变了
    $recPath = $(if ($slot) { $slot.RecPath } else { $script:HistPath })
    $isTts = ($s.PSObject.Properties['Kind'] -and $s.Kind -eq 'tts')
    if (-not $isTts) {
        foreach ($p in $Presets) { if ($p.Path -eq $s.Path) { return } }
    } else {
        foreach ($p in (Get-TtsPresets)) { if ($p.Path -eq $s.Path) { return } }
    }
    if (-not (Test-Path -LiteralPath $s.Path)) { return }
    $keep = @()
    if (Test-Path -LiteralPath $recPath) {
        foreach ($l in @(Get-Content -LiteralPath $recPath -Encoding UTF8)) {
            if (-not $l.Trim()) { continue }
            $p0 = ($l -split '\|')[0].Trim()
            if ($p0 -eq $s.Path) { continue }   # 同一个文件只留最新一条，排到最前面
            $keep += $l
        }
    }
    if ($isTts) {
        $rec = (@($s.Path, $s.Title, [string]$s.Device, [string]$s.Steps, [string]$s.Codec)) -join '|'
    } else {
        $rec = (@($s.Path, $s.Alias, [string]$s.Ctx, [string]$s.Pct, [string]$s.Moe)) -join '|'
    }
    $out = @($rec) + $keep
    [void](Write-IniLines $recPath $out)
}
function Rebuild-ModelList([string]$selectTitle) {
    $items = @()
    $tts = Is-TtsSlot $script:Cur
    if ($tts) {
        foreach ($p in (Get-TtsPresets)) { $items += $p }
    } else {
        foreach ($p in $Presets) {
            # 预设的 Path 在脚本加载时定型过：启动时移动硬盘没插/目录改名，插回来也不会恢复。
            # 每次重建列表按 Rel 重新解析一遍（只是几条 Test-Path）
            if ($p.PSObject.Properties['Rel'] -and $p.Rel) { $p.Path = Resolve-ModelPath $p.Rel }
            $items += $p
        }
    }
    foreach ($h in (Get-HistoryModels)) { $items += $h }
    if ($tts) {
        $items += (New-Object PSObject -Property @{
            Title = '其他声音模型（自己选 base gguf）'; Detail = ''; Path = ''; Alias = ''; Ctx = 0; MaxOut = 0
            Pct = 100; Moe = 0; Extra = @(); IsMoe = $false
            Custom = $true; Hist = $false; Kind = 'tts'; Codec = ''; Device = 'Vulkan0'; Steps = 12
        })
    } else {
        $items += (New-Object PSObject -Property @{
            Title = '其他模型（自己选 gguf 文件）'; Detail = ''; Path = ''; Alias = ''; Ctx = 65536; MaxOut = 8192
            Pct = 100; Moe = 0; Extra = @('-fa','on','-ctk','q8_0','-ctv','q8_0'); IsMoe = $false
            Custom = $true; Hist = $false
        })
    }
    # 不管哪一类条目，说明行都按实际文件重新算一遍
    foreach ($it in $items) {
        $isTtsItem = ($it.PSObject.Properties['Kind'] -and $it.Kind -eq 'tts')
        if ($isTtsItem) {
            if ($it.Path) {
                $cd = $it.Codec
                if (-not $cd) { $cd = Get-TtsCodecFor $it.Path }
                $it.Detail = Format-TtsDetail $it.Path $cd $it.Device ([int]$it.Steps)
            } else {
                $it.Detail = '声音模型：要 base 与编解码器（tokenizer）两个文件；设备 Vulkan0，步数 12 最稳'
            }
        } elseif ($it.Path) {
            $it.Detail = Format-ModelDetail $it.Path $it.Alias ([int]$it.Ctx)
        } elseif (-not $it.Custom) {
            # 预设但文件不在了（换盘/搬目录/删了）：在列表里直接说清楚，别只给一个空说明行
            $it.Detail = '（模型文件缺失）' + "
" + '检查模型根目录，或到 ini 里加一行 模型根目录=<模型所在目录>'
        } elseif ($it.Custom) {
            $it.Detail = '点「自识别」选模型文件夹，识别后自动登记到上方装载源'
        }
    }
    # 扫描/下拉列表附能力标签：走路径/大小/时间戳缓存，避免下拉重建时重复解析模型头
    foreach ($it in $items) {
        if ($it.Path -and (Test-Path -LiteralPath $it.Path)) {
            try {
                $d2 = Get-DetectCached $it.Path
                if ($d2.Label -and $it.Detail -notlike ('*' + $d2.Label + '*')) {
                    $it.Detail = ([string]$it.Detail).TrimEnd() + ' ｜ ' + $d2.Label
                }
                if ($d2.RuntimePlan) {
                    $rd2 = Get-ModelLoadReadiness $d2
                    $rtTag = (Format-ModelLoadStatus $rd2).Label
                    if ($rd2.RequiredMissing.Count -gt 0) { $rtTag += '·缺' + ($rd2.RequiredMissing -join '/') }
                    if ($it.Detail -notlike ('*' + $rtTag + '*')) { $it.Detail = ([string]$it.Detail).TrimEnd() + ' ｜ ' + $rtTag }
                }
            } catch { }
        }
    }
    # 换到另一种类型的槽位时，别沿用上一个槽位的选中项（否则会落在「其他…」那一行）
    $prevKind = 'llm'
    try {
        if ($cmbModel -and $cmbModel.SelectedIndex -ge 0 -and $script:ModelItems -and $script:ModelItems.Count -gt $cmbModel.SelectedIndex) {
            $pi = $script:ModelItems[$cmbModel.SelectedIndex]
            if ($pi.PSObject.Properties['Kind'] -and $pi.Kind -eq 'tts') { $prevKind = 'tts' } else { $prevKind = 'llm' }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $script:ModelItems = $items
    if (-not $cmbModel) { return }
    $old = $cmbModel.SelectedIndex
    $cmbModel.Items.Clear()
    foreach ($it in $items) { [void]$cmbModel.Items.Add($it.Title) }
    $idx = -1
    if ($selectTitle) {
        for ($i = 0; $i -lt $items.Count; $i++) { if ($items[$i].Title -eq $selectTitle) { $idx = $i; break } }
    }
    $kindNow = $(if ($tts) { 'tts' } else { 'llm' })
    if ($idx -lt 0 -and $prevKind -eq $kindNow -and $old -ge 0 -and $old -lt $items.Count) { $idx = $old }
    if ($idx -lt 0) { $idx = 0 }
    $cmbModel.SelectedIndex = $idx
}
function Test-CustomModelRow {
    if ($cmbModel.SelectedIndex -lt 0) { return $false }
    if (-not $script:ModelItems -or $script:ModelItems.Count -le $cmbModel.SelectedIndex) { return $false }
    return ($script:ModelItems[$cmbModel.SelectedIndex].Custom -eq $true)
}
function Get-SelectedModelItem {
    if ($cmbModel.SelectedIndex -lt 0 -or -not $script:ModelItems) { return $null }
    if ($script:ModelItems.Count -le $cmbModel.SelectedIndex) { return $null }
    return $script:ModelItems[$cmbModel.SelectedIndex]
}

