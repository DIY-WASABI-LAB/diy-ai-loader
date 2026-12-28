# ---------- 远程互联：WebView2 生命周期 / 页面消息桥 / 远程指令 ----------
function Set-RemoteState([string]$text,[string]$kind) {
    # 所有状态文案统一脱敏：信令地址（含 IP / 域名）不进入界面
    $text = Strip-EpAddr $text
    $script:RemoteState = $text
    $lblRemoteState.Text = $text
    switch ($kind) {
        'ok'   { $lblRemoteState.ForeColor = $C_OK }
        'wait' { $lblRemoteState.ForeColor = $C_WARN }
        'bad'  { $lblRemoteState.ForeColor = $C_ERR }
        default { $lblRemoteState.ForeColor = $C_CAP }
    }
}

function Get-RemoteStatusObj {
    $arr = @()
    foreach ($s in $script:Slots) {
        $ph = 'stop'
        try { $ph = [string](Get-SlotPhase $s) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $md = ''
        try { $md = [string](Get-SlotIni $s '模型路径') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $al = ''
        try { $al = [string](Get-SlotIni $s '别名') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if (-not $al -and $md) { $al = [IO.Path]::GetFileNameWithoutExtension($md) }
        # 能力：手机端要按能力把模型分组（对话 / 看图 / 语音 / 画图 / 视频），不能只靠端口猜
        $caps = @('text')
        if ([string]$s.Kind -eq 'asr') { $caps = @('asr') }
        elseif ([string]$s.Kind -eq 'ocr') { $caps = @('ocr') }
        elseif ([string]$s.Kind -eq 'music') { $caps = @('music','audio_gen') }
        elseif ([string]$s.Kind -eq 'vc') { $caps = @('vc') }
        elseif ([string]$s.Kind -eq 'tts') { $caps = @('audio') }
        elseif ([string]$s.Kind -eq 'image') { $caps = @('image_gen') }
        elseif ([string]$s.Kind -eq 'video') { $caps = @('video_gen') }
        elseif ([string]$s.Kind -eq 'apihub') {
            # API转发 对外是 OpenAI 兼容的对话面：手机端按「对话」归类，不要让它落到看图分支
            $caps = @('text')
        }
        else {
            try { if (Get-MMprojForGguf $md) { $caps = @('text','image') } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            # 用途标注：embedding / rerank 槽位把能力位带上，手机端 / apihub 按 caps 归类。
            $usage = [string](Get-SlotIni $s '模型用途')
            if ($usage -eq 'embedding') { $caps += 'embedding' }
            elseif ($usage -eq 'rerank') { $caps += 'rerank' }
        }
        # 扩散族识别（SDXL/SD1.5/Flux/SD3/Wan）与外部引擎/服务地址（ComfyUI/Diffusers/外部 WebUI）。
        $fam = 'unknown'; $pred = 'auto'
        if (Is-SdSlot $s) {
            try { $fi = Get-SdFamilyInfo $md; $fam = $fi.Family; $pred = $fi.Prediction } catch { }
        }
        $extUrl = Get-ExtServiceUrl $s
        $extKind = [string](Get-SlotIni $s '外部引擎类型')
        # 通用适配层扩展字段：modality/runtime/adapterId/familyLabel/ready 为新增；旧 kind/caps 分组不变。
        $hubExt = [pscustomobject]@{ Modality='unknown'; Runtime='none'; AdapterId='none'; FamilyLabel=''; Ready=$false; Source='model-loader' }
        if ($md) { try { $dc = Get-DetectCached $md; if ($dc) { $hubExt = Build-HubExtension $dc } } catch { } }
        # API转发 没有模型文件：卡片上给一句能看懂的说明，别显示空白
        $mdShow = $md
        if ([string]$s.Kind -eq 'apihub') {
            $mdShow = ''
            $al = '3 条线上大模型 API'
        }
        $arr += [pscustomobject]@{
            idx   = [int]$s.Idx
            name  = [string]$s.Name
            label = ([string]$s.Name + ' · ' + (Get-SlotKindLabel ([string]$s.Kind)))
            kind  = [string]$s.Kind
            caps  = $caps
            phase = $ph
            port  = [int]$s.Port
            cur   = [bool]($s -eq $script:Cur)
            model = $mdShow
            alias = $al
            family = $fam
            prediction = $pred
            extUrl = $extUrl
            extKind = $extKind
            ext   = $(if ([string]$s.Kind -eq 'api') { try { [string](Get-SlotIni $s '外部地址') } catch { '' } } else { '' })
            host  = $(try { if ($s.PSObject.Properties['BindHost'] -and [string]$s.BindHost) { [string]$s.BindHost } else { $hh = ''; try { $aS = Get-SlotIni $s ('地址' + (Get-EffMode $s)); if (-not $aS) { $aS = Get-SlotIni $s '外部地址' }; if ($aS) { $hh = [string](Parse-Addr $aS).Host } } catch {}; if (-not $hh -or $hh -eq '0.0.0.0' -or $hh -eq '::') { '127.0.0.1' } else { $hh } } } catch { '127.0.0.1' })
            modality = $hubExt.Modality
            runtime  = $hubExt.Runtime
            adapterId = $hubExt.AdapterId
            familyLabel = $hubExt.FamilyLabel
            ready   = [bool]$hubExt.Ready
        }
    }
    return [pscustomobject]@{
        v     = 1
        type  = 'status'
        ts    = (Get-Date).ToString('HH:mm:ss')
        cur   = [int]$script:CurIdx
        slots = $arr
    }
}

# 20261215（模型4·API接入口）：把槽位状态落成本机 JSON 文件。
# 原来这份状态只经 PostWebMessageAsJson 推给 WebView2（$script:WV 存在才推），
# 而 API转发 的 python 子进程不是 WebView2，看不到广播——所以必须有一份文件给它读。
# 每 3 秒原子写一次（写临时文件再替换），读方永远看到完整 JSON，不会读到半截。
function Save-RuntimeState {
    if ($script:ReadOnlyCheck) { return }
    if (-not $script:RuntimeStatePath) { return }
    try {
        $o = Get-RemoteStatusObj
        $hubPort = 1237
        try {
            $hubSlot = @($o.slots | Where-Object { [int]$_.idx -eq 4 } | Select-Object -First 1)
            if ($hubSlot -and $hubSlot.port) { $hubPort = [int]$hubSlot.port }
            else { $hubPort = [int](Get-SlotPortDefault 4) }
        } catch { $hubPort = 1237 }
        if ($hubPort -lt 1 -or $hubPort -gt 65535) { $hubPort = 1237 }
        $o | Add-Member -NotePropertyName hubPort -NotePropertyValue $hubPort -Force
        try {
            $ctlPortNow = [int]$script:CtlPort
            if ($ctlPortNow -gt 0) {
                $o | Add-Member -NotePropertyName controlPort -NotePropertyValue $ctlPortNow -Force
                $o | Add-Member -NotePropertyName controlProtocol -NotePropertyValue 'v1' -Force
            }
        } catch { }
        $json = $o | ConvertTo-Json -Depth 6 -Compress
        $tmp = [string]$script:RuntimeStatePath + '.tmp'
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $script:RuntimeStatePath) {
            try { [IO.File]::Replace($tmp, [string]$script:RuntimeStatePath, $null) }
            catch {
                # Replace 要求目标卷支持；不支持就退化成「删了再搬」
                try { Remove-Item -LiteralPath $script:RuntimeStatePath -Force -ErrorAction SilentlyContinue } catch { }
                Move-Item -LiteralPath $tmp -Destination ([string]$script:RuntimeStatePath) -Force
            }
        } else {
            Move-Item -LiteralPath $tmp -Destination ([string]$script:RuntimeStatePath) -Force
        }
    } catch { }  # intentionally ignored: 状态文件写不出来不该影响主流程
}

# 只发给本机页面（WebView2），不广播给对端：手机要的是「能用」，不是「知道密钥」
function Send-RemoteKeys {
    $items = @()
    foreach ($s in $script:Slots) {
        $k = ''
        try {
            if (Test-SlotIniKey $s 'API密钥') { $k = [string](Get-SlotIni $s 'API密钥') }
            elseif ($s.Idx -eq 1 -and (Test-IniKey 'API密钥')) { $k = [string](Get-IniValue 'API密钥') }
            else { $k = '' }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        # 未配置密钥的槽位下发空串，由页面按未配置处理；不接受任何旧静态/弱占位密钥。
        $items += [pscustomobject]@{ idx = [int]$s.Idx; key = $k }
    }
    Post-RemoteMessage ([pscustomobject]@{ v = 1; type = 'keys'; items = $items })
}

$script:RemoteOffPending = $false
function Post-RemoteMessage($obj) {    if (-not $script:WV) { return }
    try {
        $core = $script:WV.CoreWebView2
        if (-not $core) { return }
        $json = ConvertTo-Json -InputObject $obj -Compress -Depth 8
        $core.PostWebMessageAsJson($json)
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

# 默认房间号：大写字母+数字，去掉 0/O/1/I/L 这些念出来、抄下来都会错的字符
# 5.0 房间号：由信令服务器分配 8 位字母+数字（A-Z0-9）
function New-RoomCode {
    $cs = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'
    # R6-D-09：熵源改用密码学随机数（.NET RNGCryptoServiceProvider）取字母表索引，替代 Get-Random；
    # 字母表长度 32，256 % 32 = 0，取模无偏。本地随机性不替代服务端独立限流/弱码策略（后端待办，见台账）。
    $rng = $null
    try { $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider } catch { $rng = $null }
    $buf = New-Object byte[] 1
    $sb = ''
    for ($i = 0; $i -lt 8; $i++) {
        $idx = 0
        if ($rng) {
            try { $rng.GetBytes($buf); $idx = $buf[0] % $cs.Length } catch { $idx = (Get-Random -Minimum 0 -Maximum $cs.Length) }
        } else {
            $idx = (Get-Random -Minimum 0 -Maximum $cs.Length)
        }
        $sb = $sb + $cs[$idx]
    }
    if ($rng) { try { $rng.Dispose() } catch {} }
    return $sb
}

# H3：出厂占位房号 TESTCODE 首启即换成随机码并落盘；其它值（含空）原样返回，不自动连信令。
function Resolve-StartupRoom {
    $r0 = ([string](Get-IniValue '远程房间')).Trim().ToUpper()
    if ($r0 -eq 'TESTCODE') {
        # v5：房间号由信令服务器分配，不再本地生成
        try { Set-IniValue '远程房间' ''; Set-IniValue '远程房间自定义' '1' } catch { }
        return ''
    }
    return $r0
}

