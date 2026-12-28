# ---------- 图像/视频 高级参数弹窗（20261218） ----------
# UI 字段 ↔ 槽位 ini 键映射；下拉项必须与引擎白名单枚举一致，文本数字走区间/正则校验，
# 不在白名单内的枚举值无法通过 UI 选中；保存落到 Build-SpecFromSlot 已读取的同一批键。
function Get-SdAdvFields {
    return @(
        @{ Key='预测模式';       Kind='combo';  Items=@('auto','eps','v','flow'); Def='auto' }
        @{ Key='采样器';         Kind='combo';  Items=$script:SdSamplerAllowed }
        @{ Key='调度器';         Kind='combo';  Items=$script:SdSchedulerAllowed }
        @{ Key='权重类型';       Kind='combo';  Items=$script:SdTypeAllowed }
        @{ Key='步数';           Kind='int';    Min=1;  Max=200 }
        @{ Key='CFG';            Kind='float';  Min=0;  Max=30 }
        @{ Key='宽度';           Kind='int';    Min=64; Max=4096 }
        @{ Key='高度';           Kind='int';    Min=64; Max=4096 }
        @{ Key='种子';           Kind='seed' }
        @{ Key='CLIP跳过';       Kind='int';    Min=0;  Max=12 }
        @{ Key='FlowShift';      Kind='float';  Min=0;  Max=100 }
        @{ Key='后端';           Kind='text' }
        @{ Key='VAE路径';        Kind='file' }
        @{ Key='CLIP-L路径';     Kind='file' }
        @{ Key='CLIP-G路径';     Kind='file' }
        @{ Key='文本编码器路径'; Kind='file' }
        @{ Key='LoRA目录';       Kind='dir' }
        @{ Key='控制网路径';     Kind='file' }
        @{ Key='TAESD路径';      Kind='file' }
        @{ Key='额外扩散参数';   Kind='text' }
        @{ Key='外部引擎地址';   Kind='url' }
        @{ Key='外部引擎类型';   Kind='combo';  Items=@('comfyui','diffusers','webui','外部服务'); Def='' }
    )
}

function Show-SdAdvDialog {
    if (-not $script:Cur) { return }
    if (-not (Is-SdSlot $script:Cur)) { return }
    $slot = $script:Cur
    $fields = Get-SdAdvFields
    Ensure-LoaderNative

    $dlg = [Windows.Forms.Form]::new()
    $dlg.Text = '图像 / 视频 · 高级参数'
    $dlg.ClientSize = [Drawing.Size]::new(620, 560)
    $dlg.FormBorderStyle = 'FixedSingle'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterParent'
    $dlg.BackColor = $C_BG
    $dlg.Font = Get-UiFontRole 'DialogBody'
    try { $dlg.add_HandleCreated({ param($s,$e) try { [LoaderUiNative]::EnableDarkTitle($s.Handle) } catch { } }) } catch { }

    $panel = [Windows.Forms.Panel]::new()
    $panel.Dock = 'Fill'; $panel.AutoScroll = $true; $panel.BackColor = $C_BG
    $dlg.Controls.Add($panel)

    $ctrls = @{}
    $row = 0
    foreach ($f in $fields) {
        $y = 16 + $row * 36
        $cap = New-Label $f.Key 16 $y 112 22 $script:UiTokens.FontSizes.Body $false $C_CAP
        $panel.Controls.Add($cap)
        $ini = [string](Get-SlotIni $slot $f.Key)
        if ($f.Kind -eq 'combo') {
            $cb = [TechCombo]::new()
            $cb.DropDownStyle = 'DropDownList'
            $cb.Location = [Drawing.Point]::new(134, $y-3)
            $cb.Size = [Drawing.Size]::new(330, 28)
            $cb.Font = Get-UiFontRole 'Body'
            $cb.ItemHeight = 22
            foreach ($it in $f.Items) { [void]$cb.Items.Add([string]$it) }
            $sel = -1
            if ($ini) { $sel = [array]::IndexOf([string[]]$f.Items, $ini.Trim().ToLower()) }
            if ($sel -lt 0 -and $f.Def) { $sel = [array]::IndexOf([string[]]$f.Items, $f.Def) }
            $cb.SelectedIndex = $(if ($sel -ge 0) { $sel } else { -1 })
            Set-ComboInputTheme $cb
            $panel.Controls.Add($cb); $ctrls[$f.Key] = $cb
        } else {
            $tb = [Windows.Forms.TextBox]::new()
            $tb.Location = [Drawing.Point]::new(134, $y-3)
            $tb.Size = [Drawing.Size]::new(330, 28)
            $tb.Font = Get-UiFontRole 'Body'
            $tb.Text = $ini
            Set-TextInputTheme $tb -UseInputSurface
            $panel.Controls.Add($tb); $ctrls[$f.Key] = $tb
            if ($f.Kind -eq 'file' -or $f.Kind -eq 'dir') {
                $br = New-SmallButton '浏览...' 474 ($y-1) 80 $false
                $fKind = $f.Kind; $tbRef = $tb
                $br.add_Click({
                    if ($fKind -eq 'dir') {
                        $d = [Windows.Forms.FolderBrowserDialog]::new()
                        if ($d.ShowDialog() -eq 'OK') { $tbRef.Text = $d.SelectedPath }
                    } else {
                        $d = [Windows.Forms.OpenFileDialog]::new()
                        $d.Filter = '模型资产 (*.safetensors;*.gguf;*.onnx)|*.safetensors;*.gguf;*.onnx|所有文件 (*.*)|*.*'
                        if ($d.ShowDialog() -eq 'OK') { $tbRef.Text = $d.FileName }
                    }
                })
                $panel.Controls.Add($br)
            }
        }
        $row++
    }

    $hintY = 16 + $row * 36
    $hint = New-Label '提示：完整 SDXL checkpoint 自带 CLIP-L/CLIP-G，通常无需外挂；Flux/SD3 需 T5（SD3 另需 CLIP-G），Wan 需 VAE + T5。填了「外部引擎地址」即由外部服务生成，本地 sd.cpp 不会拉起。' 16 $hintY 560 60 $script:UiTokens.FontSizes.Hint $false $C_HINT
    $hint.AutoSize = $false; $hint.MaximumSize = [Drawing.Size]::new(560, 0)
    $panel.Controls.Add($hint)

    $ok = New-Button '保存' 408 ($hintY + 64) 90 $true
    $cancel = New-Button '取消' 508 ($hintY + 64) 80 $false
    $panel.Controls.Add($ok); $panel.Controls.Add($cancel)

    $ok.add_Click({
        foreach ($f in $fields) {
            $c = $ctrls[$f.Key]; $val = ''
            if ($f.Kind -eq 'combo') {
                if ($c.SelectedIndex -ge 0) { $val = [string]$c.SelectedItem }
            } else { $val = [string]$c.Text.Trim() }
            switch ($f.Kind) {
                'int' {
                    $iv = 0
                    if ([int]::TryParse($val, [ref]$iv)) {
                        if ($iv -lt $f.Min) { $iv = $f.Min }; if ($iv -gt $f.Max) { $iv = $f.Max }
                        $val = [string]$iv
                    } else { $val = '' }
                }
                'float' {
                    $dv = 0.0
                    if ([double]::TryParse($val, [ref]$dv)) {
                        if ($dv -lt $f.Min) { $dv = $f.Min }; if ($dv -gt $f.Max) { $dv = $f.Max }
                        $val = [string]$dv
                    } else { $val = '' }
                }
                'seed' { if ($val -notmatch '^-?\d+$') { $val = '' } }
            }
            Set-SlotIniIfChanged $slot $f.Key $val
        }
        $dlg.Tag = 'ok'; $dlg.Close()
    })
    $cancel.add_Click({ $dlg.Tag = 'no'; $dlg.Close() })
    $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel
    [void]$dlg.ShowDialog()
    $dlg.Dispose()
}

function Update-TtsRow {
    $script:TtsSyncing = $true
    try {
        $it = Get-SelectedModelItem
        $codecs = Get-TtsCodecList
        $want = ''
        if ($script:Cur) { $want = Get-SlotIni $script:Cur '编解码器' }
        if (-not $want -and $it -and $it.PSObject.Properties['Codec'] -and $it.Codec) { $want = [string]$it.Codec }
        if (-not $want -and $it -and $it.Path) { $want = Get-TtsCodecFor ([string]$it.Path) }
        # 下拉只在内容真的变了才重建：这个函数每 4 秒被定时器调一次，
        # 每次 Items.Clear() + Add 会让正在展开/正被点的下拉闪一下甚至丢选中
        $names = @($codecs | ForEach-Object { [string]$_.Name })
        $same = ($cmbCodec.Items.Count -eq $names.Count)
        if ($same) {
            for ($k0 = 0; $k0 -lt $names.Count; $k0++) { if ([string]$cmbCodec.Items[$k0] -ne $names[$k0]) { $same = $false; break } }
        }
        if (-not $same) {
            $cmbCodec.Items.Clear()
            foreach ($c in $codecs) { [void]$cmbCodec.Items.Add($c.Name) }
        }
        if ($codecs.Count -gt 0) {
            $idx = -1
            if ($want) {
                for ($k = 0; $k -lt $codecs.Count; $k++) {
                    if ([string]::Equals([string]$codecs[$k].Path, $want, [StringComparison]::OrdinalIgnoreCase)) { $idx = $k; break }
                }
            }
            if ($idx -ge 0) {
                $cmbCodec.SelectedIndex = $idx
                $lblCodecHint.Text = '与 base 分开的 tokenizer，必填'
                $lblCodecHint.ForeColor = $C_HINT
            } elseif ($want) {
                # 记录里的 tokenizer 已经不在了（换了模型目录/删了文件）：留空让用户重选，
                # 不能默默选第 0 个然后在保存时把它写回 ini，把原来的记录覆盖掉
                $cmbCodec.SelectedIndex = -1
                $lblCodecHint.Text = '记录的编解码器不存在，请重选：' + [IO.Path]::GetFileName($want)
                $lblCodecHint.ForeColor = $C_ERR
            } else {
                $cmbCodec.SelectedIndex = 0
                $lblCodecHint.Text = '与 base 分开的 tokenizer，必填'
                $lblCodecHint.ForeColor = $C_HINT
            }
        } else {
            $lblCodecHint.Text = '没找到 omnivoice-tokenizer-*.gguf（应在 models\TTS\OmniVoice-GGUF）'
            $lblCodecHint.ForeColor = $C_ERR
        }

        $dv = ''
        if ($script:Cur) { $dv = Get-SlotIni $script:Cur '设备' }
        if (-not $dv -and $it -and $it.PSObject.Properties['Device'] -and $it.Device) { $dv = [string]$it.Device }
        if (-not $dv) { $dv = 'Vulkan0' }
        Sync-DeviceItems          # 下拉按引擎真实枚举到的卡生成（多卡/换卡后不会只剩 Vulkan0）
        Set-DeviceUi $dv
        if ($dv -eq 'CPU') { $lblDevHint.Text = 'CPU 跑，慢但不吃显存' }
        elseif ($dv -match '^(Vulkan\d+)') { $lblDevHint.Text = $Matches[1] + ' 上显卡，最快' }
        else { $lblDevHint.Text = $dv }
        $lblDevHint.ForeColor = $C_HINT

        $st = 12
        $sr = ''
        if ($script:Cur) { $sr = Get-SlotIni $script:Cur '步数' }
        if (-not $sr -and $it -and $it.PSObject.Properties['Steps'] -and [int]$it.Steps -ge 1) { $sr = [string]$it.Steps }
        if ($sr -match '^\d+$') { $st = [int]$sr }
        if ($txtSteps.Text -ne [string]$st) { $txtSteps.Text = [string]$st }
        $lblStepsHint.Text = '步数决定质量与速度：8–32，实测 12 步音质够、最快（默认 12）'
        $lblStepsHint.ForeColor = $C_HINT

        $lblTtsNote.Text = '声音模型 = 本机 Piper ONNX 合成（.onnx + 同名 .onnx.json），和 llama.cpp 的 LLM 不是一套算子：' + "
" +
            '上下文(-c)、显存/内存占比(-ngl/-ncmoe)、连接上限(-np) 都不适用，所以这一栏不显示它们。装载后 POST <连接地址>/v1/audio/speech 合成。'
        $lblTtsNote.ForeColor = $C_HINT

        $pn = $(if ($it -and $it.Path) { [string]$it.Path } else { $txtModel.Text.Trim() })
        if ($pn) {
            $lblDetail.Text = Format-TtsDetail $pn (Get-CodecPathFromUi) (Get-DeviceFromUi) (Get-StepsFromUi)
        } else {
            $lblDetail.Text = '声音模型：选好 base gguf（按量化自动配编解码器）→ 设备 Vulkan0 → 12 步 → 点装载'
        }
        try { Set-TtsDetailLayout } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    } finally { $script:TtsSyncing = $false }
}

function Update-AsrRow {
    if (-not $script:Cur) { return }
    $kA = [string]$script:Cur.Kind
    if ($kA -notin @('asr','ocr','music','vc')) { return }
    if ($lblTtsNote) {
        $nwA = 560; $topA = 422; $hA = 80
        try {
            if ($lblAddrHint -and $lblAddrHint.Width -ge 240) { $nwA = $lblAddrHint.Width - 8 }
            $topA = $lblAddrHint.Location.Y + $lblAddrHint.Height + 6
            $hA = [Math]::Max(34, ($btnLoad.Location.Y - 8) - $topA)
        } catch { }
        if (-not $lblTtsNote.Visible) { $lblTtsNote.Visible = $true }
        $lblTtsNote.Font = Get-UiFontRole 'Small'
        $lblTtsNote.Location = [Drawing.Point]::new(26, $topA)
        $lblTtsNote.Size = [Drawing.Size]::new($nwA, $hA)
        $lblTtsNote.Text = $(if ($kA -eq 'ocr') { '文字识别 = 本机离线 OCR（OpenAI 兼容 /v1/ocr /v1/vision/ocr），支持 RapidOCR/PaddleOCR ONNX 模型目录，默认内置中文模型。' } elseif ($kA -eq 'music') { '音乐/音频生成 = 本机 Diffusers 音乐管线或 Transformers MusicGen 模型目录（POST /v1/audio/generations），也可配置上游代理。' } elseif ($kA -eq 'vc') { '实时变声 = 本机 OpenAI 兼容变声服务（POST /v1/audio/voice-conversion），支持 MeanVC2 ONNX、Seed-VC 与 RVC 音色目录。' } else { '语音识别 = 本机离线转写（OpenAI 兼容 /v1/audio/transcriptions），支持 faster-whisper、Whisper ONNX、SenseVoice、Paraformer、Zipformer 等模型目录。' })
        $lblTtsNote.ForeColor = $C_HINT
    }
    $pA = ''
    try { $pA = [string](Get-SlotIni $script:Cur '模型路径') } catch { }
    if (-not $pA) { $pA = Get-SlotModelPathFor $script:Cur }
    if ($pA -and (Test-Path -LiteralPath $pA)) {
        if ($txtModel -and $txtModel.Text -ne $pA) { $script:TtsSyncing = $true; try { $txtModel.Text = $pA } finally { $script:TtsSyncing = $false } }
        $dA = $null
        try { $dA = Get-DetectCached $pA } catch { }
        if ($dA) { $lblDetail.Text = Format-DetectDetail $dA }
        else { $lblDetail.Text = (Get-AuxLabel $kA) + '模型：' + (Split-Path -Leaf ($pA.TrimEnd('\','/'))) + ' · 点「装载并切换」本机拉起' + (Get-AuxLabel $kA) + '服务' }
    } else {
        $lblDetail.Text = '还没选' + (Get-AuxLabel $kA) + '模型：点「选文件夹」选择模型所在文件夹'
    }
}

function Update-ModelRow {
    if (-not $script:Cur) { return }
    $k = [string]$script:Cur.Kind
    # 20261216（第八轮）：API转发（槽位4）不挂本地模型 —— 装载源下拉 / 模型路径框 / 选模型按钮 / 说明行
    # 一律隐藏并直接返回；原实现走「非 llm」分支会把 txtModel、btnPickModel、lblDetail 又亮出来（截图残留「选模型...」）。
    if ($k -eq 'apihub') {
        if ($cmbModel) { $cmbModel.Visible = $false }
        if ($txtModel) { $txtModel.Visible = $false }
        if ($btnPickModel) { $btnPickModel.Visible = $false }
        if ($btnSdAdv) { $btnSdAdv.Visible = $false }
        if ($lblDetail) { $lblDetail.Visible = $false }
        if ($capModel) { $capModel.Visible = $false }
        return
    }
    if ($k -ne 'llm') {
        # 语音 / 图像 / 视频：没有「内置模型列表」这一说，直接把槽位 ini 里的文件路径摆出来
        $pN = Get-SlotModelPathFor $script:Cur
        if ($pN -and $pN -ne [string](Get-SlotIni $script:Cur '模型路径')) {
            try { Set-SlotIni $script:Cur '模型路径' $pN } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { Set-SlotIni $script:Cur '装载源名' ([IO.Path]::GetFileNameWithoutExtension($pN)) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { Set-SlotIni $script:Cur ('模型路径·' + $k) $pN } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        if ($txtModel.Text -ne $pN) {
            $script:TtsSyncing = $true
            try { $txtModel.Text = $pN } finally { $script:TtsSyncing = $false }
        }
        if ($cmbModel) { $cmbModel.Visible = $false }
        $txtModel.Visible = $true
        $btnPickModel.Visible = $true
        if ($btnSdAdv) { $btnSdAdv.Visible = ($k -eq 'image' -or $k -eq 'video') }
        if (Is-AuxSlot $script:Cur) {
            Update-AsrRow
            return
        }
        if ($k -eq 'tts') {
            Update-TtsRow
        }
        if ($pN -and (Test-Path -LiteralPath $pN)) {
            $dRow = $null
            try { $dRow = Get-DetectCached $pN } catch { }
            $detLine = ''
            if ($dRow) { $detLine = Format-DetectDetail $dRow }
            if ($detLine) { $lblDetail.Text = $detLine }
            else { $lblDetail.Text = ('文件：' + [IO.Path]::GetFileName($pN) + ' · ' + $(if ($k -eq 'video') { '视频' } elseif ($k -eq 'image') { '图像' } else { '语音' }) + ' · 点「装载」本机拉起引擎') }
        } else {
            $lblDetail.Text = $(if ($k -eq 'tts') { '还没选声音模型：点「选 onnx...」挑一个 .onnx（同名 .onnx.json 要在旁边）' } elseif ($k -eq 'video') { '还没选视频模型：点「选模型...」挑 wan 的 .gguf（VAE / T5 已内置在 引擎\sd\models）' } else { '还没选图像模型：点「选模型...」挑 sd / sdxl 的 .gguf / .safetensors' })
        }
        return
    }
    if ($cmbModel) { $cmbModel.Visible = $true }
    $it = Get-SelectedModelItem
    $custom = ($it -and $it.Custom)
    $txtModel.Visible = $custom
    $btnPickModel.Visible = $custom
    if ($btnSdAdv) { $btnSdAdv.Visible = $false }
    if ($custom) {
        $txtModel.Text = Get-SlotIni $script:Cur '模型路径'
        if (-not $txtCtx.Text.Trim()) { $txtCtx.Text = '65536' }
        $cv = 0; [void][int]::TryParse($txtCtx.Text.Trim(), [ref]$cv); if ($cv -le 0) { $cv = 65536 }
        $p = $txtModel.Text.Trim()
        if ($p -and (Test-Path -LiteralPath $p)) {
            $nm = [IO.Path]::GetFileNameWithoutExtension($p)
            $al = ($nm.ToLower() -replace '[^a-z0-9\-\.]', '-').Trim('-')
            if (-not $al) { $al = 'custom-model' }
            $lblDetail.Text = Format-ModelDetail $p $al $cv
            $dL = $null; try { $dL = Get-DetectCached $p } catch { }
            if ($dL) {
                if (-not $script:SlotLoading -and ($dL.Family -eq 'embedding' -or $dL.Family -eq 'rerank')) {
                    $want = $(if ($dL.Family -eq 'embedding') { 'embedding' } else { 'rerank' })
                    if ([string](Get-SlotIni $script:Cur '模型用途') -ne $want) { try { Set-SlotIniIfChanged $script:Cur '模型用途' $want } catch { } }
                }
                if ($dL.Label) { $lblDetail.Text = $lblDetail.Text + ' ｜ ' + $dL.Label }
            }
        }
        else { $lblDetail.Text = '点「自识别」选模型文件夹，识别后自动登记到上方装载源' }
    } elseif ($it) {
        # 这个槽位已经存过上下文/占比时，切装载源行不能把用户手改的值盖回预设值：
        # 以前直接铺预设，用户改的 32768 被盖回 262144，点装载就按 256K 起，显存直接炸
        $hasCtx = [bool](Get-SlotIni $script:Cur '上下文')
        if ($script:SlotLoading -or -not $hasCtx) {
            $script:SyncCtx = $true
            $txtCtx.Text = [string]$it.Ctx
            $script:SyncCtx = $false
        }
        $cv2 = 0; [void][int]::TryParse($txtCtx.Text.Trim(), [ref]$cv2); if ($cv2 -le 0) { $cv2 = [int]$it.Ctx }
        $lblDetail.Text = Format-ModelDetail $it.Path $it.Alias $cv2
        if ($it.Path -and (Test-Path -LiteralPath $it.Path)) {
            $dL = $null; try { $dL = Get-DetectCached $it.Path } catch { }
            if ($dL) {
                if (-not $script:SlotLoading -and ($dL.Family -eq 'embedding' -or $dL.Family -eq 'rerank')) {
                    $want = $(if ($dL.Family -eq 'embedding') { 'embedding' } else { 'rerank' })
                    if ([string](Get-SlotIni $script:Cur '模型用途') -ne $want) { try { Set-SlotIniIfChanged $script:Cur '模型用途' $want } catch { } }
                }
                if ($dL.Label) { $lblDetail.Text = $lblDetail.Text + ' ｜ ' + $dL.Label }
            }
        }
        # 预设自带的占比只用来铺界面，不自动写进模型自己的 ini（否则会把用户设的值改掉）
        if ($script:AllocMode -eq 1 -and ($script:SlotLoading -or -not (Get-SlotIni $script:Cur '显存占比'))) {
            $script:SyncPct = $true; $txtPct.Text = [string]$it.Pct; $txtMoe.Text = [string]$it.Moe; $script:SyncPct = $false
        }
    }
    # 切槽位期间由程序重建下拉：不要把这些「自动匹配」的结果写回 ini，覆盖用户原来存的装载源
    if (-not $script:SlotLoading -and $script:Cur) {
        Set-SlotIni $script:Cur '装载源' ([string]$cmbModel.SelectedIndex)
        if ($it) { Set-SlotIni $script:Cur '装载源名' ([string]$it.Title) }
    }
    if ($script:AllocMode -ne 1) { $script:SyncPct = $true; $txtPct.Text = $(if ($script:AllocMode -eq 0) { '100' } else { '0' }); $txtMoe.Text = $(if ($script:AllocMode -eq 0) { '0' } else { '100' }); $script:SyncPct = $false }
    Update-Layers
}

$cmbModel.add_SelectedIndexChanged({ Update-ModelRow })
$cmbAlloc.add_SelectedIndexChanged({ if ($script:Ready) { Apply-Alloc $cmbAlloc.SelectedIndex } })
$cmbGpu.add_SelectedIndexChanged({
    if ($script:GpuSyncing) { return }
    Update-GpuHint
    if ($script:Ready) { Set-SlotIniSoon $script:Cur '显卡' (Get-GpuFromUi) }
})
$script:SyncPct = $false
$script:SyncCtx = $false   # 回填预设上下文时不要落盘，否则用户手改的值会被预设覆盖
$script:AddrSyncing = $false   # 程序回填地址期间不要写 ini
$script:SlotLoading = $false   # 切槽位初始化期间不要把「自动匹配到的行」写回 ini
$txtPct.add_TextChanged({
    if ($script:SyncPct) { return }
    $p = 0
    # 只接受 0–100 的整数：以前把输入框原文直接写进 ini，
    # 用户打个字母就会让「切槽位」时的 [int] 转换抛异常
    if ([int]::TryParse($txtPct.Text.Trim(), [ref]$p) -and $p -ge 0 -and $p -le 100) {
        $script:SyncPct = $true
        $txtMoe.Text = [string](100 - $p)   # 显存 + 内存 恒等于 100
        $script:SyncPct = $false
        Set-SlotIniSoon $script:Cur '显存占比' ([string]$p)
        Set-SlotIniSoon $script:Cur '内存占比' ([string](100 - $p))
    }
    Update-Calc
})
$txtMoe.add_TextChanged({
    if ($script:SyncPct) { return }
    $m = 0
    if ([int]::TryParse($txtMoe.Text.Trim(), [ref]$m) -and $m -ge 0 -and $m -le 100) {
        $script:SyncPct = $true
        $txtPct.Text = [string](100 - $m)
        $script:SyncPct = $false
        Set-SlotIniSoon $script:Cur '内存占比' ([string]$m)
        Set-SlotIniSoon $script:Cur '显存占比' ([string](100 - $m))
    }
    Update-Calc
})
$txtCtx.add_TextChanged({
    if ($script:SyncCtx) { return }
    if ($script:Ready -and $script:Cur -and -not (Is-TtsSlot $script:Cur) -and -not (Is-AsrSlot $script:Cur)) {
        # 只接受 512–8388608 的整数：以前原文直接落盘，写进 "abc"/"12k"/"1" 之后
        # 装载时 TryParse 失败会悄悄回落 65536（写 "1" 则真的用 -c 1 让引擎报错），
        # 界面显示的和真正生效的完全不一致
        $ctxOk = $false
        $cv0 = 0L
        if ([int64]::TryParse($txtCtx.Text.Trim(), [ref]$cv0) -and $cv0 -ge 512 -and $cv0 -le 8388608) { $ctxOk = $true }
        if ($ctxOk) {
            $txtCtx.BackColor = $C_INPUT
            Set-SlotIniSoon $script:Cur '上下文' $txtCtx.Text.Trim()
        } else {
            # 非法值不写盘，只标红提示；下次切回来还是上一次的合法值
            $txtCtx.BackColor = $C_INPUT_ERR
        }
        Update-CtxHint
    }
})
$script:KeySyncing = $false   # 切槽位时回填 KEY / 并发数，别触发落盘
$txtKey.add_TextChanged({
    if ($script:KeySyncing) { return }
    if ($script:Ready -and $script:Cur) {
        # 每个槽位各存一份；模型1 同时写全局那份当基准
        Set-SlotIniSoon $script:Cur 'API密钥' $txtKey.Text.Trim()
        if ($script:Cur.Idx -eq 1) { Set-IniValueSoon 'API密钥' $txtKey.Text.Trim() }
        # 改完 KEY 800ms 内把新密钥广播给已连的手机；不必等重启装载器或重新装载
        if ($script:KeyCastTimer) { try { $script:KeyCastTimer.Stop(); $script:KeyCastTimer.Dispose() } catch {} }
        $script:KeyCastTimer = [Windows.Forms.Timer]::new()
        $script:KeyCastTimer.Interval = 800
        $script:KeyCastTimer.add_Tick({
            try { $script:KeyCastTimer.Stop() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { if ($script:WV -and (Test-Path -LiteralPath $script:RemotePage)) { Send-RemoteKeys } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        })
        $script:KeyCastTimer.Start()
    }
})
$txtLimit.add_TextChanged({
    if ($script:KeySyncing) { return }
    if ($script:Ready -and $script:Cur) {
        $ln0 = Get-ConnLimit
        Set-SlotIniSoon $script:Cur '连接上限' ([string]$ln0)
        if ($script:Cur.Idx -eq 1) { Set-IniValueSoon '连接上限' ([string]$ln0) }
        Update-CtxHint
    }
})
$txtModel.add_TextChanged({
    if ($script:TtsSyncing) { return }
    if (-not (Test-CustomModelRow)) { return }
    if (Is-TtsSlot $script:Cur) {
        # 声音模型的「自定义」存的是 base gguf，不是大模型的「自定义模型」
        Set-SlotIniSoon $script:Cur '模型路径' $txtModel.Text.Trim()
        Update-TtsRow
    } elseif (Is-AuxSlot $script:Cur) {
        Set-SlotIniSoon $script:Cur '模型路径' $txtModel.Text.Trim()
        Set-SlotIniSoon $script:Cur ('模型路径·' + [string]$script:Cur.Kind) $txtModel.Text.Trim()
        Update-AsrRow
    } else {
        # 和 Save-CurSlot / Build-SpecFromSlot 统一用「模型路径」：以前写成 自定义模型，
        # 选完模型没点装载就退出，重启后读 模型路径 是空的，快速启动报「还没选模型」
        Set-SlotIniSoon $script:Cur '模型路径' $txtModel.Text.Trim()
        Update-Layers
    }
})

# 声音模型：编解码器 / 设备 / 步数 一改就记进这个槽位的设置
$cmbCodec.add_SelectedIndexChanged({
    if ($script:TtsSyncing) { return }
    if ($script:Ready -and (Is-TtsSlot $script:Cur)) { Set-SlotIniSoon $script:Cur '编解码器' (Get-CodecPathFromUi); Update-TtsRow }
})
$cmbDevice.add_SelectedIndexChanged({
    if ($script:TtsSyncing) { return }
    if ($script:Ready -and (Is-TtsSlot $script:Cur)) { Set-SlotIniSoon $script:Cur '设备' (Get-DeviceFromUi); Update-TtsRow }
})
$txtSteps.add_TextChanged({
    if ($script:TtsSyncing) { return }
    if ($script:Ready -and (Is-TtsSlot $script:Cur)) {
        $sn = 0
        # 非法输入不落盘、框字标红：以前静默改成 12 还写进 ini，界面显示 abc、引擎却用 12
        if (-not [int]::TryParse($txtSteps.Text.Trim(), [ref]$sn) -or $sn -lt 1 -or $sn -gt 128) {
            $txtSteps.ForeColor = $C_ERR
            $lblDetail.Text = '步数要填 1–128 的整数（当前输入无效，装载时不会用这个值）'
            return
        }
        $txtSteps.ForeColor = $C_TEXT
        Set-SlotIniSoon $script:Cur '步数' ([string]$sn)
        $pn2 = $(if ((Get-SelectedModelItem) -and (Get-SelectedModelItem).Path) { [string](Get-SelectedModelItem).Path } else { $txtModel.Text.Trim() })
        if ($pn2) { $lblDetail.Text = Format-TtsDetail $pn2 (Get-CodecPathFromUi) (Get-DeviceFromUi) $sn }
    }
})


# 20261224: 自识别成功后把模型直接登记进当前槽位的「装载记录」，并刷新上方「装载源」下拉选中它。
function Register-DetectedModelToHistory([object]$slot, [object]$det, [string]$path) {
    try {
        if (-not $slot -or -not $path) { return '' }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
        $k = [string]$slot.Kind
        if ($k -notin @('llm','tts')) { return '' }
        $title = [IO.Path]::GetFileNameWithoutExtension($path)
        if (-not $title) { $title = Split-Path -Leaf $path }
        if ($k -eq 'tts') {
            $codec = ''
            try { $codec = Get-TtsCodecFor $path } catch { }
            $dev = 'Vulkan0'; $steps = 12
            try { $dv = [string](Get-SlotIni $slot '设备'); if ($dv) { $dev = $dv } } catch { }
            try { $sv = 0; if ([int]::TryParse([string](Get-SlotIni $slot '步数'), [ref]$sv) -and $sv -ge 1) { $steps = $sv } } catch { }
            $rec = [pscustomobject]@{ Path=$path; Title=$title; Kind='tts'; Device=$dev; Steps=$steps; Codec=$codec }
        } else {
            $alias = ($title.ToLower() -replace '[^a-z0-9\-\.]', '-').Trim('-')
            if (-not $alias) { $alias = 'custom-model' }
            $ctx = 65536; $pct = 100; $moe = 0
            try { $cv = 0; if ([int]::TryParse([string](Get-SlotIni $slot '上下文'), [ref]$cv) -and $cv -gt 0) { $ctx = $cv } } catch { }
            try { $pv = 0; if ([int]::TryParse([string](Get-SlotIni $slot '显存占比'), [ref]$pv) -and $pv -ge 0 -and $pv -le 100) { $pct = $pv } } catch { }
            try { $mv = 0; if ([int]::TryParse([string](Get-SlotIni $slot '内存占比'), [ref]$mv) -and $mv -ge 0 -and $mv -le 100) { $moe = $mv } } catch { }
            $rec = [pscustomobject]@{ Path=$path; Title=$title; Kind='llm'; Alias=$alias; Ctx=$ctx; Pct=$pct; Moe=$moe }
        }
        Add-LoadRecord $rec $slot
        if ($script:Cur -eq $slot) {
            $script:HistPath = $slot.RecPath
            Rebuild-ModelList $title
        }
        return $title
    } catch { return '' }
}

$btnPickModel.add_Click({
    $picked = ''
    $fb = [Windows.Forms.FolderBrowserDialog]::new()
    $fb.Description = '选择模型所在文件夹（自动识别并配置，不用管模型类型）'
    $fb.ShowNewFolderButton = $false
    try {
        $curP0 = [string](Get-SlotIni $script:Cur '模型路径')
        if ($curP0 -and (Test-Path -LiteralPath $curP0 -PathType Container)) { $fb.SelectedPath = $curP0 }
        else {
            $curPar = ''
            if ($curP0) { try { $curPar = Split-Path -Parent $curP0 } catch { } }
            if ($curPar -and (Test-Path -LiteralPath $curPar)) { $fb.SelectedPath = $curPar }
            elseif (Test-Path -LiteralPath $script:BaseDir) { $fb.SelectedPath = $script:BaseDir }
        }
    } catch { }
    if ($fb.ShowDialog() -ne 'OK') { return }
    $picked = [string]$fb.SelectedPath
    try { $fb.Dispose() } catch { }
    if (-not $picked) { return }

    $cands = @()
    try { $cands = @(Find-ModelCandidates $picked) } catch { $cands = @() }
    $chosen = ''
    if ($cands.Count -eq 1) { $chosen = [string]$cands[0].Path }
    elseif ($cands.Count -gt 1) {
        $chosen = Show-ModelCandidatePicker $cands $picked
        if (-not $chosen) { return }
    } else { $chosen = $picked }

    $det = $null
    try { $det = Get-DetectCached $chosen } catch { $det = $null }
    if (-not $det) { try { $det = Invoke-ModelDetect $chosen } catch { $det = $null } }
    $dirNoModel = ($det -and [string]$det.Family -eq 'dir' -and [string]$det.Label -eq '目录·未识别' -and [string]$det.Confidence -eq 'low')
    if (-not $det -or $dirNoModel -or ([string]$det.Family -eq 'unknown' -and [string]$det.Confidence -eq 'unknown')) {
        Set-Status ('这个文件夹里没找到能装载的模型：' + $picked) $C_ERR
        return
    }
    $applyPath = [string]$det.Path
    if (-not $applyPath -or -not (Test-Path -LiteralPath $applyPath)) { $applyPath = $chosen }
    $script:TtsSyncing = $true
    try { $txtModel.Text = $applyPath } finally { $script:TtsSyncing = $false }
    # 只让用户指个文件夹：类型、引擎、配套、默认参数全部由识别结果自动写好，不再弹框问用户。
    # 运行中改类型：先停旧引擎释放端口，避免旧引擎还在监听、运行状态/端口映射却已按新类型改写。
    $kindChanged0 = $false
    try { $kindChanged0 = ([string]$script:Cur.Kind -ne [string]$det.ProposedKind) } catch { }
    if ($kindChanged0) {
        try { if (Test-SlotAlive $script:Cur) { $null = Stop-SlotEngine $script:Cur } } catch { }
    }
    $null = Apply-DetectedToSlot $script:Cur $det $applyPath
try { [void](Register-DetectedModelToHistory $script:Cur $det $applyPath) } catch { }
    $finalKind = ''
    try { $finalKind = [string]$script:Cur.Kind } catch { }
    if ($finalKind -eq 'tts') { try { Update-TtsRow } catch { } }
    elseif ($finalKind -in @('asr','ocr','music','vc')) { try { Update-AsrRow } catch { } }
    elseif ($finalKind -eq 'llm') { try { Update-Layers } catch { } }
    try { Apply-SlotKindUI } catch { }
    try { Update-ModelRow } catch { }
    try { Update-SlotUI } catch { }
    if ($det) { try { $lblDetail.Text = Format-DetectDetail $det } catch { } }
    try {
        $tail1 = $(if ($kindChanged0) { '（类型已自动切换，原引擎已停止并释放端口）' } else { '' })
        Set-Status ('已自动识别为「' + (Get-SlotKindLabel $finalKind) + '」并装好' + $tail1 + '，点「装载 / 启动」即可。') $C_OK
    } catch { }
})


$btnSdAdv.add_Click({ Show-SdAdvDialog })

