# ---------- 显卡枚举：界面上的「显卡」下拉 ----------
# llama.cpp 的 Vulkan 后端按 Vulkan0 / Vulkan1… 的固定顺序给显卡编号，哪个号是哪张卡由驱动决定，
# 所以这里不猜，直接问引擎（--list-devices）拿「编号 → 卡名 + 显存」。
$script:GpuDevices = @()
$script:GpuProbed  = $false
$script:GpuDevCountMax = 0   # 见过的最多设备数：枚举不完整时不能拿它去清用户存好的显卡号
$script:GpuProbeError = ''
$script:GpuProbeAt = [DateTime]::MinValue
$script:GpuSyncing = $false
$script:GpuSel     = ''

# 引擎在哪儿：先认默认位置，再在 runtime 目录里找，然后退到 LM Studio 自带的 Vulkan 后端（同款 llama.cpp）
# 结果缓存一份：这个函数在装载、探测显卡时都会被调，不能每次都去扫盘
$script:EngineResolved     = ''
$script:EngineResolvedDone = $false
function Resolve-EnginePath {
    # 只缓存「找到了」的结果：找不到时（还没装引擎/换盘）要是也缓存，用户装好后必须重启程序才认
    if ($script:EngineResolvedDone -and $script:EngineResolved) { return $script:EngineResolved }
    $found = ''
    if ($EnginePath -and (Test-Path -LiteralPath $EnginePath)) { $found = $EnginePath }
    if (-not $found) {
        try {
            # 运行时（llamacpp-vulkan）现在随「模型装载器」放在 AppDir\runtime\ 内
            $rt = Join-Path $script:AppDir 'runtime'
            if (Test-Path -LiteralPath $rt) {
                $hit = Get-ChildItem -LiteralPath $rt -Recurse -Filter 'llama-server.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($hit) { $found = $hit.FullName }
            }
            if (-not $found) {
                # 兼容旧包：runtime 仍放在「模型装载器」的上一级
                $rtLegacy = Join-Path $script:BaseDir 'runtime'
                if (Test-Path -LiteralPath $rtLegacy) {
                    $hit = Get-ChildItem -LiteralPath $rtLegacy -Recurse -Filter 'llama-server.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
                    if ($hit) { $found = $hit.FullName }
                }
            }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    if (-not $found) {
        try {
            $lm = Join-Path $env:USERPROFILE '.lmstudio\extensions\backends'
            if (Test-Path -LiteralPath $lm) {
                # 同一台机器可能并存多个版本的 Vulkan 后端（2.67.0 / 2.73.0…）。
                # 以前按目录名排序取第一个，永远拿到旧版；这里按版本号取最高，其次看写入时间
                $cands = @(Get-ChildItem -LiteralPath $lm -Directory -ErrorAction SilentlyContinue |
                           Where-Object { $_.Name -like 'llama.cpp*' -and $_.Name -like '*vulkan*' })
                $best = ''; $bestVer = $null; $bestTime = [DateTime]::MinValue
                foreach ($d0 in $cands) {
                    $ex0 = Join-Path $d0.FullName 'llama-server.exe'
                    if (-not (Test-Path -LiteralPath $ex0)) { continue }
                    $ver = $null
                    if ($d0.Name -match '(\d+\.\d+\.\d+)') { try { $ver = [version]$Matches[1] } catch { $ver = $null } }
                    $tm = [DateTime]::MinValue
                    try { $tm = (Get-Item -LiteralPath $ex0).LastWriteTime } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    $better = $false
                    if (-not $best) { $better = $true }
                    elseif ($ver -and $bestVer) {
                        if ($ver -gt $bestVer) { $better = $true }
                        elseif ($ver -eq $bestVer -and $tm -gt $bestTime) { $better = $true }
                    } elseif ($ver -and -not $bestVer) {
                        # 新候选带版本号、当前最好那个解析不出版本：带版本号的优先，别被无版本目录抢走
                        $better = $true
                    } elseif (-not $ver -and -not $bestVer) {
                        if ($tm -gt $bestTime) { $better = $true }
                    }
                    if ($better) { $best = $ex0; $bestVer = $ver; $bestTime = $tm }
                }
                if ($best) { $found = $best }
            }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $script:EngineResolved = $found
    if ($found) { $script:EngineResolvedDone = $true }
    return $found
}

$script:GpuJob = $null          # 后台枚举任务：--list-devices 要拉起引擎，几百毫秒到几秒，不能卡在 UI 线程
$script:GpuJobAt = $null
$script:GpuNeedsRefresh = $false
function Parse-GpuDevices([string]$out) {
    $list = New-Object System.Collections.ArrayList
    if (-not $out) { return ,$list }
    $rx = '(?m)^\s*(?:Vulkan|CUDA|HIP)(\d+)\s*[：:]\s*(.+?)\s*\((\d+)\s*MiB,\s*(\d+)\s*MiB free\)'
    foreach ($m in [regex]::Matches($out, $rx)) {
        [void]$list.Add((New-Object PSObject -Property @{
            Index = [int]$m.Groups[1].Value; Name = $m.Groups[2].Value.Trim()
            TotalMiB = [int]$m.Groups[3].Value; FreeMiB = [int]$m.Groups[4].Value
        }))
    }
    if ($list.Count -eq 0) {
        # 主正则要求「(N MiB, M MiB free)」严丝合缝：新引擎把 free 写成 "(0 MiB free)"、
        # 或只有 "(10240 MiB)"、或中间用 | 分隔时整行都匹配不上，界面就变成「显卡未枚举到」。
        # 这里做一遍宽松解析：名字照收，容量拿不到就给 0
        foreach ($ln in ($out -split "`r?`n")) {
            $m2 = [regex]::Match($ln, '^\s*(?:Vulkan|CUDA|HIP)\s*(\d+)\s*[：:\|]\s*(.+)$')
            if (-not $m2.Success) { continue }
            $nm2 = $m2.Groups[2].Value.Trim()
            $tot2 = 0; $free2 = 0
            $m3 = [regex]::Match($nm2, '\((\d+)\s*MiB(?:\s*,\s*(\d+)\s*MiB\s*free)?\)')
            if ($m3.Success) {
                $tot2 = [int]$m3.Groups[1].Value
                $free2 = $(if ($m3.Groups[2].Success) { [int]$m3.Groups[2].Value } else { $tot2 })
                $nm2 = $nm2.Substring(0, $m3.Index).Trim()
            }
            [void]$list.Add((New-Object PSObject -Property @{
                Index = [int]$m2.Groups[1].Value; Name = $nm2; TotalMiB = $tot2; FreeMiB = $free2
            }))
        }
    }
    return ,$list
}
function Set-GpuDevicesFromOutput([string]$out) {
    $list = Parse-GpuDevices $out
    $script:GpuDevices = @($list)
    if ($list.Count -gt 0) {
        if ($list.Count -gt $script:GpuDevCountMax) { $script:GpuDevCountMax = $list.Count }
        $script:GpuProbed = $true
        $script:GpuProbeError = ''
        $script:GpuNeedsRefresh = $true
    } else {
        $script:GpuProbeError = '引擎输出里没有 Vulkan/CUDA 设备行（驱动不支持 Vulkan，或显卡被禁用）'
        $firstLine = (($out -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1)
        if ($firstLine) { $script:GpuProbeError += '；引擎首行：' + $firstLine.Trim() }
        try { Write-StartLog ('显卡枚举失败：' + $script:GpuProbeError) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    return $script:GpuDevices
}
function Get-GpuDevices {
    # 只有「真的解析出至少一张卡」才算探测完成：以前一进来就置 GpuProbed=$true，
    # 首次调用时引擎没就绪/命令失败就把空列表缓存一辈子，之后界面永远显示「未枚举到卡」，
    # 快速启动还会因此把用户存好的 显卡=N 清掉。
    if ($script:GpuProbed) { return $script:GpuDevices }
    # ① 后台任务：完成就收结果；超时/失败就丢弃，别让它一直挂在那儿
    if ($script:GpuJob) {
        try {
            if ($script:GpuJob.State -eq 'Completed') {
                $outJ = (@($script:GpuJob | Receive-Job -ErrorAction SilentlyContinue) -join "
")
                try { Remove-Job -Job $script:GpuJob -Force -ErrorAction SilentlyContinue } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                $script:GpuJob = $null; $script:GpuJobAt = $null
                return (Set-GpuDevicesFromOutput $outJ)
            }
            $tooLong = ($script:GpuJobAt -and ((Get-Date) - $script:GpuJobAt).TotalSeconds -gt 25)
            if ($script:GpuJob.State -eq 'Failed' -or $tooLong) {
                try { Stop-Job -Job $script:GpuJob -ErrorAction SilentlyContinue } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                try { Remove-Job -Job $script:GpuJob -Force -ErrorAction SilentlyContinue } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                $script:GpuJob = $null; $script:GpuJobAt = $null
                $script:GpuProbeError = $(if ($tooLong) { '显卡枚举超时（25 秒）' } else { '显卡枚举后台任务失败' })
                $script:GpuProbeAt = Get-Date
                return $script:GpuDevices
            }
            return $script:GpuDevices
        } catch {
            try { Remove-Job -Job $script:GpuJob -Force -ErrorAction SilentlyContinue } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $script:GpuJob = $null; $script:GpuJobAt = $null
        }
    }
    # ② 失败后 10 秒内不再重试（避免每次刷新都去拉起一次引擎）
    if ($script:GpuProbeError -and ((Get-Date) - $script:GpuProbeAt).TotalSeconds -lt 10) { return $script:GpuDevices }
    $exe = Resolve-EnginePath
    if (-not $exe) { $script:GpuProbeError = '找不到引擎 llama-server.exe，没法枚举显卡'; $script:GpuProbeAt = Get-Date; return $script:GpuDevices }
    # ③ 起后台任务，本函数立刻返回（首次打开界面不再等枚举）；结果由 MonTimer 收
    try {
        $script:GpuJob = Start-Job -ScriptBlock {
            param($e)
            try { & $e --list-devices 2>&1 | Out-String } catch { '' }
        } -ArgumentList $exe
        $script:GpuJobAt = Get-Date
        return $script:GpuDevices
    } catch {
        # 后台任务起不来（极少数受限环境）：退回同步执行，至少功能还在
        $out = ''
        try { $out = (& $exe --list-devices 2>&1 | Out-String) }
        catch {
            $script:GpuProbeError = ('执行 --list-devices 失败：' + $_.Exception.Message)
            $script:GpuProbeAt = Get-Date
            try { Write-StartLog ('显卡枚举失败：' + $script:GpuProbeError) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            return $script:GpuDevices
        }
        return (Set-GpuDevicesFromOutput $out)
    }
}

# 下拉框只有 100 来像素：把长名字压成 6900XT / 3060Ti 这种一眼能认出来的短名
function Get-GpuShortName([string]$n) {
    if (-not $n) { return '' }
    $s = $n -replace '(?i)(AMD|NVIDIA|Radeon|GeForce|RTX|RX|Graphics|Processor)', ' '
    $s = ($s -replace '\s+', '').Trim()
    if ($s.Length -gt 12) { $s = $s.Substring(0, 12) }
    return $s
}

