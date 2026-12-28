# ---------- 多模型槽位：最多 4 个，每个槽位独立的目录 / 设置 / 日志 / 装载记录 ----------
# 目录结构：<程序目录>\槽位\槽1 … 槽4
$script:SlotCount = 4
$script:Slots = @()
for ($si = 1; $si -le $script:SlotCount; $si++) {
    # 四个槽位名字统一为 模型1…模型4；类型（文本/语音/图像/视频）由 Kind 决定，不写进目录名。
    $sname = '模型' + $si
    $kind  = $(if ($si -eq 2) { 'tts' } else { 'llm' })
    $sdir = Join-Path (Join-Path $script:AppDir '槽位') $sname
    # 老版目录叫 槽1…槽4；2 号槽旧目录名叫「声音模型」：改名后自动搬过来，用户不用手动挪
    $oldDir = Join-Path (Join-Path $script:AppDir '槽位') ('槽' + $si)
    $ttsDir = Join-Path (Join-Path $script:AppDir '槽位') '声音模型'
    if (-not $script:ReadOnlyCheck) {
        if (-not (Test-Path -LiteralPath $sdir)) {
            if ($si -eq 2 -and (Test-Path -LiteralPath $ttsDir)) { try { Move-Item -LiteralPath $ttsDir -Destination $sdir -Force -ErrorAction Stop } catch {} }
            elseif (Test-Path -LiteralPath $oldDir) { try { Move-Item -LiteralPath $oldDir -Destination $sdir -Force -ErrorAction Stop } catch {} }
        }
        if (-not (Test-Path -LiteralPath $sdir)) { try { New-Item -ItemType Directory -Path $sdir -Force | Out-Null } catch {} }
    }
    $eng = $EnginePath
    if ($kind -eq 'tts') { $eng = $TtsEnginePath }
    elseif ($kind -eq 'image' -or $kind -eq 'video') { $eng = $SdEnginePath }
    $script:Slots += (New-Object PSObject -Property @{
        Idx     = $si
        Name    = $sname
        BaseName = ('模型' + $si)   # 显示名基名：类型可变，叫「模型2 · 语音合成」而不是写死「声音模型」
        NameLabel = $sname
        ExtAddr = ''                # 外部接口槽位的上游地址
        ProbeAt = $null              # 外部接口最近一次连通性探测时间
        ProbeOk = $false
        Kind    = $kind
        Engine  = $eng
        Dir     = $sdir
        IniPath = (Join-Path $sdir '槽位设置.ini')
        LogPath = (Join-Path $sdir '引擎输出.log')
        RecPath = (Join-Path $sdir '装载记录.txt')
        Port    = (1233 + $si)
        Pid     = 0       # 引擎进程（llama-server / tts-server）自己的 pid
        CmdPid  = 0       # 真正拉起来的 cmd.exe 的 pid：引擎还在加载、还没有 pid 时靠它判活
        ApiKey  = ''      # 这个槽位启动引擎时实际用的密钥（用于探测和提示密钥不一致）
        Np      = 0       # 这个槽位启动时的并发上限（-np）
        BindHost = ''     # 引擎实际监听地址；Start-Engine 装载后写回，状态页/远程用它显示真实地址
        LastProbe = [DateTime]::MinValue
    })
}
$script:CurIdx = 1
$script:Cur = $script:Slots[0]
# 这个槽位是不是「声音模型」（TTS）：整套参数、引擎、界面都按它分流
function Is-TtsSlot([object]$slot) {
    if (-not $slot) { return $false }
    try { if ($slot.PSObject.Properties['Kind'] -and $slot.Kind -eq 'tts') { return $true } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $false
}
# 图像 / 视频槽位：同由 sd-server 拉起，参数比 llama.cpp 少
# 这个槽位是不是「语音识别」（ASR）：本机 asr-server.cmd 提供 OpenAI 兼容转写
function Is-AsrSlot([object]$slot) {
    if (-not $slot) { return $false }
    try { if ($slot.PSObject.Properties['Kind'] -and [string]$slot.Kind -eq 'asr') { return $true } } catch { }
    return $false
}
function Is-AuxSlot([object]$slot) {
    if (-not $slot) { return $false }
    try { if ($slot.PSObject.Properties['Kind'] -and [string]$slot.Kind -in @('asr','ocr','music','vc')) { return $true } } catch { }
    return $false
}
function Get-AuxLabel([string]$kind) {
    switch ([string]$kind) {
        'asr'   { return '语音识别（ASR）' }
        'ocr'   { return '文字识别（OCR）' }
        'music' { return '音乐/音频生成' }
        'vc'    { return '实时变声（VC）' }
        default { return '辅助服务' }
    }
}
function Get-AuxEndpoint([string]$kind) {
    switch ([string]$kind) {
        'asr'   { return '/v1/audio/transcriptions' }
        'ocr'   { return '/v1/ocr' }
        'music' { return '/v1/audio/generations' }
        'vc'    { return '/v1/audio/voice-conversion' }
        default { return '/v1/models' }
    }
}
function Get-AuxEnginePathFor([string]$kind) {
    switch ([string]$kind) {
        'asr'   { return $AsrEnginePath }
        'ocr'   { return $OcrEnginePath }
        'music' { return $MusicEnginePath }
        'vc'    { return $VcEnginePath }
        default { return $AsrEnginePath }
    }
}
function Is-SdSlot([object]$slot) {
    if (-not $slot) { return $false }
    try { if ($slot.PSObject.Properties['Kind'] -and $slot.Kind -in @('image','video')) { return $true } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $false
}
function Is-VideoSlot([object]$slot) {
    if (-not $slot) { return $false }
    try { if ($slot.PSObject.Properties['Kind'] -and $slot.Kind -eq 'video') { return $true } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $false
}
# 外部接口槽位：历史配置里的 api 已经不再支持，统一回落成大模型
function Is-ApiSlot([object]$slot) {
    return $false
}
# 20261215（模型4·API接入口）：API转发 槽位（只允许槽位4）。
# 和历史上被废弃的 api（纯转发、不监听）是两回事：apihub 自己起本机 OpenAI 兼容服务，并有聚合与按 model 名分流。
function Is-ApiHubSlot([object]$slot) {
    if (-not $slot) { return $false }
    try { if ($slot.PSObject.Properties['Kind'] -and [string]$slot.Kind -eq 'apihub') { return $true } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $false
}
function Get-SlotKindLabel([string]$kind) {
    switch ([string]$kind) {
        'asr'   { return '语音识别' }
        'ocr'   { return '文字识别' }
        'music' { return '音乐/音频生成' }
        'tts'   { return '语音合成' }
        'image' { return '图像生成' }
        'video' { return '视频生成' }
        'apihub' { return 'API转发（书库、P2P同用）' }
        'vc'    { return '实时变声（VC）' }
        default { return '大模型' }
    }
}
# 槽位类型只有一个真源：Kind。引擎路径、显示名都跟着它走，
# 这样「哪个槽位装什么」是配置而不是代码里写死 2 号槽。
# 四类：llm（llama.cpp 文本 / 多模态）、tts（Piper 语音）、image / video（sd.cpp 扩散）。
# 某一类槽位在本机自带的默认模型文件（没选过文件时直接用它，点装载就能跑）
function Get-KindDefaultModelPath([string]$k) {
    switch ($k) {
        'image' {
            $d = Join-Path $SdModelDir 'sd15-q8.gguf'
            if (Test-Path -LiteralPath $d) { return $d }
        }
        'video' {
            $d = Join-Path $SdModelDir 'wan13-q8.gguf'
            if (Test-Path -LiteralPath $d) { return $d }
        }
        'asr' {
            if (Test-Path -LiteralPath $AsrModelDir) {
                foreach ($sd in @(Get-ChildItem -LiteralPath $AsrModelDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
                    $df = @(Get-ChildItem -LiteralPath $sd.FullName -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLower() })
                    if (($df -contains 'model.bin' -and $df -contains 'config.json') -or ($df -contains 'tokens.txt' -and @($df | Where-Object { $_ -like '*.onnx' }).Count -gt 0)) { return $sd.FullName }
                }
            }
        }
        'ocr' {
            if (Test-Path -LiteralPath $OcrModelDir) {
                $subO = Get-ChildItem -LiteralPath $OcrModelDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 1
                if ($subO) { return $subO.FullName }
                return $OcrModelDir
            }
        }
        'music' {
            if (Test-Path -LiteralPath $MusicModelDir) {
                $subM = Get-ChildItem -LiteralPath $MusicModelDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 1
                if ($subM) { return $subM.FullName }
                return $MusicModelDir
            }
        }
        'tts' {
            if (Test-Path -LiteralPath $TtsModelDir) {
                $f0 = Get-ChildItem -LiteralPath $TtsModelDir -Filter '*.onnx' -File -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($f0) { return $f0.FullName }
            }
        }
        'vc' {
            # 优先 MeanVC2 ONNX（低延迟零样本，模型目录 meanvc2-onnx\int8）；其次 RVC 音色（voices\<音色>），再 Seed-VC（seedvc）。
            if (Test-Path -LiteralPath $VcModelDir) {
                $vcMean = Join-Path (Join-Path $VcModelDir 'meanvc2-onnx') 'int8'
                if (Test-Path -LiteralPath (Join-Path $vcMean 'dit_120ms.onnx')) { return $vcMean }
                $vcMeanRoot = Join-Path $VcModelDir 'meanvc2-onnx'
                if (Test-Path -LiteralPath $vcMeanRoot) { return $vcMeanRoot }
                $vcVoices = Join-Path $VcModelDir 'voices'
                if (Test-Path -LiteralPath $vcVoices) {
                    $v0 = Get-ChildItem -LiteralPath $vcVoices -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 1
                    if ($v0) { return $v0.FullName }
                }
                $vcSeed = Join-Path $VcModelDir 'seedvc'
                if (Test-Path -LiteralPath $vcSeed) { return $vcSeed }
                return $VcModelDir
            }
        }
    }
    return ''
}
# 一个槽位在四种类型间来回切，各自记各自的文件：按类型取路径，取不到才用本机默认
function Get-SlotModelPathFor([object]$slot) {
    if (-not $slot) { return '' }
    $k = ([string]$slot.Kind).Trim().ToLower()
    if ($k -notin @('llm','asr','ocr','music','tts','image','video','vc')) { $k = 'llm' }
    $p = ''
    try { $p = [string](Get-SlotIni $slot ('模型路径·' + $k)) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($p -and (Test-Path -LiteralPath $p)) {
        if ($k -in @('asr','ocr','music','vc') -and -not (Test-Path -LiteralPath $p -PathType Container)) { $p = '' }
        if ($k -eq 'tts' -and $p -notlike '*.onnx') { $p = '' }
        if (($k -eq 'image' -or $k -eq 'video') -and $p -like '*.onnx') { $p = '' }
        if ($p) { return $p }
    }
    $p = ''
    try { $p = [string](Get-SlotIni $slot '模型路径') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $reuse = ($p -and (Test-Path -LiteralPath $p))
    if ($reuse -and $k -ne 'llm') {
        # 当前路径是别的类型记下来的（比如文本槽留下的 gguf 进了图像槽），不能拿来就用
        foreach ($o in @('llm','asr','ocr','music','tts','image','video','vc')) {
            if ($o -eq $k) { continue }
            $q = ''
            try { $q = [string](Get-SlotIni $slot ('模型路径·' + $o)) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if ($q -and $q -eq $p) { $reuse = $false }
        }
        if ($k -in @('asr','ocr','music','vc') -and -not (Test-Path -LiteralPath $p -PathType Container)) { $reuse = $false }
        if ($k -eq 'tts' -and $p -notlike '*.onnx') { $reuse = $false }
        if (($k -eq 'image' -or $k -eq 'video') -and $p -like '*.onnx') { $reuse = $false }
    }
    if ($reuse) { return $p }
    if ($k -eq 'llm') {
        $lg = ''
        try { $lg = [string](Get-SlotIni $slot '自定义模型') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($lg -and (Test-Path -LiteralPath $lg)) { return $lg }
    }
    return (Get-KindDefaultModelPath $k)
}

function Set-SlotKind([object]$slot, [string]$kind) {
    if (-not $slot) { return }
    $k = ([string]$kind).Trim().ToLower()
    # 20261215（模型4·API接入口）：apihub 只允许出现在槽位4；其它槽位即使 ini 里写了也回落成大模型。
    if ($k -eq 'apihub' -and [int]$slot.Idx -ne 4) { $k = 'llm' }
    if ($k -notin @('llm','asr','ocr','music','tts','image','video','apihub','vc')) { $k = 'llm' }
    $old = ''
    try { $old = ([string]$slot.Kind).Trim().ToLower() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 一个槽位会在四种类型之间来回切：先把旧类型当前用的文件路径存回它自己的键，
    # 否则「文本槽改成图像槽」会把原来的 gguf 路径顶掉，再切回文本就找不到了
    # apihub 不加载模型文件，切进/切出时不需要搬「模型路径·apihub」这种键。
    if ($old -and $old -ne $k -and $old -ne 'apihub' -and $k -ne 'apihub') {
        $pOld = ''
        try { $pOld = [string](Get-SlotIni $slot '模型路径') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($pOld) { try { Set-SlotIni $slot ('模型路径·' + $old) $pOld } catch {} }
    }
    $slot.Kind = $k
    switch ($k) {
        'asr'   { $slot.Engine = $AsrEnginePath }
        'ocr'   { $slot.Engine = $OcrEnginePath }
        'music' { $slot.Engine = $MusicEnginePath }
        'vc'    { $slot.Engine = $VcEnginePath }
        'tts'   { $slot.Engine = $TtsEnginePath }
        'image' { $slot.Engine = $SdEnginePath }
        'video' { $slot.Engine = $SdEnginePath }
        'apihub' { $slot.Engine = $HubEnginePath }
        default { $slot.Engine = $EnginePath }
    }
    if ($k -eq 'apihub') {
        # 不要求模型文件：清掉装载源，避免切回大模型时读到一堆陈年 gguf 路径
        try { Set-SlotIni $slot '模型路径' '' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { Set-SlotIni $slot '装载源名' '' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    # 换类型后立刻把「模型路径」指到这个类型能用的文件：
    # 先找这个类型上次用过的，没有就指向本机自带引擎模型（sd15 / wan / piper 声音），
    # 这样切完类型不用手动选文件，点装载就能跑
    if ($k -ne 'apihub') {
        $pNew = Get-SlotModelPathFor $slot
        if ($pNew) {
            try { Set-SlotIni $slot '模型路径' $pNew } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { Set-SlotIni $slot '装载源名' ([IO.Path]::GetFileNameWithoutExtension($pNew)) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { Set-SlotIni $slot ('模型路径·' + $k) $pNew } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        } elseif ($old -and $old -ne $k) {
            try { Set-SlotIni $slot '模型路径' '' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { Set-SlotIni $slot '装载源名' '' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    }
    $base = ''
    try { $base = [string]$slot.BaseName } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $base) { $base = '模型' + [string]$slot.Idx }
    $slot.Name = $base
    try { $slot.NameLabel = $base + ' · ' + (Get-SlotKindLabel $k) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

# 20261216：阳光浅色主题（晴蓝底 + 白色卡片 + 高对比墨蓝文字；状态色仍保留语义）
$C_CAP   = [Drawing.Color]::FromArgb(78,99,121)
$C_HINT  = [Drawing.Color]::FromArgb(103,121,142)
$C_TEXT  = [Drawing.Color]::FromArgb(31,45,61)
$C_TITLE = [Drawing.Color]::FromArgb(16,42,67)
$C_ERR   = [Drawing.Color]::FromArgb(203,55,67)
$C_OK    = [Drawing.Color]::FromArgb(18,138,90)
$C_WARN  = [Drawing.Color]::FromArgb(178,101,0)
$C_BG    = [Drawing.Color]::FromArgb(243,248,254)
$C_PANEL = [Drawing.Color]::FromArgb(255,255,255)
$C_PANEL2 = [Drawing.Color]::FromArgb(244,249,255)
$C_CARD  = [Drawing.Color]::FromArgb(255,255,255)
$C_CARD_ACTIVE = [Drawing.Color]::FromArgb(234,245,255)
$C_INPUT = [Drawing.Color]::FromArgb(247,250,254)
$C_INPUT_FOCUS = [Drawing.Color]::FromArgb(234,244,255)
$C_INPUT_OK = [Drawing.Color]::FromArgb(232,247,240)
$C_INPUT_ERR = [Drawing.Color]::FromArgb(253,236,239)
$C_LOG_BG = [Drawing.Color]::FromArgb(248,251,255)
$C_BORDER = [Drawing.Color]::FromArgb(201,216,232)
$C_BORDER_HI = [Drawing.Color]::FromArgb(22,132,245)
$C_ACCENT = [Drawing.Color]::FromArgb(22,132,245)
$C_ACCENT2 = [Drawing.Color]::FromArgb(0,168,142)
$C_PRIMARY = [Drawing.Color]::FromArgb(22,119,232)
$C_BTN = [Drawing.Color]::FromArgb(238,245,252)
$C_BTN_HOVER = [Drawing.Color]::FromArgb(220,238,255)
$C_BTN_BORDER = [Drawing.Color]::FromArgb(197,216,236)
$C_DISABLED = [Drawing.Color]::FromArgb(147,164,184)

