# ---------- 模型自识别（20261218 第三轮）：大类 / 引擎 / 族 / 预测 / 配套 ----------
# 只读头/元数据 + 文件名兜底；不做全盘慢扫描。配套查找范围限定：模型同目录、引擎\sd\models、模型根目录。
# GGUF 头元数据缓存：键 = 路径|字节数|LastWriteTimeUtc.Ticks，避免下拉重建时重复重读全部 KV。
$script:GgufMetaCache = @{}
function Get-GgufMeta([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return @{} }
    try {
        $fi = Get-Item -LiteralPath $path -ErrorAction Stop
        $key = $path + '|' + [string]$fi.Length + '|' + [string]$fi.LastWriteTimeUtc.Ticks
        if ($script:GgufMetaCache.ContainsKey($key)) { return $script:GgufMetaCache[$key] }
        $meta = @{}
        $fs = [IO.File]::OpenRead($path); $br = New-Object IO.BinaryReader($fs)
        try {
            if ([Text.Encoding]::ASCII.GetString($br.ReadBytes(4)) -ne 'GGUF') { $script:GgufMetaCache[$key] = $meta; return $meta }
            $null = $br.ReadUInt32(); $null = $br.ReadUInt64()
            $kv = $br.ReadUInt64()
            for ($i = 0; $i -lt [int]$kv; $i++) {
                $kl = $br.ReadUInt64()
                $key2 = [Text.Encoding]::UTF8.GetString($br.ReadBytes([int]$kl))
                $type = $br.ReadUInt32()
                $val = $null
                switch ($type) {
                    0  { $val = $br.ReadByte() }
                    1  { $val = $br.ReadSByte() }
                    2  { $val = $br.ReadUInt16() }
                    3  { $val = $br.ReadInt16() }
                    4  { $val = $br.ReadUInt32() }
                    5  { $val = $br.ReadInt32() }
                    6  { $val = $br.ReadSingle() }
                    7  { $val = $br.ReadBoolean() }
                    10 { $val = $br.ReadUInt64() }
                    11 { $val = $br.ReadInt64() }
                    12 { $val = $br.ReadDouble() }
                    8  { $nl = $br.ReadUInt64(); $val = [Text.Encoding]::UTF8.GetString($br.ReadBytes([int]$nl)) }
                    9  {
                        $et = $br.ReadUInt32(); $cnt = [int]$br.ReadUInt64()
                        if ($et -eq 8) {
                            $arr = @()
                            for ($j = 0; $j -lt $cnt; $j++) { $nl = $br.ReadUInt64(); $arr += [Text.Encoding]::UTF8.GetString($br.ReadBytes([int]$nl)) }
                            $val = $arr
                        } else {
                            $size = switch ($et) { 0 {1} 1 {1} 2 {2} 3 {2} 4 {4} 5 {4} 6 {4} 7 {1} 10 {8} 11 {8} 12 {8} default {0} }
                            if ($size -gt 0) { $null = $br.ReadBytes($size * $cnt) }
                        }
                    }
                }
                if ($null -ne $val) { $meta[$key2] = $val }
            }
        } finally { $br.Dispose(); $fs.Dispose() }
        $script:GgufMetaCache[$key] = $meta
        return $meta
    } catch { return @{} }
}
# 真实 GGUF 架构键常见为 general.architecture / <arch>.architecture；兼容旧脚本的字面 architecture。
function Get-GgufArch([hashtable]$meta) {
    if (-not $meta) { return '' }
    foreach ($k in @('general.architecture', 'architecture')) {
        if ($meta.ContainsKey($k)) { return [string]$meta[$k] }
    }
    foreach ($k in $meta.Keys) { if ($k -like '*.architecture') { return [string]$meta[$k] } }
    return ''
}
function Get-GgufPooling([hashtable]$meta) {
    if (-not $meta) { return $null }
    foreach ($k in $meta.Keys) {
        if ($k -like '*pooling*') {
            $v = $meta[$k]
            if ($null -eq $v) { continue }
            if ($v -is [string]) {
                $t = $v.Trim().ToLower()
                if ($t -eq '' -or $t -in @('none', 'unspecified', 'null', 'unknown', '0', '-1')) { continue }
            } else {
                $dv = 0.0
                if ([double]::TryParse([string]$v, [ref]$dv) -and $dv -eq 0) { continue }
            }
            return $v
        }
    }
    return $null
}

function Get-SdCompanionDirs([string]$modelPath) {
    $dirs = New-Object Collections.Generic.List[string]
    if ($modelPath) {
        $d0 = Split-Path -Parent $modelPath
        if ($d0 -and (Test-Path -LiteralPath $d0) -and -not $dirs.Contains($d0)) { $dirs.Add($d0) }
    }
    if ($SdModelDir -and (Test-Path -LiteralPath $SdModelDir) -and -not $dirs.Contains($SdModelDir)) { $dirs.Add($SdModelDir) }
    foreach ($r in (Get-ModelRoots)) {
        if ($r -and (Test-Path -LiteralPath $r) -and -not $dirs.Contains($r)) { $dirs.Add($r) }
    }
    return @($dirs)
}

function Find-SdCompanions([string]$modelPath, [string]$family) {
    $found = @{}
    $dirs = Get-SdCompanionDirs $modelPath
    # 独立资产同时匹配 .gguf 与常见 .safetensors；只在限定目录内按文件名模式匹配，不做递归慢扫。
    $patterns = @{
        'VAE'   = @('wan-vae.safetensors', '*vae*.safetensors', '*vae*.gguf')
        'T5'    = @('umt5*.gguf', '*t5xxl*.gguf', '*t5*.gguf', '*t5xxl*.safetensors', '*t5*.safetensors')
        'ClipL' = @('clip_l*.gguf', '*clip-l*.gguf', 'clip_l*.safetensors', '*clip-l*.safetensors')
        'ClipG' = @('clip_g*.gguf', '*clip-g*.gguf', 'clip_g*.safetensors', '*clip-g*.safetensors')
    }
    foreach ($role in $patterns.Keys) {
        foreach ($d in $dirs) {
            foreach ($pat in $patterns[$role]) {
                $hit = Get-ChildItem -LiteralPath $d -Filter $pat -File -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($hit) { $found[$role] = $hit.FullName; break }
            }
            if ($found.ContainsKey($role)) { break }
        }
    }
    return $found
}

# 必备配套：缺了本地 sd.cpp 难以按族正确拉起。
function Get-SdRequiredCompanions([string]$family) {
    switch ($family) {
        'sd3'  { return @('T5','ClipG') }
        'flux' { return @('T5') }
        'wan'  { return @('VAE','T5') }
        default { return @() }
    }
}
# 常见独立旁挂：完整 checkpoint 往往已内置，找到只作提示，不算硬缺失。
function Get-SdOptionalCompanions([string]$family) {
    switch ($family) {
        'sd15' { return @('VAE') }
        'sdxl' { return @('VAE') }
        'sd3'  { return @('ClipL') }
        'flux' { return @('ClipL') }
        default { return @() }
    }
}

# sd.cpp --help 已声明但本机无权重、未实机验证的实验性参数族。
# 只做文件名/元数据关键词占位识别；不伪造默认尺寸/CFG/步数；所需 --llm / audio encoder / connector 仅作提示，未登记参数不透传。
function Get-SdExperimentalFamilies {
    return @(
        [pscustomobject]@{ Id='qwen-image'; Label='Qwen-Image'; Keywords=@('qwen-image','qwenimage','qwenvl','qwenvl2.5'); ExtraArgs=@('--llm qwenvl2.5'); Hints=@('需配套 qwenvl2.5 LLM 视觉编码器'); Verified=$false }
        [pscustomobject]@{ Id='flux2'; Label='FLUX.2'; Keywords=@('flux2','flux-2','mistral-small3.2'); ExtraArgs=@('--llm mistral-small3.2'); Hints=@('需配套 mistral-small3.2 LLM'); Verified=$false }
        [pscustomobject]@{ Id='ltx'; Label='LTX'; Keywords=@('ltxv','ltx-video','ltx'); ExtraArgs=@('--audio-vae','--embeddings-connectors LTXAV'); Hints=@('LTXAV 音频连接器 / 音频 VAE'); Verified=$false }
        [pscustomobject]@{ Id='minimax-h3'; Label='MiniMax-H3'; Keywords=@('minimax-h3','minimax','p-h3','h3-image','ref2va'); ExtraArgs=@('--embeddings-connectors P-H3-Image','--ref-image'); Hints=@('P-H3-Image 连接器 / Ref2VA 参考图'); Verified=$false }
        [pscustomobject]@{ Id='ideogram'; Label='Ideogram'; Keywords=@('ideogram'); ExtraArgs=@('--uncond-diffusion-model'); Hints=@('Ideogram4 无条件扩散模型参数'); Verified=$false }
        [pscustomobject]@{ Id='wan2.2-s2v'; Label='Wan2.2-S2V'; Keywords=@('wan2.2-s2v','wan-s2v','s2v'); ExtraArgs=@('--audio-encoder wav2vec2','--audio'); Hints=@('wav2vec2 音频编码器'); Verified=$false }
    )
}
function Test-SdExperimentalFamily([string]$family) {
    return [bool](@(Get-SdExperimentalFamilies) | Where-Object { $_.Id -eq [string]$family })
}

function Get-OcrMusicModelInfo([string]$dir) {
    try {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $null }
        $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)
        if ($files.Count -eq 0) { return $null }
        $names = @($files | ForEach-Object { $_.Name.ToLower() })
        $leaf = (Split-Path -Leaf $dir).ToLower()
        $joined = $leaf + ' ' + ($names -join ' ')
        $hasModelIndex = ($names -contains 'model_index.json')
        $hasConfig = ($names -contains 'config.json')
        $musicHint = $false
        if ($hasModelIndex) {
            try {
                $txt = [IO.File]::ReadAllText((Join-Path $dir 'model_index.json'), [Text.Encoding]::UTF8).ToLower()
                if ($txt -match 'stable.?audio|audioldm|musicldm|tango|ace.?step|riffusion|musicgen|diffrhythm|yu.?e|audio') { $musicHint = $true }
            } catch { }
        }
        if ($hasConfig) {
            try {
                $txt2 = [IO.File]::ReadAllText((Join-Path $dir 'config.json'), [Text.Encoding]::UTF8).ToLower()
                if ($txt2 -match 'musicgen|stable.?audio|audioldm|musicldm|audio.?encoder') { $musicHint = $true }
            } catch { }
        }
        if ($leaf -match 'music|audio|stable-audio|audioldm|musicgen|ace.?step|riffusion|diffrhythm|yu.?e|tango') { $musicHint = $true }
        if ($musicHint -and ($hasModelIndex -or $hasConfig -or (@($names | Where-Object { $_ -match '\.(safetensors|ckpt|bin|pt)$' }).Count -gt 0))) {
            $famM = $(if ($hasModelIndex) { 'music-diffusers' } else { 'music-transformers' })
            return @{ Family=$famM; Label='音乐/音频生成·' + $(if ($hasModelIndex) { 'Diffusers' } else { 'Transformers' }); Confidence='medium'; Reasons=@('检测到音乐/音频模型目录签名') }
        }
        $onnx = @($names | Where-Object { $_ -like '*.onnx' })
        $ocrName = ($joined -match 'ocr|rapidocr|paddleocr|ppocr|ch_pp|det_infer|rec_infer')
        $hasDet = @($onnx | Where-Object { $_ -match '(^|[-_.])(det|detect|dbnet|det_infer)' }).Count -gt 0
        $hasRec = @($onnx | Where-Object { $_ -match '(^|[-_.])(rec|recogn|crnn|svtr|rec_infer)' }).Count -gt 0
        if ($onnx.Count -ge 1 -and ($ocrName -or ($hasDet -and $hasRec))) {
            return @{ Family='ocr-onnx'; Label='文字识别·OCR（PaddleOCR/RapidOCR ONNX）'; Confidence='high'; Reasons=@('检测到 OCR det/rec ONNX 模型目录') }
        }
    } catch { }
    return $null
}

function Get-AsrModelInfo([string]$dir) {
    try {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $null }
        $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)
        if ($files.Count -eq 0) { return $null }
        $names = @($files | ForEach-Object { $_.Name.ToLower() })
        $leaf = (Split-Path -Leaf $dir).ToLower()
        $all = $leaf + ' ' + ($names -join ' ')
        $hasTok = ($names -contains 'tokens.txt')
        $onnx = @($names | Where-Object { $_ -like '*.onnx' })
        $enc = @($names | Where-Object { $_ -match '(^|[-_.])encoder.*\.onnx$' -or $_ -like 'encode*.onnx' }).Count -gt 0
        $dec = @($names | Where-Object { $_ -match '(^|[-_.])decoder.*\.onnx$' -or $_ -like 'decode*.onnx' }).Count -gt 0
        $joiner = @($names | Where-Object { $_ -like '*joiner*.onnx' }).Count -gt 0
        if (($names -contains 'model.bin') -and ($names -contains 'config.json')) {
            return @{ Family='asr-whisper'; Label='语音识别·Whisper（faster-whisper）'; Confidence='high'; Reasons=@('检测到 model.bin + config.json（CTranslate2 格式）') }
        }
        if ($hasTok -and $enc -and $dec -and $joiner) {
            return @{ Family='asr-transducer'; Label='语音识别·Zipformer/Transducer'; Confidence='high'; Reasons=@('检测到 tokens.txt + encoder/decoder/joiner.onnx') }
        }
        if ($hasTok -and $enc -and $dec) {
            if ($all -match 'fire.?red') { return @{ Family='asr-firered'; Label='语音识别·FireRedASR'; Confidence='high'; Reasons=@('检测到 FireRedASR ONNX 文件') } }
            return @{ Family='asr-whisper-onnx'; Label='语音识别·Whisper ONNX'; Confidence='high'; Reasons=@('检测到 tokens.txt + encoder/decoder.onnx') }
        }
        if ($hasTok -and $onnx.Count -ge 1) {
            if ($all -match 'sensevoice') { return @{ Family='asr-sensevoice'; Label='语音识别·SenseVoice'; Confidence='high'; Reasons=@('检测到 SenseVoice ONNX（tokens.txt + model*.onnx）') } }
            if ($all -match 'paraformer') { return @{ Family='asr-paraformer'; Label='语音识别·Paraformer'; Confidence='high'; Reasons=@('检测到 Paraformer ONNX（tokens.txt + model*.onnx）') } }
            if ($all -match 'dolphin') { return @{ Family='asr-dolphin'; Label='语音识别·Dolphin'; Confidence='medium'; Reasons=@('检测到 Dolphin ONNX') } }
            if ($all -match 'telespeech') { return @{ Family='asr-telespeech'; Label='语音识别·TeleSpeech'; Confidence='medium'; Reasons=@('检测到 TeleSpeech ONNX') } }
            if ($all -match 'nemo|parakeet') { return @{ Family='asr-nemo'; Label='语音识别·NeMo CTC'; Confidence='medium'; Reasons=@('检测到 NeMo ONNX') } }
            return @{ Family='asr-onnx'; Label='语音识别·ONNX'; Confidence='low'; Reasons=@('检测到 tokens.txt + ONNX 模型（按常见 Paraformer ONNX 尝试加载）') }
        }
        if (($names -contains 'config.yaml') -and (($names -contains 'model.pt') -or ($names -contains 'model.pt.avg'))) {
            return @{ Family='asr-funasr'; Label='语音识别·FunASR（需导出 ONNX）'; Confidence='low'; Reasons=@('检测到 FunASR 训练目录 model.pt；本机引擎需要 ONNX 模型（tokens.txt + model.onnx / encoder+decoder）') }
        }
    } catch { }
    return $null
}

function Get-VcModelInfo([string]$dir) {
    try {
        if ([string]::IsNullOrWhiteSpace($dir)) { return $null }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $null }
        $full = [string]$dir
        $files = @(Get-ChildItem -LiteralPath $full -File -ErrorAction SilentlyContinue)
        $subDirs = @(Get-ChildItem -LiteralPath $full -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLowerInvariant() })
        $leaf = ([IO.Path]::GetFileName($full.TrimEnd([char]92,'/'))).ToLowerInvariant()
        $meanOnnx = @($files | Where-Object { $_.Name -match '(?i)^(dit_(40|120)ms|content_(80|160)ms|speaker|vocoder)\.onnx$' })
        if ($leaf -match 'meanvc' -or $meanOnnx.Count -ge 3) {
            $meanInt8 = Join-Path $full 'int8'
            $p = $full
            if ((Test-Path -LiteralPath (Join-Path $meanInt8 'dit_120ms.onnx')) -or (Test-Path -LiteralPath (Join-Path $meanInt8 'dit_40ms.onnx'))) { $p = $meanInt8 }
            return [pscustomobject]@{ Family='vc-meanvc2'; Label='实时变声·MeanVC2 ONNX'; Confidence='high'; Reasons=@('检测到 MeanVC2 ONNX 模型目录'); Path=$p }
        }
        $seedVcHf = (@($subDirs | Where-Object { $_ -in @('models--plachta--seed-vc','models--funaudiollm--cosyvoice-300m','models--funasr--campplus','models--facebook--wav2vec2-xls-r-300m') }).Count -gt 0)
        if (($subDirs -contains 'checkpoints') -or ($subDirs -contains 'seedvc') -or ($subDirs -contains 'rmvpe' -and $subDirs -contains 'voices') -or $seedVcHf -or $leaf -match 'seed-?vc') {
            return [pscustomobject]@{ Family='vc-seedvc'; Label='实时变声·Seed-VC'; Confidence='medium'; Reasons=@('检测到 Seed-VC 模型目录'); Path=$full }
        }
        $vcPth = @($files | Where-Object { $_.Extension -ieq '.pth' })
        $vcIdx = @($files | Where-Object { $_.Extension -ieq '.index' })
        if ($vcPth.Count -gt 0 -and $vcIdx.Count -gt 0) {
            return [pscustomobject]@{ Family='vc-rvc'; Label='实时变声·RVC 音色'; Confidence='medium'; Reasons=@('检测到 RVC 音色目录（*.pth + *.index）'); Path=$full }
        }
    } catch { }
    return $null
}

function Invoke-ModelDetect([string]$path) {
    $det = [pscustomobject]@{
        Path=$path; Ext=''; Engine='none'; Family='unknown'; ProposedKind='llm'
        Prediction='auto'; NeedT5=$false; NeedClipG=$false; NeedClipL=$false; NeedVae=$false
        Label='未识别'; Confidence='unknown'; Reasons=@(); Missing=@(); Companion=@{}
        Defaults=$null; Suggested=@(); Hints=@(); PredSource=''
    }
    if ([string]::IsNullOrWhiteSpace($path)) { $det.Reasons += '路径为空'; return (Complete-ModelDetect $det) }
    if (-not (Test-Path -LiteralPath $path)) { $det.Reasons += '文件不存在'; return (Complete-ModelDetect $det) }
    $ext = [IO.Path]::GetExtension($path).ToLower()
    $name = [IO.Path]::GetFileNameWithoutExtension($path).ToLower()
    $det.Ext = $ext

    # 目录型模型（Diffusers / HF Transformers 目录）：只看配置文件名与顶层权重，不递归读大权重。
    $isDir = $false
    try { $isDir = (Get-Item -LiteralPath $path -Force).PSIsContainer } catch { }
    if ($isDir) {
        $vcInfo = $null
        try { $vcInfo = Get-VcModelInfo $path } catch { }
        if ($vcInfo) {
            $det.Family = [string]$vcInfo.Family; $det.Engine = 'vc'; $det.ProposedKind = 'vc'
            $det.Label = [string]$vcInfo.Label; $det.Confidence = [string]$vcInfo.Confidence
            $det.Reasons = @($vcInfo.Reasons)
            if ([string]$vcInfo.Path -and [string]$vcInfo.Path -ne $path) { $det.Path = [string]$vcInfo.Path }
            return (Complete-ModelDetect $det)
        }
        $dirNames = @()
        try { $dirNames = @(Get-ChildItem -LiteralPath $path -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLower() }) } catch { }
        $looksAsr = ($dirNames -contains 'model.bin') -or ($dirNames -contains 'tokens.txt') -or ($dirNames -contains 'config.yaml')
        if (-not $looksAsr) {
            $ocrMusicInfo = Get-OcrMusicModelInfo $path
            if ($ocrMusicInfo) {
                $det.Family = [string]$ocrMusicInfo.Family
                $det.Engine = $(if ($det.Family -like 'ocr-*') { 'ocr' } else { 'music' })
                $det.ProposedKind = $(if ($det.Family -like 'ocr-*') { 'ocr' } else { 'music' })
                $det.Label = [string]$ocrMusicInfo.Label; $det.Confidence = [string]$ocrMusicInfo.Confidence
                $det.Reasons = @($ocrMusicInfo.Reasons)
                return (Complete-ModelDetect $det)
            }
        }
        $asrInfo = Get-AsrModelInfo $path
        if ($asrInfo) {
            $det.Family = [string]$asrInfo.Family; $det.Engine = 'asr'; $det.ProposedKind = 'asr'
            $det.Label = [string]$asrInfo.Label; $det.Confidence = [string]$asrInfo.Confidence
            $det.Reasons = @($asrInfo.Reasons)
            return (Complete-ModelDetect $det)
        }
        # 目录里若是 gguf / 单文件 safetensors / Piper onnx，递归识别实际模型文件（用户只需要给文件夹）
        $candDir0 = @(Get-DirModelCandidatesShallow $path)
        if ($candDir0.Count -gt 0 -and [string]$candDir0[0].Path -ne $path -and (Test-Path -LiteralPath ([string]$candDir0[0].Path))) {
            $inner0 = Invoke-ModelDetect ([string]$candDir0[0].Path)
            if ($inner0) {
                try { $inner0 | Add-Member -NotePropertyName SelectedDir -NotePropertyValue $path -Force } catch { }
                return $inner0
            }
        }
        $sig = Get-ModelDirSignatures $path
        $det.Family = 'dir'
        if ($sig.Diffusers) {
            $det.ProposedKind = 'image'; $det.Label = '目录·Diffusers'; $det.Confidence = 'medium'
            $det.Reasons += '检测到 model_index.json 等 Diffusers 目录签名；不递归读取大权重'
            $det.Missing += '外部 ComfyUI/Diffusers 运行时或可靠单文件转换工具'
        } elseif ($sig.HfTransformers) {
            $det.ProposedKind = 'llm'; $det.Label = '目录·HF Transformers'; $det.Confidence = 'medium'
            $det.Reasons += '检测到 config.json 与顶层权重文件；可转 GGUF（依赖未就绪时仅出转换计划）'
            $det.Missing += 'GGUF 转换依赖（transformers/gguf/torch）或外部 Transformers 服务'
        } else {
            $det.ProposedKind = 'llm'; $det.Label = '目录·未识别'; $det.Confidence = 'low'
            $det.Reasons += '目录内未发现常见 Diffusers/HF 签名'
            $det.Missing += '结构线索不足，需人工确认模型类型'
        }
        return (Complete-ModelDetect $det)
    }

    if ($ext -eq '.safetensors') {
        if ($name -match 'musicgen|stable.?audio|audioldm|musicldm|tango|ace.?step|riffusion|diffrhythm|yu.?e|music') {
            $det.Family='music-diffusers'; $det.Engine='music'; $det.ProposedKind='music'
            $det.Label='音乐/音频生成·权重文件'; $det.Confidence='medium'
            $det.Reasons += '文件名指向音乐/音频生成模型'
            return (Complete-ModelDetect $det)
        }
        $info = Get-SdFamilyInfo $path
        $det.Family = $info.Family
        $det.Prediction = $info.Prediction
        $det.NeedT5 = $info.NeedT5; $det.NeedClipG = $info.NeedClipG
        $det.Reasons += ('族来源：' + $info.Source)
        if ($info.ArchMeta) { $det.Reasons += ('元数据架构：' + $info.ArchMeta) }
        if ($info.PredSource -eq 'family-default') {
            $det.Reasons += ('预测按族默认 ' + $info.Prediction + '，未手填时生效，可在高级参数覆盖')
        }
        if ($info.Family -eq 'unknown') {
            $det.Engine = 'sdcpp'; $det.ProposedKind = 'image'; $det.Confidence = 'unknown'
            $det.Label = '扩散·未识别'; $det.Missing += '结构线索不足，需人工确认族系'
            return (Complete-ModelDetect $det)
        }
        $det.Engine = 'sdcpp'
        $exp = @(Get-SdExperimentalFamilies) | Where-Object { $_.Id -eq $info.Family }
        if ($exp) {
            # 实验性参数族：help 声明、无本机权重、未实机验证；不伪造默认尺寸/CFG，所需配套仅作提示。
            $e = $exp[0]
            $expVideoIds = @('wan2.2-s2v', 'ltx')
            $det.ProposedKind = $(if ($expVideoIds -contains $e.Id) { 'video' } else { 'image' })
            $det.Label = $(if ($expVideoIds -contains $e.Id) { '视频·' } else { '图像·' }) + $e.Label + '·实验性(未实机)'
            $det.Confidence = 'low'
            $det.Reasons += 'sd.cpp --help 声明该参数族；本机无对应权重，未实机验证/出图'
            foreach ($h in $e.Hints) { $det.Hints += $h }
            $det.Reasons += ('高级额外参数提示：' + ($e.ExtraArgs -join ' '))
            $det.Companion = @{}
            $det.Defaults = Get-SdFamilyDefaults $info.Family
            $det.PredSource = $info.PredSource
            return (Complete-ModelDetect $det)
        }
        $det.ProposedKind = $(if ($info.Family -eq 'wan') { 'video' } else { 'image' })
        $zh = @{ sd15='SD1.5'; sdxl='SDXL'; sd3='SD3'; flux='FLUX'; wan='Wan' }
        $predTag = switch ($info.Prediction) { 'v' {'v-pred'} 'eps' {'eps'} 'flow' {'flow'} default {''} }
        $det.Label = $(if ($info.Family -eq 'wan') { '视频·Wan' } else { '图像·' + $zh[$info.Family] }) + $(if ($predTag) { '·' + $predTag } else { '' })
        $det.Confidence = switch ($info.Source) { 'metadata' {'high'} 'header' {'medium'} default {'low'} }
        $det.Companion = Find-SdCompanions $path $info.Family
        # 必备配套计入硬缺失；常见旁挂未找到时给软提示（权重已内置/已手选可忽略），不写成阻断性 Missing。
        foreach ($req in (Get-SdRequiredCompanions $info.Family)) {
            if (-not $det.Companion.ContainsKey($req)) { $det.Missing += $req }
        }
        foreach ($opt in (Get-SdOptionalCompanions $info.Family)) {
            if (-not $det.Companion.ContainsKey($opt)) { $det.Suggested += $opt }
        }
        # 推荐/有效参数（空 ini 下的族默认；显式 ini 覆盖在启动构造时优先），供详情一行摘要展示。
        $emptySpec = New-Object PSObject -Property @{ Sampler=''; Scheduler=''; SdSteps=''; SdCfg=''; SdWidth=''; SdHeight=''; ClipSkip=''; FlowShift='' }
        $det.Defaults = Resolve-SdEffective $emptySpec $info
        $det.PredSource = $info.PredSource
        return (Complete-ModelDetect $det)
    }

    if ($ext -eq '.gguf') {
        $meta = Get-GgufMeta $path
        $arch = Get-GgufArch $meta
        $pooling = Get-GgufPooling $meta
        $isMm = ($name -match '\.mmproj[-_.]' -or $name -match 'mmproj' -or $arch -match 'clip|mmproj|vision|llava|minicpm|mllama')
        if ($isMm) {
            $det.Family = 'mmproj'; $det.Engine = 'llamacpp'; $det.ProposedKind = 'llm'
            $det.Label = '多模态·mmproj（视觉编码器）'
            $det.Confidence = $(if ($name -match 'mmproj') { 'high' } else { 'medium' })
            $det.Reasons += 'GGUF 键名/架构指向视觉编码器'
            return (Complete-ModelDetect $det)
        }
        $isRerank = ($name -match 'rerank|bge-reranker|jina-reranker|cohere-reranker|ranker')
        $isEmbed = ($name -match 'embedding|bge-|gte-|m3e|e5-|jina-emb|code-emb|dmeta-emb|piccolo-embed' -or $null -ne $pooling)
        if ($isRerank) {
            $det.Family = 'rerank'; $det.Engine = 'llamacpp'; $det.ProposedKind = 'llm'
            $det.Label = '文本·Rerank'; $det.Confidence = 'medium'; $det.Reasons += '文件名/元数据指向重排序模型'
            return (Complete-ModelDetect $det)
        }
        if ($isEmbed) {
            $det.Family = 'embedding'; $det.Engine = 'llamacpp'; $det.ProposedKind = 'llm'
            $det.Label = '文本·Embedding'; $det.Confidence = 'medium'
            $det.Reasons += $(if ($null -ne $pooling) { 'GGUF pooling 元数据指向向量模型' } else { '文件名指向向量模型' })
            # 同目录 mmproj 配对提示（多模态主模型旁挂视觉编码器）
            $mm = Get-MMprojForGguf $path
            if ($mm) { $det.Companion['Mmproj'] = $mm }
            return (Complete-ModelDetect $det)
        }
        # stable-diffusion.cpp 的 .gguf 权重也是 gguf，但它是图像/视频模型，不能当文本大模型装载
        $leafG = ''
        try { $leafG = (Split-Path -Leaf (Split-Path -Parent $path)).ToLower() } catch { }
        $hintG = ($name + ' ' + $leafG + ' ' + $arch).ToLower()
        $sdFamG = ''
        if ($hintG -match '(^|[^a-z0-9])(wan|wan2|wan1[._-]?3|wan2[._-]?[12])([^a-z0-9]|$)') { $sdFamG = 'wan' }
        elseif ($hintG -match '(^|[^a-z0-9])(sdxl)([^a-z0-9]|$)') { $sdFamG = 'sdxl' }
        elseif ($hintG -match '(^|[^a-z0-9])(sd3|sd-3)([^a-z0-9]|$)') { $sdFamG = 'sd3' }
        elseif ($hintG -match '(^|[^a-z0-9])(flux)([^a-z0-9]|$)') { $sdFamG = 'flux' }
        elseif ($hintG -match '(^|[^a-z0-9])(sd15|sd1[._-]?5|sd-v1|stable-diffusion|sd)([^a-z0-9]|$)') { $sdFamG = 'sd15' }
        if ($sdFamG) {
            $det.Family = $sdFamG; $det.Engine = 'sdcpp'; $det.ProposedKind = $(if ($sdFamG -eq 'wan') { 'video' } else { 'image' })
            $zhG = @{ sd15='SD1.5'; sdxl='SDXL'; sd3='SD3'; flux='FLUX'; wan='Wan' }
            $det.Label = $(if ($sdFamG -eq 'wan') { '视频·Wan' } else { '图像·' + $zhG[$sdFamG] }) + '·GGUF'
            $det.Confidence = 'medium'
            $det.Reasons += '文件名/架构指向扩散模型 GGUF'
            $det.Companion = Find-SdCompanions $path $sdFamG
            foreach ($reqG in (Get-SdRequiredCompanions $sdFamG)) {
                if (-not $det.Companion.ContainsKey($reqG)) { $det.Missing += $reqG }
            }
            foreach ($optG in (Get-SdOptionalCompanions $sdFamG)) {
                if (-not $det.Companion.ContainsKey($optG)) { $det.Suggested += $optG }
            }
            $specG = New-Object PSObject -Property @{ Sampler=''; Scheduler=''; SdSteps=''; SdCfg=''; SdWidth=''; SdHeight=''; ClipSkip=''; FlowShift='' }
            $det.Defaults = Resolve-SdEffective $specG ([pscustomobject]@{ Family=$sdFamG; Resolution=''; Anime=$false })
            return (Complete-ModelDetect $det)
        }
        $det.Family = 'llm'; $det.Engine = 'llamacpp'; $det.ProposedKind = 'llm'
        $det.Label = '文本·GGUF'; $det.Confidence = 'medium'
        $det.Reasons += '通用 GGUF，按文本/多模态大模型处理'
        $mm = Get-MMprojForGguf $path
        if ($mm) { $det.Companion['Mmproj'] = $mm }
        return (Complete-ModelDetect $det)
    }

    if ($ext -eq '.onnx') {
        $ocrSib = $null
        try { $ocrSib = Get-OcrMusicModelInfo (Split-Path -Parent $path) } catch { }
        if ($ocrSib -and [string]$ocrSib.Family -like 'ocr-*') {
            $det.Family='ocr-onnx'; $det.Engine='ocr'; $det.ProposedKind='ocr'
            $det.Label=[string]$ocrSib.Label; $det.Confidence=[string]$ocrSib.Confidence
            $det.Reasons=@('检测到 OCR 同目录 ONNX 模型')
            return (Complete-ModelDetect $det)
        }
        # 同一目录若是 ASR ONNX 模型（tokens.txt + onnx），优先识别为语音识别，而不是 Piper TTS
        $asrSib = $null
        try { $asrSib = Get-AsrModelInfo (Split-Path -Parent $path) } catch { }
        if ($asrSib -and [string]$asrSib.Family -notlike 'asr-whisper') {
            $det.Family = [string]$asrSib.Family; $det.Engine = 'asr'; $det.ProposedKind = 'asr'
            $det.Label = [string]$asrSib.Label; $det.Confidence = [string]$asrSib.Confidence
            $det.Reasons = @($asrSib.Reasons)
            return (Complete-ModelDetect $det)
        }
        $json = $path + '.json'
        if (Test-Path -LiteralPath $json) {
            $det.Family = 'tts-onnx'; $det.Engine = 'piper'; $det.ProposedKind = 'tts'
            $det.Label = '语音·Piper'; $det.Confidence = 'high'; $det.Reasons += '存在同名 .onnx.json，判定 Piper 主模型'
        } else {
            if ($name -match 'codec|vocoder|decoder|encoder|codec') {
                $det.Family = 'onnx-audio'; $det.Label = '语音编解码器/辅助模型'
            } else {
                $det.Family = 'onnx'; $det.Label = '其他 ONNX'
            }
            $det.Engine = 'piper'; $det.ProposedKind = 'tts'; $det.Confidence = 'low'
            $det.Missing += 'Piper 同名 .onnx.json'
            $det.Reasons += '未找到同名 .onnx.json，可能是编解码器/辅助模型或其他 ONNX'
        }
        return (Complete-ModelDetect $det)
    }

    $det.Reasons += ('未知扩展名：' + $ext)
    $det.Missing += '无法识别的格式，建议改走外部引擎'
    return (Complete-ModelDetect $det)
}

# 极简选模型：用户只给一个文件夹，自动找出里面的模型并装到当前槽位。
function Get-DirModelCandidatesShallow([string]$dir) {
    $list = New-Object System.Collections.ArrayList
    try {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return @() }
        try { $vci = Get-VcModelInfo $dir; if ($vci) { [void]$list.Add([pscustomobject]@{ Path=[string]$vci.Path; Score=100 }); return @($list.ToArray()) } } catch { }
        $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)
        if ($files.Count -eq 0) { return @() }
        $names = @($files | ForEach-Object { $_.Name.ToLower() })
        # 目录型：ASR / OCR / 音乐
        try { $ai = Get-AsrModelInfo $dir; if ($ai) { [void]$list.Add([pscustomobject]@{ Path=$dir; Score=100 }); return @($list.ToArray()) } } catch { }
        try { $omi = Get-OcrMusicModelInfo $dir; if ($omi) { [void]$list.Add([pscustomobject]@{ Path=$dir; Score=100 }); return @($list.ToArray()) } } catch { }
        # Piper：优先带同名 .onnx.json 的 onnx
        $onnx = @($files | Where-Object { $_.Extension -ieq '.onnx' })
        if ($onnx.Count -gt 0) {
            $piper = @($onnx | Where-Object { Test-Path -LiteralPath ($_.FullName + '.json') } | Sort-Object Length -Descending)
            if ($piper.Count -gt 0) { [void]$list.Add([pscustomobject]@{ Path=$piper[0].FullName; Score=95 }); return @($list.ToArray()) }
            $on1 = @($onnx | Sort-Object Length -Descending)[0]
            [void]$list.Add([pscustomobject]@{ Path=$on1.FullName; Score=60 })
            return @($list.ToArray())
        }
        # Diffusers / HF 目录：保留目录路径本身，由检测函数判定图像/文本/音乐
        $hasIndex = ($names -contains 'model_index.json')
        $hasCfg = ($names -contains 'config.json')
        $hasSt = (@($files | Where-Object { $_.Extension -ieq '.safetensors' }).Count -gt 0)
        if ($hasIndex -or ($hasCfg -and $hasSt)) {
            [void]$list.Add([pscustomobject]@{ Path=$dir; Score=90 })
            return @($list.ToArray())
        }
        # 单文件权重：gguf 取最大的主模型（排除 mmproj）
        $gg = @($files | Where-Object { $_.Extension -ieq '.gguf' -and $_.Name -notmatch '(?i)mmproj' } | Sort-Object Length -Descending)
        if ($gg.Count -gt 0) { [void]$list.Add([pscustomobject]@{ Path=$gg[0].FullName; Score=80 }) }
        # safetensors 取最大主模型，排除 VAE/CLIP/T5/LoRA 等旁挂
        $st = @($files | Where-Object {
            $_.Extension -ieq '.safetensors' -and $_.Name -notmatch '(?i)(^|[-_.])(vae|clip|clip_l|clip_g|t5|text_encoder|text-encoder|audio_encoder|audio-encoder|lora|adapter|controlnet|ip-?adapter|embedding)([-_.]|$)'
        } | Sort-Object Length -Descending)
        if ($st.Count -gt 0) { [void]$list.Add([pscustomobject]@{ Path=$st[0].FullName; Score=70 }) }
        return @($list.ToArray())
    } catch { }
    return @()
}

function Find-ModelCandidates([string]$root) {
    $out = New-Object System.Collections.ArrayList
    try {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { return @() }
        $rootC = @(Get-DirModelCandidatesShallow $root)
        if ($rootC.Count -gt 0) { return $rootC }
        $queue = New-Object System.Collections.ArrayList
        foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            if ($d.Name -match '^[._]' -or $d.Name -in @('__pycache__','node_modules','.git')) { continue }
            [void]$queue.Add([pscustomobject]@{ D=$d.FullName; Depth=1 })
        }
        $visited = 0
        while ($queue.Count -gt 0 -and $visited -lt 80) {
            $q0 = $queue[0]; $queue.RemoveAt(0); $visited++
            $cc = @(Get-DirModelCandidatesShallow ([string]$q0.D))
            if ($cc.Count -gt 0) { foreach ($x in $cc) { [void]$out.Add($x) }; continue }
            if ([int]$q0.Depth -lt 2) {
                foreach ($d in @(Get-ChildItem -LiteralPath ([string]$q0.D) -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
                    if ($d.Name -match '^[._]' -or $d.Name -in @('__pycache__','node_modules','.git')) { continue }
                    [void]$queue.Add([pscustomobject]@{ D=$d.FullName; Depth=([int]$q0.Depth + 1) })
                }
            }
        }
        return @($out.ToArray())
    } catch { return @($out.ToArray()) }
}

function Show-ModelCandidatePicker([object[]]$cands, [string]$root) {
    Ensure-LoaderNative
    $dlg = [Windows.Forms.Form]::new()
    $dlg.Text = '发现多个模型'
    $dlg.ClientSize = [Drawing.Size]::new(580, 416)
    $dlg.StartPosition = 'CenterScreen'
    $dlg.FormBorderStyle = 'FixedSingle'
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.TopMost = $true
    $dlg.ShowInTaskbar = $false
    $dlg.BackColor = $C_BG
    $dlg.Font = Get-UiFontRole 'DialogBody'
    try { $dlg.add_HandleCreated({ param($s,$e) try { [LoaderUiNative]::EnableDarkTitle($s.Handle) } catch { } }) } catch { }

    $title = New-Label '发现多个模型' 18 14 544 28 $script:UiTokens.FontSizes.DialogTitle $true $C_TITLE
    $sub = New-Label '选择这次要装载的模型，识别后会自动写入当前槽位并登记到装载源。' 18 46 544 22 $script:UiTokens.FontSizes.Hint $false $C_HINT
    $dlg.Controls.Add($title); $dlg.Controls.Add($sub)

    $card = [Windows.Forms.Panel]::new()
    $card.Location = [Drawing.Point]::new(16, 78)
    $card.Size = [Drawing.Size]::new(548, 270)
    $card.Padding = [Windows.Forms.Padding]::new(8)
    Set-CardSurface $card 10 $C_PANEL $C_BORDER $false

    $lb = [Windows.Forms.ListBox]::new()
    $lb.Dock = 'Fill'
    $lb.BorderStyle = 'None'
    $lb.BackColor = $C_PANEL
    $lb.ForeColor = $C_TEXT
    $lb.DrawMode = [Windows.Forms.DrawMode]::OwnerDrawFixed
    $lb.ItemHeight = 32
    $lb.IntegralHeight = $false
    $lb.HorizontalScrollbar = $false
    Set-ListInputTheme $lb
    $lb.Font = Get-UiFontRole 'Body'
    $lb.BackColor = $C_PANEL

    foreach ($c in $cands) {
        $p0 = [string]$c.Path
        $nm0 = [IO.Path]::GetFileName($p0.TrimEnd([char]92,'/'))
        if (-not $nm0) { $nm0 = $p0 }
        $lbTxt = $nm0
        try { $d0 = Get-DetectCached $p0; if ($d0 -and [string]$d0.Label) { $lbTxt = $nm0 + '  ·  ' + [string]$d0.Label } } catch { }
        [void]$lb.Items.Add($lbTxt)
    }
    if ($lb.Items.Count -gt 0) { $lb.SelectedIndex = 0 }

    $lb.add_DrawItem({
        param($s,$e)
        try {
            if ($e.Index -lt 0 -or $e.Index -ge $s.Items.Count) { return }
            $g = $e.Graphics
            $r = $e.Bounds
            if ($r.Width -le 0 -or $r.Height -le 0) { return }
            $selected = (($e.State -band [Windows.Forms.DrawItemState]::Selected) -ne 0)
            $bg = $(if ($selected) { $C_PRIMARY } else { $C_PANEL })
            $fg = $(if ($selected) { [Drawing.Color]::White } else { $C_TEXT })
            $br = [Drawing.SolidBrush]::new($bg)
            $g.FillRectangle($br, $r)
            $br.Dispose()
            $txt = [string]$s.Items[$e.Index]
            $tr = [Drawing.Rectangle]::new($r.X + 12, $r.Y, [Math]::Max(1, $r.Width - 24), $r.Height)
            $flags = [Windows.Forms.TextFormatFlags]::VerticalCenter -bor [Windows.Forms.TextFormatFlags]::Left -bor [Windows.Forms.TextFormatFlags]::EndEllipsis -bor [Windows.Forms.TextFormatFlags]::NoPrefix
            [Windows.Forms.TextRenderer]::DrawText($g, $txt, $s.Font, $tr, $fg, $flags)
        } catch { }
    })
    $card.Controls.Add($lb)
    $dlg.Controls.Add($card)

    $cnt = New-Label ("共 " + [string]$lb.Items.Count + " 个候选模型 · 双击可直接确认") 18 358 360 20 $script:UiTokens.FontSizes.Small $false $C_HINT
    $dlg.Controls.Add($cnt)
    $ok = New-Button '就装这个' 366 368 112 $true
    $cancel = New-Button '取消' 488 368 76 $false
    $dlg.Controls.Add($ok); $dlg.Controls.Add($cancel)
    $ok.add_Click({ $dlg.DialogResult = [Windows.Forms.DialogResult]::OK; $dlg.Close() })
    $cancel.add_Click({ $dlg.DialogResult = [Windows.Forms.DialogResult]::Cancel; $dlg.Close() })
    $lb.add_DoubleClick({ if ($lb.SelectedIndex -ge 0) { $dlg.DialogResult = [Windows.Forms.DialogResult]::OK; $dlg.Close() } })
    $dlg.add_Shown({ try { $dlg.Activate(); $lb.Focus() } catch { } })
    $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel
    $r = $dlg.ShowDialog()
    $idx = $lb.SelectedIndex
    $dlg.Dispose()
    if ($r -eq [Windows.Forms.DialogResult]::OK -and $idx -ge 0 -and $idx -lt $cands.Count) { return [string]$cands[$idx].Path }
    return ''
}

# 识别缓存：路径+字节数+LastWriteTimeUtc.Ticks 为键，UI 重建不重复解析大模型头。
$script:DetectCache = @{}
function Get-DetectCached([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $fi = Get-Item -LiteralPath $path -ErrorAction Stop
        $key = $path + '|' + [string]$fi.Length + '|' + [string]$fi.LastWriteTimeUtc.Ticks
        if ($script:DetectCache.ContainsKey($key)) { return $script:DetectCache[$key] }
        $d = Invoke-ModelDetect $path
        $script:DetectCache[$key] = $d
        return $d
    } catch { return $null }
}

# 详情行纯格式化：标签 + 推断原因 + 必备配套缺失 + 常见旁挂提示（可单测，不依赖 UI 控件）。
function Format-DetectDetail([object]$det) {
    if (-not $det) { return '' }
    $parts = @([string]$det.Label)
    if ($det.Reasons -and $det.Reasons.Count) { $parts += ($det.Reasons -join '；') }
    if ($det.Missing -and $det.Missing.Count) { $parts += ('配套缺失：' + ($det.Missing -join '、')) }
    if ($det.Suggested -and $det.Suggested.Count) {
        $parts += ('未发现常见 ' + ($det.Suggested -join '、') + '，若权重已内置或已手选可忽略')
    }
    if ($det.Hints -and $det.Hints.Count) {
        $parts += ('提示：' + ($det.Hints -join '、'))
    }
    if ($det.Companion -and $det.Companion.Count) {
        $opt = @($det.Companion.Keys | Where-Object { $_ -ne 'Mmproj' })
        if ($opt.Count) { $parts += ('常见旁挂：' + ($opt -join '、') + '（若已内置/已手选可忽略）') }
    }
    if ($det.Defaults) {
        $d = $det.Defaults
        $seg = @()
        if ($d.Sampler) { $seg += ($d.Sampler + '/' + $d.Scheduler) }
        if ($d.Steps -gt 0) { $seg += ([string]$d.Steps + '步') }
        if ($d.Cfg -ge 0) { $seg += ('CFG' + [string]$d.Cfg) }
        if ($d.Width -gt 0) { $seg += ([string]$d.Width + 'x' + [string]$d.Height) }
        if ($d.ClipSkip -ne 0) { $seg += ('CLIP skip ' + $d.ClipSkip) }
        if ($d.FlowShift -ge 0) { $seg += ('FlowShift ' + $d.FlowShift) }
        if ($seg.Count) { $parts += ('默认：' + ($seg -join ' · ') + '；未手填时生效，可在高级参数覆盖') }
    }
    if ($det.RuntimePlan) {
        $p = $det.RuntimePlan
        $rtLabel = switch ([string]$p.Status) {
            'experimental' { '实验性·未实机/未就绪' }
            default { switch ([string]$p.Runtime) { 'native' {'原生'} 'convert' {'需转换'} 'external' {'外部引擎'} 'cloud' {'云 API'} default {'暂缺适配器'} } }
        }
        $rseg = @($rtLabel, $p.Status, $(if ($p.Ready) { '可启动' } else { '未就绪' }))
        $line = '运行时：' + ($rseg -join ' · ')
        if ($p.Reason) { $line += '；' + $p.Reason }
        if ($p.NextStep) { $line += '；下一步：' + $p.NextStep }
        if ($p.ArtifactDir) { $line += '；转换产物：' + $p.ArtifactDir }
        $parts += $line
    }
    # 第16章：统一可载入状态标签 + 证据明细（类型/族/模态/格式/预测来源/后端建议/必需可选缺失/已搜目录）。
    try {
        $rd = Get-ModelLoadReadiness $det
        $st = Format-ModelLoadStatus $rd
        $parts += $st.Label
        foreach ($l in $st.Lines) { if ($l) { $parts += $l } }
    } catch { }  # intentionally ignored: 详情渲染容错，不阻断主界面
    return ($parts -join ' · ')
}

# ================= 通用适配层（20261218：多模态/运行时/转换/外部引擎决策） =================
# 目录签名：只看配置文件名与顶层权重，不递归读取大权重；供 Diffusers / HF Transformers 目录识别。
function Get-ModelDirSignatures([string]$dir) {
    $sig = [pscustomobject]@{ IsDir=$false; Diffusers=$false; HfTransformers=$false; HasWeights=$false; Weights=@(); Note='' }
    if ([string]::IsNullOrWhiteSpace($dir)) { return $sig }
    if (-not (Test-Path -LiteralPath $dir)) { return $sig }
    try { $item = Get-Item -LiteralPath $dir -Force } catch { return $sig }
    if (-not $item.PSIsContainer) { return $sig }
    $sig.IsDir = $true
    $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)
    $names = @($files | ForEach-Object { $_.Name.ToLower() })
    $sig.Weights = @($files | Where-Object { $_.Extension -in @('.safetensors', '.gguf', '.bin', '.onnx') } | ForEach-Object { $_.FullName })
    $sig.HasWeights = $sig.Weights.Count -gt 0
    $hasModelIndex = $names -contains 'model_index.json'
    $hasConfig = $names -contains 'config.json'
    $subDirs = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLower() })
    $diffuserSub = @('unet', 'transformer', 'vae', 'text_encoder', 'text_encoder_2', 'image_encoder')
    $sig.Diffusers = $hasModelIndex -and (($subDirs | Where-Object { $diffuserSub -contains $_ }).Count -gt 0)
    $sig.HfTransformers = (-not $sig.Diffusers) -and $hasConfig -and $sig.HasWeights
    if ($sig.Diffusers) { $sig.Note = 'Diffusers 目录；权重未递归读取' }
    elseif ($sig.HfTransformers) { $sig.Note = 'HF Transformers 目录；权重未递归读取' }
    return $sig
}

# 本机真实引擎能力清单；版本/特性以 engine-help 下 --help 与 --version 输出为准，不凭旧文档。
function Get-RuntimeCapability([string]$runtime) {
    switch ([string]$runtime) {
        'llamacpp' {
            return [pscustomobject]@{
                Runtime='llamacpp'; Version='0.9.0-dev (build 1, commit 494d0f4)'; HelpFile='engine-help/llama-server-help.txt'
                Formats=@('gguf'); Domains=@('llm', 'embedding')
                Features=@('--model', '--model-url', '--hf-file', '--models-dir router', '--lora', '--lora-scaled', '--control-vector', '--spec-draft-model', '--embedding', '--rerank', '--pooling none/mean/cls/last/rank', '--mmproj', '--mmproj-auto', '--api-key', '--chat-template', '--tts-lang', '--tts-voice')
                Limits=@('help 未提供 STT/asr 端点', '音频生成 TTS 能力依赖对应权重，本机未实机验证')
            }
        }
        'sdcpp' {
            return [pscustomobject]@{
                Runtime='sdcpp'; Version='stable-diffusion.cpp commit 52491bd'; HelpFile='engine-help/sd-server-help.txt'
                Formats=@('safetensors', 'gguf(量化)'); Families=@('sd15', 'sdxl', 'sd3', 'flux', 'wan')
                HelpDeclared=@(
                    'qwen-image: --llm qwenvl2.5 / --qwen-image-layers / sigma preset qwen-image-2.1-turbo',
                    'flux2: --llm mistral-small3.2 / scheduler flux2',
                    'ltx: --audio-vae / --embeddings-connectors LTXAV / scheduler ltx2',
                    'minimax-h3: --embeddings-connectors P-H3-Image / sigmas minimax-h3-image / h3_av_flow / Ref2VA --ref-image',
                    'ideogram: --uncond-diffusion-model Ideogram4 CFG',
                    'wan2.2-s2v: --audio-encoder wav2vec2 / --audio',
                    'controlnet', 'lora', 'vae', 'clip-l/g/vision', 't5xxl', 'esrgan upscale', 'hires fix'
                )
                Limits=@('help 仅证明二进制接受这些参数；本机无对应权重，未实机出图', 'qwen-image/flux2/ltx/h3/ideogram 等族需真实权重回归')
            }
        }
        'piper' {
            return [pscustomobject]@{
                Runtime='piper'; Version='bundled (piper.exe + onnxruntime)'; HelpFile='引擎/piper/tts_server.py'
                Formats=@('onnx'); Features=@('同名 .onnx.json 配置', 'espeak-ng-data', 'onnxruntime')
                Limits=@('Piper 引擎自身只做语音合成；ASR/OCR/音乐/图像/视频由各自引擎槽位承担')
            }
        }
        'asr' {
            return [pscustomobject]@{
                Runtime='asr'; Version='bundled asr_server.py (faster-whisper 1.2.1 / sherpa-onnx 2.0.4)'; HelpFile='引擎/asr/asr_server.py'
                Formats=@('faster-whisper 目录', 'onnx'); Domains=@('asr')
                Features=@('/v1/audio/transcriptions', '/v1/audio/translations', 'multipart/原始音频', 'json/text/srt/vtt/verbose_json')
                Limits=@('FunASR model.pt 目录已纳入兼容启动流程（引擎按可用后端尝试）')
            }
        }
        'ocr' {
            return [pscustomobject]@{
                Runtime='ocr'; Version='bundled ocr_server.py (RapidOCR / onnxruntime)'; HelpFile='引擎/ocr/ocr_server.py'
                Formats=@('onnx', 'ocr dir'); Domains=@('ocr')
                Features=@('/v1/ocr', '/ocr', '/v1/vision/ocr', 'JSON image_base64 / multipart / 原始图片', 'RapidOCR 默认中文模型')
                Limits=@()
            }
        }
        'music' {
            return [pscustomobject]@{
                Runtime='music'; Version='bundled music_server.py (Diffusers 0.43 / Transformers MusicGen)'; HelpFile='引擎/music/music_server.py'
                Formats=@('diffusers dir', 'transformers dir', 'safetensors'); Domains=@('music', 'audio')
                Features=@('/v1/audio/generations', '/v1/music/generations', 'WAV/JSON 响应', 'diffusers / MusicGen / 上游代理')
                Limits=@()
            }
        }
        'vc' {
            return [pscustomobject]@{
                Runtime='vc'; Version='bundled vc_service.py (MeanVC2 ONNX / Seed-VC / RVC)'; HelpFile='引擎/vc/vc_service.py'
                Formats=@('meanvc2 onnx dir', 'seed-vc dir', 'rvc voice dir'); Domains=@('vc', 'audio')
                Features=@('/v1/audio/voice-conversion', 'MeanVC2 / Seed-VC / RVC', 'JSON 或原始音频体', 'WAV 或 JSON 响应')
                Limits=@('模型权重不随发布包；无权重时服务可启动，变声请求返回 503')
            }
        }
        default {
            return [pscustomobject]@{ Runtime=[string]$runtime; Version='unknown'; Formats=@(); Features=@(); Limits=@('未在本机引擎能力清单中') }
        }
    }
}

# 适配器目录：每个适配器描述运行时类别、模态、输入/配套、转换需求、健康检查与能力位。
function Get-ModelAdapterCatalog {
    return @(
        [pscustomobject]@{ AdapterId='llamacpp-gguf-llm'; Runtime='native'; Modality='llm'; InputExts=@('.gguf'); Families=@('llm'); RequiredCompanions=@(); OptionalCompanions=@('Mmproj'); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='gguf'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='通用 GGUF 文本/对话模型；架构线索不足时低置信回落此项' }
        [pscustomobject]@{ AdapterId='llamacpp-mmproj'; Runtime='native'; Modality='multimodal'; InputExts=@('.gguf'); Families=@('mmproj'); RequiredCompanions=@('MainGguf'); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='gguf'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='视觉编码器，需与主 GGUF 配对由 llama-server 挂载' }
        [pscustomobject]@{ AdapterId='llamacpp-embedding'; Runtime='native'; Modality='embedding'; InputExts=@('.gguf'); Families=@('embedding'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='gguf'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/embeddings'; Hosted=$true; Status='supported'; Notes='向量模型；llama-server 以 --embedding 提供嵌入端点' }
        [pscustomobject]@{ AdapterId='llamacpp-rerank'; Runtime='native'; Modality='rerank'; InputExts=@('.gguf'); Families=@('rerank'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='gguf'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$false; HealthPath='/v1/rerank'; Hosted=$true; Status='supported'; Notes='重排序模型；llama-server 以 --rerank 提供排序端点' }
        [pscustomobject]@{ AdapterId='sdcpp-image'; Runtime='native'; Modality='image'; InputExts=@('.safetensors'); Families=@('sd15', 'sdxl', 'sd3', 'flux'); RequiredCompanions=@(); OptionalCompanions=@('VAE', 'ClipL'); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='safetensors'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$false; HealthPath='/sdapi/v1/options'; Hosted=$true; Status='supported'; Notes='sd.cpp 原生图像模型；必备配套按族由 Get-SdRequiredCompanions 动态判定，静态清单不写死 T5/ClipG' }
        [pscustomobject]@{ AdapterId='sdcpp-wan'; Runtime='native'; Modality='video'; InputExts=@('.safetensors'); Families=@('wan'); RequiredCompanions=@('VAE', 'T5'); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='safetensors'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$false; HealthPath='/sdapi/v1/options'; Hosted=$true; Status='supported'; Notes='sd.cpp 原生视频模型（Wan）' }
        [pscustomobject]@{ AdapterId='piper-onnx'; Runtime='native'; Modality='tts'; InputExts=@('.onnx'); Families=@('tts-onnx'); RequiredCompanions=@('OnnxJson'); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='onnx'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$false; HealthPath='/health'; Hosted=$true; Status='supported'; Notes='Piper 语音主模型；需同名 .onnx.json' }
        [pscustomobject]@{ AdapterId='asr-faster-whisper'; Runtime='native'; Modality='asr'; InputExts=@(''); Families=@('faster-whisper'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='faster-whisper dir'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='Whisper / distil-whisper CTranslate2 目录（model.bin + config.json + tokenizer.json）' }
        [pscustomobject]@{ AdapterId='asr-sherpa-onnx'; Runtime='native'; Modality='asr'; InputExts=@('.onnx', ''); Families=@('sensevoice','paraformer','transducer','whisper-onnx','firered','dolphin','nemo','telespeech','onnx'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='onnx dir'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='sherpa-onnx 离线识别：SenseVoice / Paraformer / Zipformer / Whisper ONNX / FireRedASR 等' }
        [pscustomobject]@{ AdapterId='ocr-rapidocr'; Runtime='native'; Modality='ocr'; InputExts=@('.onnx', ''); Families=@('ocr-onnx'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='ocr onnx dir'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='RapidOCR / PaddleOCR ONNX 目录（默认内置中文模型，也可替换 det/rec/cls）' }
        [pscustomobject]@{ AdapterId='music-diffusers'; Runtime='native'; Modality='music'; InputExts=@('', '.safetensors'); Families=@('music-diffusers','music-transformers'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='diffusers / transformers audio dir'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='本机音乐/音频生成服务：Diffusers 音频管线、MusicGen、上游代理' }
        [pscustomobject]@{ AdapterId='vc-native'; Runtime='native'; Modality='vc'; InputExts=@('', '.onnx'); Families=@('vc-meanvc2','vc-seedvc','vc-rvc'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='vc model dir'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='实时变声（VC）：MeanVC2 ONNX / Seed-VC / RVC 音色目录，POST /v1/audio/voice-conversion' },
        [pscustomobject]@{ AdapterId='hf-transformers-dir'; Runtime='native'; Modality='llm'; InputExts=@(''); Families=@('dir'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='HF Transformers dir'; OutputExt=''; Deps=@('transformers', 'torch'); EstimatedDiskMB=0 }; OpenAICompatible=$true; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='HF 目录纳入本机兼容加载流程；失败时查看日志确认依赖' }
        [pscustomobject]@{ AdapterId='diffusers-dir'; Runtime='native'; Modality='image'; InputExts=@(''); Families=@('dir'); RequiredCompanions=@(); OptionalCompanions=@(); Conversion=[pscustomobject]@{ Needed=$false; SourceFormat='Diffusers dir'; OutputExt=''; Deps=@(); EstimatedDiskMB=0 }; OpenAICompatible=$false; HealthPath='/v1/models'; Hosted=$true; Status='supported'; Notes='Diffusers 目录纳入本机兼容加载流程；图像/音频按槽位区分' }
    )
}

# 外部运行时目录：探活端点、命令模板、可执行/脚本名与模型目录环境变量；未托管进程时只做探活与命令预览。
function Get-ExternalRuntimeCatalog {
    return @(
        [pscustomobject]@{ RuntimeId='ollama'; Kind='llm'; BaseUrl='http://127.0.0.1:11434'; ProbePaths=@('/v1/models'); OpenAICompatible=$true; Managed=$false; LaunchTemplate='ollama serve'; ExeNames=@('ollama.exe'); ScriptNames=@(); ModelDirEnv='OLLAMA_MODELS'; Notes='本机 Ollama 服务；未托管进程，仅探活与命令预览' }
        [pscustomobject]@{ RuntimeId='lmstudio'; Kind='llm'; BaseUrl='http://127.0.0.1:1234'; ProbePaths=@('/v1/models'); OpenAICompatible=$true; Managed=$false; LaunchTemplate='LM Studio 本地服务器启动'; ExeNames=@('lm-studio.exe','LM Studio.exe'); ScriptNames=@(); ModelDirEnv=''; Notes='LM Studio 兼容 OpenAI 接口；未托管进程' }
        [pscustomobject]@{ RuntimeId='vllm'; Kind='llm'; BaseUrl='http://127.0.0.1:8000'; ProbePaths=@('/v1/models'); OpenAICompatible=$true; Managed=$false; LaunchTemplate='vllm serve <model>'; ExeNames=@('vllm.exe'); ScriptNames=@(); ModelDirEnv=''; Notes='vLLM 服务；未托管进程' }
        [pscustomobject]@{ RuntimeId='transformers-serve'; Kind='llm'; BaseUrl='http://127.0.0.1:8080'; ProbePaths=@('/v1/models'); OpenAICompatible=$true; Managed=$false; LaunchTemplate='python -m transformers serve <model>'; ExeNames=@('python.exe'); ScriptNames=@('serve.py'); ModelDirEnv=''; Notes='Transformers 兼容服务；未托管进程' }
        [pscustomobject]@{ RuntimeId='comfyui'; Kind='image'; BaseUrl='http://127.0.0.1:8188'; ProbePaths=@('/system_stats'); OpenAICompatible=$false; Managed=$false; LaunchTemplate='python main.py'; ExeNames=@('python.exe'); ScriptNames=@('main.py'); ModelDirEnv=''; Notes='ComfyUI 独立外部运行时；不属于 sd.cpp 本地加载' }
        [pscustomobject]@{ RuntimeId='diffusers-service'; Kind='image'; BaseUrl='http://127.0.0.1:7860'; ProbePaths=@('/health', '/v1/models'); OpenAICompatible=$false; Managed=$false; LaunchTemplate='diffusers WebUI 启动脚本'; ExeNames=@('python.exe'); ScriptNames=@('app.py','webui.py','server.py'); ModelDirEnv=''; Notes='Diffusers 独立外部服务；未托管进程' }
        [pscustomobject]@{ RuntimeId='gpt-sovits'; Kind='tts'; BaseUrl='http://127.0.0.1:9880'; ProbePaths=@('/'); OpenAICompatible=$false; Managed=$false; LaunchTemplate='api_v2.py 启动脚本'; ExeNames=@('python.exe'); ScriptNames=@('api_v2.py'); ModelDirEnv=''; Notes='GPT-SoVITS 语音外部运行时；未托管进程' }
        [pscustomobject]@{ RuntimeId='cosyvoice'; Kind='tts'; BaseUrl='http://127.0.0.1:50000'; ProbePaths=@('/'); OpenAICompatible=$false; Managed=$false; LaunchTemplate='CosyVoice 服务脚本'; ExeNames=@('python.exe'); ScriptNames=@('webui.py','server.py'); ModelDirEnv=''; Notes='CosyVoice 语音外部运行时；未托管进程' }
        [pscustomobject]@{ RuntimeId='fish-speech'; Kind='tts'; BaseUrl='http://127.0.0.1:8080'; ProbePaths=@('/v1/models'); OpenAICompatible=$true; Managed=$false; LaunchTemplate='fish-speech 服务脚本'; ExeNames=@('python.exe'); ScriptNames=@('server.py','api.py'); ModelDirEnv=''; Notes='Fish Speech 语音外部运行时；未托管进程' }
    )
}

# 外部运行时本机安装探测：只查 PATH、常见安装目录与显式路径，不做全盘慢扫；找不到且 URL 不通时标记 not-installed-or-down。
function Find-ExternalRuntimeInstall([string]$runtimeId, [string]$explicitPath = '') {
    $res = [pscustomobject]@{ RuntimeId=[string]$runtimeId; Found=$false; ExecPath=''; WorkDir=''; LaunchScript=''; Source=''; Candidates=@(); Notes='未在 PATH/常见目录/显式路径发现可执行文件或启动脚本' }
    $cat = @(Get-ExternalRuntimeCatalog) | Where-Object { $_.RuntimeId -eq [string]$runtimeId } | Select-Object -First 1
    if (-not $cat) { $res.Notes = '未知外部运行时：' + [string]$runtimeId; return $res }
    # 1) 显式路径优先（ini/环境变量提供的安装目录或可执行文件）。
    if (-not [string]::IsNullOrWhiteSpace($explicitPath)) {
        if (Test-Path -LiteralPath $explicitPath) {
            $item = Get-Item -LiteralPath $explicitPath -Force
            if ($item.PSIsContainer) { $res.WorkDir = $item.FullName; $res.LaunchScript = '' } else { $res.ExecPath = $item.FullName; $res.WorkDir = $item.DirectoryName }
            $res.Found = $true; $res.Source = 'explicit'; $res.Notes = '显式路径指定的安装位置'; return $res
        }
        $res.Candidates += $explicitPath
    }
    # 2) PATH 中可执行文件；通用 python.exe 不作为独立安装证据（需配合启动脚本）。
    foreach ($exe in @($cat.ExeNames)) {
        if ([string]::IsNullOrWhiteSpace($exe)) { continue }
        if ($exe -eq 'python.exe') { continue }
        $cmd = Get-Command -Name $exe -ErrorAction SilentlyContinue
        if ($cmd) { $res.ExecPath = $cmd.Source; $res.WorkDir = Split-Path -Parent $cmd.Source; $res.Found = $true; $res.Source = 'PATH'; $res.Notes = 'PATH 中发现可执行文件'; return $res }
    }
    # 3) 常见安装目录（浅层：根目录下一级目录）；不递归全盘。通用 python.exe 不单独算作安装证据。
    $roots = @($env:LOCALAPPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)}, (Join-Path $env:USERPROFILE 'AppData\Local\Programs')) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique
    foreach ($root in $roots) {
        $subs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Select-Object -First 40)
        foreach ($sub in $subs) {
            foreach ($sc in @($cat.ScriptNames)) {
                $hit = Join-Path $sub.FullName $sc
                if (Test-Path -LiteralPath $hit) { $res.LaunchScript = $hit; $res.WorkDir = $sub.FullName; $res.Found = $true; $res.Source = 'common-dir'; $res.Notes = '常见安装目录发现启动脚本'; return $res }
            }
            foreach ($exe in @($cat.ExeNames)) {
                if ($exe -eq 'python.exe') { continue }
                $hit = Join-Path $sub.FullName $exe
                if (Test-Path -LiteralPath $hit) { $res.ExecPath = $hit; $res.WorkDir = $sub.FullName; $res.Found = $true; $res.Source = 'common-dir'; $res.Notes = '常见安装目录发现可执行文件'; return $res }
            }
        }
    }
    return $res
}

# 外部运行时综合计划：安装探测 + 探活 + 命令模板；进程托管与 GUI 配置未完成，不自动启动外部进程。
function Get-ExternalRuntimePlan([string]$runtimeId, [string]$explicitPath = '', [string]$baseUrl = '') {
    $cat = @(Get-ExternalRuntimeCatalog) | Where-Object { $_.RuntimeId -eq [string]$runtimeId } | Select-Object -First 1
    $install = Find-ExternalRuntimeInstall $runtimeId $explicitPath
    $probeUrl = [string]$baseUrl
    if ([string]::IsNullOrWhiteSpace($probeUrl)) { $probeUrl = $(if ($cat) { $cat.BaseUrl } else { '' }) }
    if ($probeUrl -and $probeUrl -notmatch '^https?://') { $probeUrl = 'http://' + $probeUrl }
    $alive = Test-ExternalRuntimeAlive $probeUrl $runtimeId
    $status = 'not-installed-or-down'
    if ($install.Found -and $alive.Ok) { $status = 'installed-and-alive' }
    elseif ($install.Found) { $status = 'installed-only' }
    elseif ($alive.Ok) { $status = 'remote-alive' }
    $cmd = $(if ($cat) { $cat.LaunchTemplate } else { '' })
    if ($install.LaunchScript) { $cmd = 'python ' + $install.LaunchScript }
    return [pscustomobject]@{
        RuntimeId=[string]$runtimeId; Kind=$(if ($cat) { $cat.Kind } else { '' }); BaseUrl=$probeUrl
        Managed=$false; Status=$status; Install=$install; Alive=$alive
        CommandTemplate=$cmd; WorkDir=$install.WorkDir; ModelDirEnv=$(if ($cat) { $cat.ModelDirEnv } else { '' })
        OpenAICompatible=$(if ($cat) { $cat.OpenAICompatible } else { $false })
        Boundary='进程托管与 GUI 配置未完成；当前仅安装探测、探活与命令预览，不自动启动外部进程'
    }
}

# 预留模态描述符：STT 已由 asr 槽位原生托管；音乐 / OCR 当前未托管启动；云 API 需用户提供 URL 与密钥引用。
function Get-ReservedAdapterDescriptors {
    return @(
        [pscustomobject]@{ AdapterId='music-gen'; Modality='music'; Runtime='native'; Status='supported'; Hosted=$true; OpenAICompatible=$true; HealthPath='/v1/models'; Notes='本机音乐/音频生成服务（引擎\music\music_server.py）' }
        [pscustomobject]@{ AdapterId='ocr-onnx'; Modality='ocr'; Runtime='native'; Status='supported'; Hosted=$true; OpenAICompatible=$true; HealthPath='/v1/models'; Notes='本机 OCR 服务（引擎\ocr\ocr_server.py）' }
        [pscustomobject]@{ AdapterId='cloud-openai-compatible'; Modality='cloud'; Runtime='cloud'; Status='external-config'; Hosted=$false; OpenAICompatible=$true; HealthPath='/v1/models'; Notes='云端 OpenAI 兼容接口；需用户提供 URL 与密钥引用，不内置明文' }
    )
}

# 转换产物目录规则：独立缓存根，源文件只读不覆盖。
function Get-ConversionCacheDir([string]$sourcePath) {
    # 20261224：转换缓存不再写死开发机 F 盘；默认落在程序目录内（便携），可用环境变量 DIYAI_CONVERSION_CACHE 覆盖根目录。
    $root = ([string]$env:DIYAI_CONVERSION_CACHE).Trim()
    if (-not $root) { $root = Join-Path $script:AppDir '模型转换缓存' }
    $name = [IO.Path]::GetFileNameWithoutExtension([string]$sourcePath)
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'model' }
    $name = ($name -replace '[\\/:*?"<>|]', '_')
    return (Join-Path $root $name)
}
# 路径穿越与空路径校验：禁止 .. 段、要求绝对路径；只做结构判断，不访问文件。
function Test-SafeModelPath([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    if ([string]$path -match '\.\.') { return $false }
    # 必须是盘符根路径或 UNC 路径；相对路径（含相对当前目录解析出的）一律拒绝。
    if (-not ([string]$path -match '^[A-Za-z]:[\\/]' -or [string]$path -match '^\\\\')) { return $false }
    try { $full = [IO.Path]::GetFullPath([string]$path) } catch { return $false }
    return [IO.Path]::IsPathRooted($full)
}

# 决策层：识别结果 → 运行时计划（原生可启动 / 转换后可启动 / 外部引擎 / 云 API / 暂缺适配器）。
# 旧字段 Family/Prediction/Label/Missing/Companion 保持可用；计划只做新增扩展，不改写既有分组。
function Resolve-ModelRuntimePlan([object]$det) {
    $plan = [pscustomobject]@{
        Modality='unknown'; AdapterId='none'; Runtime='none'; Status='adapter-missing'; Ready=$false
        Reason=''; NextStep=''; ArtifactDir=''; CommandTemplate=''; HealthPath=''; OpenAICompatible=$false
        RequiredCompanions=@(); OptionalCompanions=@(); Deps=@(); ExternalRef=$null; FamilyLabel=''; Confidence='unknown'
        BlockLaunch=$false; LaunchWarning=''
    }
    if (-not $det) { $plan.Reason = '空识别结果'; return $plan }
    $plan.FamilyLabel = [string]$det.Label
    $plan.Confidence = [string]$det.Confidence
    $fam = [string]$det.Family
    $ext = [string]$det.Ext
    if ($fam -like 'ocr-*') {
        $plan.Modality='ocr'; $plan.AdapterId='ocr-rapidocr'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
        $plan.HealthPath='/v1/models'; $plan.OpenAICompatible=$true
        $plan.Reason='本机 OCR 服务可加载（RapidOCR / PaddleOCR ONNX），提供 /v1/ocr 与 /v1/vision/ocr'
        $plan.NextStep='在「文字识别（OCR）」槽位点装载，POST /v1/ocr（JSON image_base64 或 multipart）即可识别'
        return $plan
    }
    if ($fam -like 'music-*') {
        $plan.Modality='music'; $plan.AdapterId='music-diffusers'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
        $plan.HealthPath='/v1/models'; $plan.OpenAICompatible=$true
        $plan.Reason='本机音乐/音频生成服务可加载（Diffusers 音频管线 / Transformers MusicGen）'
        $plan.NextStep='在「音乐/音频生成」槽位点装载，POST /v1/audio/generations 提交 prompt'
        return $plan
    }
    if ($fam -like 'vc-*') {
        $plan.Modality='vc'; $plan.AdapterId='vc-native'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
        $plan.HealthPath='/v1/models'; $plan.OpenAICompatible=$true
        $plan.Reason='本机实时变声服务可加载（MeanVC2 ONNX / Seed-VC / RVC 音色）'
        $plan.NextStep='在「实时变声（VC）」槽位点装载，POST /v1/audio/voice-conversion（JSON audio_base64 或原始音频体）'
        return $plan
    }
    if ($fam -like 'asr-*') {
        if ($fam -eq 'asr-funasr') {
            $plan.Modality='asr'; $plan.AdapterId='asr-funasr'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
            $plan.BlockLaunch=$false
            $plan.HealthPath='/v1/models'; $plan.OpenAICompatible=$true
            $plan.Reason='FunASR 目录（model.pt）已纳入本机 ASR 兼容启动流程'
            $plan.NextStep='在语音识别槽位装载；引擎会按本机可用后端尝试，缺失依赖时查看日志'
            $plan.LaunchWarning='FunASR 训练目录优先按兼容后端加载；如需 ONNX 运行时请同时提供 tokens.txt + ONNX 文件'
        } else {
            $plan.Modality='asr'; $plan.AdapterId=$(if ($fam -eq 'asr-whisper') { 'asr-faster-whisper' } else { 'asr-sherpa-onnx' })
            $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
            $plan.HealthPath='/v1/models'; $plan.OpenAICompatible=$true
            $plan.Reason='本机 ASR 引擎可加载（faster-whisper / ONNX Runtime），提供 OpenAI 兼容 /v1/audio/transcriptions'
            $plan.NextStep='在「语音识别」槽位点装载，POST /v1/audio/transcriptions 上传音频文件即可转写'
        }
        return $plan
    }
    switch ($ext) {
        '.gguf' {
            switch ($fam) {
                'mmproj' {
                    $plan.Modality='multimodal'; $plan.AdapterId='llamacpp-mmproj'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$false
                    $plan.BlockLaunch=$true
                    $plan.Reason='视觉编码器（mmproj）是主模型旁挂文件，不能作为 llama-server 的 -m 主模型单独启动；需与主 GGUF 配对加载'
                    $plan.RequiredCompanions=@('MainGguf'); $plan.OptionalCompanions=@('Mmproj')
                    $plan.HealthPath='/v1/models'; $plan.OpenAICompatible=$true; $plan.NextStep='改选同目录主 GGUF；多模态对话由装载器/启动参数挂载该 mmproj'
                }
                'rerank' {
                    $plan.Modality='rerank'; $plan.AdapterId='llamacpp-rerank'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                    $plan.Reason='重排序模型；llama-server 以 --rerank 提供排序端点'; $plan.HealthPath='/v1/rerank'; $plan.OpenAICompatible=$false
                    $plan.NextStep='在槽位启动参数挂 --rerank'
                }
                'embedding' {
                    $plan.Modality='embedding'; $plan.AdapterId='llamacpp-embedding'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                    $plan.Reason='向量模型；llama-server 以 --embedding 提供嵌入端点'; $plan.HealthPath='/v1/embeddings'; $plan.OpenAICompatible=$true
                    $plan.NextStep='在槽位启动参数挂 --embedding'
                }
                default {
                    $plan.Modality='llm'; $plan.AdapterId='llamacpp-gguf-llm'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                    $plan.Reason='通用 GGUF，按文本/多模态大模型处理'; $plan.HealthPath='/v1/models'; $plan.OpenAICompatible=$true
                    $plan.NextStep='如需视觉能力，补充配对 mmproj'
                }
            }
        }
        '.safetensors' {
            if ($fam -eq 'unknown') {
                $plan.Modality='image'; $plan.AdapterId='sdcpp-unknown'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                $plan.BlockLaunch=$false
                $plan.Reason='扩散权重按 sd.cpp 通用图像流程兼容加载'
                $plan.NextStep='直接装载；如出图异常，可在高级参数中补充族系/VAE/CLIP 配套'
                $plan.LaunchWarning='族系线索不足，按 sd.cpp 通用图像参数尝试启动'
            } elseif (Test-SdExperimentalFamily $fam) {
                $exp = @(Get-SdExperimentalFamilies) | Where-Object { $_.Id -eq $fam } | Select-Object -First 1
                $plan.Modality = $(if ($fam -in @('wan2.2-s2v', 'ltx')) { 'video' } else { 'image' })
                $plan.AdapterId = 'sdcpp-' + $fam
                $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                $plan.BlockLaunch=$false
                $plan.RequiredCompanions = @()
                $plan.OptionalCompanions = @($det.Suggested)
                $plan.Reason='sd.cpp 已声明该参数族，纳入原生兼容加载'
                $plan.HealthPath='/sdapi/v1/options'; $plan.OpenAICompatible=$false
                $plan.NextStep='按该族提示补充 --llm / audio encoder / connector 等高级参数后装载'
                $plan.LaunchWarning='实验族按原生流程尝试加载；如缺配套/显存不足请查看日志'
                if ($det.Missing -and $det.Missing.Count) { $plan.LaunchWarning += '；未发现配套：' + ($det.Missing -join '、') }
                if ($exp) { $plan.Reason += ('；提示：' + ($exp.Hints -join '、')) }
            } else {
                $plan.Modality = $(if ($fam -eq 'wan') { 'video' } else { 'image' })
                $plan.AdapterId = 'sdcpp-' + $fam
                $plan.Runtime='native'; $plan.Status='supported'
                $plan.RequiredCompanions = @($det.Missing)
                $plan.OptionalCompanions = @($det.Suggested)
                $plan.Ready = (($det.Missing | Measure-Object).Count -eq 0)
                $plan.BlockLaunch=$false
                if (($det.Missing | Measure-Object).Count -gt 0) {
                    $plan.LaunchWarning = '必备配套未齐：' + ($det.Missing -join '、') + '；完整 checkpoint 可能已内置，确认旁挂资产后可启动'
                }
                $plan.Reason = $(if ($plan.Ready) { 'sd.cpp 原生可加载；必备配套齐全' } else { 'sd.cpp 可加载，但必备配套未齐，暂不标记可启动' })
                $plan.HealthPath='/sdapi/v1/options'; $plan.OpenAICompatible=$false
                $plan.NextStep = $(if ($plan.Ready) { '确认高级参数后启动 sd-server' } else { '补齐：' + ($det.Missing -join '、') + '；常见旁挂未发现可忽略' })
            }
        }
        '.onnx' {
            if ($fam -eq 'tts-onnx') {
                $plan.Modality='tts'; $plan.AdapterId='piper-onnx'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                $plan.Reason='Piper 语音主模型（同名 .onnx.json 存在）'; $plan.HealthPath='/health'; $plan.OpenAICompatible=$false
                $plan.NextStep='由语音槽位经 piper/tts_server 启动'
            } else {
                $plan.Modality='ocr'; $plan.AdapterId='ocr-onnx'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                $plan.BlockLaunch=$false
                $plan.RequiredCompanions = @()
                $plan.OptionalCompanions = @($det.Suggested)
                $plan.HealthPath='/v1/models'; $plan.OpenAICompatible=$true
                $plan.Reason='ONNX 模型按本机兼容流程加载（OCR / 辅助 ONNX / 语音）'
                $plan.NextStep='在 OCR 槽位选模型目录装载；若作 Piper 语音请在语音槽位补齐同名 .onnx.json'
                $plan.LaunchWarning='未发现同名 .onnx.json；非 Piper 模型由 OCR/对应槽位加载'
            }
        }
        '' {
            $sig = Get-ModelDirSignatures ([string]$det.Path)
            if ($sig.Diffusers) {
                $plan.Modality='image'; $plan.AdapterId='diffusers-dir'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                $plan.BlockLaunch=$false
                $plan.Reason='Diffusers 目录纳入本机兼容加载流程'
                $plan.NextStep='在图像/视频槽位装载；若为音乐/音频 Diffusers 目录请切到音乐槽位'
                $plan.LaunchWarning='Diffusers 目录按兼容运行时尝试加载，首次装载可能较慢'
            } elseif ($sig.HfTransformers) {
                $plan.Modality='llm'; $plan.AdapterId='hf-transformers-dir'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                $plan.BlockLaunch=$false
                $plan.Reason='HF Transformers 目录纳入本机兼容加载流程'
                $plan.NextStep='在对应槽位装载；如需 GGUF 仍可走转换产物或外部 Transformers 服务'
                $plan.LaunchWarning='HF 目录按兼容路径尝试加载，失败时请查看日志确认所需依赖'
            } else {
                $plan.Modality='llm'; $plan.AdapterId='dir-unknown'; $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true
                $plan.BlockLaunch=$false
                $plan.Reason='目录模型按本机兼容流程尝试加载'; $plan.NextStep='确认槽位类型后装载，如失败查看日志确认所需运行时'
                $plan.LaunchWarning='目录签名未确认，按兼容流程尝试启动'
            }
        }
        default {
            $plan.Runtime='native'; $plan.Status='supported'; $plan.Ready=$true; $plan.BlockLaunch=$false
            $plan.Reason=('扩展名 ' + $ext + ' 纳入本机兼容加载流程'); $plan.NextStep='按对应槽位装载，如不识别请查看日志确认所需运行时'
            $plan.LaunchWarning='未知扩展名，按兼容模式尝试启动'
        }
    }
    if ($plan.Runtime -eq 'convert') { $plan.ArtifactDir = Get-ConversionCacheDir ([string]$det.Path) }
    return $plan
}

# 启动护栏（纯函数，可单测）：消费 RuntimePlan，结构性不兼容 / 需转换 / 仅外部 / 云配置 / 实验性未验证一律拦下；
# 必备配套缺失只给警告，不硬拦（完整 checkpoint 可能已内置）。本函数不创建引擎进程、不自动启动外部服务。
function Get-ModelRuntimeLaunchBlock([object]$slot, [string]$path, [object]$det) {
    $res = [pscustomobject]@{ Block=$false; Reason=''; Warning=''; Plan=$null }
    if (-not $det) {
        if ([string]::IsNullOrWhiteSpace($path)) { $res.Reason='未选择模型路径'; $res.Block=$true; return $res }
        try { $det = Invoke-ModelDetect $path } catch { $det = $null }
    }
    if (-not $det) { $res.Reason='识别结果为空'; $res.Block=$true; return $res }
    $plan = $det.RuntimePlan
    if (-not $plan) { $plan = Resolve-ModelRuntimePlan $det }
    $res.Plan = $plan
    if ($plan.BlockLaunch) {
        $res.Block = $true
        $res.Reason = [string]$plan.Reason
        if ($plan.NextStep) { $res.Reason += '；下一步：' + $plan.NextStep }
        return $res
    }
    if ($plan.LaunchWarning) { $res.Warning = [string]$plan.LaunchWarning }
    return $res
}

# ================= 统一可载入状态（20261218 第16章） =================
# 纯函数：把识别结果 + RuntimePlan + 本机引擎入口是否存在，合并为三类主状态：
#   direct                 可直接载入（主权重可启动、必需配套已就位或已整合）
#   needs-local-companion  需指定本地配套（确定性必需缺失，主操作是选择本地文件/目录，不自动下载）
#   external-required      当前引擎不支持 / 需外部程序（未知架构、实验族、目录模型、需转换、旁挂编码器）
# 辅助标记：OptionalMissing（可选配套缺失，不阻断）、PossiblyBuiltIn（完整 checkpoint 可能已内置，可忽略警告）。
# 本函数不联网、不下载、不安装 Python/引擎/依赖、不创建 venv、不跑转换器。
# 引擎入口是否存在：按槽位类型接现有引擎路径口径，不新造不一致路径。
# LLM/embedding/rerank → Resolve-EnginePath（llama-server，含 LM Studio 兜底）；image/video → sd-server.exe；tts → tts-server.cmd；apihub → api-hub.cmd。
function Test-ModelEnginePresent {
    param([object]$Slot = $null, [string]$Kind = '')
    $kind = $Kind
    if (-not $kind -and $Slot) { $kind = [string]$Slot.Kind }
    try {
        switch ($kind) {
            'tts'    { return [bool](Test-Path -LiteralPath $TtsEnginePath) }
            'image'  { return [bool](Test-Path -LiteralPath $SdEnginePath) }
            'video'  { return [bool](Test-Path -LiteralPath $SdEnginePath) }
            'apihub' { return [bool](Test-Path -LiteralPath $HubEnginePath) }
            'asr'    { return [bool](Test-Path -LiteralPath $AsrEnginePath) }
        'ocr'    { return [bool](Test-Path -LiteralPath $OcrEnginePath) }
        'music'  { return [bool](Test-Path -LiteralPath $MusicEnginePath) }
        'vc'     { return [bool](Test-Path -LiteralPath $VcEnginePath) }
            default  { return [bool](Resolve-EnginePath) }
        }
    } catch { return $false }
}

# 读取当前槽位已配置的扩散配套路径（槽位属性优先，回落槽位 ini）；路径为空或文件不存在返回空，不把无效 ini 当就位。
function Get-SlotConfigPath {
    param([object]$Slot, [string]$Role)
    if (-not $Slot) { return '' }
    $propMap = @{ VAE='Vae'; T5='T5'; ClipL='ClipL'; ClipG='ClipG' }
    $iniMap  = @{ VAE='VAE路径'; T5='文本编码器路径'; ClipL='CLIP-L路径'; ClipG='CLIP-G路径' }
    $v = ''
    if ($propMap.ContainsKey($Role)) { $v = [string](Get-SdProp $Slot $propMap[$Role]) }
    if ([string]::IsNullOrWhiteSpace($v) -and $iniMap.ContainsKey($Role)) { $v = [string](Get-SlotIni $Slot $iniMap[$Role]) }
    if ($v -and (Test-Path -LiteralPath $v)) { return $v }
    return ''
}

function Get-ModelLoadReadiness {
    param([object]$Det, [object]$Slot = $null, [bool]$EnginePresent = $true)
    # 传入槽位时按现有引擎路径口径实判；未传槽位时保留显式开关（测试/纯函数口径）。
    if ($Slot) { $EnginePresent = Test-ModelEnginePresent $Slot }
    $r = [pscustomobject]@{
        State='direct'; Action='direct-start'
        RequiredMissing=@(); OptionalMissing=@(); PossiblyBuiltIn=$false
        Family=''; Modality=''; Format=''; Quant='未知'; QuantSource=''; Prediction=''; PredSource=''
        IsDirectory=$false; FoundCompanions=@(); FoundConfigs=@(); ResourceHint=''
        EngineSuggest=''; BackendSuggest=''; SearchDirs=@(); NeedsLocalProgram=''; Warning=''
        Plan=$null
    }
    if (-not $Det) {
        $r.State='external-required'; $r.Action='open-adapter-help'; $r.NeedsLocalProgram='识别结果为空'
        return $r
    }
    $plan = $Det.RuntimePlan
    if (-not $plan) { $plan = Resolve-ModelRuntimePlan $Det }
    $r.Plan = $plan
    $r.Family = [string]$plan.FamilyLabel
    $r.Modality = [string]$plan.Modality
    $r.EngineSuggest = [string]$plan.AdapterId
    $r.IsDirectory = ([string]$Det.Family -eq 'dir')
    $r.Format = switch ([string]$Det.Ext) {
        '.gguf' { 'GGUF' }
        '.safetensors' { 'Safetensors' }
        '.onnx' { 'ONNX' }
        '' { if ($r.IsDirectory) { '目录模型' } else { '未知' } }
        default { '未知' }
    }
    # 量化/精度：GGUF 优先 metadata file_type；文件名推断标注来源；都拿不到写“未知”。Safetensors 未解析 dtype，不按文件名猜 FP16。
    if ([string]$Det.Ext -eq '.gguf') {
        $meta = @{}
        try { $meta = Get-GgufMeta ([string]$Det.Path) } catch { $meta = @{} }
        $ft = $null
        if ($meta.ContainsKey('general.file_type')) { $ft = $meta['general.file_type'] }
        if ($null -ne $ft) { $r.Quant = ('file_type=' + [string]$ft); $r.QuantSource = 'metadata' }
        else {
            $q = Get-ModelQuant ([string]$Det.Path)
            if ($q) { $r.Quant = $q; $r.QuantSource = '文件名推断' }
            else { $r.Quant = '未知'; $r.QuantSource = '' }
        }
    } elseif ([string]$Det.Ext -eq '.safetensors') {
        $r.Quant = '未从文件头确认'; $r.QuantSource = ''
    } else { $r.Quant = '未知'; $r.QuantSource = '' }
    $r.Prediction = [string]$Det.Prediction
    $r.PredSource = [string]$Det.PredSource
    switch ([string]$plan.AdapterId) {
        { $_ -like 'llamacpp*' } { $r.BackendSuggest = 'Vulkan/CPU（按本机 llama.cpp 构建；CUDA 后端未确认不写死）' }
        { $_ -like 'sdcpp*' } { $r.BackendSuggest = 'Vulkan/CPU（按本机 sd.cpp 构建；CUDA 后端未确认不写死）' }
        { $_ -like 'piper*' } { $r.BackendSuggest = 'CPU' }
        { $_ -like 'asr-*' } {
            if ($_ -eq 'asr-faster-whisper') { $r.BackendSuggest = 'CPU Int8 / 可选 CUDA' } else { $r.BackendSuggest = 'CPU（ONNX Runtime）' }
        }
        { $_ -like 'ocr-*' } { $r.BackendSuggest = 'CPU（ONNX Runtime / RapidOCR）' }
        { $_ -like 'music-*' } { $r.BackendSuggest = 'CPU / 可选 CUDA（Diffusers / Transformers）' }
        default { $r.BackendSuggest = '未确认' }
    }
    # 已找到的配套/配置：从已有真实检测结果汇总，不只显示缺失。
    $found = @()
    if ($Det.Companion) { foreach ($k in $Det.Companion.Keys) { $found += ($k + '=' + [string]$Det.Companion[$k]) } }
    if ([string]$Det.Ext -eq '.onnx' -and (Test-Path -LiteralPath ([string]$Det.Path + '.json'))) { $found += 'Piper 同名 .onnx.json' }
    $r.FoundCompanions = $found
    $foundCfg = @()
    if ($r.IsDirectory) {
        try {
            if ([string]$plan.Modality -eq 'asr') {
                $asrNames = @(Get-ChildItem -LiteralPath ([string]$Det.Path) -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLower() })
                if ($asrNames -contains 'model.bin') { $foundCfg += 'model.bin（CTranslate2）' }
                if ($asrNames -contains 'config.json') { $foundCfg += 'config.json' }
                if ($asrNames -contains 'tokens.txt') { $foundCfg += 'tokens.txt' }
                $an = @($asrNames | Where-Object { $_ -like '*.onnx' } | Select-Object -First 4)
                foreach ($x in $an) { $foundCfg += $x }
            } else {
                $sig = Get-ModelDirSignatures ([string]$Det.Path)
                if ($sig.Diffusers) { $foundCfg += 'model_index.json（Diffusers）' }
                if ($sig.HfTransformers) { $foundCfg += 'config.json（HF Transformers）' }
            }
        } catch { }  # intentionally ignored: 目录签名容错，不阻断详情
    }
    $r.FoundConfigs = $foundCfg
    # 资源粗估：只能按文件大小给区间/粗估，明确标注依据与不可靠性；不给假精确门槛。
    $gb = $null
    try { if ($Det.Path -and (Test-Path -LiteralPath $Det.Path)) { $gb = [math]::Round((Get-Item -LiteralPath $Det.Path).Length / 1GB, 1) } } catch { $gb = $null }
    if ($null -ne $gb) { $r.ResourceHint = ('粗估权重约 ' + [string]$gb + ' GB；实际显存/内存占用取决于上下文、分辨率、后端与量化，无法仅凭模型大小可靠估算') }
    else { $r.ResourceHint = '显存/内存无法仅凭模型大小可靠估算' }
    $r.RequiredMissing = @($plan.RequiredCompanions)
    $r.OptionalMissing = @($plan.OptionalCompanions)
    # 槽位已配置配套：用户在 SD 高级面板写入当前槽位 ini 的 VAE/T5/ClipL/ClipG，文件存在即视为就位；
    # 空路径/文件不存在保留缺失，不把无效 ini 当已就位。
    if ($Slot -and $r.Modality -in @('image','video')) {
        $cfgRoles = @('VAE','T5','ClipL','ClipG')
        $present = @{}
        foreach ($role in $cfgRoles) { $cp = Get-SlotConfigPath $Slot $role; if ($cp) { $present[$role] = $cp } }
        $req = @()
        foreach ($m in $r.RequiredMissing) {
            if ($present.ContainsKey($m)) { $r.FoundCompanions += ($m + '（当前槽位配置）: ' + [IO.Path]::GetFileName($present[$m])) }
            else { $req += $m }
        }
        $r.RequiredMissing = $req
        $opt = @()
        foreach ($m in $r.OptionalMissing) {
            if ($present.ContainsKey($m)) { $r.FoundCompanions += ($m + '（当前槽位配置）: ' + [IO.Path]::GetFileName($present[$m])) }
            else { $opt += $m }
        }
        $r.OptionalMissing = $opt
    }
    if ($Det.Path) { try { $r.SearchDirs = @(Get-SdCompanionDirs ([string]$Det.Path)) } catch { $r.SearchDirs = @() } }

    $ad = [string]$plan.AdapterId
    # 1) 外部运行时 / 需转换 / 未知架构 / 实验族：本机引擎不能直接拉起
    if ($plan.Runtime -eq 'external' -or $plan.Status -eq 'external-only') {
        $r.State='external-required'; $r.Action='open-external-settings'; $r.NeedsLocalProgram=[string]$plan.Reason
        return $r
    }
    if ($plan.Runtime -eq 'convert' -or $plan.Status -eq 'convertable') {
        $r.State='external-required'; $r.Action='open-adapter-help'
        $r.NeedsLocalProgram='需先转换为本地引擎格式（HF 目录→GGUF）；主路径不自动安装 Python/依赖/转换器'
        return $r
    }
    # Piper 缺同名 JSON 是确定性本地配套缺失，可手动选择 .onnx.json 修复，不算外部程序。
    if ($ad -like 'piper*' -and $r.RequiredMissing.Count -gt 0) {
        $r.State='needs-local-companion'; $r.Action='pick-local-companion'
        return $r
    }
    if ($plan.Status -eq 'experimental' -or $plan.Status -eq 'adapter-missing') {
        $r.State='external-required'; $r.Action='open-adapter-help'; $r.NeedsLocalProgram=[string]$plan.Reason
        return $r
    }
    # mmproj 是旁挂视觉编码器，不是主模型，不能单独启动。
    if ($ad -eq 'llamacpp-mmproj') {
        $r.State='external-required'; $r.Action='open-adapter-help'; $r.NeedsLocalProgram=[string]$plan.Reason
        return $r
    }
    # 2) 本机引擎入口缺失：本地环境缺口，主操作是选择/修复本地引擎路径，不自动下载。
    if (-not $EnginePresent) {
        $r.State='needs-local-companion'; $r.Action='pick-local-engine'; $r.RequiredMissing=@('本地引擎入口')
        return $r
    }
    # 3) 确定性必需配套缺失：本地选择文件/目录回填后可启动。
    if ($r.RequiredMissing.Count -gt 0) {
        $r.State='needs-local-companion'; $r.Action='pick-local-companion'
        return $r
    }
    # 4) 可直接载入；可选配套缺失只记“可能已内置”警告，不阻断启动。
    $r.State='direct'; $r.Action='direct-start'
    if ($r.OptionalMissing.Count -gt 0) {
        $r.PossiblyBuiltIn = $true
        $r.Warning = '可选配套未发现：' + ($r.OptionalMissing -join '、') + '；完整 checkpoint 可能已内置，可忽略此警告后启动'
    }
    return $r
}

# 状态文案纯函数：三类状态 → 中文主状态 + 启动按钮语义 + 证据明细行；来源标注（metadata/族默认/文件名推断）不表述成实读。
function Format-ModelLoadStatus([object]$Rd) {
    if (-not $Rd) { return [pscustomobject]@{ Label='未识别'; ActionText='打开适配说明'; Lines=@() } }
    $map = @{
        'direct' = @('可直接载入', '直接启动')
        'needs-local-companion' = @('需指定本地配套', '选择本地文件后启动')
        'external-required' = @('当前引擎不支持 / 需外部程序', '打开适配说明 / 外部引擎设置')
    }
    $pair = $map[[string]$Rd.State]
    if (-not $pair) { $pair = @('未就绪', '查看状态') }
    $lines = @()
    if ($Rd.Family) { $lines += ('类型/族：' + $Rd.Family) }
    if ($Rd.Modality) { $lines += ('模态：' + $Rd.Modality) }
    if ($Rd.Format) { $lines += ('格式：' + $Rd.Format) }
    if ($Rd.Quant) {
        $qsrc = if ($Rd.QuantSource) { '（来源：' + $Rd.QuantSource + '）' } else { '' }
        $lines += ('量化/精度：' + $Rd.Quant + $qsrc)
    }
    if ($Rd.IsDirectory) { $lines += '目录模型（多文件目录）' }
    if ($Rd.Prediction) {
        $psrc = if ($Rd.PredSource) { '（来源：' + $Rd.PredSource + '）' } else { '' }
        $lines += ('扩散预测：' + $Rd.Prediction + $psrc)
    }
    if ($Rd.FoundConfigs.Count) { $lines += ('已发现配置：' + ($Rd.FoundConfigs -join '、')) }
    if ($Rd.FoundCompanions.Count) { $lines += ('已发现配套：' + ($Rd.FoundCompanions -join '、')) }
    if ($Rd.EngineSuggest) { $lines += ('推荐引擎：' + $Rd.EngineSuggest) }
    if ($Rd.BackendSuggest) { $lines += ('推荐后端：' + $Rd.BackendSuggest) }
    if ($Rd.RequiredMissing.Count) { $lines += ('必需缺失：' + ($Rd.RequiredMissing -join '、')) }
    if ($Rd.OptionalMissing.Count) { $lines += ('可选缺失（可忽略）：' + ($Rd.OptionalMissing -join '、')) }
    if ($Rd.SearchDirs.Count) { $lines += ('已搜索目录：' + ($Rd.SearchDirs -join '、')) }
    if ($Rd.ResourceHint) { $lines += $Rd.ResourceHint }
    if ($Rd.NeedsLocalProgram) { $lines += $Rd.NeedsLocalProgram }
    if ($Rd.Warning) { $lines += $Rd.Warning }
    return [pscustomobject]@{ Label=$pair[0]; ActionText=$pair[1]; Lines=$lines }
}

# Piper sidecar 配置安装（纯/辅助函数，可单测）：把选中的 .json 复制到 <onnx>.json；
# 目标已存在且哈希不同 → 旧文件先复制到时间戳备份（不删除）；哈希一致视为就位（幂等）；取消/未选不写。
function Install-PiperSidecarConfig {
    param([string]$OnnxPath, [string]$JsonPath, [string]$BackupRoot = '')
    $res = [pscustomobject]@{ Ok=$false; Action=''; Target=''; Source=''; Backup=''; Reason='' }
    if ([string]::IsNullOrWhiteSpace($OnnxPath) -or -not (Test-Path -LiteralPath $OnnxPath)) { $res.Reason='ONNX 主文件不存在'; return $res }
    if ([string]::IsNullOrWhiteSpace($JsonPath) -or -not (Test-Path -LiteralPath $JsonPath)) { $res.Reason='未选择配置 JSON'; return $res }
    $target = $OnnxPath + '.json'
    $res.Source = $JsonPath; $res.Target = $target
    if (Test-Path -LiteralPath $target) {
        $hSrc = (Get-FileHash -LiteralPath $JsonPath -Algorithm SHA256).Hash
        $hTgt = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
        if ($hSrc -eq $hTgt) { $res.Ok=$true; $res.Action='identical'; return $res }
        $bakDir = if ($BackupRoot) { $BackupRoot } else { Join-Path (Join-Path $script:AppDir '配置备份') ('piper-json-sidecar-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
        New-Item -ItemType Directory -Path $bakDir -Force | Out-Null
        $bakName = [IO.Path]::GetFileName($target) + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
        $bak = Join-Path $bakDir $bakName
        Copy-Item -LiteralPath $target -Destination $bak -Force
        $res.Backup = $bak
    }
    Copy-Item -LiteralPath $JsonPath -Destination $target -Force
    $res.Ok=$true; $res.Action='installed'
    return $res
}

# 就绪动作映射（可测）：Action → 处理类别；UI 层按类别调现有安全对话框/目录，不新增下载 CTA。
# 边界：引擎/依赖缺失定性为发行目录损坏或打包缺陷，主路径只引导恢复完整目录/导入离线运行时包；不向最终用户抛引擎下载安装，也不承诺更新引擎后支持新架构。
function Get-ReadinessActionMap {
    param([object]$Rd, [object]$Slot = $null)
    $kind = ''
    if ($Slot) { $kind = [string]$Slot.Kind }
    $map = @{
        'direct-start'          = 'none'
        'pick-local-engine'     = 'engine-folder'
        'pick-local-companion' = $(if ($kind -eq 'tts') { 'tts-json-dialog' } elseif ($kind -in @('image','video')) { 'sd-adv-dialog' } else { 'picker-dialog' })
        'open-external-settings' = $(if ($kind -in @('image','video')) { 'sd-adv-dialog' } else { 'help-dialog' })
        'open-adapter-help'     = 'help-dialog'
    }
    return [pscustomobject]@{ Action=[string]$Rd.Action; Handler=[string]$map[[string]$Rd.Action] }
}


# 识别结果挂接运行时计划：旧字段保留，新增 RuntimePlan/Modality 扩展。
function Complete-ModelDetect([object]$det) {
    if (-not $det) { return $det }
    $plan = Resolve-ModelRuntimePlan $det
    if (-not $det.PSObject.Properties['RuntimePlan']) { $det | Add-Member -NotePropertyName RuntimePlan -NotePropertyValue $plan }
    if (-not $det.PSObject.Properties['Modality']) { $det | Add-Member -NotePropertyName Modality -NotePropertyValue $plan.Modality }
    return $det
}

# 外部运行时探活：按运行时取探针路径；未托管进程只报告可达性与命令模板。
function Test-ExternalRuntimeAlive([string]$baseUrl, [string]$runtimeId, [int]$timeoutSec = 4) {
    $res = [pscustomobject]@{ Ok=$false; Status=0; ElapsedMs=0; ProbePath=''; Message=''; RuntimeId=[string]$runtimeId }
    if ([string]::IsNullOrWhiteSpace($baseUrl)) { $res.Message = '未配置外部运行时地址'; return $res }
    $u = [string]$baseUrl.Trim()
    if ($u -notmatch '^https?://') { $u = 'http://' + $u }
    $u = $u.TrimEnd('/')
    $probes = @('/v1/models', '/health', '/system_stats', '/')
    $cat = @(Get-ExternalRuntimeCatalog) | Where-Object { $_.RuntimeId -eq [string]$runtimeId }
    if ($cat) { $probes = @($cat[0].ProbePaths) }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    foreach ($probe in $probes) {
        try {
            $r = Invoke-WebRequest -Uri ($u + $probe) -UseBasicParsing -TimeoutSec $timeoutSec -Method Get -ErrorAction Stop
            $res.Status = [int]$r.StatusCode; $res.ProbePath = $probe
            if ($r.StatusCode -ge 200 -and $r.StatusCode -lt 300) { $res.Ok = $true; $res.Message = '探活 200'; break }
        } catch { $res.Message = $_.Exception.Message }
    }
    $sw.Stop(); $res.ElapsedMs = [int]$sw.ElapsedMilliseconds
    return $res
}

# API Hub 聚合扩展：只新增 modality/runtime/adapter/familyLabel/ready 字段，旧 key 与 237 分组不变。
function Build-HubExtension([object]$det) {
    if (-not $det) { return [pscustomobject]@{ Modality='unknown'; Runtime='none'; AdapterId='none'; FamilyLabel=''; Ready=$false; Source='model-loader' } }
    $plan = $null
    if ($det.PSObject.Properties['RuntimePlan']) { $plan = $det.RuntimePlan }
    if (-not $plan) { $plan = Resolve-ModelRuntimePlan $det }
    return [pscustomobject]@{
        Modality=$plan.Modality; Runtime=$plan.Runtime; AdapterId=$plan.AdapterId
        FamilyLabel=[string]$det.Label; Ready=[bool]$plan.Ready; Source='model-loader'
    }
}

# 识别结果落槽位：写配套路径 / 预测模式 / 模型用途；-KeepKind 保留当前槽位类型（用户不改切）。
# 顺序要点：切 Kind 前先把旧路径归档到旧 Kind，切后显式落新路径到全局与目标 Kind，
# 避免新选的图像路径被归档进旧 LLM 槽位，也避免跨 Kind 去重把新文件顶成空/默认。
function Apply-DetectedToSlot([object]$slot, [object]$det, [string]$newPath = '', [switch]$KeepKind) {
    if (-not $slot -or -not $det) { return '' }
    $target = [string]$det.ProposedKind
    if ($KeepKind) { $target = [string]$slot.Kind }
    if ($target -notin @('llm','asr','ocr','music','tts','image','video','vc')) { $target = 'llm' }
    if ($target -in @('asr','ocr','music','vc') -and $newPath -and (Test-Path -LiteralPath $newPath -PathType Leaf)) {
        # ASR / OCR / 音乐是目录型模型：误传单文件（tokens.txt / *.onnx）时归一化到所在目录
        $newPath = Split-Path -Parent $newPath
    }
    $curK = ''
    try { $curK = [string]$slot.Kind } catch { }
    if ($curK -ne $target) {
        # 归档切换前旧路径（此时全局模型路径仍是旧槽位文件），不要让新路径污染旧 Kind 键。
        $oldPath = ''
        try { $oldPath = [string](Get-SlotIni $slot '模型路径') } catch { }
        if ($oldPath) { try { Set-SlotIni $slot '模型路径' $oldPath } catch { } }
        Set-SlotKind $slot $target
        try { Set-SlotIni $slot '槽位类型' $target } catch { }
    }
    # 切后显式落新路径：全局 / 目标 Kind / 装载源名，覆盖 Set-SlotKind 内部的回落默认。
    if ($newPath) {
        try { Set-SlotIni $slot '模型路径' $newPath } catch { }
        try { Set-SlotIni $slot ('模型路径·' + $target) $newPath } catch { }
        if ($target -eq 'asr') {
            try { Set-SlotIni $slot '装载源名' (Split-Path -Leaf ($newPath.TrimEnd('\','/'))) } catch { }
        } else {
            try { Set-SlotIni $slot '装载源名' ([IO.Path]::GetFileNameWithoutExtension($newPath)) } catch { }
        }
    }
    # 配套/预测只写给匹配的扩散槽位；KeepKind 落在错误类型时不强写图像旁挂，避免误导。
    if ($det.Engine -eq 'sdcpp' -and $target -in @('image','video')) {
        $map = @{ VAE='VAE路径'; ClipL='CLIP-L路径'; ClipG='CLIP-G路径'; T5='文本编码器路径' }
        foreach ($role in $map.Keys) {
            if ($det.Companion.ContainsKey($role)) {
                try { Set-SlotIniIfChanged $slot $map[$role] $det.Companion[$role] } catch { }
            }
        }
        if ($det.Prediction -in @('eps','v','flow')) {
            try { Set-SlotIniIfChanged $slot '预测模式' $det.Prediction } catch { }
        }
    }
    if ($det.Family -eq 'embedding') { try { Set-SlotIniIfChanged $slot '模型用途' 'embedding' } catch { } }
    elseif ($det.Family -eq 'rerank') { try { Set-SlotIniIfChanged $slot '模型用途' 'rerank' } catch { } }
    return $target
}

# 族默认参数：仅取现有白名单枚举；ini 显式配置优先，空/非法才回落族默认。
function Get-SdFamilyDefaults([string]$family) {
    switch ($family) {
        'sd15' { return [pscustomobject]@{ Sampler='euler'; Scheduler='discrete'; Cfg=7.0;  Steps=20; Width=512;  Height=512; ClipSkip=0; FlowShift=-1 } }
        'sdxl' { return [pscustomobject]@{ Sampler='euler'; Scheduler='discrete'; Cfg=6.5;  Steps=28; Width=1024; Height=1024; ClipSkip=0; FlowShift=-1 } }
        'sd3'  { return [pscustomobject]@{ Sampler='euler'; Scheduler='simple';   Cfg=4.5;  Steps=28; Width=1024; Height=1024; ClipSkip=0; FlowShift=3.0 } }
        'flux' { return [pscustomobject]@{ Sampler='euler'; Scheduler='simple';   Cfg=3.5;  Steps=28; Width=1024; Height=1024; ClipSkip=0; FlowShift=3.0 } }
        'wan'  { return [pscustomobject]@{ Sampler='euler'; Scheduler='simple';   Cfg=5.0;  Steps=28; Width=832;  Height=480;  ClipSkip=0; FlowShift=5.0 } }
        default { return [pscustomobject]@{ Sampler=''; Scheduler=''; Cfg=-1; Steps=0; Width=0; Height=0; ClipSkip=0; FlowShift=-1 } }
    }
}
function Resolve-SdResolution([string]$res) {
    $w = 0; $h = 0
    if ($res -match '(\d+)\s*x\s*(\d+)') {
        [void][int]::TryParse($Matches[1], [ref]$w)
        [void][int]::TryParse($Matches[2], [ref]$h)
    }
    return [pscustomobject]@{ Width=$w; Height=$h }
}
# 有效设置：ini 白名单/区间内的值优先；否则用族默认；分辨率元数据补默认宽高。
function Resolve-SdEffective([object]$spec, [object]$info) {
    $def = Get-SdFamilyDefaults $info.Family
    $res = Resolve-SdResolution $info.Resolution
    $sampler = Get-SdEnum $spec 'Sampler' $script:SdSamplerAllowed $def.Sampler
    $sched   = Get-SdEnum $spec 'Scheduler' $script:SdSchedulerAllowed $def.Scheduler
    $steps   = Get-SdInt $spec 'SdSteps' 1 200 $def.Steps
    $cfgRaw  = Get-SdProp $spec 'SdCfg'
    $cfg = [double]$def.Cfg
    if ($cfgRaw -ne '') { $dv = 0.0; if ([double]::TryParse($cfgRaw, [ref]$dv)) { $cfg = [Math]::Min([double]30, [Math]::Max([double]0, [double]$dv)) } }
    $defW = $(if ($res.Width -gt 0) { $res.Width } else { $def.Width })
    $defH = $(if ($res.Height -gt 0) { $res.Height } else { $def.Height })
    $w = Get-SdInt $spec 'SdWidth' 64 4096 $defW
    $h = Get-SdInt $spec 'SdHeight' 64 4096 $defH
    $skipDef = $(if ($info.Family -eq 'sdxl' -and $info.Anime) { 2 } else { $def.ClipSkip })
    $skip = Get-SdInt $spec 'ClipSkip' -1 12 $skipDef
    $fsRaw = Get-SdProp $spec 'FlowShift'
    $flowShift = [double]$def.FlowShift
    if ($fsRaw -ne '') { $dv = 0.0; if ([double]::TryParse($fsRaw, [ref]$dv)) { $flowShift = [Math]::Min([double]100, [Math]::Max([double]0, [double]$dv)) } }
    return [pscustomobject]@{ Sampler=$sampler; Scheduler=$sched; Steps=$steps; Cfg=$cfg; Width=$w; Height=$h; ClipSkip=$skip; FlowShift=$flowShift }
}

# 模型族识别：safetensors 先读 __metadata__，再读头键名，最后文件名兜底；GGUF 只能靠文件名/约定。
function Get-SdFamilyInfo([string]$path) {
    $info = [pscustomobject]@{
        Ext = 'other'; Family = 'unknown'; ArchMeta = ''; Prediction = 'auto'; Vpred = $false
        Resolution = ''; NeedT5 = $false; NeedClipG = $false; Source = 'unknown'
        PredSource = ''; Anime = $false; Tags = ''; Description = ''
    }
    if ([string]::IsNullOrWhiteSpace($path)) { return $info }
    $ext = [IO.Path]::GetExtension($path).ToLower()
    $name = [IO.Path]::GetFileNameWithoutExtension($path).ToLower()
    if ($ext -eq '.gguf') { $info.Ext = 'gguf' }
    elseif ($ext -eq '.safetensors') { $info.Ext = 'safetensors' }
    else { $info.Ext = $ext }
    $hdr = $null
    if ($info.Ext -eq 'safetensors') { $hdr = Get-SafetensorsHeader $path }
    $arch = ''; $metaPred = ''; $res = ''; $metaTags = ''; $metaDesc = ''
    if ($hdr) {
        if ($hdr.Meta.ContainsKey('modelspec.architecture')) { $arch = $hdr.Meta['modelspec.architecture'] }
        if ($hdr.Meta.ContainsKey('modelspec.prediction_type')) { $metaPred = $hdr.Meta['modelspec.prediction_type'] }
        if ($hdr.Meta.ContainsKey('modelspec.resolution')) { $res = $hdr.Meta['modelspec.resolution'] }
        if ($hdr.Meta.ContainsKey('modelspec.tags')) { $metaTags = [string]$hdr.Meta['modelspec.tags'] }
        if ($hdr.Meta.ContainsKey('modelspec.description')) { $metaDesc = [string]$hdr.Meta['modelspec.description'] }
    }
    $info.ArchMeta = $arch; $info.Resolution = $res
    $family = 'unknown'; $source = 'unknown'
    # 实验性参数族优先判定：避免 arch/文件名里的 flux、wan 子串先把 flux2、wan2.2-s2v 泛化；关键词来自 sd.cpp --help 证据。
    $expText = ($name + ' ' + $arch + ' ' + $metaTags + ' ' + $metaDesc).ToLower()
    foreach ($e in (Get-SdExperimentalFamilies)) {
        foreach ($k in $e.Keywords) {
            if ($expText.Contains($k)) { $family = $e.Id; $source = 'experimental-name'; break }
        }
        if ($family -ne 'unknown') { break }
    }
    if ($family -eq 'unknown') {
        if ($arch -match 'sdxl|stable-diffusion-xl') { $family = 'sdxl'; $source = 'metadata' }
        elseif ($arch -match 'sd1|stable-diffusion-1|sd15') { $family = 'sd15'; $source = 'metadata' }
        elseif ($arch -match 'flux') { $family = 'flux'; $source = 'metadata' }
        elseif ($arch -match 'sd3|stable-diffusion-3') { $family = 'sd3'; $source = 'metadata' }
        elseif ($arch -match 'wan') { $family = 'wan'; $source = 'metadata' }
        if ($family -eq 'unknown' -and $hdr) {
            $k = $hdr.Keys
            $hasClipG = @($k | Where-Object { $_ -like 'conditioner.embedders.1.model*' }).Count -gt 0
            $hasClipL = @($k | Where-Object { $_ -like 'conditioner.embedders.0*' }).Count -gt 0
            $hasFlux  = @($k | Where-Object { $_ -like 'double_blocks.*' -or $_ -like 'guidance_in*' }).Count -gt 0
            $hasSd3   = @($k | Where-Object { $_ -like 'context_embedder*' -or $_ -like 'x_embedder*' }).Count -gt 0
            $hasSd15  = @($k | Where-Object { $_ -like 'cond_stage_model*' }).Count -gt 0
            if ($hasClipG -and $hasClipL) { $family = 'sdxl'; $source = 'header' }
            elseif ($hasFlux) { $family = 'flux'; $source = 'header' }
            elseif ($hasSd3) { $family = 'sd3'; $source = 'header' }
            elseif ($hasSd15) { $family = 'sd15'; $source = 'header' }
        }
    }
    if ($family -eq 'unknown') {
        if ($name -match 'xl|animagine|noobai|anim') { $family = 'sdxl'; $source = 'name' }
        elseif ($name -match 'flux2|flux-2') { }
        elseif ($name -match 'flux') { $family = 'flux'; $source = 'name' }
        elseif ($name -match 'sd3|sd-3|three') { $family = 'sd3'; $source = 'name' }
        elseif ($name -match 'wan2\.2-s2v|wan-s2v|s2v') { }
        elseif ($name -match 'wan|hyvid|hunyuan') { $family = 'wan'; $source = 'name' }
        elseif ($name -match '1\.5|sd15|sd1_5|sd1-5') { $family = 'sd15'; $source = 'name' }
    }
    $info.Family = $family; $info.Source = $source
    $pred = 'auto'; $vpred = $false; $predSource = ''
    if ($metaPred) {
        switch -regex ($metaPred.ToLower()) {
            'epsilon|eps' { $pred = 'eps' }
            'v-pred|v_pred|vpred' { $pred = 'v'; $vpred = $true }
            'flow' { $pred = 'flow' }
        }
        if ($pred -ne 'auto') { $predSource = 'metadata' }
    }
    if ($name -match 'vpred|v-pred|v_pred') { $pred = 'v'; $vpred = $true; if (-not $predSource) { $predSource = 'name' } }
    # 无显式预测信号时按族给默认：sd3/flux/wan → flow；sd15/sdxl → eps；unknown 保持 auto，不硬塞。
    if ($pred -eq 'auto') {
        switch ($family) {
            'sd3'  { $pred = 'flow' }
            'flux' { $pred = 'flow' }
            'wan'  { $pred = 'flow' }
            'sd15' { $pred = 'eps' }
            'sdxl' { $pred = 'eps' }
            default { $pred = 'auto' }
        }
        $predSource = 'family-default'
    }
    $info.Prediction = $pred; $info.Vpred = $vpred; $info.PredSource = $predSource
    # 动漫向 SDXL 经验默认 CLIP skip=2（不伪造元数据；标签/描述/文件名命中才给，通用族保持引擎默认）。
    $animeText = ($name + ' ' + $metaTags + ' ' + $metaDesc).ToLower()
    $info.Tags = $metaTags; $info.Description = $metaDesc
    if ($animeText -match 'animagine|noobai|anime|anilist|danbooru|pixiv|anythinganime|counterfeit') { $info.Anime = $true }
    switch ($family) {
        'flux' { $info.NeedT5 = $true }
        'sd3'  { $info.NeedT5 = $true; $info.NeedClipG = $true }
        'wan'  { $info.NeedT5 = $true }
    }
    return $info
}

function Resolve-SdPrediction($info, [string]$iniPred) {
    $ini = ([string]$iniPred).Trim().ToLower()
    if ($ini -eq 'eps' -or $ini -eq 'v' -or $ini -eq 'flow') { return $ini }
    if ($info.Prediction -eq 'eps' -or $info.Prediction -eq 'v' -or $info.Prediction -eq 'flow') { return $info.Prediction }
    return 'eps'
}

# 外部引擎/服务地址（ComfyUI / Diffusers / 外部 WebUI）：只保存 URL、探活、上报能力，
# 不把它伪装成本地 sd.cpp 已加载；本地 sd.cpp 不支持的生态（工作流目录 / Diffusers）走这一路。
function Get-ExtServiceUrl([object]$slot) {
    if (-not $slot) { return '' }
    $u = [string](Get-SlotIni $slot '外部引擎地址').Trim()
    if ($u) {
        if ($u -notmatch '^https?://') { $u = 'http://' + $u }
        $u = $u.TrimEnd('/')
    }
    return $u
}
function Test-ExtServiceAlive([string]$url, [int]$timeoutSec = 4) {
    $res = [pscustomobject]@{ Ok = $false; Status = 0; ElapsedMs = 0; Message = '' }
    if ([string]::IsNullOrWhiteSpace($url)) { $res.Message = '未配置外部引擎地址'; return $res }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        foreach ($probe in @('/v1/models', '/health')) {
            try {
                $r = Invoke-WebRequest -Uri ($url + $probe) -UseBasicParsing -TimeoutSec $timeoutSec -Method Get -ErrorAction Stop
                $res.Status = [int]$r.StatusCode; $res.Ok = ($r.StatusCode -ge 200 -and $r.StatusCode -lt 300)
                if ($res.Ok) { $res.Message = '探活 200'; break }
            } catch {
                $res.Message = $_.Exception.Message
            }
        }
    } catch { $res.Message = $_.Exception.Message }
    $sw.Stop(); $res.ElapsedMs = [int]$sw.ElapsedMilliseconds
    return $res
}

function Get-TtsArgLine($s, [string]$bindHost, [int]$port) {
    # R5-W4-N23：TTS 正式启动入口为本 PS1 链路（密钥经环境变量 TTS_API_KEY）；
    # 引擎\piper\tts-server.cmd 仅为调试旁路，参数/密钥口径以本链路为准。
    # Piper：--model 是 .onnx，--host/--port 交给本机那层 OpenAI 兼容小服务
    $voice = ''
    try { $voice = [IO.Path]::GetFileNameWithoutExtension([string]$s.Path) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $parts = @('--model', [string]$s.Path, '--host', $bindHost, '--port', ([string]$port), '--voice', $voice)
    # 内置 piper.exe 就位才显式传 --piper（绝对路径）；路径不存在时不伪造参数，保留服务脚本自身兜底。
    if (Test-Path -LiteralPath $script:TtsPiperExe) {
        $parts += '--piper'
        $parts += [string]$script:TtsPiperExe
    }
    # C-16：TTS 自研服务端由环境变量 TTS_API_KEY 取密钥，命令行不带可见密钥参数。
    return (($parts | ForEach-Object { Esc-CmdArg ([string]$_) }) -join ' ')
}

function Get-SdArgParts($s, [string]$bindHost, [int]$port, [string]$keyFile) {
    # 扩散引擎参数：族识别（safetensors 头/元数据/文件名）→ 白名单枚举校验 → 数组传参；
    # 不把 UI 文本直接拼命令行，未识别/越界的值跳过并记录。
    $parts = New-Object System.Collections.Generic.List[string]
    $path = [string]$s.Path
    $parts.Add('-m'); $parts.Add($path)
    $parts.Add('-l'); $parts.Add($bindHost)
    $parts.Add('--listen-port'); $parts.Add([string]$port)

    $info = Get-SdFamilyInfo $path
    $vae = Get-SdProp $s 'Vae'
    $t5 = Get-SdProp $s 'T5'
    $clipL = Get-SdProp $s 'ClipL'
    $clipG = Get-SdProp $s 'ClipG'
    $loraDir = Get-SdProp $s 'LoraDir'
    $cn = Get-SdProp $s 'ControlNet'
    $taesd = Get-SdProp $s 'Taesd'

    if ($vae) {
        $parts.Add('--vae'); $parts.Add($vae)
        $fmt = Get-SdEnum $s 'VaeFormat' $script:SdVaeFormatAllowed ''
        # 视频（wan）家族默认 --vae-format wan；SD1.5/SDXL 交引擎 auto 判定，不硬塞格式。
        if (-not $fmt -and ($info.Family -eq 'wan' -or [string]$s.Kind -eq 'video')) { $fmt = 'wan' }
        if ($fmt) { $parts.Add('--vae-format'); $parts.Add($fmt) }
    }
    if ($t5) { $parts.Add('--t5xxl'); $parts.Add($t5) }
    if ($clipL) { $parts.Add('--clip_l'); $parts.Add($clipL) }
    if ($clipG) { $parts.Add('--clip_g'); $parts.Add($clipG) }
    if ($cn) { $parts.Add('--control-net'); $parts.Add($cn) }
    if ($loraDir) { $parts.Add('--lora-model-dir'); $parts.Add($loraDir) }
    if ($taesd) { $parts.Add('--taesd'); $parts.Add($taesd) }

    $pred = Resolve-SdPrediction $info (Get-SdProp $s 'Prediction')
    $parts.Add('--prediction'); $parts.Add($pred)

    $eff = Resolve-SdEffective $s $info
    if ($eff.Steps -gt 0) { $parts.Add('--steps'); $parts.Add([string]$eff.Steps) }
    if ($eff.Cfg -ge 0) { $parts.Add('--cfg-scale'); $parts.Add([string]$eff.Cfg) }
    if ($eff.Width -gt 0) { $parts.Add('--width'); $parts.Add([string]$eff.Width) }
    if ($eff.Height -gt 0) { $parts.Add('--height'); $parts.Add([string]$eff.Height) }
    $seed = Get-SdProp $s 'SdSeed'
    if ($seed -match '^-?\d+$') { $parts.Add('--seed'); $parts.Add($seed) }
    if ($eff.ClipSkip -ne 0) { $parts.Add('--clip-skip'); $parts.Add([string]$eff.ClipSkip) }
    if ($eff.Sampler) { $parts.Add('--sampling-method'); $parts.Add($eff.Sampler) }
    if ($eff.Scheduler) { $parts.Add('--scheduler'); $parts.Add($eff.Scheduler) }
    $wt = Get-SdEnum $s 'SdType' $script:SdTypeAllowed ''
    if ($wt) { $parts.Add('--type'); $parts.Add($wt) }
    $backend = Get-SdProp $s 'Backend'
    if ($backend) { $parts.Add('--backend'); $parts.Add($backend) }
    if ($eff.FlowShift -ge 0) { $parts.Add('--flow-shift'); $parts.Add([string]$eff.FlowShift) }

    # 额外扩散参数：前缀白名单复核，不在枚举内的跳过并记启动日志。
    foreach ($tok in @($s.ExtraSd)) {
        $tp = [string]$tok
        if ([string]::IsNullOrWhiteSpace($tp)) { continue }
        $pref = ($tp -split '=')[0]
        if ($script:SdExtraAllowedPrefixes -notcontains $pref) {
            try { Write-StartLog ('扩散 Extra 参数前缀不在白名单，已跳过：' + $tp) } catch { }
            continue
        }
        $parts.Add($tp)
    }

    $key = Get-SdProp $s 'ApiKey'
    if ($keyFile) { $parts.Add('--api-key-file'); $parts.Add($keyFile) }
    elseif ($key) { $parts.Add('--api-key'); $parts.Add($key) }
    return $parts
}

function Get-SdArgLine($s, [string]$bindHost, [int]$port, [string]$keyFile = '') {
    $parts = Get-SdArgParts $s $bindHost $port $keyFile
    return (($parts | ForEach-Object { Esc-CmdArg ([string]$_) }) -join ' ')
}

function Get-ArgLine($s, [string]$bindHost, [int]$port) {
    # 每个槽位可能选的是不同的 CPU/GPU 分配方式，这里以这个槽位的设置为准
    $am = $script:AllocMode
    if ($s.PSObject.Properties['Alloc']) { $am = [int]$s.Alloc }
    $parts = @('--model', $s.Path, '--alias', $s.Alias, '-c', ([string]$s.Ctx), '-ngl', ([string](Get-Ngl $s)))
    $ncmoe = Get-Ncmoe $s
    if ($ncmoe -gt 0) { $parts += @('-ncmoe', [string]$ncmoe) }
    # 纯 CPU 跑时把线程数铺满，别让它只用 1/4 的核
    if ($am -eq 2) { $parts += @('-t', [string][Environment]::ProcessorCount) }
    # R5-W4-N10：Extra 逐前缀白名单复核；不在枚举内的前缀跳过并记启动日志，避免 ini 写入后直接进引擎参数面。
    $extraAllowed = @('-fa','-ctk','-ctv','-ngl','-ncmoe','-t','-np','-c','-sm','-psm','--mmproj','--reasoning','--reasoning-format','--alias','--mlock','--no-mmap','--embedding','--rerank','--pooling','--embd-normalize','--lora','--lora-scaled','--tags','--seed','--temp','--top-k','--top-p','--min-p','--control-vector','--reasoning-effort','--kv-offload')
    foreach ($tok in @($s.Extra)) {
        $tp = [string]$tok
        if ([string]::IsNullOrWhiteSpace($tp)) { continue }
        if ($tp.StartsWith('-')) {
            $pref = ($tp -split '=')[0]
            if ($extraAllowed -notcontains $pref) {
                try { Write-StartLog ('Extra 参数前缀不在白名单，已跳过：' + $tp) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                continue
            }
        }
        $parts += $tok
    }
    # 用途开关：embedding / rerank 按 ini「模型用途」补引擎开关；pooling 仅在显式配置时透传。
    $usage = ''
    if ($s.PSObject.Properties['Usage']) { $usage = [string]$s.Usage }
    if ($usage -eq 'embedding') { $parts += '--embedding' }
    elseif ($usage -eq 'rerank') { $parts += '--rerank' }
    # 多模态模型：主模型旁边有同名 .mmproj-*.gguf 就自动带上视觉编码器
    # （Extra 里已经写 --mmproj / --mmproj=xxx 的都不重复加；以前只认完全等于 '--mmproj' 这一种写法）
    $hasMm = @($parts | Where-Object { ([string]$_).StartsWith('--mmproj', [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
    if (-not $hasMm) {
        $mm = Get-MMprojForGguf $s.Path
        if ($mm) { $parts += @('--mmproj', $mm) }
    }
    # API KEY / 连接上限按「这个槽位」自己的配置来：
    # 右侧栏直接启动别的槽位时，不能套用当前界面上那个槽位的密钥和并发数。
    # LLM 密钥不再进命令行：由 Start-Engine 经环境变量 LLAMA_API_KEY 注入（引擎 --help 已确认支持 env: LLAMA_API_KEY）。
    $np = 1
    if ($s.PSObject.Properties['Np']) { [void][int]::TryParse([string]$s.Np, [ref]$np) }
    if ($np -lt 1) { $np = 1 }; if ($np -gt 16) { $np = 16 }
    $parts += @('--host', $bindHost, '--port', ([string]$port), '-np', [string]$np)
    return (($parts | ForEach-Object { Esc-CmdArg ([string]$_) }) -join ' ')
}

# 20261215（模型4·API接入口）：API转发 槽位的启动参数。
# 只传监听地址与端口——api-hub.cmd 的参数白名单只放行 --host / --port（多给一个参数会被它直接 exit /b 2）。
# 3 条线上配置与 Key 全部走环境变量（不进命令行，避免 tasklist / 日志泄露）。
function Get-HubArgLine($s, [string]$bindHost, [int]$port) {
    $parts = @('--host', $bindHost, '--port', ([string]$port))
    return (($parts | ForEach-Object { Esc-CmdArg ([string]$_) }) -join ' ')
}

# 语音识别（ASR）启动参数：模型目录 + 监听地址/端口 + 推理设备（密钥只走环境变量 ASR_API_KEY）。
function Get-AsrArgLine($s, [string]$bindHost, [int]$port) {
    $parts = @('--model', [string]$s.Path, '--host', $bindHost, '--port', ([string]$port))
    $kindArg = ''
    try { $kindArg = [string]$s.Kind } catch { }
    if ($kindArg -ne 'ocr') {
        $dev = 'auto'
        if ($s.PSObject.Properties['AsrDevice'] -and [string]$s.AsrDevice) { $dev = [string]$s.AsrDevice }
        $parts += @('--device', $dev)
    }
    return (($parts | ForEach-Object { Esc-CmdArg ([string]$_) }) -join ' ')
}

function Reset-LogFile([object]$slot) {
    # 刚 Kill 的引擎句柄可能还没释放：删/改名失败要重试；三次都不行就换一个新文件名。
    # 以前静默失败——旧日志还在、LogPos 已归零，界面会把上一轮内容整段重放
    if (-not $slot) { return }
    $pth = [string]$slot.LogPath
    if (-not $pth -or -not (Test-Path -LiteralPath $pth)) { return }
    $lenR = 0L
    try { $lenR = [int64](Get-Item -LiteralPath $pth).Length } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    for ($t = 0; $t -lt 3; $t++) {
        try {
            if ($lenR -gt 20MB) {
                # R5-W4-N26：槽位日志轮转保留固定 3 份（.1/.2/.3），超出最旧份自动清理。
                for ($ri = 3; $ri -ge 1; $ri--) {
                    $oldR = "$pth.$ri"
                    if ($ri -eq 1) { $newR = $pth } else { $newR = "$pth.$($ri - 1)" }
                    if (Test-Path -LiteralPath $oldR) { Remove-Item -LiteralPath $oldR -Force -ErrorAction SilentlyContinue }
                    if (Test-Path -LiteralPath $newR) { Move-Item -LiteralPath $newR -Destination $oldR -Force -ErrorAction SilentlyContinue }
                }
            } else {
                Remove-Item -LiteralPath $pth -Force -ErrorAction Stop
            }
            return
        } catch { Start-Sleep -Milliseconds 200 }
    }
    $alt = [IO.Path]::Combine([IO.Path]::GetDirectoryName($pth), [IO.Path]::GetFileNameWithoutExtension($pth) + '-' + (Get-Date -Format 'HHmmss') + '.log')
    try { $slot.LogPath = $alt; Write-StartLog ('日志文件被占用，已改用新文件：' + $alt) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

function Reset-Log([object]$slot = $null) {
    # 一定要按「被装载的那个槽位」删日志：装载途中用户切走槽位时 $script:Cur 已经不是它了
    if (-not $slot) { $slot = $script:Cur }
    $script:MountAt = Get-Date
    if ($slot -and $slot -eq $script:Cur) { Reset-LogBuffer }
    $script:StatDoneTok = 0.0
    $script:StatDoneSec = 0.0
    $script:StatCurTok = 0.0
    $script:StatCurSec = 0.0
    $script:StatLastTok = 0.0
    $script:StatSig = ''
    $script:StatEvalCount = -1
    # 日志轮转：大文件先改名留一份（引擎长时间跑，单个 引擎输出.log 能到上百 MB）；
    # 小文件直接删掉，保持「装载即清空」的老行为。失败重试 + 换名在 Reset-LogFile 里做
    Reset-LogFile $slot
}

# 后台起引擎：CreateNoWindow，输出重定向到「这个槽位」的日志文件，不弹任何 CMD 窗口
# R5-W4-N20（本地威胁模型，建议项）：程序目录 ACL 应收窄为仅管理员/属主可写；
# 启动时可对关键 ini / 本脚本做哈希校验并在异常时提示。本轮不改 ACL、不内置完整性阻断，避免误锁本机配置。
# 启动前类型护栏（纯函数，可单测）：非语音/非扩散/非转发槽位挂了 .safetensors 或 .onnx 时，
# 返回明确报错；允许的槽位类型返回空串。不直接拉起子进程。
function Get-SdSlotGuardError([object]$slot, [string]$path) {
    if (-not $slot) { return '' }
    $isTts = Is-TtsSlot $slot; $isSd = Is-SdSlot $slot; $isHub = Is-ApiHubSlot $slot; $isAsr = Is-AuxSlot $slot
    if ($isTts -or $isSd -or $isHub -or $isAsr) { return '' }
    $p = [string]$path
    if (-not $p) { return '' }
    $ext = [IO.Path]::GetExtension($p).ToLower()
    if ($ext -eq '.safetensors') { return '选中的是扩散模型权重（.safetensors），不能按 llama.cpp 大模型启动；请把槽位类型切到图像/视频，或改用外部引擎。' }
    if ($ext -eq '.onnx') { return '选中的是语音/Piper 配套（.onnx），不能按 llama.cpp 大模型启动；请把槽位类型切到语音，并确认同名 .onnx.json 已放在同目录。' }
    return ''
}

function Start-Engine($s, [string]$bindHost, [int]$port, [object]$slot) {
    if (-not $slot) { $slot = $script:Cur }
    # 槽位是 PSObject：旧版对象没有 BindHost 属性，直接赋值会抛
    # “在此对象上找不到属性 BindHost”。先补属性再写，兼容旧对象。
    if ($slot.PSObject.Properties['BindHost']) { $slot.BindHost = $bindHost }
    else { Add-Member -InputObject $slot -MemberType NoteProperty -Name BindHost -Value $bindHost }
    $isCur = [bool]($slot -and $slot -eq $script:Cur)
    if ($isCur) { $script:MountAt = Get-Date }
    # 用「这个槽位」的密钥启动，并记下来：后面探测、提示都用引擎里真正生效的那把
    $keyNow = ''
    if ($s.PSObject.Properties['ApiKey']) { $keyNow = [string]$s.ApiKey }
    # 右侧「启动」别的槽位时，不能把当前槽位的探测状态/挂载时间改掉
    if ($isCur) { $script:ApiKeyNow = $keyNow }
    $slot.ApiKey = $keyNow
    if ($s.PSObject.Properties['Np']) { $slot.Np = ConvertTo-IntSafe $s.Np 1 }
    $script:LastStartFailed = $false
    $script:LastStartError = ''
    $slot.Pid = 0
    $slot.CmdPid = 0
    $isTts = Is-TtsSlot $slot
    $isSd = Is-SdSlot $slot
    # 20261215（模型4·API接入口）：API转发 槽位——本机不加载任何模型，只起一个转发+聚合服务
    $isHub = Is-ApiHubSlot $slot
    $isAsr = Is-AuxSlot $slot
    # 扩散权重 / 语音 ONNX 误挂到文本槽位时在此拦下（纯函数护栏），不给 llama-server 传错文件。
    $guardErr = Get-SdSlotGuardError $slot $s.Path
    if ($guardErr) {
        $script:LastStartFailed = $true
        $script:LastStartError = $guardErr
        try { Write-StartLog $script:LastStartError } catch { }
        return
    }
    # 运行时计划护栏：目录/未知族/需转换/仅外部/云配置/实验性未验证在此拦下，不构造 sd-server 或 llama-server 参数；
    # 必备配套缺失只记警告，不硬拦（完整 checkpoint 可能已内置）。API 转发槽位不加载本机模型，跳过此护栏。
    if (-not $isHub -and -not $isAsr) {
        $launchDet = $null
        if ($s.Path) { try { $launchDet = Get-DetectCached ([string]$s.Path) } catch { $launchDet = $null } }
        $launchBlock = Get-ModelRuntimeLaunchBlock $slot ([string]$s.Path) $launchDet
        if ($launchBlock.Block) {
            $script:LastStartFailed = $true
            $script:LastStartError = $launchBlock.Reason
            try { Write-StartLog $script:LastStartError } catch { }
            return
        }
        if ($launchBlock.Warning) {
            try { Write-StartLog ('启动提示：' + $launchBlock.Warning) } catch { }
        }
    }
    # Piper 声音模型缺同名 .onnx.json 时在此拦下，不等到子进程起来才报引擎错误。
    if ($isTts) {
        $ttsPath = [string]$s.Path
        if ($ttsPath -and [IO.Path]::GetExtension($ttsPath).ToLower() -eq '.onnx' -and -not (Test-Path -LiteralPath ($ttsPath + '.json'))) {
            $script:LastStartFailed = $true
            $script:LastStartError = 'Piper 声音模型缺少同名 .onnx.json：把 .json 与 .onnx 放同目录再启动（编解码器/其他 ONNX 不能当作声音模型拉起）。'
            try { Write-StartLog $script:LastStartError } catch { }
            return
        }
    }
    # 启动前先查端口：以前直接拉起引擎，端口被别的程序占着时只会在日志里留一句 bind 失败
    if ($port -gt 0) {
        $busyPid = 0
        $cmdletAvailable = $false
        try { $cmdletAvailable = ((Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) -ne $null) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($cmdletAvailable) {
            try {
                $conn = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($conn) { $busyPid = [int]$conn.OwningProcess }
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        # C-10：cmdlet 缺失/抛错时回退 netstat 结构化反查占用 PID，不能因为主查询失败就当作端口空闲放行。
        if ($busyPid -le 0) { try { $busyPid = [int](Get-PortOwnerPid $port -Force) } catch {} }
        if ($busyPid -gt 0 -and $busyPid -ne [int]$slot.Pid) {
            $script:LastStartFailed = $true
            $script:LastStartError = ('端口 ' + $port + ' 已被进程 ' + $busyPid + ' 占用，先停掉它再启动')
            return
        }
    }
    # 日志目录可能被用户删掉/换盘后不存在：cmd 的 > 重定向会直接失败，引擎等于没启动
    $logDir = ''
    try { $logDir = [IO.Path]::GetDirectoryName([string]$slot.LogPath) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
        try { New-Item -ItemType Directory -Path $logDir -Force | Out-Null } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    # R5-W4-N21：模型/旁挂资产路径传参前统一转绝对路径，相对路径不再依赖引擎工作目录解析。
    foreach ($pp in @('Path','Vae','T5','Codec','ClipL','ClipG','LoraDir','ControlNet','Taesd')) {
        if ($s.PSObject.Properties[$pp]) { $s.$pp = (Resolve-AbsPath ([string]$s.$pp)) }
    }
    # SD 引擎无环境变量传钥通道，仅支持 --api-key-file：启动期在 TEMP 建一次性密钥文件，
    # 进程拉起后立即删除；ACL 收紧到当前用户（best-effort，失败不阻断启动）。
    $sdKeyFile = ''
    if ($isSd -and $keyNow) {
        try {
            $sdKeyFile = Join-Path $env:TEMP ('DIYAI-SD-KEY-' + [guid]::NewGuid().ToString('N') + '.txt')
            [IO.File]::WriteAllText($sdKeyFile, ($keyNow + "`n"), [Text.Encoding]::UTF8)
            try {
                $acl = Get-Acl -LiteralPath $sdKeyFile
                $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
                $acl.SetAccessRuleProtection($true, $false)
                $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($me, 'Read', 'Allow')))
                $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')))
                Set-Acl -LiteralPath $sdKeyFile -AclObject $acl
            } catch { }
        } catch { $sdKeyFile = '' }
    }
    $argLine = $(if ($isHub) { Get-HubArgLine $s $bindHost $port } elseif ($isSd) { Get-SdArgLine $s $bindHost $port $sdKeyFile } elseif ($isTts) { Get-TtsArgLine $s $bindHost $port } elseif ($isAsr) { Get-AsrArgLine $s $bindHost $port } else { Get-ArgLine $s $bindHost $port })
    $eng = $EnginePath
    if ($isHub) { $eng = $HubEnginePath }
    elseif ($isSd) { $eng = $SdEnginePath }
    elseif ($isAsr) { $eng = $(if ($slot.PSObject.Properties['Engine'] -and $slot.Engine) { [string]$slot.Engine } else { Get-AuxEnginePathFor ([string]$slot.Kind) }) }
    elseif ($isTts -and $slot.PSObject.Properties['Engine'] -and $slot.Engine) { $eng = [string]$slot.Engine }
    # 引擎默认位置可能被搬走/换盘：LLM 槽位在这里兜底找一遍
    # 20261215（模型4·API接入口）：hub 的引擎路径就是 $HubEnginePath，绝不能被 Resolve-EnginePath 换成 llama-server
    if (-not $isTts -and -not $isSd -and -not $isHub -and -not $isAsr) { $rp = Resolve-EnginePath; if ($rp) { $eng = $rp } }
    # 引擎文件本身不存在时，cmd 只会回一句「不是内部或外部命令」，别让它白跑一趟
    if (-not (Test-Path -LiteralPath $eng)) {
        $script:LastStartFailed = $true
        $script:LastStartError = ('找不到引擎：' + $eng)
        return
    }
    # 显卡钉死：llama.cpp 的 Vulkan 后端只认 GGML_VK_VISIBLE_DEVICES（逗号分隔的设备号）
    # 设成 '0' 就是只用 Vulkan0，'1' 就是只用 Vulkan1；不设 = 全部可见
    $gpuSel = ''
    if ($s.PSObject.Properties['Gpu']) { $gpuSel = [string]$s.Gpu }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-SysExe 'cmd.exe')
    # R5-W4-N22：引擎 stderr 经 cmd 重定向全量回灌槽位日志，重定向层难做落盘前过滤；
    # 已知残留：引擎原生报错/参数片段仍可能进槽位日志。本端构造的诊断文案在界面/启动日志侧经 Mask-ApiKey 脱敏；
    # 日志导出应在界面可追溯，后续如需更强过滤可在引擎与槽位日志之间加一层过滤代理。
    $psi.Arguments = '/c ""' + ($eng -replace '%','%%') + '" ' + $argLine + ' > "' + ($slot.LogPath -replace '%','%%') + '" 2>&1"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = Split-Path -Parent $eng
    # C-16：密钥优先环境变量传递。TTS 自研服务端读 TTS_API_KEY；LLM 引擎读 LLAMA_API_KEY
    # （--help 已确认 env: LLAMA_API_KEY）；SD 无 env 通道，走上面的一次性 --api-key-file 临时文件。
    if ($isTts -and $keyNow) { $psi.EnvironmentVariables['TTS_API_KEY'] = $keyNow }
    elseif ($isAsr -and $keyNow) {
        $auxKeyVar = switch ([string]$slot.Kind) { 'ocr' { 'OCR_API_KEY' } 'music' { 'MUSIC_API_KEY' } 'vc' { 'VC_API_KEY' } default { 'ASR_API_KEY' } }
        $psi.EnvironmentVariables[$auxKeyVar] = $keyNow
    }
    elseif (-not $isHub -and -not $isSd -and $keyNow) { $psi.EnvironmentVariables['LLAMA_API_KEY'] = $keyNow }
    # 20261215（模型4·API接入口）：hub 的全部配置与 Key 只经环境变量传给子进程。
    # 3 条线上大模型 API 的 Key 一律走 DIYAI_APIKEY_1..3，命令行与槽位日志里都不出现明文。
    if ($isHub) {
        try {
            # 非回环监听（局域网/IPv6/P2P 监听口）必须有外部直连令牌；回环模式不强制生成。
            # 令牌复用槽位4 API密钥的 DPAPI 存储，只经环境变量传给 Python，不进命令行和启动日志。
            $hubRemoteToken = ''
            try { $hubRemoteToken = Get-HubAccessToken $slot } catch { }
            if ([string]$bindHost -ne '127.0.0.1' -and [string]::IsNullOrWhiteSpace($hubRemoteToken)) {
                $hubRemoteToken = Get-HubAccessToken $slot -Create
            }
            if ($hubRemoteToken) {
                $psi.EnvironmentVariables['DIYAI_HUB_REMOTE_TOKEN'] = $hubRemoteToken
                $keyNow = $hubRemoteToken
                try { $slot.ApiKey = $hubRemoteToken } catch { }
                if ($isCur) { $script:ApiKeyNow = $hubRemoteToken }
            }
            $hubPairs = @(Get-HubEnvPairs)
            $cfgJson = ConvertTo-Json -InputObject $hubPairs -Depth 6 -Compress
            $psi.EnvironmentVariables['DIYAI_HUB_CFG'] = [string]$cfgJson
            $agv = $(if ($chkHubAgg -and $chkHubAgg.Checked) { '1' } else { '0' })
            $psi.EnvironmentVariables['DIYAI_HUB_AGG'] = $agv
            if ($script:RuntimeStatePath) { $psi.EnvironmentVariables['DIYAI_HUB_STATE'] = [string]$script:RuntimeStatePath }
            for ($hi = 0; $hi -lt 3; $hi++) {
                # 先看界面上有没有刚填的（还没落 ini 的），没有再读 ini 里的已存值
                $hk = ''
                try { $hk = [string](Collect-HubPanel)[$hi].Key } catch { }
                if (-not $hk) { try { $hk = [string](Get-SlotIni $script:Slots[3] ($script:HubCfgKeys[$hi] + '密钥')) } catch { } }
                if ($hk) { $psi.EnvironmentVariables['DIYAI_APIKEY_' + [string]($hi + 1)] = $hk }
            }
            # 兜底：本机槽位1–3 的端口/鉴权，让 hub 能回头转发本地模型（不写死 1234/1235/1236）
            $psi.EnvironmentVariables['DIYAI_LOCAL_PORTS'] = (@(1,2,3 | ForEach-Object { [string](Get-SlotPortOf $script:Slots[$_ - 1]) }) -join ',')
            $locKeys = @()
            foreach ($li in @(1,2,3)) {
                $ls = $script:Slots[$li - 1]
                $lk = ''
                try { if ($ls) { $lk = [string]$ls.ApiKey } } catch { }
                if ($lk) { $psi.EnvironmentVariables['DIYAI_LOCALKEY_' + [string]$li] = $lk }
                $locKeys += $(if ($lk) { '1' } else { '0' })
            }
            $psi.EnvironmentVariables['DIYAI_LOCAL_KEYED'] = ($locKeys -join ',')
            try { Write-StartLog ('API转发：已注入 ' + [string]$hubPairs.Count + ' 条线上配置（上游 Key 走环境变量，未落命令行）；' + $(if ([string]$bindHost -eq '127.0.0.1') { '当前仅回环，外部网卡不监听' } elseif ($hubRemoteToken) { '外部网卡已启用直连令牌校验，回环/P2P宿主转发免令牌' } else { '警告：外部监听但未取得直连令牌，Hub 将拒绝外部请求' })) } catch { }
        } catch {
            try { Write-StartLog ('API转发：注入配置失败——' + $_.Exception.Message) } catch { }
        }
    }
    $gpuOk = $false
    if ($gpuSel -match '^\d+(,\d+)*$') {
        # C-21：显卡号必须落在此刻已枚举到的设备范围内；越界（换卡/枚举不全）不设可见设备，回落全部可见，避免引擎 invalid device index 秒退。
        $gpuIdxList = @($gpuSel -split ',' | ForEach-Object { [int]$_ })
        $gpuDevs = @(Get-GpuDevices)
        if ($gpuDevs.Count -eq 0) { $gpuOk = $true }   # 枚举不全时不拦，沿用原行为
        else {
            $gpuOk = $true
            foreach ($gi in $gpuIdxList) {
                $hitG = $false
                foreach ($dg in $gpuDevs) { if ([int]$dg.Index -eq $gi) { $hitG = $true; break } }
                if (-not $hitG) { $gpuOk = $false; break }
            }
        }
    }
    if ($gpuOk) {
        $psi.EnvironmentVariables['GGML_VK_VISIBLE_DEVICES'] = $gpuSel
        # 万一换成了 CUDA 版引擎，同名思路换成 CUDA 的设备号
        if ([string]$eng -match '(?i)cuda') { $psi.EnvironmentVariables['CUDA_VISIBLE_DEVICES'] = $gpuSel }
    } else {
        foreach ($k in @('GGML_VK_VISIBLE_DEVICES','CUDA_VISIBLE_DEVICES','HIP_VISIBLE_DEVICES')) {
            if ($psi.EnvironmentVariables.ContainsKey($k)) { $psi.EnvironmentVariables.Remove($k) }
        }
    }
    $proc = New-Object Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    # SD 一次性密钥文件：引擎启动期读取后即删除，缩短磁盘密钥暴露窗口。
    if ($sdKeyFile) { try { Remove-Item -LiteralPath $sdKeyFile -Force -ErrorAction SilentlyContinue } catch { } }
    # 引擎是 cmd 拉起来的子进程。先直接找 cmd 的子进程：模型还在加载、端口还没起来也能拿到 pid，
    # 这样「停止」不会因为查不到 pid 而杀不动。找不到再退回「按端口反查」。
    $cmdPid = 0
    try { $cmdPid = [int]$proc.Id } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $slot.CmdPid = $cmdPid
    $childPid = 0
    # 找子进程最多 2 秒（原来 16×400=6.4 秒）：正常情况 cmd 起来 200ms 内就有子进程，
    # 一直等满会把界面卡住（这段在 UI 线程里）。真慢的机器交给后面的按端口轮询 + Wait-Engine
    # C-15：派生窗口放宽到 4 秒，慢机器不在 2 秒内判死；真失败交给下面的 cmd 退出判定区分。
    for ($k = 0; $k -lt 16; $k++) {
        Start-Sleep -Milliseconds 250
        # 只认 llama-server / tts-server：cmd 的第一个子进程是隐藏的 conhost.exe，不能拿它当引擎
        $childPid = [int](Get-EngineChildPid $cmdPid $slot)
        if ($childPid -gt 0) { break }
        [Windows.Forms.Application]::DoEvents()
        $ex0 = $false
        try { $ex0 = [bool]$proc.HasExited } catch { $ex0 = $false }
        if ($ex0) { break }
    }
    if ($childPid -gt 0) { $slot.Pid = $childPid }
    if ([int]$slot.Pid -le 0) {
        # 引擎还没生出来时别急：端口映射每次都现查，30 秒缓存里可能是上一个引擎的旧 pid
        # 按端口反查也最多 2 秒（原来 6.4 秒）
        for ($k = 0; $k -lt 16; $k++) {
            Start-Sleep -Milliseconds 250
            $script:PortPidAt = [DateTime]::MinValue
            $owner = Get-PortOwnerPid ([int]$port)
            if ($owner -gt 0) {
                $nm0 = ''
                try { $nm0 = (Get-Process -Id $owner -ErrorAction Stop).ProcessName } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                if (Test-EngineProcName $nm0 $slot) { $slot.Pid = $owner; break }
            }
            [Windows.Forms.Application]::DoEvents()
            $ex1 = $false
            try { $ex1 = [bool]$proc.HasExited } catch { $ex1 = $false }
            if ($ex1) { break }
        }
    }
    # cmd 已经退出、又没有子进程/端口：启动已经失败，让 Wait-Engine 立刻返回，别白等满 150 秒
    $ex2 = $false
    try { $ex2 = [bool]$proc.HasExited } catch { $ex2 = $false }
    if ([int]$slot.Pid -le 0 -and $ex2) {
        $code = 0
        try { $code = [int]$proc.ExitCode } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        # 残留的 cmd 也要收掉：它可能还挂着并继续拉起引擎，下次装载会撞端口
        try {
            $cr0 = Get-Process -Id ([int]$cmdPid) -ErrorAction Stop
            if ($cr0.ProcessName -match '(?i)cmd') { Stop-ProcessTree ([int]$cmdPid) 2000 }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $script:LastStartFailed = $true
        $script:LastStartError = ('引擎启动后马上退出了（退出代码 ' + [string]$code + '，cmd pid ' + [string]$cmdPid + '）')
        $slot.Pid = 0
        $slot.CmdPid = 0
    }
}

$script:LogVer = 0
$script:LogViewMax = 30000        # 日志视图一次显示的上限（统一常量，统计/显示共用口径）
$script:LastLogPoll = [DateTime]::MinValue
$script:LastStartFailed = $false   # 引擎启动阶段就退出时置 true，Wait-Engine 立刻返回，不再干等
$script:DrawnVer = -1
$script:StatVer = -1
$script:StatParts = @('首字延迟 —','当前 —','挂载以来平均 —')

function Get-LogTail([int]$max) {
    # 直接从 StringBuilder 里取尾部，不再 ToString() 整块（30~40 万字拷贝是主要 GC 来源）
    $len = $script:LogBuf.Length
    if ($len -le 0) { return '' }
    if ($len -le $max) { return $script:LogBuf.ToString() }
    $tail = $script:LogBuf.ToString($len - $max, $max)
    # 从中间切出来的第一行往往是半截（"…tokens per sec" 被切成 "okens per sec"），
    # 正则统计/显示都会受影响：丢掉第一行不完整的内容
    $nl = $tail.IndexOf("`n")
    if ($nl -gt 0 -and $nl -lt ($tail.Length - 1)) { $tail = $tail.Substring($nl + 1) }
    return $tail
}
# 读「某个槽位自己的」日志尾部：装载过程中用户可能切到别的槽位，全局 LogBuf 已经换成本槽的日志了
function Get-LogTailFromFile([string]$path, [int]$max = 4000) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $fs = New-Object IO.FileStream($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
        try {
            $len = [int64]$fs.Length
            $take = [int][Math]::Min($max, $len)
            if ($take -le 0) { return '' }
            $fs.Seek($len - $take, 'Begin') | Out-Null
            $bytes = New-Object byte[] $take
            $read = $fs.Read($bytes, 0, $take)
            if ($read -le 0) { return '' }
            # 从任意字节偏移开读，首个字符可能是半个汉字的续接字节（0x80–0xBF）：
            # 跳过它们，否则报错日志最前面会出现一堆乱码
            $skip = 0
            while ($skip -lt $read -and $bytes[$skip] -ge 0x80 -and $bytes[$skip] -le 0xBF) { $skip++ }
            if ($skip -ge $read) { return '' }
            $arr = New-Object byte[] ($read - $skip)
            [Array]::Copy($bytes, $skip, $arr, 0, ($read - $skip))
            # 严格解码：非严格模式遇到非法字节只是产出替换字符、不会抛异常，
            # 下面那条 GBK(936) 回退永远不会执行，混写 GBK 时满屏 �
            try { return (New-Object Text.UTF8Encoding($false,$true)).GetString($arr) }
            catch { return [Text.Encoding]::GetEncoding(936).GetString($arr) }
        } finally { $fs.Dispose() }
    } catch { return '' }
}

$script:LogPending = @()   # 上一个读块尾部没解完的 UTF-8 字节，等下一块拼上
$script:LogCut = $false    # 缓冲区被裁剪过：日志框需要整块重画一次
function Reset-LogBuffer {
    $script:LogBuf = [Text.StringBuilder]::new()
    $script:LogPos = 0
    $script:DrawnLen = 0
    $script:DrawnVer = -1
    $script:LogPending = @()
    $script:LogCut = $false
}
function Read-NewLog {
    if (-not (Test-Path -LiteralPath $script:LogPath)) { return }
    # 日志页没打开时 3 秒读一次就够（只在后台累积缓冲区）；打开时仍然每秒读。
    # 原来无论看不看都每秒 2MB + 严格 UTF-8 解码，纯 CPU 白烧
    if (-not $txtLog.Visible) {
        try { if (((Get-Date) - [DateTime]$script:LastLogPoll).TotalSeconds -lt 3) { return } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $script:LastLogPoll = Get-Date
    try {
        $fs = New-Object IO.FileStream($script:LogPath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
        try {
            if ($script:LogPos -gt $fs.Length) {
                # 文件被截断/重建（快速启动会先删日志）：旧缓冲区就不再代表这个文件了，整块清掉
                $script:LogBuf = [Text.StringBuilder]::new()
                $script:LogPos = 0
                $script:LogPending = @()
                $script:LogCut = $false
                $script:DrawnLen = 0
                $script:LogVer++
                $script:LogPos = 0
            }
            # 每秒最多读 2MB（每次 256KB 分块）：引擎启动瞬间日志能涨到 1MB/s 以上，
            # 以前一次只读 256KB，LogPos 永远追不上，界面显示的是几十秒前的内容
            # 单次最多读 256KB：原来 2MB，一 tick 就能把 40 万字符的缓冲裁掉大半，
            # 触发 LogCut → 下一帧整块重画，形成"日志越涨界面越卡"
            $budget = 262144
            while ($budget -gt 0) {
                $remain = [int64]$fs.Length - [int64]$script:LogPos
                if ($remain -le 0) { break }
                if ($remain -gt 262144) { $remain = 262144 }
                $budget -= [int]$remain
                $fs.Seek($script:LogPos, 'Begin') | Out-Null
                $bytes = New-Object byte[] ([int]$remain)
                $read = $fs.Read($bytes, 0, [int]$remain)
                if ($read -gt 0) {
                    $script:LogPos = [int64]$script:LogPos + [int64]$read
                    # 拼上一块留下的尾巴，避免多字节字符被块边界切断
                    $pend = [byte[]]$script:LogPending
                    $all = New-Object byte[] ($pend.Length + $read)
                    if ($pend.Length -gt 0) { [Array]::Copy($pend, 0, $all, 0, $pend.Length) }
                    [Array]::Copy($bytes, 0, $all, $pend.Length, $read)
                    # UTF-8 严格解码；失败就把尾部 1~3 字节留到下一次（块边界截断多字节字符就是这种情况）
                    # 用 GetString(bytes, index, count) 的重载，失败时不再整块复制 4 次数组
                    $chunk = ''
                    $trim = 0
                    $utf8 = New-Object Text.UTF8Encoding($false,$true)
                    for ($trim = 0; $trim -le 3; $trim++) {
                        $n2 = $all.Length - $trim
                        if ($n2 -le 0) { break }
                        try { $chunk = $utf8.GetString($all, 0, $n2); break } catch { $chunk = '' }
                    }
                    if ($trim -gt 3) {
                        # 整块都不是 UTF-8（引擎/系统工具混着写）：按 GBK 解，别让这段中文全变乱码
                        $chunk = [Text.Encoding]::GetEncoding(936).GetString($all)
                        $trim = 0
                    }
                    if ($trim -gt 0) {
                        $p2 = New-Object byte[] $trim
                        [Array]::Copy($all, $all.Length - $trim, $p2, 0, $trim)
                        $script:LogPending = $p2
                    } else { $script:LogPending = @() }
                    if ($chunk) { [void]$script:LogBuf.Append($chunk) }
                    if ($script:LogBuf.Length -gt 1000000) {
                        [void]$script:LogBuf.Remove(0, $script:LogBuf.Length - 200000)
                        $script:LogCut = $true
                    }
                    $script:LogVer++
                }
            }
        } finally { $fs.Dispose() }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

function Sync-LogBox {
    $total = $script:LogBuf.Length
    if ($total -le 0) {
        if ($txtLog.Text -ne '还没有引擎输出。点「装载并切换」后，引擎的 CMD 输出会实时显示在这里。') {
            $txtLog.Text = '还没有引擎输出。点「装载并切换」后，引擎的 CMD 输出会实时显示在这里。'
            $script:DrawnLen = 0
            $script:DrawnVer = $script:LogVer
        }
        return
    }
    # 日志没变化就什么都不做（原来每 tick 都整块 ToString + 比对）
    if ($script:DrawnVer -eq $script:LogVer -and $script:DrawnLen -eq $total) { return }

    $atBottom = $true
    try {
        $h = $txtLog.Handle
        $minV = 0; $maxV = 0
        [void][W32LOG]::GetScrollRange($h, 1, [ref]$minV, [ref]$maxV)
        if ([W32LOG]::GetScrollPos($h, 1) -lt ($maxV - 2)) { $atBottom = $false }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）

    $needFull = ($script:DrawnLen -le 0 -or $script:DrawnLen -gt $total -or
                 ($total - $script:DrawnLen) -gt 30000 -or $script:LogCut)
    # 追加/重画都要保住用户当前的阅读位置：AppendText 会把插入点拽到末尾（实测 10 → 3900）
    $sel0 = 0
    # 先记「当前屏幕第一行的字符下标」：只记插入点没意义，AppendText 之后按插入点 ScrollToCaret
    # 仍然会跳位置；按首行下标恢复才真的是原地看着
    $topIdx = -1
    try { $sel0 = $txtLog.SelectionStart } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $atBottom -and -not $needFull) {
        try {
            $lineNo = [int][W32LOG]::GetScrollPos($txtLog.Handle, 1)
            if ($lineNo -lt 0) { $lineNo = 0 }
            $topIdx = $txtLog.GetFirstCharIndexFromLine($lineNo)
        } catch { $topIdx = -1 }
    }
    if ($needFull) {
        # 日志视图上限统一成这一个常量：以前统计用 20 万字、显示用 3 万字，两处各写一遍
        $tailLen = [Math]::Min($script:LogViewMax, $total)
        $tail = $script:LogBuf.ToString($total - $tailLen, $tailLen)
        if ($total -gt $tailLen) { $tail = '……（前面省略，只显示最后 ' + [string][Math]::Round($script:LogViewMax / 10000) + ' 万字）' + "
" + $tail }
        $txtLog.Text = $tail
        $script:DrawnLen = $total
        $script:LogCut = $false
    } else {
        $delta = $script:LogBuf.ToString($script:DrawnLen, $total - $script:DrawnLen)
        $script:DrawnLen = $total
        $txtLog.AppendText($delta)
    }
    $script:DrawnVer = $script:LogVer

    if ($atBottom) {
        $txtLog.SelectionStart = $txtLog.TextLength
        $txtLog.SelectionLength = 0
        $txtLog.ScrollToCaret()
    } else {
        # 用户往上翻了：优先按「记下的首行下标」还原；拿不到首行才退回插入点
        $back = $(if ($topIdx -ge 0) { $topIdx } else { $sel0 })
        if ($back -lt 0) { $back = 0 }
        if ($back -gt $txtLog.TextLength) { $back = $txtLog.TextLength }
        $txtLog.SelectionStart = $back
        $txtLog.SelectionLength = 0
        $txtLog.ScrollToCaret()
    }
}
function Wait-Engine([int]$seconds, [string]$base, [int]$port = 0, [object]$slot = $null) {
    $until = (Get-Date).AddSeconds($seconds)
    # 设了 API KEY 的话，/props 也要带鉴权，否则会被 401 挡住、误判"模型没起来"
    $hdr = @{}
    # 用「这个槽位」启动时实际用的密钥：右侧快速启动别的槽位时，$script:ApiKeyNow 还是当前槽位的
    $keyW = $(if ($slot) { [string]$slot.ApiKey } else { [string]$script:ApiKeyNow })
    if (-not $keyW) { $keyW = [string]$script:ApiKeyNow }
    if ($keyW) { $hdr['Authorization'] = 'Bearer ' + $keyW }
    # 探测地址要带上本机回环：地址框填的是局域网/公网 IP 时，那条网卡链路还没通的话，
    # 引擎其实已经在本机跑起来了，却会被判成"没起来"。所以两个地址都试。
    $probePort = $port
    if ($probePort -lt 1) { try { $probePort = (Parse-Addr $txtAddr.Text).Port } catch { $probePort = Get-SlotPort } }
    $cands = @()
    $cands += ('http://127.0.0.1:' + $probePort)
    $cands += ('http://[::1]:' + $probePort)   # 引擎绑 :: 时用 IPv6 回环探活，避免把已起来的服务判成没起来
    if ($base) { $cands += $base }
    while ((Get-Date) -lt $until) {
        # 引擎已经退出（参数错 / 显存不够）就别再干等 150 秒了，直接把失败交回去
        if ($script:LastStartFailed) { return $false }
        if ($slot) {
            if ([int]$slot.Pid -gt 0) {
                try { $null = Get-Process -Id ([int]$slot.Pid) -ErrorAction Stop }
                catch { return $false }
            }
            # 引擎还在加载（还没 pid）时，拉起它的 cmd 死了就说明启动失败
            if ([int]$slot.CmdPid -gt 0) {
                try {
                    $c3 = Get-Process -Id ([int]$slot.CmdPid) -ErrorAction Stop
                    if ($c3.ProcessName -notmatch '(?i)cmd') { $slot.CmdPid = 0 }
                } catch { return $false }
            }
        }
        foreach ($b in $cands) {
            if (-not $b) { continue }
            # 每一次 HTTP 探测最多等 5 秒：剩下的时间不够 5 秒就按剩余时间给，别再超时 5 秒
            $left = [int][Math]::Floor(($until - (Get-Date)).TotalSeconds)
            if ($left -lt 1) { break }
            $to = [Math]::Min(5, $left)
            # 20261215（模型4·API接入口）：API转发(apihub) 没有 /props（那是 llama.cpp 的）。
            # 20261226：apihub 允许无上游配置启动；此时 /v1/models 会 503 no_config，但服务本身已就绪，
            # 因此 apihub 的就绪探活改走 /health；其它引擎仍走 /v1/models。
            $path = $(if (Is-ApiHubSlot $slot) { '/health' } elseif ((Is-TtsSlot $slot) -or (Is-SdSlot $slot) -or (Is-AuxSlot $slot)) { '/v1/models' } else { '/props' })
            try { if (Get-ApiJson ($b + $path) $hdr $to) { return $true } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 1200
    }
    return $false
}

$btnStop.add_Click({
    Set-Busy $true
    $slot = $script:Cur
    Set-Status ('正在停止「' + $slot.Name + '」上的推理服务...') $C_TEXT
    $msg = Stop-SlotEngine $slot
    if ($msg) { Set-Status ('没能停止「' + $slot.Name + '」：' + $msg) $C_ERR }
    else { Set-Status ('已停止「' + $slot.Name + '」的推理服务（其它模型不动）。') $C_TEXT }
    Set-Busy $false
    Update-SlotUI
})

$btnLoad.add_Click({
    try {
        $slot = $script:Cur
        # 外部接口槽位没有引擎可装：地址框里填的就是上游地址，这里只做一次连通性确认
        if (Is-ApiSlot $slot) {
            $eu = $txtAddr.Text.Trim()
            if ($eu -and $eu -notmatch '（' -and (Test-ExtAddrTransport $eu $true)) { Set-SlotIni $slot '外部地址' $eu; $slot.ExtAddr = $eu }
            try { $slot.ProbeAt = $null } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if (Test-ApiSlot $slot) { Set-Status ('「' + $slot.Name + '」外部接口已连通：' + [string]$slot.ExtAddr) $C_OK }
            else { Set-Status ('「' + $slot.Name + '」外部接口不通：确认地址是 OpenAI 兼容服务的 /v1 地址、API KEY 正确、本机能出网。') $C_ERR }
            Update-SlotUI
            return
        }
        # 20261215（模型4·API接入口）：API转发 槽位——没有模型文件可选，装载 = 起转发/聚合服务。
        # 20261226：API转发启动不再以线上配置为前提（无配置也能起本地聚合/转发服务）；保留引擎与端口检查。
        if (Is-ApiHubSlot $slot) {
            Save-HubPanel
            Flush-PendIni
            $enabled = @()
            try { $enabled = @((Collect-HubPanel) | Where-Object { $_.Enabled -and $_.Base }) } catch { }
            if (-not (Test-Path -LiteralPath $HubEnginePath)) {
                Set-Status ('找不到转发服务：' + $HubEnginePath + '
处理：把 引擎\apihub\ 目录（api-hub.cmd + api_hub.py）放回装载器目录。') $C_ERR
                return
            }
            $hport = Get-SlotPortOf $slot
            if ($hport -lt 1) { $hport = 1237 }
            $slot.Port = [int]$hport
            # 一个端口只能给一个槽位：先确认没被别人占着
            $script:ListenAt = [DateTime]::MinValue
            foreach ($o in $script:Slots) {
                if ($o.Idx -ne $slot.Idx -and [int]$o.Port -eq $hport -and (Test-SlotAlive $o)) {
                    Set-Status ('端口 ' + $hport + ' 是「' + $o.Name + '」在用，先把那个槽位停掉。') $C_ERR; return
                }
            }
            $hbind = Get-HubBindHost $slot
            Set-Busy $true
            try {
                Set-Status ('[1/3] 正在停止「' + $slot.Name + '」上旧的转发服务...') $C_TEXT
                $stopMsg = Stop-SlotEngine $slot
                if ($stopMsg) { throw ('停止旧的转发服务失败：' + [string]$stopMsg) }
                $stopT0 = Get-Date
                $portFree = $false
                while (((Get-Date) - $stopT0).TotalSeconds -lt 15) {
                    $script:ListenAt = [DateTime]::MinValue
                    if (-not (Test-PortOpen $hport)) { $portFree = $true; break }
                    [Windows.Forms.Application]::DoEvents()
                    Start-Sleep -Milliseconds 200
                }
                if (-not $portFree) { throw ('端口 ' + [string]$hport + ' 还被占用（等了 15 秒）。') }
                # 只给 hub 用的最小 spec：它不读模型路径，只读 Np
                $hs = [pscustomobject]@{ Path = ''; Alias = ''; Ctx = 0; Np = [string](ConvertTo-IntSafe $slot.Np 1); ApiKey = '' }
                Set-Status ('[2/3] 正在启动「' + $slot.Name + '」API转发（' + [string]$enabled.Count + ' 条线上大模型，监听 ' + $hbind + ':' + [string]$hport + '）...') $C_TEXT
                Reset-Log $slot
                Start-Engine $hs $hbind $hport $slot
                $waitSec = 60
                if (-not (Wait-Engine $waitSec ('http://127.0.0.1:' + [string]$hport + '/v1') $hport $slot)) {
                    throw ('转发服务 60 秒内没就绪。日志末尾：' + ((((Get-LogTailFromFile $slot.LogPath 2000) -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 3) -join '  ||  '))
                }
                Set-Status ('[3/3] 「' + $slot.Name + '」API转发已就绪：' + [string]$enabled.Count + ' 条线上大模型，入口 http://127.0.0.1:' + [string]$hport + '/v1（书库与手机端共用这个入口）') $C_OK
                try { Refresh-HubPreview } catch { }
            } catch {
                Set-Status ([string]$_.Exception.Message) $C_ERR
            } finally {
                Set-Busy $false
                Update-SlotUI
            }
            return
        }
        $addr = $txtAddr.Text.Trim()
        Flush-PendIni   # 装载前把防抖队列里的 KEY/上下文/占比全部落盘
        $p = Parse-Addr $addr
        # Parse-Addr 认 https://，但拼出来的地址永远是 http://（引擎也不支持 TLS）：直接拒绝，别装成假安全
        if ($p.Tls) {
            Set-Status "地址框写的是 https://，但 llama-server / tts-server 只提供 http，没有 TLS 支持。" $C_ERR
            return
        }
        if ($p.Port -lt 1 -or $p.Port -gt 65535) {
            Set-Status '地址里的端口要在 1–65535 之间（例如 http://127.0.0.1:8080/v1，IPv6 地址要带方括号）' $C_ERR; return
        }
        # 同一个端口只能给一个槽位用。端口占用以「此刻」为准：Test-SlotAlive 走 2.5 秒缓存，
        # 刚停掉的槽位会被误判成还在占用
        $script:ListenAt = [DateTime]::MinValue
        foreach ($o in $script:Slots) {
            if ($o.Idx -ne $slot.Idx -and [int]$o.Port -eq $p.Port -and (Test-SlotAlive $o)) {
                Set-Status ('端口 ' + $p.Port + ' 是「' + $o.Name + '」在用，给这个模型换个端口再装载。') $C_ERR; return
            }
        }
        $slot.Port = $p.Port
        Set-SlotIni $slot '端口' ([string]$p.Port)
        # 步数非法就别装了：Get-StepsFromUi 会静默回落 12，界面显示 abc、引擎却按 12 步跑，
        # 而且这个 12 还会被写进 ini，用户永远不知道自己填错了
        if (Is-TtsSlot $slot) {
            $sn0 = 0
            if (-not [int]::TryParse($txtSteps.Text.Trim(), [ref]$sn0) -or $sn0 -lt 1 -or $sn0 -gt 128) {
                if ($txtSteps) { $txtSteps.ForeColor = $C_ERR }
                Set-Status ("声音模型的「步数」要填 1–128 的整数，现在是「" + $txtSteps.Text + "」，已停下不装载。") $C_ERR
                return
            }
        }
        $s = Build-Current
        $isTts = Is-TtsSlot $slot
        $isAsr = Is-AuxSlot $slot
        $auxKLoad = [string]$slot.Kind
        # 第16章：统一可载入状态闸门（点击层处理；不在共享 Start-Engine 后台函数内插可重入模态框）。
        # 三类状态：direct 直接启动；needs-local-companion 选本地文件/目录回填后再启动；external-required 打开适配说明/外部引擎设置。
        $det = $null
        try { if ($s.Path) { $det = Get-DetectCached $s.Path } } catch { $det = $null }
        if ($det -and -not $isAsr) {
            $rd = Get-ModelLoadReadiness $det $slot
            if ($rd.State -eq 'external-required') {
                Set-Status ('当前引擎不支持 / 需外部程序：' + $rd.NeedsLocalProgram) $C_ERR
                try {
                    $act = Get-ReadinessActionMap $rd $slot
                    switch ($act.Handler) {
                        'sd-adv-dialog' { Show-SdAdvDialog }
                        'help-dialog' {
                            [void][Windows.Forms.MessageBox]::Show((DlgOwner), ($rd.NeedsLocalProgram + "`r`n`r`n需要对应的本地程序或可靠单文件转换工具；本主路径不自动下载 Python/引擎/依赖。"), '适配说明 / 外部引擎设置', 'OK', 'Information')
                        }
                        'engine-folder' { }
                    }
                } catch { }
                return
            }
            if ($rd.State -eq 'needs-local-companion') {
                $msg = '需指定本地配套：' + ($rd.RequiredMissing -join '、')
                if ($rd.SearchDirs.Count) { $msg += '；已搜索目录：' + ($rd.SearchDirs -join '、') }
                Set-Status $msg $C_ERR
                $proceed = $false
                try {
                    $act = Get-ReadinessActionMap $rd $slot
                    switch ($act.Handler) {
                        'sd-adv-dialog' {
                            Show-SdAdvDialog
                            # 对话框关闭后按最新槽位 ini 重建规格，不沿用对话框前的 $s；绕过配套缓存重新识别，重新判定为 direct 才续跑。
                            $s = Build-Current
                            $det2 = $null; try { if ($s.Path) { $det2 = Invoke-ModelDetect $s.Path } } catch { $det2 = $null }
                            if ($det2) { $rd2 = Get-ModelLoadReadiness $det2 $slot; if ($rd2.State -eq 'direct') { $proceed = $true } }
                        }
                        'tts-json-dialog' {
                            $dlg = [Windows.Forms.OpenFileDialog]::new()
                            $dlg.Title = '选择该 ONNX 的 Piper 配置（同名 .onnx.json）'
                            $dlg.Filter = 'Piper 配置 (*.json)|*.json|所有文件 (*.*)|*.*'
                            $picked = $null
                            if ($dlg.ShowDialog() -eq 'OK') { $picked = $dlg.FileName }
                            if (-not $picked) { Set-Status '已取消选择配置，保持当前状态。' $C_ERR; return }
                            $inst = Install-PiperSidecarConfig ([string]$s.Path) $picked
                            if (-not $inst.Ok) { Set-Status ('配置安装失败：' + $inst.Reason) $C_ERR; return }
                            $det2 = $null; try { $det2 = Invoke-ModelDetect $s.Path } catch { $det2 = $null }
                            if ($det2) {
                                $rd2 = Get-ModelLoadReadiness $det2 $slot
                                if ($rd2.State -eq 'direct') { $proceed = $true }
                                else { Set-Status ('仍需指定本地配套：' + ($rd2.RequiredMissing -join '、')) $C_ERR; return }
                            } else { $proceed = $true }
                        }
                        'picker-dialog' {
                            if ($btnPickModel) { $btnPickModel.PerformClick() }
                        }
                        'engine-folder' {
                            # 当前架构无引擎路径选择 UI：打开引擎目录并说明，不接下载；不能手动回填引擎路径。
                            if ($script:EngineRoot -and (Test-Path -LiteralPath $script:EngineRoot)) { try { Start-Process explorer.exe -ArgumentList ('/select,"' + $script:EngineRoot + '"') } catch { } }
                        }
                    }
                } catch { }
                if (-not $proceed) { return }
                # 配套就位、重新判定 direct：继续原有启动流程（落到下方引擎/模型校验与 Start-Engine）。
            }
        }
        if (-not $isTts -and -not $isAsr -and -not (Resolve-EnginePath)) {
            Set-Status ("找不到推理引擎 llama-server.exe：
默认位置 " + $EnginePath + "
处理：把 runtime\llamacpp-vulkan\ 放回 " + $script:AppDir + "（旧包上一级 runtime 也兼容；或装一个 LM Studio 的 Vulkan 后端，程序会自动兜底找它）。") $C_ERR
            return
        }
        if (-not $s.Path) {
            if ($isAsr) {
                Set-Status ('「' + $slot.Name + '」还没选' + (Get-AuxLabel $auxKLoad) + '模型：点「选文件夹」选择模型所在文件夹。') $C_ERR
                return
            }
            $rootsTxt = ((Get-ModelRoots) -join '；')
            if (-not $rootsTxt) { $rootsTxt = '（一个都没有）' }
            Set-Status ("还没选模型：请点上方「自识别」，选择放模型的文件夹（会自动识别类型并登记）。
如果模型已经在模型根目录里，也可以直接在上方「装载源」选择；当前模型根目录：" + $rootsTxt + "
（高级用法：在 装载器设置.ini 里加一行 模型根目录=<模型所在目录>，多个用分号隔开）") $C_ERR
            return
        }
        if (-not (Test-Path -LiteralPath $s.Path)) {
            Set-Status ("找不到模型文件：
" + $s.Path) $C_ERR; return
        }
        if ($isAsr) {
            $auxEngL = Get-AuxEnginePathFor $auxKLoad
            if (-not (Test-Path -LiteralPath $auxEngL)) {
                Set-Status ('找不到' + (Get-AuxLabel $auxKLoad) + '引擎：' + $auxEngL) $C_ERR; return
            }
        }
        if ($isTts) {
            # 20261215 修复（P3）：声音引擎已换成 Piper，校验口径与快速启动（Start-SlotQuick）分支对齐：
            # 要求 .onnx 主文件 + 同名 .onnx.json + 引擎 引擎\piper\tts-server.cmd 存在；不再强制 omnivoice-tokenizer-*.gguf。
            $jsCheck = ([string]$s.Path) + '.json'
            if (-not (Test-Path -LiteralPath $jsCheck)) {
                Set-Status ('Piper 缺少配置：' + $jsCheck + ' 不存在，把同名 .onnx.json 放到 onnx 旁边。') $C_ERR; return
            }
            if (-not (Test-Path -LiteralPath ([string]$slot.Engine))) {
                Set-Status ('找不到语音引擎：' + [string]$slot.Engine + '（需要 引擎\piper\tts-server.cmd + python）') $C_ERR; return
            }
        }
        if ($txtAddr.Text -match '（') {
            # 地址还是「（填你的公网IP）」这种占位提示：Parse-Addr 会当成 127.0.0.1，
            # 装起来只能本机用，用户还以为配好了。
            # 以前这个检查只看大模型（-and -not $isTts），声音模型会默默起在 127.0.0.1 上
            Set-Status ("地址框里还是占位提示，不是真实地址：
" + $txtAddr.Text + "
先点下面那行提示自动获取，或直接手填 IP，再点装载。") $C_ERR
            return
        }
        $bind = Get-BindHost $p.Host
        # 远程互联（P2P）：主装载路径同样绑 0.0.0.0，覆盖回环（页面 https→http 取引擎）与局域网直连。
        try { if ((Get-EffMode $slot) -eq 5 -and $bind -ne '127.0.0.1' -and $bind -ne '::1') { $bind = '0.0.0.0' } } catch { }
        $ngl = 0; $ncmoe = 0; $moe = ''
        if (-not $isTts -and -not $isAsr) {
            $ngl = Get-Ngl $s
            $ncmoe = Get-Ncmoe $s
            # MoE 的 -ncmoe 是「前 N 层的专家权重留内存」，不是整层留内存，提示要写准
            $moe = if ($ncmoe -gt 0) { '，前 ' + $ncmoe + ' 层专家权重留内存' } else { '' }
        }

        # 端口以地址框为准，同时写回槽位 ini：让「卡片显示的端口 / 快速启动用的端口 / 这次真正绑定的端口」三者一致
        if ($p.Port -ge 1 -and $p.Port -le 65535) {
            Set-SlotIniIfChanged $slot '端口' ([string]$p.Port)
            $slot.Port = [int]$p.Port
        }
        Set-Busy $true
        Set-Status ('[1/3] 正在停止「' + $slot.Name + '」上的旧模型...') $C_TEXT
        # 停止失败必须中止：旧引擎没退，新引擎一定抢端口秒退，最后只报「引擎自己退出」
        $stopMsg = Stop-SlotEngine $slot
        if ($stopMsg) { throw ('停止旧模型失败：' + [string]$stopMsg + '。已中止本次装载，点「停当前服务」手动清一下再试。') }
        # 只在端口真的还没释放时等（最多 15 秒），并且转圈跑 DoEvents，避免窗口「未响应」。
        # 原来只等 3.5 秒：大模型退出时要落盘 KV / 释放显存，常常 5 秒以上，
        # 端口没释放就起新引擎 → 新引擎 bind 失败秒退，界面上只看到"引擎自己退出"
        $stopT0 = Get-Date
        $portFree = $false
        while (((Get-Date) - $stopT0).TotalSeconds -lt 15) {
            $script:ListenAt = [DateTime]::MinValue
            if (-not (Test-PortOpen $p.Port)) { $portFree = $true; break }
            [Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 200
        }
        if (-not $portFree) {
            throw ('旧引擎退出后端口 ' + [string]$p.Port + ' 还被占用（等了 15 秒）。' + "
" +
                   '已中止本次装载，避免新引擎抢端口秒退。点「停当前服务」或到任务管理器结束 llama-server 后再试。')
        }

        if ($isTts) {
            Set-Status ("[2/3] 正在装载 " + $s.Title + "（设备 " + $s.Device + "，" + [string](ConvertTo-IntSafe $s.Steps 12) + " 步）...") $C_TEXT
        } elseif ($isAsr) {
            Set-Status ("[2/3] 正在装载" + (Get-AuxLabel $auxKLoad) + "模型 " + $s.Title + "…") $C_TEXT
        } else {
            Set-Status ("[2/3] 正在装载 " + $s.Title + "（上下文 " + $s.Ctx + "，上卡 " + $ngl + " 层" + $moe + "）...") $C_TEXT
        }
        Reset-Log $slot
        Start-Engine $s $bind $p.Port $slot
        # 超时按模型体积给：26B / 256K 冷加载常见 3–8 分钟，固定 150 秒会误报「引擎自己退出」
        $waitSec = 150
        if ($isAsr) {
            $waitSec = 240
        } elseif (-not $isTts) {
            $gbW = Get-ModelGB
            if ($gbW -gt 0) { $waitSec = [Math]::Min(900, 150 + [int]($gbW * 20)) }
            if ($s.PSObject.Properties['IsMoe'] -and $s.IsMoe) { $waitSec = [Math]::Min(900, $waitSec + 120) }
        }
        Set-Status ("[2/3] 正在装载 " + $s.Title + "…（最多等 " + $waitSec + " 秒）") $C_TEXT
        if (-not (Wait-Engine $waitSec (Get-ApiBase) $p.Port $slot)) {
            # 进程还活着、只是没就绪：别说成「引擎退出」，否则用户会重复装载去抢端口
            if (Test-SlotAlive $slot) {
                throw ('等了 ' + [string]$waitSec + ' 秒还没就绪，但引擎进程还活着（不是崩溃）。' + "
" +
                       '大模型 / 长上下文的冷加载可能更久；现在别重复点「装载并切换」（会抢端口）。' + "
" +
                       '看右侧「' + $slot.Name + '」的状态：变成「运行中」就能直接用；想放弃先点「停止服务」。' + "
" +
                       '日志末尾：' + ((((Get-LogTailFromFile $slot.LogPath 2000) -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 2) -join '  ||  '))
            }
            # 真失败时把原因说清楚：端口到底有没有人占、日志最后几行是什么
            $pp = $p.Port
            $who = @()
            try {
                # 用 netstat 走 Get-PortOwnerPid：老系统上没有 Get-NetTCPConnection，
                # 查不到就会把「端口被占」误报成「引擎自己退出」，误导排查方向
                $script:PortPidAt = [DateTime]::MinValue
                $owned = Get-PortOwnerPid $pp
                if ($owned -gt 0) {
                    $pn = ''
                    try { $pn = (Get-Process -Id $owned -ErrorAction SilentlyContinue).ProcessName } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                    $who += ($pn + '(pid ' + $owned + ')')
                }
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $tailLog = ''
            try { $tailLog = (((Get-LogTailFromFile $slot.LogPath 4000) -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 3) -join '  ||  ' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $why0 = [string]$script:LastStartError
            if ($who.Count -gt 0) {
                throw (($(if ($why0) { $why0 + "
" } else { '' })) + '模型没起来：端口 ' + $pp + ' 已被 ' + ($who -join '、') + ' 占用。' +
                       "
处理办法：① 点上面的「停止服务」再点「装载并切换」；② 或者把「完整连接地址」里的端口改成别的（比如 8080）再装载。" +
                       "
日志末尾：" + $tailLog)
            }
            throw (($(if ($why0) { $why0 + "
" } else { '' })) + '模型没起来：端口 ' + $pp + ' 没有被占用，是引擎自己退出了（或还没起来）。' +
                   "
常见原因：gguf 文件损坏/不完整、显存或内存不够（把显存占比、上下文调小再试）、上下文超过了模型支持的长度、引擎文件缺失。" +
                   "
日志末尾：" + $tailLog)
        }

        $readyLine = $(if ($isAsr) { (Get-AuxLabel $auxKLoad) + "模型：" + $s.Title + "
接口：" + $addr.TrimEnd('/') + (Get-AuxEndpoint $auxKLoad) + "（POST，OpenAI 兼容）
" } elseif ($isTts) { "声音模型：" + $s.Title + "
设备 " + $s.Device + " · " + [string]$s.Steps + " 步 · 编解码器 " + [IO.Path]::GetFileName($s.Codec) + "
合成接口：" + $addr.TrimEnd('/') + "/v1/audio/speech（POST，OpenAI 兼容）
" }
                   else { "模型：" + $s.Title + "
上下文 " + $s.Ctx + " · 上卡 " + $ngl + " 层" + $moe + " · 连接上限 " + (Get-ConnLimit) + " 路
" })
        Set-Status ("[3/3] 「" + $slot.Name + "」已就绪
" + $readyLine +
                    "连接地址（直接填进软件即可）：
" + $addr + "
" +
                    $(if ($bind -eq '::') { '已监听 ::（IPv4/IPv6 双栈）：外部用 IPv6 地址可直连，不用做端口映射，但要放行防火墙。' } elseif ($bind -eq '0.0.0.0') { '已监听 0.0.0.0（局域网/外网可访问）；外网直连还需路由器端口映射 + 防火墙放行。' } else { '仅本机可访问。' }) + "
" +
                    $(if ($script:ApiKeyNow) { '已校验 API KEY：客户端要带 Authorization: Bearer ' + (Mask-ApiKey $script:ApiKeyNow) } else { '未设 API KEY（谁都能连）。' })) $C_OK
        # 把这次装载的模型写进「这个槽位」的装载记录，下次直接从「装载源」里选回来
        try {
            Add-LoadRecord $s $slot
            # 装载途中用户可能已经切到别的槽位：这时不要把记录/列表刷到那个槽位头上
            if ($script:Cur -eq $slot) {
                $wasCustom = (Test-CustomModelRow)
                Rebuild-ModelList $s.Title
                if ($wasCustom) { $txtModel.Visible = $false; $btnPickModel.Visible = $false }
                if ($isTts) { $lblDetail.Text = Format-TtsDetail $s.Path $s.Codec $s.Device ([int]$s.Steps) }
                elseif ($isAsr) { Update-AsrRow }
                else { $lblDetail.Text = Format-ModelDetail $s.Path $s.Alias ([int]$s.Ctx) }
            }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        Update-SlotUI
    } catch {
        Set-Status ('失败：' + $_.Exception.Message) $C_ERR
    } finally { Set-Busy $false }
})

$btnFolder.add_Click({
    # 打开真实的模型根目录（模型通常在程序目录之外的模型盘，而不是程序目录下的 models），
    # 程序目录下没有 models 时点这个按钮以前等于什么都没打开
    $tgt = $script:BaseDir
    try {
        $rootsO = @(Get-ModelRoots)
        if ($rootsO.Count -gt 0) { $tgt = [string]$rootsO[0] }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not (Test-Path -LiteralPath $tgt)) { $tgt = $script:BaseDir }
    try { Start-Process 'explorer.exe' -ArgumentList @($tgt) } catch { try { Start-Process 'explorer.exe' -ArgumentList @($script:BaseDir) } catch { try { Write-StartLog ('打开目录失败：' + $_.Exception.Message) } catch {} } }
})

$btnHelp.add_Click({
    if ($script:Cur -and (Is-ApiHubSlot $script:Cur)) {
        [void][Windows.Forms.MessageBox]::Show((DlgOwner),
            "API 转发（槽位4）连接说明：

" +
            "1. 仅本机模式只监听 127.0.0.1，本地书库、装载器探测和 P2P 宿主转发都走回环，不需要填写直连密钥。
" +
            "2. 局域网 / IPv6 / 远程互联监听口从其它网卡进入时，必须点「复制直连密钥」，并在外部客户端的 API Key 或令牌栏粘贴。
" +
            "3. 请求头支持 Authorization: Bearer <直连密钥>，或 X-Hub-Token: <直连密钥>；不要把令牌拼到 URL 参数里。
" +
            "4. P2P 手机网关的请求由同一房间内的电脑页面经本机回环转发，不要求手机单独持有这把 Hub 令牌；若手机改为直接填写局域网/IPv6 地址，则需要令牌。
" +
            "5. 这里的直连密钥只保护 Hub 入站；各上游模型的 Base URL、Key 和模型名仍在表格中分别保存，不会因为复制直连密钥而显示。
" +
            "6. 修改监听模式或密钥后，需要重新「装载并切换」才会重启 Hub 并生效。",
            'API 转发帮助', 'OK', 'Information')
        return
    }
    if ($script:Cur -and (Is-AuxSlot $script:Cur)) {
        $auxKH = [string]$script:Cur.Kind
        [void][Windows.Forms.MessageBox]::Show((DlgOwner),
            ((Get-AuxLabel $auxKH) + '说明：`r`n`r`n') +
            "1. 模型目录选好后点「装载并切换」，本机启动 OpenAI 兼容语音识别服务。`r`n" +
            "2. 转写接口：POST <连接地址>/v1/audio/transcriptions（multipart/form-data，字段 file=音频文件，可选 language、response_format=json/text/srt/vtt/verbose_json）。`r`n" +
            "3. 也支持直接把音频二进制作为请求体 POST 到同一路径（Content-Type: audio/wav 等）。`r`n" +
            "4. 支持的模型目录：faster-whisper（model.bin+config.json+tokenizer.json）、Whisper ONNX、SenseVoice、Paraformer、Zipformer/Transducer、FireRedASR 等。`r`n" +
            "5. 密钥：槽位的 API KEY 经环境变量 ASR_API_KEY 生效，不支持密钥时留空。",
            '语音识别帮助', 'OK', 'Information')
        return
    }
    [void][Windows.Forms.MessageBox]::Show((DlgOwner),
        "五种部署方式，地址框里那一整串就是填进软件里的东西：

" +
        "1. 本地部署：http://127.0.0.1:端口/v1 —— 只有这台电脑能用。
" +
        "2. 局域网部署：http://本机局域网IP:端口/v1 —— 同一 WiFi / 路由器的手机、电脑都能用，
" +
        "   Windows 防火墙要放行该端口（第一次连可能弹提示，点允许）。
" +
        "3. 外网部署（IPv4）：http://公网IP:端口/v1 —— 互联网上任意设备可连，但必须先在路由器上
" +
        "   把这个端口映射到本机（端口转发），并且放行防火墙。

" +
        "4. IPv6 部署：http://[IPv6地址]:端口/v1 —— 不需要在路由器上做端口映射，对方只要有公网 IPv6 就能连；
" +
        "   引擎会监听 :: （双栈，IPv4 和 IPv6 同时可用），所以上面三条地址也照样能连。
" +
        "   注意两点：① IPv6 地址必须带方括号，缺了方括号软件会把它当端口分隔符； 
" +
        "   ② 家宽 IPv6 会随重拨变化，长期用建议配 DDNS，或者让地址会变的那台「主动去连」，不要指望别人找到你。
" +
        "   本机 IPv6 优先取网卡上的「非临时地址」；如果网卡上只有隐私扩展地址，取到的会随系统轮换，
" +
        "   表现为过几天忽然连不上——这时在网卡上关掉 IPv6 临时地址，或手动指定一个固定后缀。

" +
        "5. 远程互联部署：http://本机局域网IP:端口/v1 —— 引擎照局域网 IP 监听，界面直接切到「远程互联」页，
" +
        "   电脑端首次使用必须先让手机授权：点「创建房间」或「加入房间」后，远程页会显示 8 位授权码；手机在「设置 → 连接模型 → P2P 模型网关 → 组网 → 管理电脑授权」里输入并确认。
" +
        "   手机/平板在「连接模型 → P2P 模型网关 → 组网」填同一个 8 位字母+数字房间号和 Key 就能 P2P 接进来（不用配公网 IP、不用做端口映射）；
" +
        "   授权后的电脑「创建房间」会得到 8 位字母+数字房间号和 Key，把两者发给手机；手机在「组网」填入同一组并点「加入房间」即可。
" +
        "   信令线路由线上清单下发（当前 l1/l2，无内置兜底），界面只显示线路代号，不显示地址、也不能手填。
" +
        "   获得手机授权后，房间号和 Key 决定能否进房；入房后同房间设备自动两两互联，不再需要逐台配对、设备白名单或「信任」。
" +
        "   同 WiFi 设备也可直连 http://本机局域网IP:端口/v1；跨网走 P2P，不需要在路由器做端口映射。
" +
        "   两端网络太严（对称 NAT / 公司网 / 双层路由）直连会打不通：12 秒没成或候选全失败，
" +
        "   页面只提示「直连不通」——已删除 TURN 中继、不提供中继保底；请换到同一局域网 / 开启 IPv6 后点「重连」再试。

" +
        "API KEY：本机调用也要带密钥；
" +
        "客户端在请求头里加：Authorization: Bearer <界面里那把密钥>
" +
        "（软件里的「密钥 / API Key」那一栏只填密钥本身，不用写 Bearer）。
" +
        "想把校验关掉：把这一栏清空，再点「装载并切换」（日志里会提示 no API key is set）。
" +
        "改完 KEY 要重新点「装载并切换」才生效。

" +
        "连接上限：同时最多处理几路请求（引擎的 -np / --parallel），1~16，默认 1。
" +
        "   它是把「上下文」按路切开的，比如上下文 262144 + 连接上限 4 → 每路只能用到 65536；
" +
        "   多路同时跑会更吃显存/内存，慢的时候先把上限调回 1。
" +
        "   改完也要重新「装载并切换」；「已连接信息」页会显示当前几路、谁连着。

" +
        "声音模型（右边第 2 个槽位）：本机 Piper ONNX 合成（.onnx + 同名 .onnx.json），不是 llama.cpp 的 LLM，
" +
        "   所以 llama-server 读不进去——这一栏用 引擎\piper\tts-server.cmd 拉起的语音服务。
" +
        "   -c / -ngl / -ncmoe / -np 全都不适用，界面里那几项在声音模型下不显示。它要的是：
" +
        "   选一个 Piper 的 .onnx 声音模型 + 同名 .onnx.json（缺 json 起不来，需自备声音包）。
" +
        "   装载后是 OpenAI 兼容的语音服务：POST http://地址/v1/audio/speech 合成，body 写 
" +
        "   {`"model`":`"<模型名>`",`"input`":`"要念的字`",`"response_format`":`"wav`"}（wav / pcm 两种出法）。
" +
        "   它提供 /v1/models、/v1/audio/speech 等语音路由，没有 /v1/chat/completions：
" +
        "   所以 AIChat 这类软件里，主力对话仍指向大模型槽位，把「模型分工 → 语音模型」选到声音模型那一份即可朗读。
" +
        "   声音模型同样校验密钥：客户端填的 API KEY 必须与本槽位配置一致；未配置密钥时先在槽位里配好，不要留空或乱填。

" +
        "密钥：llama-server 与 tts-server 都必须与界面里那把密钥一致；模型名自动识别。",
        '接口说明')
})

