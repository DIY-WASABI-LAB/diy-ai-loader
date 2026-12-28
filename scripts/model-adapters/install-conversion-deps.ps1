# install-conversion-deps.ps1
# 转换依赖安装计划/执行脚本。默认只生成计划，不下载大依赖；加 -Apply 才经选定解释器执行 pip 安装。
# 解释器策略：优先 py -3.11 / py -3.10（项目内新建 venv 目标）；找不到时只生成指引，不向 Python 3.13 强装旧锁版本。
# 3.13 若确需尝试，须显式 -Allow313；wheel 兼容性未验证，失败项记入 Warnings，不强制降级。
[CmdletBinding()]
param(
    [switch]$Apply,
    [string]$PythonExe = '',
    [switch]$Allow313
)

$ErrorActionPreference = 'Stop'
# 20261224：路径相对脚本位置推导，不写死开发机盘符。
$LoaderRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$CacheRoot = ([string]$env:DIYAI_CONVERSION_CACHE).Trim()
if (-not $CacheRoot) { $CacheRoot = Join-Path $LoaderRoot '模型转换缓存' }
$FallbackPython = Join-Path $LoaderRoot 'runtime\python\python.exe'

# 锁定参考版本：HF 目录 → GGUF 转换所需；torch 走 CPU wheel 源。
# 版本为参考值；3.13 是否有对应 wheel 未逐一核实，安装失败以站点包实际为准。
$requirements = @(
    'transformers==4.46.3',
    'gguf==0.10.0',
    'torch==2.5.1',
    'safetensors==0.4.5',
    'numpy==1.26.4',
    'sentencepiece==0.2.0',
    'tokenizers==0.20.1',
    'protobuf==4.25.5',
    'einops==0.8.0',
    'Pillow==11.0.0',
    'accelerate==1.1.1',
    'tqdm==4.66.5'
)
$torchIndex = 'https://download.pytorch.org/whl/cpu'

# 解释器定位：显式 PythonExe → py -3.11 → py -3.10 → 工程内兜底（3.13，兼容性未验证）。
$interp = @{ Exe = ''; Args = @(); Label = ''; Version = '' }
if ($PythonExe) {
    $interp.Exe = $PythonExe
} elseif (Get-Command py -ErrorAction SilentlyContinue) {
    foreach ($tag in @('-3.11', '-3.10')) {
        try {
            $vOut = (& py $tag --version 2>&1 | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and $vOut -match 'Python 3\.(10|11)') {
                $interp.Exe = 'py'; $interp.Args = @($tag); $interp.Label = ('py ' + $tag); $interp.Version = $vOut; break
            }
        } catch { }
    }
}
if (-not $interp.Exe) { $interp.Exe = $FallbackPython }
if (-not $interp.Label) { $interp.Label = $interp.Exe }

try { $interp.Version = (& $interp.Exe @($interp.Args) --version 2>&1 | Out-String).Trim() } catch { $interp.Version = 'unknown' }

$compatible = $false
$minor = -1
if ($interp.Version -match 'Python 3\.(\d+)') { [void][int]::TryParse($Matches[1], [ref]$minor) }
if ($minor -ge 0 -and $minor -le 11) { $compatible = $true }

$guidance = @(
    ('建议先建 Python 3.11 项目 venv：py -3.11 -m venv ' + (Join-Path $LoaderRoot 'runtime\py311')),
    ('再用该 venv 的 python.exe 执行本脚本 -Apply；torch 走 CPU 索引 ' + $torchIndex),
    ('当前解释器 ' + $interp.Label + '（' + $interp.Version + '）：' + $(if ($compatible) { '版本在 3.10/3.11 区间，可继续' } else { '高于 3.11，旧锁版本大概率无 3.12/3.13 wheel，未 -Allow313 不安装' }))
)

$plan = [pscustomobject]@{
    PythonExe        = $interp.Exe
    PythonArgs       = @($interp.Args)
    PythonLabel      = $interp.Label
    PythonVersion    = $interp.Version
    PythonCompatible = $compatible
    Requirements     = $requirements
    TorchIndex       = $torchIndex
    EstimatedDiskMBMin = 290   # 区间估算：torch CPU wheel + transformers/其它；-Apply 后按站点包实际记录
    EstimatedDiskMBMax  = 390
    Applied          = [bool]$Apply
    Allow313         = [bool]$Allow313
    PackagesInstalled = @()
    Warnings         = @()
    Guidance         = $guidance
    Message          = ''
}

if (-not $Apply) {
    $plan.Message = '仅生成依赖计划，未下载/安装。确认磁盘空间与解释器后加 -Apply 执行 pip 安装。'
} elseif (-not $compatible -and -not $Allow313) {
    $plan.Message = '解释器版本高于 3.11，旧锁版本 wheel 兼容性未验证；未加 -Allow313，本次不安装。请用 py -3.11 建 venv 后重试。'
    $plan.Warnings += $plan.Message
} else {
    # torch 单独走 CPU 索引；其余从默认源。逐项执行，失败项记入 Warnings 不中断整体记录。
    try {
        & $interp.Exe @($interp.Args) -m pip install --disable-pip-version-check --index-url $torchIndex 'torch==2.5.1' 2>&1 | ForEach-Object { $plan.Warnings += [string]$_ }
        if ($LASTEXITCODE -eq 0) { $plan.PackagesInstalled += 'torch==2.5.1' }
        $rest = $requirements | Where-Object { $_ -notlike 'torch==*' }
        & $interp.Exe @($interp.Args) -m pip install --disable-pip-version-check $rest 2>&1 | ForEach-Object { $plan.Warnings += [string]$_ }
        if ($LASTEXITCODE -eq 0) { $plan.PackagesInstalled += $rest }
    } catch {
        $plan.Warnings += [string]$_.Exception.Message
    }
    $plan.Message = '已执行 pip 安装；以 Warnings 与站点包实际版本为准。'
}

$statePath = Join-Path $CacheRoot 'deps-install-state.json'
$stateDir = Split-Path $statePath -Parent
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
$plan | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $statePath -Encoding UTF8
$plan | Format-List
