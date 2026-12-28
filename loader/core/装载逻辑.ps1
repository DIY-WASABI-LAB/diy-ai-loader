# ---------- 装载逻辑 ----------
# 多模态 gguf 目录里有两类文件：主模型 NAME.<量化>.gguf 和视觉编码器 NAME.mmproj-<量化>.gguf。
# mmproj 不能当主模型（引擎会直接报 "CLIP cannot be used as main model"），这里做双向纠正：
#   选了 mmproj → 自动换成同目录的主模型；选了主模型 → 自动带上旁边的 mmproj。
function Get-MMprojForGguf([string]$main) {
    if (-not $main) { return '' }
    # 远程状态每 3 秒要为每个槽位问一次「有没有 mmproj」，这里列目录会重复扫模型文件夹
    if (-not $script:MMCache) { $script:MMCache = @{} }
    $h0 = $script:MMCache[[string]$main]
    if ($h0 -and ((Get-Date) - [DateTime]$h0.At).TotalSeconds -lt 120) { return [string]$h0.Path }
    $dir = Split-Path -Parent $main
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return '' }
    $fn  = [IO.Path]::GetFileName($main)
    $prefix = ($fn -replace '(?i)\.gguf$','')
    if ($prefix -match '^(.*)\.[^.]+$') { $prefix = $Matches[1] }
    $cands = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -match '(?i)\.mmproj.*\.gguf$' -and $_.Name.StartsWith($prefix + '.', [StringComparison]::OrdinalIgnoreCase) } |
               Sort-Object Name)
    if ($cands.Count -eq 0) { return '' }
    # 有 f16 就优先 f16（画质最准），否则用第一个（通常是 Q8_0）
    $f16 = $cands | Where-Object { $_.Name -match '(?i)f16' } | Select-Object -First 1
    if ($f16) { $script:MMCache[[string]$main] = @{ Path = $f16.FullName; At = (Get-Date) }; return $f16.FullName }
    $script:MMCache[[string]$main] = @{ Path = $cands[0].FullName; At = (Get-Date) }
    return $cands[0].FullName
}
function Get-MainGgufForMMproj([string]$mmproj) {
    if (-not $mmproj) { return '' }
    $dir = Split-Path -Parent $mmproj
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return '' }
    $fn = [IO.Path]::GetFileName($mmproj)
    $prefix = ($fn -replace '(?i)\.mmproj.*\.gguf$','')
    $cands = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -notmatch '(?i)\.mmproj' -and $_.Name -match '(?i)\.gguf$' -and $_.Name -like ($prefix + '.*') })
    if ($cands.Count -eq 0) { return '' }
    $pref = @('Q8_0','Q6_K','Q5_K_M','Q4_K_M','Q4_0')
    foreach ($p in $pref) {
        $hit = $cands | Where-Object { $_.Name -like ('*.' + $p + '.gguf') } | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $cands[0].FullName
}
function Build-Current {
    if (Is-TtsSlot $script:Cur) {
        $it = Get-SelectedModelItem
        $path = $txtModel.Text.Trim()
        if ($it -and -not $it.Custom) { $path = [string]$it.Path }
        $title = $(if ($it) { [string]$it.Title } else { [IO.Path]::GetFileNameWithoutExtension($path) })
        return (New-Object PSObject -Property @{
            Kind='tts'; Title=$title; Path=$path; Codec=(Get-CodecPathFromUi); Device=(Get-DeviceFromUi); Steps=(Get-StepsFromUi)
            Alias=''; Ctx=0; MaxOut=0; Pct=100; Moe=0; Layers=0; Alloc=0; Extra=@(); IsMoe=$false
            ApiKey=$txtKey.Text.Trim(); Np=(Get-ConnLimit)
        })
    }
    if (Is-AuxSlot $script:Cur) {
        $pathA = $txtModel.Text.Trim()
        if (-not $pathA) { $pathA = [string](Get-SlotIni $script:Cur '模型路径') }
        $titleA = ''
        if ($pathA) { $titleA = Split-Path -Leaf ($pathA.TrimEnd('\','/')) }
        $keyA0 = $txtKey.Text.Trim()
        return (New-Object PSObject -Property @{
            Kind=[string]$script:Cur.Kind; Title=$titleA; Path=$pathA; Alias=$titleA; Ctx=0; MaxOut=0; Pct=100; Moe=0; Layers=0; Alloc=0; Extra=@(); IsMoe=$false; Gpu=''
            ApiKey=$keyA0; Np=1; Device='auto'; AsrDevice='auto'; Steps=0; Codec=''
        })
    }
    $ctx = 0; [void][int64]::TryParse($txtCtx.Text.Trim(), [ref]$ctx)
    $pct = 100; [void][int]::TryParse($txtPct.Text.Trim(), [ref]$pct)
    if ($pct -lt 0) { $pct = 0 }; if ($pct -gt 100) { $pct = 100 }
    $moe = 0; [void][int]::TryParse($txtMoe.Text.Trim(), [ref]$moe)
    if ($moe -lt 0) { $moe = 0 }

    $it = Get-SelectedModelItem
    if ($it -and -not $it.Custom) {
        if ($ctx -le 0) { $ctx = $it.Ctx }
        return New-Object PSObject -Property @{ Title=$it.Title; Path=$it.Path; Alias=$it.Alias; Ctx=$ctx; MaxOut=$it.MaxOut
            Pct=$pct; Moe=$moe; Layers=$script:Layers; Alloc=$script:AllocMode; Extra=$it.Extra
            IsMoe=(Test-MoeName $it.Path); Gpu=(Get-GpuFromUi); ApiKey=$txtKey.Text.Trim(); Np=(Get-ConnLimit) }
    }
    $path = $txtModel.Text.Trim()
    # 选成 mmproj（视觉编码器）时自动换回同目录的主模型，别让引擎直接报 CLIP 错误
    if ($path -match '(?i)\.mmproj.*\.gguf$') {
        $alt = Get-MainGgufForMMproj $path
        # 纠正结果要回写界面和 ini：以前只改内存里的 $path，下拉框仍显示 mmproj，
        # 下次保存 / 重启又读回 mmproj，永远修不好
        if ($alt) {
            $path = $alt
            if (-not (Is-TtsSlot $script:Cur) -and $txtModel) { $script:TtsSyncing = $true; try { $txtModel.Text = $alt } finally { $script:TtsSyncing = $false }; Set-SlotIniSoon $script:Cur '模型路径' $alt }
        }
    }
    $name = [IO.Path]::GetFileNameWithoutExtension($path)
    $alias = ($name.ToLower() -replace '[^a-z0-9\-\.]','-').Trim('-')
    if (-not $alias) { $alias = 'custom-model' }
    if ($ctx -le 0) { $ctx = 65536 }
    return New-Object PSObject -Property @{ Title=$name; Path=$path; Alias=$alias; Ctx=$ctx; MaxOut=8192
        Pct=$pct; Moe=$moe; Layers=(Get-GgufBlockCount $path); Alloc=$script:AllocMode; Extra=@('-fa','on','-ctk','q8_0','-ctv','q8_0')
        IsMoe=(Test-MoeName $path); Gpu=(Get-GpuFromUi); ApiKey=$txtKey.Text.Trim(); Np=(Get-ConnLimit) }
}
function Test-MoeName([string]$path) {
    # MoE 判定：文件名带 A4B / A3B 这类「激活参数量」或 MoE 字样的，按 MoE 处理
    if (-not $path) { return $false }
    $n = [IO.Path]::GetFileName($path)
    return ($n -match '(?i)A\d+B|MoE')
}
function ConvertTo-IntSafe($v, [int]$def) {
    $n = 0
    if ([int]::TryParse([string]$v, [ref]$n)) { return $n }
    return $def
}
function Get-Ngl($s) {
    # 层数没读出来（GGUF 元数据缺失 / 新架构不认）时不能猜 99：
    # MoE 模型一旦按 99 层全上卡，专家权重会把显存直接吃爆，启动即 OOM。
    # 这种情况退回纯 CPU（-ngl 0）能起来，只是慢，比闪退好。
    if ([int]$s.Layers -le 0 -and $s.IsMoe) { return 0 }
    if ($s.Layers -gt 0) {
        $pct0 = ConvertTo-IntSafe $s.Pct 100
        if ($pct0 -le 0) { return 0 }        # CPU 全权：一层都不上卡
        # MoE 模型：-ncmoe 只把「专家权重」留在内存，attention/KV 仍要在显存里。
        # 这时 -ngl 必须是全部层；再按百分比给 -ngl，会和 -ncmoe 叠加，
        # 把显存压得比界面显示的「上卡 N 层」低很多（这是原来最误导人的一处）
        if ($s.IsMoe -and [int]$s.Moe -gt 0) { return [int]$s.Layers }
        $n = [int][Math]::Round($s.Layers * $pct0 / 100)
        if ($n -lt 0) { $n = 0 }; if ($n -gt $s.Layers) { $n = $s.Layers }
        return $n
    }
    $pctTail = ConvertTo-IntSafe $s.Pct 100
    if ($pctTail -ge 100) { return 99 }
    if ($pctTail -le 0) { return 0 }
    return [int][Math]::Round(99 * $pctTail / 100)
}

# 端口上是谁在监听（拿 pid）：一次 netstat 扫出全部监听端口并缓存 30 秒；只在要停止引擎时用。
# 原来每查一个端口就调一次 Get-NetTCPConnection，4 个模型轮询下来会把界面拖卡。
$script:PortPidCache = @{}
$script:PortPidAt = [DateTime]::MinValue
function Get-PortOwnerPid([int]$port, [switch]$Force) {
    if ($Force -or ((Get-Date) - $script:PortPidAt).TotalSeconds -gt 30) {
        # 同一端口可能被多个进程监听（SO_REUSEADDR，旧引擎没退干净时很常见）：
        # 以前只记第一个，停止时很容易拿到「不是本程序引擎」的 pid 而放弃
        $map = @{}
        try {
            # R7-D-N01：netstat 经 Get-SysExe 全路径解析（对齐 Get-LibPortPid 1626 口径）；找不到落空，不回退裸名。
            $netstatExe = Get-SysExe 'netstat.exe'
            foreach ($ln in (& $netstatExe -ano)) {
                if ($ln -notmatch 'LISTENING') { continue }
                $c = @($ln.Trim() -split '\s+')
                if ($c.Count -lt 5) { continue }
                $lp = 0
                if ($c[1] -match ':(\d{1,5})$') { $lp = [int]$Matches[1] }
                if ($lp -gt 0) {
                    if (-not $map.ContainsKey($lp)) { $map[$lp] = @() }
                    $map[$lp] += [int]$c[$c.Count - 1]
                }
            }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $script:PortPidCache = $map
        $script:PortPidAt = Get-Date
    }
    if (-not $script:PortPidCache.ContainsKey($port)) { return 0 }
    # 缓存里的 pid 可能早就退了（30 秒里刚重启过引擎），拿死 pid 去 Get-Process 会判「没在跑」：
    # 命中缓存但进程已不存在时立刻重扫一次
    $pids0 = @($script:PortPidCache[$port])
    $aliveCacheHit = $false
    foreach ($q in $pids0) {
        if ([int]$q -gt 0) { try { [void](Get-Process -Id ([int]$q) -ErrorAction Stop); $aliveCacheHit = $true; break } catch {} }
    }
    if (-not $Force -and -not $aliveCacheHit) { return (Get-PortOwnerPid $port -Force) }
    $pids = @($script:PortPidCache[$port])
    if ($pids.Count -eq 1) { return [int]$pids[0] }
    # 多个：优先返回名字对得上引擎的那个
    foreach ($pp in $pids) {
        try {
            if ((Get-Process -Id $pp -ErrorAction Stop).ProcessName -match '(?i)^(llama-server|tts-server|sd-server|python|pythonw)(\.exe)?$') { return [int]$pp }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    return [int]$pids[0]
}
$script:ListenCache = $null
$script:ListenAt = [DateTime]::MinValue
function Get-ListenPorts {
    # 一次列全部监听端口，2.5 秒内复用：4 张卡片只用扫一遍（首次 ~15ms，之后 0.2ms）
    if ($script:ListenCache -and ((Get-Date) - $script:ListenAt).TotalSeconds -lt 2.5) { return $script:ListenCache }
    $h = @{}
    try {
        foreach ($ep in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
            $h[[int]$ep.Port] = $true
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $script:ListenCache = $h
    $script:ListenAt = Get-Date
    return $h
}
function Test-PortOpen([int]$port) {
    # 直接问系统「现在有哪些端口在监听」：netstat 要 70ms、TCP 连一下要 60ms，这个只要几毫秒
    try { return (Get-ListenPorts).ContainsKey($port) } catch { return $false }
}
# cmd pid → 引擎 pid 的查询结果，8 秒内复用：加载中每 3 秒刷新卡片时不能每次都跑一次 WMI
$script:ChildPidCache = @{}
# 外部接口槽位没有本机进程，能不能用取决于上游地址通不通。
# 10 秒缓存：卡片 3 秒刷一次 ×4 槽位，不缓存等于每 2.5 秒去请求人家一次。
function Test-ApiSlot([object]$slot) {
    if (-not $slot) { return $false }
    try {
        if ($slot.ProbeAt -and ((Get-Date) - [DateTime]$slot.ProbeAt).TotalSeconds -lt 10) { return [bool]$slot.ProbeOk }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $slot.ProbeAt = (Get-Date)
    $ok = $false
    try {
        $base = [string]$slot.ExtAddr
        if (-not $base) { $base = [string](Get-SlotIni $slot '外部地址') }
        if ($base) {
            $base = $base.TrimEnd('/')
            $key = [string](Get-SlotIni $slot 'API密钥')
            $h = @{ 'Accept' = 'application/json' }
            # R6-D-06：定时器探测链路与 7169 交互闸门（Test-ExtAddrTransport）同一传输口径复核：
            # 明文 http 非回环/内网地址不携钥，避免 API KEY 随明文链路外发；该类上游仍做不带钥连通性探测。
            $transportOk = Test-ExtAddrTransport $base $false
            if ($key -and $transportOk) { $h['Authorization'] = 'Bearer ' + $key }
            elseif ($key) {
                try { Write-StartLog ('外部槽位上游 ' + $base + ' 为明文 http 非内网/回环地址，本次探测未携带 API KEY；对外联调请改用 https 或内网地址。') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
            $r = Invoke-WebRequest -Uri ($base + '/models') -Headers $h -Method Get -TimeoutSec 6 -UseBasicParsing -ErrorAction Stop
            if ([int]$r.StatusCode -ge 200 -and [int]$r.StatusCode -lt 300) { $ok = $true }
        }
    } catch { $ok = $false }
    $slot.ProbeOk = $ok
    return $ok
}

function Test-SlotAlive([object]$slot) {
    if (-not $slot) { return $false }
    if (Is-ApiSlot $slot) { return (Test-ApiSlot $slot) }
    if ($slot.Pid) {
        try {
            $p = Get-Process -Id ([int]$slot.Pid) -ErrorAction Stop
            # pid 可能被系统回收给了别的程序：名字对不上就不算「活着」
            if (Test-EngineProcName $p.ProcessName $slot) { return $true }
            $slot.Pid = 0
        } catch { $slot.Pid = 0 }
    }
    # 引擎还在加载、端口没起来时，cmd 还活着就算「在跑」；顺便把真正的引擎 pid 补上
    if ($slot.CmdPid) {
        try {
            $c = Get-Process -Id ([int]$slot.CmdPid) -ErrorAction Stop
            if ($c.ProcessName -match '(?i)cmd') {
                $cp = [int]$slot.CmdPid
                $ce = $script:ChildPidCache[$cp]
                if ($ce -and [int]$ce.Pid -gt 0 -and ((Get-Date) - [DateTime]$ce.At).TotalSeconds -lt 8) {
                    # 缓存里说还活着，但引擎可能刚崩：补一次存活校验，别让卡片多显示 8 秒「运行中」
                    $okP = $false
                    try {
                        $pp2 = Get-Process -Id ([int]$ce.Pid) -ErrorAction Stop
                        if (Test-EngineProcName $pp2.ProcessName $slot) { $okP = $true }
                    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    if ($okP) { $slot.Pid = [int]$ce.Pid; return $true }
                    $script:ChildPidCache.Remove($cp)
                }
                $ep = Get-EngineChildPid $cp
                if ($ep -gt 0) {
                    $slot.Pid = $ep
                    $script:ChildPidCache[$cp] = [pscustomobject]@{ Pid = $ep; At = (Get-Date) }
                }
                return $true
            }
            $slot.CmdPid = 0
        } catch { $slot.CmdPid = 0 }
    }
    # 没记 pid 就按端口探一下，但必须确认监听者是引擎：以前只看「端口开着没」，
    # 别的程序占着这个端口时卡片会显示「运行中」，启动按钮被禁用、点装载又报端口被占
    $portX = [int](Get-SlotPortOf $slot)
    if (-not (Test-PortOpen $portX)) { return $false }
    # 别在这里把 PortPidAt 清成 MinValue：卡片每 3 秒 ×4 个槽位都会走这条路径，
    # 等于每次都要重扫一遍 netstat（60~80ms ×4），界面会顿。这里用 30 秒缓存，
    # 需要「现查」的停止/装载流程自己会清（Stop-SlotEngine / Start-Engine 里都有）
    $own = Get-PortOwnerPid $portX
    if ($own -gt 0) {
        try {
            $p2 = Get-Process -Id $own -ErrorAction Stop
            if ($p2.ProcessName -match '(?i)^(llama-server|tts-server|sd-server|python|pythonw)(\.exe)?$' -or (Test-EngineProcName $p2.ProcessName $slot)) { $slot.Pid = $own; return $true }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return $false   # 端口开着但不是引擎：不能算这个槽位在跑
    }
    # C-11：端口开着但拿不到占用 PID（权限不足/查询失败）时不能默认算存活，按未运行处理，避免误卡启动按钮。
    return $false
}
# run=引擎已起来 / load=还在加载（有 cmd、还没引擎 pid）/ stop=没在跑
function Get-SlotPhase([object]$slot) {
    if (-not $slot) { return 'stop' }
    if (Is-ApiSlot $slot) { return $(if (Test-ApiSlot $slot) { 'run' } else { 'stop' }) }
    if (-not (Test-SlotAlive $slot)) { return 'stop' }
    if ([int]$slot.Pid -gt 0) { return 'run' }
    return 'load'
}
# 取子进程（带名字）。cmd.exe 会先建一个隐藏的 conhost.exe，所以不能拿「第一个子进程」当引擎。
function Get-ChildProcesses([int]$parentPid) {
    $list = @()
    if ($parentPid -le 0) { return ,$list }
    try {
        if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) {
            $list = @(Get-CimInstance Win32_Process -Filter ('ParentProcessId=' + [string]$parentPid) -ErrorAction SilentlyContinue |
                     ForEach-Object { New-Object PSObject -Property @{ Pid = [int]$_.ProcessId; Name = [string]$_.Name } })
        } else {
            $list = @(Get-WmiObject Win32_Process -Filter ('ParentProcessId=' + [string]$parentPid) -ErrorAction SilentlyContinue |
                     ForEach-Object { New-Object PSObject -Property @{ Pid = [int]$_.ProcessId; Name = [string]$_.Name } })
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return ,$list
}
# 只认真正的引擎进程名，把 conhost.exe 排除掉
function Test-EngineProcName([string]$name, [object]$slot) {
    # Get-Process 的 ProcessName 不带 .exe，WMI/ChildProcesses 的 Name 带 .exe；两种都要认
    if ($name -match '(?i)^(llama-server|sd-server|tts-server)(\.exe)?$') { return $true }
    # Piper 的 OpenAI 兼容层是 python 脚本，进程名是 python.exe；只允许语音槽位认它
    # 20261215（模型4·API接入口）：API转发(apihub) 的转发服务同样是 python 脚本，必须一起认；
    # 不认 → hub 子进程找不到、卡片永远「加载中」、停止时杀不掉。
    if ($name -match '(?i)^python(w)?(\.exe)?$') { return ((Is-TtsSlot $slot) -or (Is-ApiHubSlot $slot) -or (Is-AuxSlot $slot)) }
    return $false
}
function Get-EngineChildPid([int]$parentPid, [object]$slot = $null) {
    foreach ($c in (Get-ChildProcesses $parentPid)) {
        if (Test-EngineProcName ([string]$c.Name) $slot) { return [int]$c.Pid }
    }
    return 0
}
# C-24：递归回收整棵进程树（cmd 拉起的引擎可能再有子进程）；taskkill /T 为主，失败再退回进程级 Kill。
function Stop-ProcessTree([int]$targetPid, [int]$waitMs = 5000) {
    if ($targetPid -le 0) { return }
    try {
        $tkExe = Get-SysExe 'taskkill.exe'
        & $tkExe /PID $targetPid /T /F 2>$null | Out-Null
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try {
        $pr0 = Get-Process -Id $targetPid -ErrorAction Stop
        if (-not $pr0.HasExited) { $pr0.Kill(); [void]$pr0.WaitForExit($waitMs) }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
# 只停这个槽位自己的引擎；别的槽位照常跑。成功返回 ''，失败返回原因（界面据此提示，别假报已停止）
function Stop-SlotEngine([object]$slot) {
    if (-not $slot) { return '槽位不存在' }
    # 外部接口槽位没有本机引擎可停，只清掉探测缓存，下次点「启动」重新测一次
    if (Is-ApiSlot $slot) { try { $slot.ProbeAt = $null; $slot.ProbeOk = $false } catch {}; return '' }
    $port = [int](Get-SlotPortOf $slot)
    if ([int]$slot.CmdPid -gt 0) { [void]$script:ChildPidCache.Remove([int]$slot.CmdPid) }
    $target = 0
    $why = ''
    # 1) 启动时记下的 pid：只认引擎进程名，避免 pid 被回收后误杀别的程序
    if ($slot.Pid) {
        try {
            $pr0 = Get-Process -Id ([int]$slot.Pid) -ErrorAction Stop
            if (Test-EngineProcName $pr0.ProcessName $slot) { $target = [int]$slot.Pid }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    # 2) 引擎还在加载（端口没起来、pid 也丢了）：顺着 cmd 找它的引擎子进程；还没生出来就把我们自己的 cmd 收掉
    if ($target -le 0 -and $slot.CmdPid) {
        $ep = Get-EngineChildPid ([int]$slot.CmdPid) $slot
        if ($ep -gt 0) {
            $target = $ep
        } else {
            try {
                $c = Get-Process -Id ([int]$slot.CmdPid) -ErrorAction Stop
                if ($c.ProcessName -match '(?i)cmd') { Stop-ProcessTree ([int]$slot.CmdPid) 3000 }
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    }
    # 3) 按端口找：必须校验进程名。端口可能被别的程序占着，绝不能 Kill 了事
    if ($target -le 0) {
        $script:PortPidAt = [DateTime]::MinValue
        $cand = Get-PortOwnerPid $port
        if ($cand -gt 0) {
            $nm = ''
            try { $nm = (Get-Process -Id $cand -ErrorAction Stop).ProcessName } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if (Test-EngineProcName $nm $slot) { $target = $cand }
            else { $why = ('端口 ' + $port + ' 被「' + $nm + '」(pid ' + $cand + ') 占用，不是本程序的引擎，没有强杀') }
        }
    }
    if ($target -gt 0) {
        try {
            $pr = Get-Process -Id $target -ErrorAction Stop
            if (Test-EngineProcName $pr.ProcessName $slot) {
                Stop-ProcessTree $target 5000
            } else { $why = '目标进程不是引擎（' + $pr.ProcessName + '），没有强杀' }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $cmdPidKeep = [int]$slot.CmdPid
    if ($slot.CmdPid) {
        # cmd 正常会随子进程退出；万一还挂着（上面杀的是端口上的旧引擎），把它也收掉
        try {
            $c2 = Get-Process -Id ([int]$slot.CmdPid) -ErrorAction Stop
            if ($c2.ProcessName -match '(?i)cmd') { Stop-ProcessTree ([int]$slot.CmdPid) 2000 }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    # 到底停没停，看端口：5.5 秒（55×100ms）有限等待，仍未释放才算停止失败；不强杀非本引擎进程。
    $released = $false
    for ($k = 0; $k -lt 55; $k++) {
        $script:ListenAt = [DateTime]::MinValue
        if (-not (Test-PortOpen $port)) { $released = $true; break }
        Start-Sleep -Milliseconds 100
    }
    $script:PortPidAt = [DateTime]::MinValue
    if ($released) {
        # 端口真的释放了才清 pid：以前无条件清零，Kill 失败/端口被别的程序接手时
        # 卡片会显示「未运行」，实际还占着端口，再点装载就撞「端口被占」
        $slot.Pid = 0
        $slot.CmdPid = 0
        $script:SlotStopErr = ''
    } else {
        if (-not $why) { $why = ('端口 ' + $port + ' 仍在监听，停止没成功（可能刚又被拉起来了）') }
        if (-not $slot.CmdPid) { $slot.CmdPid = $cmdPidKeep }
        $script:SlotStopErr = ('停止失败：' + $why)
    }
    try { if (Is-ApiHubSlot $slot) { Update-DshLoaderRegistrar } } catch { }
    return $why
}
function Stop-Engine { Stop-SlotEngine $script:Cur }

$script:LogPath = $script:Cur.LogPath
$script:LogBuf  = [Text.StringBuilder]::new()
$script:LogPos  = 0

function Get-Ncmoe($s) {
    if (-not $s.IsMoe) { return 0 }   # dense 模型（12B / 8B）不支持 -ncmoe
    if ($s.Moe -le 0 -or $s.Layers -le 0) { return 0 }
    $n = [int][Math]::Round($s.Layers * $s.Moe / 100)
    if ($n -lt 1) { return 0 }
    if ($n -gt $s.Layers) { $n = $s.Layers }
    return $n
} 
# 连接上限：读输入框，1~16 之间夹一下，非法值退回 1
function Get-ConnLimit {
    $n = 1
    try { $n = [int]([string]$txtLimit.Text).Trim() } catch { $n = 1 }
    if ($n -lt 1) { $n = 1 }
    if ($n -gt 16) { $n = 16 }
    return $n
}
# 声音模型的命令行：只要 --model / --codec / --device / --steps / --host / --port
# -c、-ngl、-ncmoe、-np、--alias、--api-key 这些 LLM 参数它一个都不认
# cmd.exe 的命令行转义：参数一律加双引号（引号内 & | < > ^ 不再是控制符），
# 但 % 即使在引号里也会被当环境变量展开（"100%模型" 会变成 "100模型"），必须写成 %%
function Esc-CmdArg([string]$v) {
    $t = [string]$v
    if ($null -eq $t) { $t = '' }
    # cmd.exe 里参数本身带 " 会把引号提前闭合，后面的空格全变成参数分隔（路径里极少见，但文件名可能带）
    # 统一换成单引号，既不会破坏命令行结构，也不改变用户看到的字符
    $t = $t -replace '"', "'"
    $t = $t -replace '%', '%%'
    # R5-W4-N29（低置信，保守标注）：引号/百分号已转义；& | ^ 换行/重定向符等在引号内不解析，
    # 残余风险集中在 cmd 拼接链路本身。后续如引擎 CLI 支持，优先改经进程环境变量或直连可执行文件数组传参。
    return '"' + $t + '"'
}
# R5-W4-N21：模型/资产路径在传参前统一转绝对路径，避免相对路径以引擎工作目录为基准解析（跨引擎口径不一致）。
function Resolve-AbsPath([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    try { if (Test-Path -LiteralPath $p) { return [IO.Path]::GetFullPath($p) } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $p
}
# C-16：密钥在界面/日志回显时只露前后几位，不摆整串明文。
function Mask-ApiKey([string]$k) {
    if (-not $k) { return '' }
    if ($k.Length -le 6) { return '****' }
    return $k.Substring(0,4) + '****' + $k.Substring($k.Length - 2)
}
