# ---------- 模型根目录：预设只记相对路径，运行时就地解析 ----------
# 顺序：ini 里的「模型根目录」（分号分隔，用户可自己加）→ 程序上一级的 models → 几个常见位置
$script:ModelRoots = @()
function Get-ModelRoots {
    $cfg = ''
    try { $cfg = Get-IniValue '模型根目录' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $list = New-Object Collections.Generic.List[string]
    # 分隔符支持 ; | 换行 ：以前只按 ';' 切，路径里本身带分号或用户按行写的会整段丢掉
    foreach ($c0 in @([regex]::Split([string]$cfg, '[;|\r\n]+'))) {
        $t0 = $c0.Trim()
        if ($t0 -and (Test-Path -LiteralPath $t0)) { if (-not $list.Contains($t0)) { $list.Add($t0) } }
    }
    $d0 = Join-Path $script:BaseDir 'models'
    if (Test-Path -LiteralPath $d0) { if (-not $list.Contains($d0)) { $list.Add($d0) } }
    foreach ($c in @('D:\models','E:\models','D:\AI','E:\AI')) {
        if (Test-Path -LiteralPath $c) { if (-not $list.Contains($c)) { $list.Add($c) } }
    }
    # 不再缓存结果：换了盘 / 新插了移动硬盘后，下次调用要能立刻看到（每次最多几条 Test-Path，开销很小）
    $script:ModelRoots = @($list)
    return $script:ModelRoots
}
function Resolve-ModelPath([string]$rel) {
    if (-not $rel) { return '' }
    if ([IO.Path]::IsPathRooted($rel)) {
        if (Test-Path -LiteralPath $rel) { return $rel }
        # 绝对路径失效：取 models\ 之后那一段，仍按根目录再找一遍
        $i = $rel.ToLower().IndexOf('\models\')
        if ($i -lt 0) { return $rel }
        $rel = $rel.Substring($i + 8)
    }
    foreach ($r in (Get-ModelRoots)) {
        $p = Join-Path $r $rel
        if (Test-Path -LiteralPath $p) { return $p }
    }
    # 找不到就不要编一个「期望路径」出来：那会让预设看着能选，点装载才报「找不到模型文件」，
    # 而且路径指向一个不存在的盘符，用户看不出是「模型根目录没配」
    return ''
}
# 只做存在性校验：不存在就返回空，不再跨盘/扫全目录找同名文件。
function Find-ModelPath([string]$path) {
    if (-not $path) { return '' }
    if (Test-Path -LiteralPath $path) { return $path }
    return ''
}

# ---------- 预设模型 ----------
# 不内置任何推荐模型：软件只做装载，不对具体模型作推荐或分发。
# 这个表留空即可——Rebuild-ModelList 与装载记录判断都按它遍历，空表就等于「没有预设」，
# 列表里只有「其他模型（自己选 gguf 文件）」和用户自己装载过的记录。
$Presets = @()

# ---------- 装载源说明行：所有条目（预设 / 装载记录 / 其他模型）都走同一个格式 ----------
# 格式：模型名 · 量化 · 上下文 N · 占用约 XG · 共 N 层 · 别名 alias
function Get-ModelQuant([string]$fileName) {
    if ($fileName -match '(IQ\d[_A-Z0-9]*|Q\d[_A-Z0-9]*|BF16|F16|F32)') { return $matches[1] }
    return ''
}
function Format-ModelDetail([string]$path, [string]$alias, [int]$ctx) {
    $fn = ''
    $quant = ''
    if ($path) {
        $fn = [IO.Path]::GetFileNameWithoutExtension($path)
        $quant = Get-ModelQuant ([IO.Path]::GetFileName($path))
        if ($quant) {
            $fn = $fn -replace [regex]::Escape('.' + $quant), ''
            $fn = $fn -replace [regex]::Escape('-' + $quant), ''
        }
    }
    if (-not $fn) { $fn = '（未选择模型文件）' }
    $gb = $null
    $grids = -1
    if ($path -and (Test-Path -LiteralPath $path)) {
        try { $gb = [math]::Round((Get-Item -LiteralPath $path).Length / 1GB, 1) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { $grids = Get-GgufBlockCount $path } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $head = @($fn)
    if ($quant) { $head += $quant }
    $tail = @('上下文 ' + [string]$ctx)
    if ($gb) { $tail += ('占用约 ' + [string]$gb + 'G') } else { $tail += '占用约 —' }
    if ($grids -gt 0) { $tail += ('共 ' + [string]$grids + ' 层') }
    # WinForms 的 Label 不会自动折行，全挤一行会被右边裁掉，所以拆成两行显示
    return (($head -join ' · ') + "
" + ($tail -join ' · '))
}

# ---------- 声音模型（OmniVoice）用到的文件：base 与 tokenizer 是两个独立文件 ----------
# 目录里实际有哪些量化，就按实际铺出来，不硬编码
function Get-TtsQuantOrder([string]$q) {
    switch ($q) {
        'Q8_0'   { return 0 }
        'Q4_K_M' { return 1 }
        'BF16'   { return 2 }
        'F32'    { return 3 }
        default  { return 9 }
    }
}
function Get-TtsFiles([string]$prefix) {
    $out = @()
    if (-not (Test-Path -LiteralPath $TtsModelDir)) { return $out }
    try {
        foreach ($f in (Get-ChildItem -LiteralPath $TtsModelDir -Filter ($prefix + '-*.gguf') -File -ErrorAction Stop)) {
            $q = Get-ModelQuant $f.Name
            $out += (New-Object PSObject -Property @{ Quant=$q; Path=$f.FullName; GB=[math]::Round($f.Length / 1GB, 2); Name=$f.Name })
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $out = @($out | Sort-Object { Get-TtsQuantOrder $_.Quant })
    return $out
}
function Get-TtsBaseList   { return (Get-TtsFiles 'omnivoice-base') }
function Get-TtsCodecList  { return (Get-TtsFiles 'omnivoice-tokenizer') }
# 给某个 base 配一个编解码器：同量化优先，没有就退回目录里第一个
function Get-TtsCodecFor([string]$basePath) {
    $script:CodecFallback = ''
    $list = Get-TtsCodecList
    if ($list.Count -eq 0) { return '' }
    $q = Get-ModelQuant ([IO.Path]::GetFileName($basePath))
    foreach ($c in $list) { if ($c.Quant -eq $q) { return $c.Path } }
    # 量化对不上就退回第一个，但必须留话给界面：以前静默换掉，用户以为用的还是同量化
    $script:CodecFallback = '没有与 base 相同量化（' + $(if ($q) { $q } else { '未知' }) + '）的编解码器，已退回 ' + [IO.Path]::GetFileName($list[0].Path)
    return $list[0].Path
}
function Format-TtsDetail([string]$path, [string]$codec, [string]$device, [int]$steps) {
    $head = @('OmniVoice 声音')
    $q = Get-ModelQuant ([IO.Path]::GetFileName($path))
    if ($q) { $head += $q }
    if ($path -and (Test-Path -LiteralPath $path)) {
        try { $head += ('base ' + [string][math]::Round((Get-Item -LiteralPath $path).Length / 1GB, 2) + 'G') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $tail = @()
    if ($codec -and (Test-Path -LiteralPath $codec)) {
        try { $tail += ('编解码器 ' + [string][math]::Round((Get-Item -LiteralPath $codec).Length / 1GB, 2) + 'G') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    } else { $tail += '编解码器 —' }
    $tail += ('设备 ' + $device)
    $tail += ([string]$steps + ' 步')
    # 同 Format-ModelDetail：拆两行，避免 Label 单行被裁
    return (($head -join ' · ') + "
" + ($tail -join ' · '))
}
function Get-TtsPresets {
    $items = @()
    foreach ($b in (Get-TtsBaseList)) {
        $tagText = $(if ($b.Quant -eq 'Q8_0') { '（推荐）' } else { '' })
        $codec = Get-TtsCodecFor $b.Path
        $items += (New-Object PSObject -Property @{
            Title = ('OmniVoice 声音 ' + $b.Quant + $tagText)
            Detail = ''
            Path = $b.Path
            Alias = ''
            Ctx = 0
            MaxOut = 0
            Pct = 100
            Moe = 0
            Extra = @()
            IsMoe = $false
            Custom = $false
            Hist = $false
            Kind = 'tts'
            Codec = $codec
            Device = 'Vulkan0'
            Steps = 12
        })
    }
    return $items
}

