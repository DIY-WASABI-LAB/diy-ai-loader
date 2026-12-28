# convert-diffusers-to-sdcpp.ps1
# Diffusers 目录识别与转换计划。
# 现状：sd.cpp 不直接吃 Diffusers 目录结构；本机未捆绑可靠的反向权重转换工具。
# 本脚本只做签名识别、外部运行时建议与命令模板生成，不伪造单文件/量化产物。
# 若后续捆绑经版本锁定的转换工具，再在此脚本补真实执行分支。
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SourceDir,
    [string]$StateJson = '',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# 20261224：缓存根相对脚本位置推导，不写死开发机盘符。
$LoaderRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$CacheRoot = ([string]$env:DIYAI_CONVERSION_CACHE).Trim()
if (-not $CacheRoot) { $CacheRoot = Join-Path $LoaderRoot '模型转换缓存' }

function Test-SafeModelPath([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    if ([string]$p -match '\.\.') { return $false }
    if (-not ([string]$p -match '^[A-Za-z]:[\\/]' -or [string]$p -match '^\\\\')) { return $false }
    try { $full = [IO.Path]::GetFullPath([string]$p) } catch { return $false }
    return [IO.Path]::IsPathRooted($full)
}

if (-not (Test-SafeModelPath $SourceDir)) { throw "源路径不安全或为空: $SourceDir" }
if (-not (Test-Path -LiteralPath $SourceDir)) { throw "源目录不存在: $SourceDir" }
$srcItem = Get-Item -LiteralPath $SourceDir -Force
if (-not $srcItem.PSIsContainer) { throw "源不是目录: $SourceDir" }

$files = @(Get-ChildItem -LiteralPath $SourceDir -File -ErrorAction SilentlyContinue)
$names = @($files | ForEach-Object { $_.Name.ToLower() })
$subDirs = @(Get-ChildItem -LiteralPath $SourceDir -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLower() })
$isDiffusers = ($names -contains 'model_index.json') -and (($subDirs | Where-Object { @('unet', 'transformer', 'vae', 'text_encoder', 'text_encoder_2', 'image_encoder') -contains $_ }).Count -gt 0)

$plan = [pscustomobject]@{
    AdapterId      = 'diffusers-dir'
    Runtime        = 'external'
    Status         = ''
    StartedAt      = (Get-Date).ToString('s')
    SourceDir      = $SourceDir
    IsDiffusersDir = $isDiffusers
    DetectedSubdirs= $subDirs
    RecommendedExternal = @(
        [pscustomobject]@{ RuntimeId = 'comfyui'; Kind = 'image'; Note = 'ComfyUI 独立外部运行时；不属于 sd.cpp 本地加载' },
        [pscustomobject]@{ RuntimeId = 'diffusers-service'; Kind = 'image'; Note = 'Diffusers 独立外部服务；不经过 sd.cpp' }
    )
    ExternalCommandTemplates = @(
        'ComfyUI: python main.py （在 ComfyUI 目录启动后加载 Diffusers 检查点）',
        'Diffusers WebUI: 启动对应 diffusers WebUI 服务，按其模型目录规则挂载'
    )
    ConversionToolBundled = $false
    MissingDeps = @()
    Message = ''
}

if (-not $isDiffusers) {
    $plan.Status = 'adapter-missing'
    $plan.Message = '目录内未发现 model_index.json 与常见扩散子目录签名；需人工确认模型类型。'
} else {
    $plan.Status = 'external-only'
    $plan.Message = 'Diffusers 目录：sd.cpp 不直接加载目录结构；请使用 ComfyUI/Diffusers 外部运行时。反向单文件转换工具当前未捆绑，不生成伪产物。'
}

if (-not $StateJson) {
    $outDir = Join-Path $CacheRoot ([IO.Path]::GetFileName($SourceDir))
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    $StateJson = Join-Path $outDir 'diffusers-plan.json'
}
$plan | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $StateJson -Encoding UTF8
$plan | Format-List
