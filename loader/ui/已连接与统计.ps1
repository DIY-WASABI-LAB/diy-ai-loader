# ---------- 底部速度统计：从引擎日志里算首字延迟 / 生成速度 / 平均速度 / 挂载时长 ----------
$script:MountAt = $null
$script:LastStats = 0
$script:StatDoneTok = 0.0
$script:StatDoneSec = 0.0
$script:StatCurTok = 0.0
$script:StatCurSec = 0.0
$script:StatLastTok = 0.0
$script:StatSig = ''          # 最近一条 eval 统计行的指纹
$script:StatEvalCount = -1    # 日志尾部已见过几条 eval 统计行（用来判断来了新的一轮）
# 存活探测缓存：Test-SlotAlive 里有 netstat + Get-CimInstance + Get-Process，单次几十毫秒。
# 底部统计每秒一次、卡片每 3 秒一次、连接页每 6 秒一次，不缓存就是每秒好几次全量探测。
$script:AliveCache = @{}
function Test-SlotAliveSoft([object]$slot) {
    if (-not $slot) { return $false }
    $k = (([string]$slot.Idx) + '|' + ([string]$slot.Port) + '|' + ([string]$slot.Name))
    $c = $script:AliveCache[$k]
    # C-30：缓存命中也要按缓存期内记下的 PID 复核：原进程已退出/端口被外部抢占时，不能沿用旧的在线结论。
    if ($c -and ((Get-Date) - [DateTime]$c[0]).TotalSeconds -lt 2.5) {
        $cachedPid = 0
        if ($c.Count -ge 3) { [int]::TryParse([string]$c[2], [ref]$cachedPid) | Out-Null }
        if ($cachedPid -gt 0) {
            try {
                $pc0 = Get-Process -Id $cachedPid -ErrorAction Stop
                # C-26：PID 复核同时比对进程名；pid 被回收给别的程序时不能沿用旧的在线结论。
                if (-not (Test-EngineProcName $pc0.ProcessName $slot)) { throw 'pid reused by another process' }
            } catch { $script:AliveCache.Remove($k); $c = $null }
        }
        if ($c) { return [bool]$c[1] }
    }
    $a = $false
    try { $a = Test-SlotAlive $slot } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $alivePid = 0; try { $alivePid = [int]$slot.Pid } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $script:AliveCache[$k] = @((Get-Date), $a, $alivePid)
    return $a
}
function Update-Stats {
    # 外部接口槽位没有日志、没有引擎、没有显存占用：底部那排统计对它全是噪音
    if (Is-ApiSlot $script:Cur) {
        $t0 = '外部接口 · 请求直接转给上游，不占本机显存'
        if ($lblStats -and $lblStats.Text -ne $t0) { $lblStats.Text = $t0 }
        return
    }
    $now = [DateTime]::Now
    if (($now - [DateTime]$script:LastStats).TotalSeconds -lt 1.5) { return }
    $script:LastStats = $now

    # 服务没在跑时不要再报「挂载时间 / 首字延迟」：日志文件和 MountAt 都还在，
    # 以前会一直显示上次那次运行的数字，看起来像服务还在跑
    $aliveS = $false
    try { $aliveS = Test-SlotAliveSoft $script:Cur } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $aliveS -and -not $script:IsBusy) {
        $txtS = ($script:StatParts -join '    ·    ')
        if ($txtS -notmatch '\d') {
            if ($lblStats.Text -ne '推理服务未运行') { $lblStats.Text = '推理服务未运行' }
        } else {
            $txtS2 = '推理服务未运行 · 上次：' + $txtS
            if ($lblStats.Text -ne $txtS2) { $lblStats.Text = $txtS2 }
        }
        return
    }

    # 挂载时间：优先取 llama-server 进程的真实启动时间，取不到再退回日志文件创建时间
    try {
        if ($script:Cur -and [int]$script:Cur.Pid -gt 0) {
            $srv = Get-Process -Id ([int]$script:Cur.Pid) -ErrorAction Stop
            if ($srv) { $script:MountAt = $srv.StartTime }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $script:MountAt -and (Test-Path -LiteralPath $script:LogPath)) {
        try { $script:MountAt = (Get-Item -LiteralPath $script:LogPath).CreationTime } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    if (-not $script:MountAt) { $lblStats.Text = ''; return }

    if ($script:StatVer -eq $script:LogVer -and $script:StatParts) {
        # 日志没长：只重算挂载时间那一项，别重复跑正则
        $sec0 = [int](([DateTime]::Now - [DateTime]$script:MountAt).TotalSeconds)
        $span0 = if ($sec0 -ge 3600) { [string][math]::Floor($sec0 / 3600) + ' 小时 ' + [string]([math]::Floor(($sec0 % 3600) / 60)) + ' 分' }
                 elseif ($sec0 -ge 60) { [string]([math]::Floor($sec0 / 60)) + ' 分 ' + [string]($sec0 % 60) + ' 秒' }
                 else { [string]$sec0 + ' 秒' }
        $txt0 = (($script:StatParts + ('挂载时间 ' + $span0)) -join '    ·    ')
        if ($lblStats.Text -ne $txt0) { $lblStats.Text = $txt0 }
        return
    }
    $script:StatVer = $script:LogVer
    # 取尾部 20 万字（原来是 6 万字）：窗口太小，长回复的 eval 统计行很快滑出去
    $buf = Get-LogTail 200000
    $firstTok = $null      # 单位：秒
    $curTps = $null
    $taskTok = 0.0         # 当前这一轮已经生成了多少 token
    $taskSec = 0.0

    # 老版引擎：prompt eval time = 1234.56 ms / 19 tokens (...)  +  eval time = 95.12 ms / 2 tokens (... 10.51 tokens per second)
    $pm = [regex]::Matches($buf, 'prompt eval time\s*=\s*([\d\.,]+)\s*ms')
    # 新版引擎：prompt processing, n_tokens = 1174, progress = 1.00, t = 14.56 s / 80.63 tokens per second
    $pm2 = [regex]::Matches($buf, 'prompt processing[\s\S]{0,160}?t\s*=\s*([\d\.,]+)\s*s')
    if ($pm.Count -gt 0 -or $pm2.Count -gt 0) {
        $a = 0.0; $b = 0.0
        if ($pm.Count -gt 0) { $a = ([double]($pm[$pm.Count-1].Groups[1].Value -replace ',','')) / 1000.0 }
        if ($pm2.Count -gt 0) { $b = [double]($pm2[$pm2.Count-1].Groups[1].Value -replace ',','') }
        $firstTok = [math]::Round([math]::Max($a, $b), 2)
    }

    $em = [regex]::Matches($buf, 'eval time\s*=\s*([\d\.,]+)\s*ms\s*/\s*(\d+)\s*(?:tokens|runs)[^\r\n]*?([\d\.]+)\s*tokens per second')
    $em2 = [regex]::Matches($buf, 'n_gen\s*=\s*(\d+),\s*tg\s*=\s*([\d\.]+)\s*t/s')
    if ($em.Count -gt 0) {
        $last = $em[$em.Count-1]
        $taskTok = [double]$last.Groups[2].Value
        $taskSec = ([double]($last.Groups[1].Value -replace ',','')) / 1000.0
        $curTps = $last.Groups[3].Value
    } elseif ($em2.Count -gt 0) {
        $last = $em2[$em2.Count-1]
        $taskTok = [double]$last.Groups[1].Value
        $curTps = $last.Groups[2].Value
        if ([double]$curTps -gt 0) { $taskSec = $taskTok / [double]$curTps }
    }

    # 「挂载以来平均」= 把每一轮生成的 token 和耗时累加。
    # 判断「新的一轮」不能看 token 数变少：长回复的统计行只打印一次，中途重新请求时
    # 数字还没出现，等新行出现时 token 可能比上一轮更大（短请求接长回复就会把上一轮覆盖掉）。
    # 改成数「日志里一共出现过几条 eval 统计行」，变多就说明又来了一轮。
    $evalCount = $em.Count + $em2.Count
    # 旧统计行滑出 20 万字窗口后，条数会「变少」：这时把基线重置，
    # 否则 StatEvalCount 永远大于现在的 evalCount，"新的一轮"判断此后一直失效、平均速度不再累加
    if ($script:StatEvalCount -ge 0 -and $evalCount -lt $script:StatEvalCount) {
        $script:StatEvalCount = $evalCount
        $script:StatSig = ''
    }
    if ($taskTok -gt 0 -and $taskSec -gt 0) {
        $sig = ([string]$taskTok) + '|' + ([string]$taskSec) + '|' + ([string]$curTps)
        if ($script:StatEvalCount -ge 0 -and $evalCount -gt $script:StatEvalCount -and $script:StatSig -and $script:StatSig -ne $sig) {
            if ($script:StatCurTok -gt 0) {
                $script:StatDoneTok += $script:StatCurTok
                $script:StatDoneSec += $script:StatCurSec
            }
            $script:StatCurTok = 0.0
            $script:StatCurSec = 0.0
        }
        $script:StatCurTok = $taskTok
        $script:StatCurSec = $taskSec
        $script:StatSig = $sig
        $script:StatEvalCount = $evalCount
    }
    $cumTok = $script:StatDoneTok + $script:StatCurTok
    $cumSec = $script:StatDoneSec + $script:StatCurSec

    $parts = @()
    if ($firstTok -and [double]$firstTok -gt 0) { $parts += ('首字延迟 ' + [math]::Round([double]$firstTok, 2) + ' 秒') } else { $parts += '首字延迟 —' }
    if ($curTps)   { $parts += ('当前 ' + $curTps + ' tok/s') } else { $parts += '当前 —' }
    if ($cumSec -gt 0 -and $cumTok -gt 0) { $parts += ('挂载以来平均 ' + [math]::Round($cumTok / $cumSec, 1) + ' tok/s') }
    else { $parts += '挂载以来平均 —' }
    $script:StatParts = $parts
    $sec = [int](([DateTime]::Now - [DateTime]$script:MountAt).TotalSeconds)
    $span = if ($sec -ge 3600) { [string][math]::Floor($sec / 3600) + ' 小时 ' + [string]([math]::Floor(($sec % 3600) / 60)) + ' 分' }
            elseif ($sec -ge 60) { [string]([math]::Floor($sec / 60)) + ' 分 ' + [string]($sec % 60) + ' 秒' }
            else { [string]$sec + ' 秒' }
    $txt = (($parts + ('挂载时间 ' + $span)) -join '    ·    ')
    if ($lblStats.Text -ne $txt) { $lblStats.Text = $txt }
}

# ---------- 已连接信息：谁连着、几个槽位在忙、最近的请求活动 ----------
$script:LastConn = 0
$script:ConnFail = 0   # 连续探测失败次数：>=3 时把重试间隔拉到 30 秒
function Update-ConnInfo {
    $now = [DateTime]::Now
    # 6 秒刷一次就够：这个函数会同步发 /props、/v1/models，间隔太小会把界面拖顿
    if (($now - [DateTime]$script:LastConn).TotalSeconds -lt 6) { return }
    $script:LastConn = $now

    $addr = $txtAddr.Text.Trim()
    $base = Get-ApiBase
    $port = (Parse-Addr $txtAddr.Text).Port
    $hdr = @{}
    # 探测用「引擎启动时真正生效」的那把密钥：界面里改了 KEY 但没重新装载时，
    # 拿新 KEY 去探旧引擎会一直 401，看起来像服务挂了（日志里那串 Invalid API Key 就是这类）
    $keyUse = ''
    try { if ($script:Cur -and $script:Cur.ApiKey) { $keyUse = [string]$script:Cur.ApiKey } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $keyUse) { $keyUse = $txtKey.Text.Trim() }
    if ($keyUse) { $hdr['Authorization'] = 'Bearer ' + $keyUse }

    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('服务地址    ' + $addr)
    # 公网模式下检查地址是不是「本机现在的公网 IP」：宽带重播后旧地址会一直留着，
    # 用户还以为能从外网连上，实际早就不通了
    try {
        $effM0 = Get-EffMode $script:Cur
        if ($effM0 -eq 2 -and $script:PubIP) {
            $hNow = (Parse-Addr $addr).Host
            if ($hNow -and $hNow -ne [string]$script:PubIP) {
                $lines.Add('⚠ 地址不是本机当前公网 IP：现在是 ' + [string]$script:PubIP + '，地址框里是 ' + $hNow + '（可能是宽带重播后的旧地址）')
            }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # API KEY 状态固定显示一行：以前只有「改了但没重装」时才提示，用户看不出到底启没启用
    try {
        $kOn = [string]$script:Cur.ApiKey
        if (-not $kOn) { $kOn = $txtKey.Text.Trim() }
        if ($kOn) {
            $kS = if ($kOn.Length -le 6) { '****' } else { $kOn.Substring(0,4) + '****' + $kOn.Substring($kOn.Length - 2) }
            $lines.Add('API KEY     已启用（' + $kS + '，' + [string]$kOn.Length + ' 位）：客户端要带 Authorization: Bearer …')
        } else {
            $lines.Add('API KEY     未启用：本机/局域网可直接连，别把端口暴露到公网')
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try {
        if ($script:Cur -and $script:Cur.ApiKey -and ($txtKey.Text.Trim() -ne [string]$script:Cur.ApiKey)) {
            # 连接信息页经常被截图/直播：密钥只显示前后几位，别整串明文摆出来
            $k0 = [string]$script:Cur.ApiKey
            $kShow = if ($k0.Length -le 10) { $k0.Substring(0,1) + '****' } else { $k0.Substring(0,4) + '****' + $k0.Substring($k0.Length - 2) }
            $lines.Add('⚠ API KEY 已改：引擎仍在用装载时那把（' + $kShow + '，前 4 位 + 后 2 位），客户端要按它连；重新「装载并切换」后新 KEY 才生效')
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）

    $props = $null
    $ifaceDone = $false
    if ((Is-TtsSlot $script:Cur) -or (Is-AuxSlot $script:Cur)) {
        # 声音/辅助服务没有 /props、没有 /slots（不做上下文、不做多路），只认 /v1/models 与对应接口
        $auxKConn = ''
        try { $auxKConn = [string]$script:Cur.Kind } catch { }
        $isAsrConn = Is-AuxSlot $script:Cur
        $auxIface = switch ($auxKConn) { 'asr' { '语音识别服务（POST /v1/audio/transcriptions，OpenAI 兼容）' } 'ocr' { '文字识别服务（POST /v1/ocr，OpenAI 兼容）' } 'music' { '音乐/音频生成服务（POST /v1/audio/generations）' } 'vc' { '实时变声服务（POST /v1/audio/voice-conversion，OpenAI 兼容）' } default { 'Piper 声音服务（POST /v1/audio/speech，OpenAI 兼容）' } }
        $auxSvcName = switch ($auxKConn) { 'asr' { '语音识别服务' } 'ocr' { '文字识别服务' } 'music' { '音乐生成服务' } 'vc' { '实时变声服务' } default { '声音服务' } }
        $mid = ''
        try { $mid = (Get-ApiJson ($base + '/v1/models') $hdr 1 -Quiet).data[0].id } catch { }
        if ($mid) {
            $lines.Add('模型        ' + $mid)
            $lines.Add('接口        ' + $(if ($isAsrConn) { $auxIface } else { 'Piper 声音服务（POST /v1/audio/speech，OpenAI 兼容）' }))
        } else {
            $lines.Add('接口        没有响应（' + $(if ($isAsrConn) { $auxSvcName } else { '声音服务' }) + '没起来，或地址/端口不对）')
        }
        $ifaceDone = $true
        $script:NoSvcTime = $(if ($mid) { $null } else { $now })
    }
    # 本机地址先看端口有没有在监听：没监听就没必要发 HTTP（HttpWebRequest 要等连接被拒/超时，
    # 连接页每 6 秒卡一下就是这个原因）。远程地址不能这么判断，只能照旧发请求
    $localDead = $false
    try {
        $h0 = (Parse-Addr $addr).Host
        $isLocal = ($h0 -eq '127.0.0.1') -or ($h0 -eq 'localhost') -or ($h0 -eq '::1') -or
                   ($h0 -eq $script:LanIP) -or ($h0 -eq $script:PubIP) -or ($script:PubV6 -and $h0 -eq $script:PubV6)
        if ($isLocal -and -not (Test-PortOpen $port)) { $localDead = $true }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($localDead) { $script:NoSvcTime = $now }
    # 服务没在跑的时候，HttpWebRequest 每次都要等连接被拒，而这个函数被定时器反复调用，
    # 结果就是「已连接信息」页看起来一直卡着。失败一次静默 10 秒；
    # 连续失败 3 次说明服务真的挂了，改成静默 30 秒（服务抖动时不再每 6 秒卡一下）
    $probe = (-not $localDead)
    $waitC = 10
    if ([int]$script:ConnFail -ge 3) { $waitC = 30 }
    try { if ($script:NoSvcTime -and (($now - [DateTime]$script:NoSvcTime).TotalSeconds -lt $waitC)) { $probe = $false } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($probe -and -not (Is-TtsSlot $script:Cur) -and -not (Is-AuxSlot $script:Cur)) {
        try { $props = Get-ApiJson ($base + '/props') $hdr 1 -Quiet } catch { }
        if (-not $props) {
            $script:NoSvcTime = $now
            $script:ConnFail = [int]$script:ConnFail + 1
        } else {
            $script:NoSvcTime = $null
            $script:ConnFail = 0
        }
    }
    # TTS 分支也计一次失败，避免声音服务挂了还每 6 秒 1 秒超时地卡
    if ($ifaceDone -and -not $mid) { $script:ConnFail = [int]$script:ConnFail + 1 }
    if ($props) {
        $lines.Add('模型        ' + $props.model_alias + '   (' + $props.model_ftype + ')')
        # /props 的字段可能缺失（不同引擎版本 / 加载中）：直接 [int] 会抛异常，整个函数中断、页面停在旧内容
        $slotsN = ConvertTo-IntSafe $props.total_slots 0
        # 0 路 = 没开并行（--parallel 1 时引擎回 0），别伪造"1 路"让人以为上下文是 ×1 的量
        if ($slotsN -lt 1) {
            $lines.Add('连接上限    引擎未启用并行槽位（total_slots=0），一次只服务一个请求')
            $slotsN = 0
        }
        $perSlot = 0
        try { $perSlot = ConvertTo-IntSafe $props.default_generation_settings.n_ctx 0 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($slotsN -gt 0 -and $perSlot -gt 0) {
            # /props 里的 n_ctx 是「每路」的，总量要乘回路数
            $lines.Add('连接上限    ' + $slotsN + ' 路 · 上下文合计 ' + ($perSlot * $slotsN) + ' · 每路 ' + $perSlot + ' tokens')
        } elseif ($slotsN -gt 0) {
            $lines.Add('连接上限    ' + $slotsN + ' 路 · 上下文未知（引擎没回 n_ctx）')
        } else {
            $lines.Add('上下文      ' + $(if ($perSlot -gt 0) { [string]$perSlot + ' tokens（单路）' } else { '未知（引擎没回 n_ctx）' }))
        }
    } elseif (-not $ifaceDone) {
        $lines.Add('接口        没有响应（服务没起来，或地址/端口不对，或 API KEY 不匹配）')
    }

    # 真实 TCP 连接（HTTP 短连接关得快，这里看到的就是此刻挂着的）
    $tc = @()
    try { $tc = @(Get-TcpEstablished $port) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($tc.Count -gt 0) {
        $peers = $tc | Group-Object RemoteAddress | ForEach-Object { $_.Name + '(' + $_.Count + ')' }
        $lines.Add('HTTP 连接    ' + $tc.Count + ' 个已建立：' + ($peers -join '  '))
    } else {
        $lines.Add('HTTP 连接    0 个（此刻没人挂着连接）')
    }

    # 右侧连接列表：一条一个 IP:端口，尽量保留原来选中的那条
    $sel = ''
    try { if ($lstConn.SelectedItem) { $sel = [string]$lstConn.SelectedItem } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $items = @()
    foreach ($c in $tc) { $items += ([string]$c.RemoteAddress + ':' + [string]$c.RemotePort) }
    $items = @($items | Sort-Object -Unique)
    try {
        $lstConn.BeginUpdate()
        try {
            $lstConn.Items.Clear()
            try { $lstConn.SelectedIndex = -1 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            foreach ($it in $items) { [void]$lstConn.Items.Add($it) }
            if ($sel -and ($items -contains $sel)) { $lstConn.SelectedItem = $sel }
            elseif ($items.Count -eq 1) { $lstConn.SelectedIndex = 0 }
        } finally { $lstConn.EndUpdate() }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）

    # 各个槽位（-np N 就是 N 个槽位）的忙闲与上下文占用；用 ConvertFrom-Json 保证多槽位时是数组
    $sl = @()
    try {
        if (-not $props) { throw 'no service' }
        $raw = Get-HttpText ($base + '/slots') $hdr 1
        $j = ConvertFrom-JsonCompat $raw
        if ($j -is [Array]) { $sl = @($j) } else { $sl = @($j) }
    } catch { try { Write-StartLog ('槽位状态获取失败：' + $base + ' / ' + $_.Exception.Message) } catch {} }
    if ($sl.Count -gt 0 -and $sl[0]) {
        $lines.Add('')
        $lines.Add('槽位状态（共 ' + $sl.Count + ' 路）')
        $i = 1
        foreach ($s in $sl) {
            $st = if ($s.is_processing) { '处理中' } else { '空闲  ' }
            $mp = [int]$s.n_prompt_tokens_processed
            $lines.Add(('  槽位 ' + $i + '   ' + $st + '   提示词 ' + [string]$s.n_prompt_tokens + ' tokens（已处理 ' + $mp + '），上下文上限 ' + [string]$s.n_ctx))
            $i++
        }
    }

    # 最近的请求活动：从引擎日志里挑 slot 的接单/释放行
    $act = @()
    $buf = '暂无引擎日志（点了「装载并切换」后才有）。'
    # 只取尾部 3000 字：以前 ToString() 整块（最大 40 万字）每 4 秒拷一次，还整段塞进文本框
    # 直接读当前槽位的日志文件（20KB），别读显示缓冲：缓冲会被截断，历史活动就"消失"了
    try { $buf = Get-LogTailFromFile $script:Cur.LogPath 20000 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $buf) { try { $buf = Get-LogTail 3000 } catch {} }
    foreach ($l in ($buf -split "`r?`n")) {
        if ($l -match 'launch_slot_|release:|get_availabl') { $act += $l.Trim() }
    }
    $lines.Add('')
    $lines.Add('最近请求活动')
    if ($act.Count -gt 0) {
        $tail = $act | Select-Object -Last 5
        foreach ($l in $tail) { $lines.Add('  ' + $l) }
    } else {
        # 没匹配到时只放最后几行，绝不把整段日志塞进这个文本框（会把连接页卡成几万行）
        $lines.Add('  最近没有「接单 / 释放」记录，下面是日志末尾：')
        $tailLines = @(($buf -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 6)
        if ($tailLines.Count -eq 0) { $lines.Add('  ' + $buf) }
        else { foreach ($tl in $tailLines) { $lines.Add('  ' + $tl.TrimEnd()) } }
    }

    $newConn = ($lines -join "
")
    if ($txtConn.Text -ne $newConn) {
        # 每 6 秒整块重写会把用户滚动位置/选中文本弹回顶部：相同文本直接跳过，变化时保留选择起点
        $ss0 = 0
        try { $ss0 = [int]$txtConn.SelectionStart } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $txtConn.Text = $newConn
        try { if ($ss0 -gt 0 -and $ss0 -le $txtConn.TextLength) { $txtConn.SelectionStart = $ss0 } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    Update-BlockList
}

# 右侧「已拉黑的 IP」：直接读防火墙里我们建的那批规则，所见即真实生效的
function Update-BlockList {
    $sel = ''
    try { if ($lstBlock.SelectedItem) { $sel = [string]$lstBlock.SelectedItem } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $ips = @()
    try {
        $names = Get-BlockRuleNames
        $map = Read-BlockMap
        foreach ($n in $names) {
            if ($map.ContainsKey($n)) { $ips += [string]$map[$n] }
            else { $ips += ($n -replace '^LocalAI_Block_', '') }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $ips = @($ips | Sort-Object -Unique)
    try {
        $lstBlock.BeginUpdate()
        try {
            $lstBlock.Items.Clear()
            try { $lstBlock.SelectedIndex = -1 } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            foreach ($ip in $ips) { [void]$lstBlock.Items.Add($ip) }
            if ($sel -and ($ips -contains $sel)) { $lstBlock.SelectedItem = $sel }
        } finally { $lstBlock.EndUpdate() }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

$script:TtsSyncing = $false
function Get-TtsControls { return @($lblCodecCap,$cmbCodec,$lblCodecHint,$lblDevCap,$cmbDevice,$lblDevHint,$lblStepsCap,$txtSteps,$lblStepsHint,$lblTtsNote) }
# OmniVoice 专属的三行（编解码器 / 设备 / 步数）；换成 Piper 后不再显示
function Get-TtsOmniControls { return @($lblCodecCap,$cmbCodec,$lblCodecHint,$lblDevCap,$cmbDevice,$lblDevHint,$lblStepsCap,$txtSteps,$lblStepsHint) }
function Get-LlmOnlyControls { return @($capCtx,$txtCtx,$lblCtxHint,$capKey,$txtKey,$capConn,$txtLimit,$lblConnHint,$capMem,$cmbAlloc,$cmbGpu,$lblGpuName,$lblPct,$txtPct,$lblPctUnit,$lblCalc,$lblMoe,$txtMoe,$lblMoeUnit,$lblMoeHint) }
# 20261215（模型4·API接入口）：服务地址那一整块（部署方式 + 地址框 + 跟随开关）。
# API转发 类型下整块隐藏——端口固定 1237，监听地址改由面板里的「对外暴露」决定。
function Get-NetControls { return @($capNet,$rdoLocal,$rdoLan,$rdoWan,$rdoV6,$rdoRemote,$chkFollow,$lblFollowHint,$lblAddr,$txtAddr,$lblAddrHint) }

# 声音模型下这些值从哪个控件取
function Get-CodecPathFromUi {
    try {
        $list = Get-TtsCodecList
        if ($list.Count -eq 0) { return '' }
        $i = $cmbCodec.SelectedIndex
        # 没有选中项（记录的 tokenizer 已经不在了）就返回空：不要偷偷取第 0 个，
        # 否则一保存就把错的那个写回 ini，用户的记录被覆盖
        if ($i -lt 0 -or $i -ge $list.Count) { return '' }
        return [string]$list[$i].Path
    } catch { return '' }
}
function Get-DeviceFromUi {
    if (-not $cmbDevice) { return 'Vulkan0' }
    $it = $cmbDevice.SelectedItem
    if ($it -and ([string]$it) -match '^CPU') { return 'CPU' }
    # 下拉项是 'Vulkan0（NVIDIA …）' 这种样式：原样取前面的设备号，不再一律当 Vulkan0
    if ($it -and ([string]$it) -match '^(Vulkan\d+)') { return $Matches[1] }
    return 'Vulkan0'
}
function Get-StepsFromUi {
    $n = 0
    if ($txtSteps -and [int]::TryParse($txtSteps.Text.Trim(), [ref]$n)) {
        if ($n -lt 1) { $n = 1 }; if ($n -gt 128) { $n = 128 }
        return $n
    }
    return 12
}
function Set-DeviceUi([string]$dev) {
    if (-not $cmbDevice) { return }
    $dev0 = if ([string]::IsNullOrWhiteSpace($dev)) { 'Vulkan0' } else { $dev.Trim() }
    if ($dev0 -eq 'CPU') {
        for ($i0 = 0; $i0 -lt $cmbDevice.Items.Count; $i0++) {
            if (([string]$cmbDevice.Items[$i0]) -match '^CPU') { $cmbDevice.SelectedIndex = $i0; return }
        }
        $cmbDevice.Items.Add('CPU（纯处理器）') | Out-Null
        $cmbDevice.SelectedIndex = $cmbDevice.Items.Count - 1
        return
    }
    if ($dev0 -notmatch '^(Vulkan\d+)') { $dev0 = 'Vulkan0' }
    for ($i0 = 0; $i0 -lt $cmbDevice.Items.Count; $i0++) {
        if (([string]$cmbDevice.Items[$i0]) -match ('^' + [regex]::Escape($dev0) )) { $cmbDevice.SelectedIndex = $i0; return }
    }
    # 引擎枚举到的卡比这里多（Vulkan1 之类手工加的设备）：补一项进去，别再被写成 Vulkan0
    $cmbDevice.Items.Insert([Math]::Max(0, $cmbDevice.Items.Count - 1), ($dev0 + '（未枚举）')) | Out-Null
    for ($i0 = 0; $i0 -lt $cmbDevice.Items.Count; $i0++) {
        if (([string]$cmbDevice.Items[$i0]) -match ('^' + [regex]::Escape($dev0) )) { $cmbDevice.SelectedIndex = $i0; return }
    }
}

# 用引擎的真实设备列表刷新声音模型「推理设备」下拉（保留已经选的 VulkanN）
function Sync-DeviceItems {
    if (-not $cmbDevice) { return }
    $devs0 = @(Get-GpuDevices)
    if ($devs0.Count -eq 0) { return }
    $cur0 = Get-DeviceFromUi
    $want = @()
    foreach ($d0 in $devs0) { $want += ('Vulkan' + $d0.Index + '（' + $d0.Name + '）') }
    $want += 'CPU（纯处理器）'
    $isSame = ($cmbDevice.Items.Count -eq $want.Count)
    if ($isSame) {
        for ($i1 = 0; $i1 -lt $want.Count; $i1++) { if ([string]$cmbDevice.Items[$i1] -ne $want[$i1]) { $isSame = $false; break } }
    }
    if (-not $isSame) {
        $cmbDevice.Items.Clear()
        foreach ($w in $want) { $cmbDevice.Items.Add($w) | Out-Null }
    }
    Set-DeviceUi $cur0
}

