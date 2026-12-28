# convert-hf-to-gguf.ps1
# HF Transformers 目录 → GGUF 转换计划/执行脚本。
# 边界：源目录只读，不覆盖；产物默认落到 <装载器目录>\模型转换缓存\<源名>-<短指纹>\（可用环境变量 DIYAI_CONVERSION_CACHE 覆盖根目录）；依赖缺失或转换器未捆绑时只出状态计划，
# 不伪造转换成功产物。Python 固定使用工程内 runtime\python\python.exe，不污染全局 Python。
# 指纹口径：QuickFingerprint = 名称+大小+mtime 的快速哈希（DryRun 默认，不读大权重）；
# SourceSHA256 = 顶层权重逐文件真实 SHA256，仅在 -ComputeSourceHash 或非 DryRun 时计算；DryRun 默认记 skipped-dry-run。
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SourceDir,
    [string]$OutputDir = '',
    [string]$PythonExe = '',
    [string]$ConverterScript = '',
    [string]$OutType = 'q8_0',
    [switch]$DryRun,
    [switch]$ComputeSourceHash,
    [string]$StateJson = ''
)

$ErrorActionPreference = 'Stop'

# 20261224：路径全部相对脚本位置推导，不写死开发机盘符。
$LoaderRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$CacheRoot = ([string]$env:DIYAI_CONVERSION_CACHE).Trim()
if (-not $CacheRoot) { $CacheRoot = Join-Path $LoaderRoot '模型转换缓存' }
if (-not $PythonExe) { $PythonExe = Join-Path $LoaderRoot 'runtime\python\python.exe' }

function Test-SafeModelPath([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    if ([string]$p -match '\.\.') { return $false }
    # 必须是盘符根路径或 UNC 路径；相对路径一律拒绝。
    if (-not ([string]$p -match '^[A-Za-z]:[\\/]' -or [string]$p -match '^\\\\')) { return $false }
    try { $full = [IO.Path]::GetFullPath([string]$p) } catch { return $false }
    return [IO.Path]::IsPathRooted($full)
}

function Get-FileSha256([string]$path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $fs = [IO.File]::OpenRead($path)
        try { return [BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '') }
        finally { $fs.Dispose() }
    } finally { $sha.Dispose() }
}

if (-not (Test-SafeModelPath $SourceDir)) { throw "源路径不安全或为空: $SourceDir" }
if (-not (Test-Path -LiteralPath $SourceDir)) { throw "源目录不存在: $SourceDir" }
$srcItem = Get-Item -LiteralPath $SourceDir -Force
if (-not $srcItem.PSIsContainer) { throw "源不是目录: $SourceDir" }

$weights = @(Get-ChildItem -LiteralPath $SourceDir -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Extension -in @('.safetensors', '.bin', '.gguf') })
if ($weights.Count -eq 0) { throw "目录内未发现权重文件: $SourceDir" }

# 快速指纹：名称 + 字节数 + 最后写入时间 ticks 参与哈希，不读取大权重内容。
$sha = [Security.Cryptography.SHA256]::Create()
$ms = New-Object IO.MemoryStream
foreach ($w in $weights) {
    $line = ("{0}|{1}|{2}" -f $w.Name, $w.Length, $w.LastWriteTimeUtc.Ticks)
    $b = [Text.Encoding]::UTF8.GetBytes($line)
    $ms.Write($b, 0, $b.Length)
}
$quickHash = [BitConverter]::ToString($sha.ComputeHash($ms.ToArray())).Replace('-', '')
$ms.Dispose(); $sha.Dispose()
$quickShort = $quickHash.Substring(0, 8)

# 真实源 SHA256：DryRun 默认跳过（避免几十 GB 全量读）；-ComputeSourceHash 或真实执行时逐文件计算。
$sourceSha256 = 'skipped-dry-run'
if ($ComputeSourceHash -or -not $DryRun) {
    $sourceSha256 = @($weights | ForEach-Object {
        [pscustomobject]@{ Path = $_.FullName; Bytes = $_.Length; SHA256 = (Get-FileSha256 $_.FullName) }
    })
}

$srcName = [IO.Path]::GetFileName($SourceDir.TrimEnd('\'))
if ([string]::IsNullOrWhiteSpace($srcName)) { $srcName = 'model' }
if (-not $OutputDir) {
    $OutputDir = Join-Path $CacheRoot ($srcName + '-' + $quickShort)
}
New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null

# 转换器定位：优先脚本同目录，其次工程 runtime；均未捆绑时标记 needs-converter。
if (-not $ConverterScript) {
    $cand = @(
        (Join-Path $PSScriptRoot 'convert_hf_to_gguf.py'),
        (Join-Path $LoaderRoot 'runtime\llamacpp-vulkan\convert_hf_to_gguf.py')
    )
    $ConverterScript = ($cand | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
}
$converterAvailable = (-not [string]::IsNullOrWhiteSpace($ConverterScript)) -and (Test-Path -LiteralPath $ConverterScript)

# 依赖探测：工程内 Python，只 import 探测，不安装。
$missing = @()
foreach ($m in @('transformers', 'gguf', 'torch', 'safetensors', 'numpy')) {
    & $PythonExe -c "import $m" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $missing += $m }
}
$toolVersion = ''
try { $toolVersion = (& $PythonExe --version 2>&1 | Out-String).Trim() } catch { $toolVersion = 'unknown' }

# 命令行参数以数组收集；真实执行经 ProcessStartInfo.ArgumentList 逐项传参，避免字符串拼接注入。
$argv = New-Object Collections.Generic.List[string]
$outFile = Join-Path $OutputDir ($srcName + '.gguf')
if ($converterAvailable) {
    $argv.Add($PythonExe)
    $argv.Add($ConverterScript)
    $argv.Add($SourceDir)
    $argv.Add('--outtype'); $argv.Add($OutType)
    $argv.Add('--outfile'); $argv.Add($outFile)
}

$state = [pscustomobject]@{
    AdapterId         = 'hf-transformers-dir'
    Status            = ''
    StartedAt         = (Get-Date).ToString('s')
    SourceDir         = $SourceDir
    QuickFingerprint  = $quickHash
    QuickFingerprintShort = $quickShort
    SourceSHA256      = $sourceSha256
    SourceWeights     = @($weights | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Bytes = $_.Length; LastWriteTimeUtc = $_.LastWriteTimeUtc.ToString('o') } })
    OutputDir         = $OutputDir
    OutputFile        = $outFile
    PythonExe         = $PythonExe
    PythonVersion     = $toolVersion
    ConverterScript   = $ConverterScript
    ConverterAvailable = $converterAvailable
    MissingDeps       = $missing
    OutType           = $OutType
    Argv              = @($argv)
    DryRun            = [bool]$DryRun
    OutputFiles       = @()
    OutputHashes      = @()
    EstimatedDiskMB   = 0
    Message           = ''
}

if (-not $converterAvailable) {
    $state.Status = 'needs-converter'
    $state.Message = '未捆绑 llama.cpp convert_hf_to_gguf.py；需提供固定 commit 转换器，或先安装转换依赖后执行。'
} elseif ($missing.Count -gt 0) {
    $state.Status = 'needs-deps'
    $state.Message = '转换依赖缺失：' + ($missing -join ', ')
} elseif ($DryRun) {
    $state.Status = 'dry-run'
    $state.Message = '仅生成转换计划，未读取/改写源权重。'
} else {
    $logDir = Join-Path $OutputDir '_logs'
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    $outLog = Join-Path $logDir 'convert.stdout.log'
    $errLog = Join-Path $logDir 'convert.stderr.log'
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $PythonExe
    foreach ($a in $argv) { [void]$psi.ArgumentList.Add([string]$a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = [Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    Set-Content -LiteralPath $outLog -Value $stdout -Encoding UTF8
    Set-Content -LiteralPath $errLog -Value $stderr -Encoding UTF8
    if ($proc.ExitCode -ne 0) {
        $state.Status = 'failed'
        $state.Message = '转换器退出码 ' + $proc.ExitCode + '；详见 stderr 日志。'
    } else {
        $state.Status = 'done'
        Get-ChildItem -LiteralPath $OutputDir -Filter '*.gguf' -File | ForEach-Object {
            $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            $state.OutputFiles += $_.FullName
            $state.OutputHashes += [pscustomobject]@{ Path = $_.FullName; Bytes = $_.Length; SHA256 = $h }
        }
    }
}

if (-not $StateJson) { $StateJson = Join-Path $OutputDir 'convert-state.json' }
$state | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $StateJson -Encoding UTF8
$state | Format-List
