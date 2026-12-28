# RuntimeBootstrap.ps1
# 第 15 章：运行时交付层（结构化清单 / 安装状态 / 安全下载校验 / 解压安全 / 原子安装 /
# 任务队列规划 / 转换环境 / 外部运行时进程记录 / 离线包导入导出 / UI 动作映射）。
# 纯函数与本地文件操作分离；本模块不启动大模型、不联网下载、不写入系统配置。
# 被主脚本受保护 dot-source；测试脚本可直接 dot-source 并配 stub。

# 模块根：scripts\runtime-bootstrap；项目根为其上两级。
$script:RtModuleDir = $PSScriptRoot
if (-not $script:RtModuleDir) { $script:RtModuleDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:RtProjectRoot = Split-Path -Parent (Split-Path -Parent $script:RtModuleDir)
$script:RtManifestCache = $null

# ---------------------------------------------------------------------------
# 清单加载与 schema 校验
# ---------------------------------------------------------------------------

function Get-RtBootstrapRoot { return [string]$script:RtProjectRoot }

function Get-RtManifestPath { return (Join-Path $script:RtModuleDir 'runtime-manifest.json') }

function Get-RtManifest {
    if ($script:RtManifestCache) { return $script:RtManifestCache }
    $path = Get-RtManifestPath
    if (-not (Test-Path -LiteralPath $path)) { throw "runtime-manifest.json 不存在：$path" }
    $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    $script:RtManifestCache = $raw | ConvertFrom-Json
    return $script:RtManifestCache
}

function Test-RtComponentSchema {
    param([object]$comp)
    $errors = @()
    if ($null -eq $comp) { return [pscustomobject]@{ Ok = $false; Errors = @('组件为空') } }
    $id = [string]$comp.id
    if ([string]::IsNullOrWhiteSpace($id)) { $errors += '缺少 id' }
    $validCats = @('engine', 'python', 'converter', 'dependency', 'companion', 'external', 'system-prereq')
    if ([string]::IsNullOrWhiteSpace([string]$comp.category)) { $errors += "$id 缺少 category" }
    elseif ($validCats -notcontains [string]$comp.category) { $errors += "$id category 非法：$($comp.category)" }
    $validScope = @('required', 'optional', 'experimental', 'gated')
    if ([string]::IsNullOrWhiteSpace([string]$comp.scope)) { $errors += "$id 缺少 scope" }
    elseif ($validScope -notcontains [string]$comp.scope) { $errors += "$id scope 非法：$($comp.scope)" }
    $hashStatus = [string]$comp.hashStatus
    if ([string]::IsNullOrWhiteSpace($hashStatus)) { $errors += "$id 缺少 hashStatus" }
    elseif (@('verified', 'unverified', 'local-only', 'not-required') -notcontains $hashStatus) { $errors += "$id hashStatus 非法：$hashStatus" }
    # 未取得真实哈希时必须为 null + unverified/local-only；禁止编造已验证哈希。
    if ($hashStatus -eq 'verified' -and [string]::IsNullOrWhiteSpace([string]$comp.sha256)) { $errors += "$id 标记 verified 但 sha256 为空" }
    if ($null -ne $comp.sha256 -and $hashStatus -eq 'unverified') { $errors += "$id hashStatus=unverified 却带 sha256，疑似编造" }
    return [pscustomobject]@{ Ok = ($errors.Count -eq 0); Errors = $errors }
}

function Test-RtManifestSchema {
    param([object]$manifest)
    $errors = @()
    if ($null -eq $manifest) { return [pscustomobject]@{ Ok = $false; Errors = @('清单为空') } }
    if ($null -eq $manifest.components) { $errors += '缺少 components 数组' }
    else {
        foreach ($c in @($manifest.components)) {
            $r = Test-RtComponentSchema $c
            if (-not $r.Ok) { $errors += $r.Errors }
            $lp = Test-RtLocalPaths $c
            if (-not $lp.Ok) { $errors += $lp.Errors }
        }
    }
    return [pscustomobject]@{ Ok = ($errors.Count -eq 0); Errors = $errors }
}

# 相对路径解析到项目根；拒绝穿越。
function Get-RtLocalFilePath {
    param([string]$relPath)
    if ([string]::IsNullOrWhiteSpace($relPath)) { return '' }
    if ($relPath -match '\.\.') { return '' }
    if ($relPath -match '^[A-Za-z]:[\\/]' -or $relPath -match '^\\\\') { return '' }
    return (Join-Path $script:RtProjectRoot ($relPath -replace '/', '\'))
}

# 去掉 installDir 前缀，得到相对 installDir 的条目路径；前缀不匹配时原样返回。
function Strip-RtRelPrefix {
    param([string]$Rel, [string]$Prefix)
    if ([string]::IsNullOrWhiteSpace($Rel) -or [string]::IsNullOrWhiteSpace($Prefix)) { return $Rel }
    $r = $Rel.Replace('/', '\').TrimEnd('\')
    $p = $Prefix.Replace('/', '\').TrimEnd('\')
    if ($r -ieq $p) { return '' }
    if ($r.StartsWith($p + '\', [StringComparison]::OrdinalIgnoreCase)) { return $r.Substring($p.Length + 1) }
    return $Rel
}

# ---------------------------------------------------------------------------
# 安装状态缓存（不污染源目录；放在独立转换缓存根）
# ---------------------------------------------------------------------------

function Get-RtCacheRoot {
    # 20261224：缓存根相对项目根推导，可用环境变量 DIYAI_CONVERSION_CACHE 覆盖；不写死开发机盘符。
    $root = ([string]$env:DIYAI_CONVERSION_CACHE).Trim()
    if (-not $root) { $root = Join-Path $script:RtProjectRoot '模型转换缓存' }
    return $root
}
function Get-RtStatePath { return (Join-Path (Get-RtCacheRoot) 'runtime-install-state.json') }

function Get-RtInstallState {
    $path = Get-RtStatePath
    $state = @{}
    if (Test-Path -LiteralPath $path) {
        try {
            $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $loaded = $raw | ConvertFrom-Json
                foreach ($p in $loaded.PSObject.Properties) {
                    $state[$p.Name] = $p.Value
                }
            }
        } catch {
            # 状态文件损坏不致命：回落到空状态，由安装流程重建。
            $state = @{}
        }
    }
    return $state
}

function Get-RtInstallRecord {
    param([hashtable]$State, [string]$Id)
    if ($null -eq $State) { return $null }
    if ($State.ContainsKey($Id)) { return $State[$Id] }
    return $null
}

function Save-RtInstallState {
    param([hashtable]$State)
    $path = Get-RtStatePath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = $path + '.tmp'
    ($State | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Set-RtInstallRecord {
    param([hashtable]$State, [string]$Id, [object]$Record)
    if ($null -eq $State) { return }
    $State[$Id] = $Record
}

# ---------------------------------------------------------------------------
# 哈希 / 磁盘空间 / 临时文件
# ---------------------------------------------------------------------------

function Get-FileSha256Hex {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $fs = [IO.File]::OpenRead($Path)
        try { $bytes = $sha.ComputeHash($fs) } finally { $fs.Close() }
        return ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

# 期望哈希为空：状态记 unverified（不算通过也不算失败）；否则大小写不敏感比较。
function Test-FileSha256 {
    param([string]$Path, [string]$ExpectedHex)
    $actual = Get-FileSha256Hex $Path
    if ([string]::IsNullOrWhiteSpace($ExpectedHex)) {
        return [pscustomobject]@{ Verified = $null; Actual = $actual; Status = 'unverified'; Match = $null }
    }
    $exp = $ExpectedHex.Trim().ToLowerInvariant()
    $match = ($actual -eq $exp)
    return [pscustomobject]@{ Verified = [bool]$match; Actual = $actual; Status = $(if ($match) { 'verified' } else { 'hash-mismatch' }); Match = [bool]$match }
}

# 离线包组件指纹：按有序 relPath 汇总 "relPath|sha256|bytes"，再取 SHA256；内容不同指纹必然不同。
function Get-RtPackageFingerprint {
    param([object[]]$Entries)
    $lines = @($Entries | Sort-Object @{ Expression = { [string]$_.relPath } } | ForEach-Object {
        ([string]$_.relPath) + '|' + ([string]$_.sha256) + '|' + ([string]$_.bytes)
    })
    $joined = ($lines -join "`n")
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($joined)
        $hash = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-FreeDiskSpaceMB {
    param([string]$Path)
    $root = $Path
    if (-not (Test-Path -LiteralPath $root)) { $root = $env:SystemDrive }
    $drive = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($root))
    $di = [IO.DriveInfo]::GetDrives() | Where-Object { $_.Name -eq $drive } | Select-Object -First 1
    if ($null -eq $di) { return $null }
    return [Math]::Round($di.AvailableFreeSpace / 1MB, 1)
}

function Test-RtDiskSpaceEnough {
    param([double]$NeededMB, [string]$Path, [double]$MarginMB = 100)
    $free = Get-FreeDiskSpaceMB $Path
    if ($null -eq $free) { return [pscustomobject]@{ Ok = $null; FreeMB = $null; NeededMB = $NeededMB; Reason = '无法读取磁盘容量' } }
    $ok = ($free -ge ($NeededMB + $MarginMB))
    return [pscustomobject]@{ Ok = [bool]$ok; FreeMB = $free; NeededMB = ($NeededMB + $MarginMB); Reason = $(if ($ok) { '' } else { "可用空间 ${free}MB，不足需求 $([Math]::Round($NeededMB + $MarginMB,1))MB" }) }
}

function New-RtPartFile {
    param([string]$Dir, [string]$Id)
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    $guid = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $safeId = ($Id -replace '[\\/:*?"<>|]', '_')
    return (Join-Path $Dir ("$safeId-$guid.part"))
}

# 续传偏移：已存在 `.part` 的字节长度；不存在或为空则从 0 开始。
function Get-RtResumeOffset {
    param([string]$DestPartFile)
    if (-not (Test-Path -LiteralPath $DestPartFile)) { return 0 }
    $len = (Get-Item -LiteralPath $DestPartFile).Length
    if ($len -le 0) { return 0 }
    return [int64]$len
}

# Range 请求头：仅在已有部分文件时携带 `bytes=<offset>-`；不支持 Range 的服务器返回 200 时全量重下。
function Get-RtRangeHeader {
    param([string]$DestPartFile)
    $offset = Get-RtResumeOffset $DestPartFile
    if ($offset -le 0) { return @{} }
    return @{ Range = "bytes=$offset-" }
}

# 流式落盘：把响应流分块写入 .part，不在内存全量缓存；Append 用于 206 续传，Create 用于 200 全量。
function Save-RtDownloadStream {
    param([IO.Stream]$Stream, [string]$DestPartFile, [switch]$Append)
    $mode = if ($Append) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
    $fs = New-Object IO.FileStream($DestPartFile, $mode, [IO.FileAccess]::Write)
    $written = 0
    try {
        $buf = New-Object byte[] 81920
        while (($n = $Stream.Read($buf, 0, $buf.Length)) -gt 0) {
            $fs.Write($buf, 0, $n)
            $written += $n
        }
    } finally { $fs.Close() }
    return $written
}

# 下载接口：临时 `.part` 文件 + 断点续传 / 重试 / 超时 / 进度回调参数；DryRun 只返回请求计划不联网。
# 真实下载分支本轮未联网联调（未下载大组件）；流式落盘核心由 Save-RtDownloadStream 拆分可测；
# 哈希不匹配时删除临时产物并失败。本下载器为 dry-run/未生产验证，不得表述为已支持大文件断点下载。
function Invoke-RtDownload {
    param(
        [string]$Url, [string]$DestPartFile, [string]$ExpectedSha256 = '',
        [int]$TimeoutSec = 30, [int]$Retries = 2,
        [scriptblock]$ProgressCallback = $null, [switch]$DryRun
    )
    if ([string]::IsNullOrWhiteSpace($Url)) { return [pscustomobject]@{ Ok = $false; Category = 'network'; Reason = '下载 URL 为空'; Dest = $DestPartFile } }
    if ($DryRun) {
        $offset = Get-RtResumeOffset $DestPartFile
        $headers = Get-RtRangeHeader $DestPartFile
        return [pscustomobject]@{ Ok = $true; Action = 'dry-run'; Url = $Url; Dest = $DestPartFile; TimeoutSec = $TimeoutSec; Retries = $Retries; ResumeOffset = $offset; RangeHeader = $headers; Actual = ''; Category = '' }
    }
    $attempt = 0
    while ($attempt -le $Retries) {
        $attempt++
        try {
            $headers = Get-RtRangeHeader $DestPartFile
            $resp = Invoke-WebRequest -Uri $Url -Headers $headers -TimeoutSec $TimeoutSec -UseBasicParsing
            $offset = Get-RtResumeOffset $DestPartFile
            if ($resp.StatusCode -eq 206) {
                # 服务端支持 Range：流式追加续传片段到已有 part；进度回调带回追加字节数。
                $written = Save-RtDownloadStream -Stream $resp.RawContentStream -DestPartFile $DestPartFile -Append
                if ($null -ne $ProgressCallback) { & $ProgressCallback $written $offset }
            } else {
                # 200：服务器不支持 Range 或返回全量，删除旧 part 后流式完整重写。
                if (Test-Path -LiteralPath $DestPartFile) { Remove-Item -LiteralPath $DestPartFile -Force }
                $written = Save-RtDownloadStream -Stream $resp.RawContentStream -DestPartFile $DestPartFile
                if ($null -ne $ProgressCallback) { & $ProgressCallback $written 0 }
            }
            $hash = Test-FileSha256 $DestPartFile $ExpectedSha256
            if ($hash.Match -eq $false) {
                if (Test-Path -LiteralPath $DestPartFile) { Remove-Item -LiteralPath $DestPartFile -Force }
                return [pscustomobject]@{ Ok = $false; Category = 'hash'; Reason = '下载哈希不匹配：' + $hash.Actual; Dest = $DestPartFile }
            }
            return [pscustomobject]@{ Ok = $true; Action = 'downloaded'; Url = $Url; Dest = $DestPartFile; Actual = $hash.Actual; Category = ''; DownloaderMode = 'streaming-dry-run-untested' }
        } catch {
            if ($attempt -gt $Retries) {
                if (Test-Path -LiteralPath $DestPartFile) { Remove-Item -LiteralPath $DestPartFile -Force }
                return [pscustomobject]@{ Ok = $false; Category = 'network'; Reason = [string]$_.Exception.Message; Dest = $DestPartFile }
            }
        }
    }
    return [pscustomobject]@{ Ok = $false; Category = 'network'; Reason = '下载重试耗尽'; Dest = $DestPartFile }
}

# ---------------------------------------------------------------------------
# 解压路径穿越安全检查
# ---------------------------------------------------------------------------

# 校验归档条目名：拒绝绝对路径、盘符、UNC、.. 段、符号链接；只允许归档内相对路径。
function Test-RtArchiveEntrySafe {
    param([string]$EntryName)
    if ([string]::IsNullOrWhiteSpace($EntryName)) { return $false }
    $name = $EntryName.Replace('/', '\').TrimStart('\')
    if ($name -match '^[A-Za-z]:') { return $false }
    if ($EntryName.StartsWith('\\')) { return $false }
    $segments = $name.Split('\') | Where-Object { $_ -ne '' }
    foreach ($seg in $segments) {
        if ($seg -eq '..') { return $false }
        if ($seg -match '^[A-Za-z]:') { return $false }
        if ($seg -match 'symlink|junction|lnk$') { return $false }
    }
    return $true
}

# 解压前逐条校验；返回不安全条目列表。
function Get-RtUnsafeEntries {
    param([string[]]$Entries)
    $bad = @()
    foreach ($e in @($Entries)) {
        if (-not (Test-RtArchiveEntrySafe $e)) { $bad += $e }
    }
    return $bad
}

# 安全解压 zip 到临时目录；条目全部通过安全检查后才展开。返回解压目录与校验结果。
function Expand-RtZipSafe {
    param([string]$ArchivePath, [string]$DestDir, [string]$ExpectedSha256 = '')
    $hash = Test-FileSha256 $ArchivePath $ExpectedSha256
    if ($hash.Match -eq $false) {
        return [pscustomobject]@{ Ok = $false; Category = 'hash'; Stage = 'verify'; Reason = '归档哈希不匹配：' + $hash.Actual; DestDir = '' }
    }
    if (-not (Test-Path -LiteralPath $ArchivePath)) {
        return [pscustomobject]@{ Ok = $false; Category = 'extract'; Stage = 'open'; Reason = '归档不存在'; DestDir = '' }
    }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $bad = @($zip.Entries | ForEach-Object { $_.FullName } | Where-Object { -not (Test-RtArchiveEntrySafe $_) })
        if ($bad.Count -gt 0) {
            return [pscustomobject]@{ Ok = $false; Category = 'extract'; Stage = 'entry-check'; Reason = '存在穿越/绝对路径条目：' + ($bad -join '、'); DestDir = '' }
        }
        if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
        [IO.Compression.ZipFileExtensions]::ExtractToDirectory($zip, $DestDir)
        return [pscustomobject]@{ Ok = $true; Category = ''; Stage = 'done'; Reason = ''; DestDir = $DestDir }
    } finally { $zip.Dispose() }
}

# 系统 tar 是否可用（Windows 自带 bsdtar）；不可用时测试应 skip，不假装通过。
function Test-RtTarAvailable {
    $t = Get-Command tar -ErrorAction SilentlyContinue
    return [bool]$t
}

# 列出 tar / tar.gz 归档条目名；先列条目做安全校验，再解压。
function Get-RtTarEntries {
    param([string]$ArchivePath)
    if (-not (Test-Path -LiteralPath $ArchivePath)) { return @() }
    $isGz = $ArchivePath -match '\.tar\.gz$|\.tgz$'
    $tarArgs = @($(if ($isGz) { '-tzf' } else { '-tf' }), $ArchivePath)
    $out = & tar @tarArgs 2>&1
    return @($out | ForEach-Object { ([string]$_).TrimEnd('/') } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

# 安全解压 tar / tar.gz：哈希校验 → 条目穿越校验 → 系统 tar 解压到目标目录。
function Expand-RtTarSafe {
    param([string]$ArchivePath, [string]$DestDir, [string]$ExpectedSha256 = '')
    $hash = Test-FileSha256 $ArchivePath $ExpectedSha256
    if ($hash.Match -eq $false) {
        return [pscustomobject]@{ Ok = $false; Category = 'hash'; Stage = 'verify'; Reason = '归档哈希不匹配：' + $hash.Actual; DestDir = '' }
    }
    if (-not (Test-Path -LiteralPath $ArchivePath)) {
        return [pscustomobject]@{ Ok = $false; Category = 'extract'; Stage = 'open'; Reason = '归档不存在'; DestDir = '' }
    }
    if (-not (Test-RtTarAvailable)) {
        return [pscustomobject]@{ Ok = $false; Category = 'extract'; Stage = 'tar-missing'; Reason = '系统 tar 不可用，跳过 tar 解压'; DestDir = '' }
    }
    $entries = Get-RtTarEntries $ArchivePath
    $bad = @($entries | Where-Object { -not (Test-RtArchiveEntrySafe $_) })
    if ($bad.Count -gt 0) {
        return [pscustomobject]@{ Ok = $false; Category = 'extract'; Stage = 'entry-check'; Reason = '存在穿越/绝对路径条目：' + ($bad -join '、'); DestDir = '' }
    }
    if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
    $isGz = $ArchivePath -match '\.tar\.gz$|\.tgz$'
    $tarArgs = @($(if ($isGz) { '-xzf' } else { '-xf' }), $ArchivePath, '-C', $DestDir)
    & tar @tarArgs 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Ok = $false; Category = 'extract'; Stage = 'extract'; Reason = 'tar 解压退出码 ' + $LASTEXITCODE; DestDir = $DestDir }
    }
    return [pscustomobject]@{ Ok = $true; Category = ''; Stage = 'done'; Reason = ''; DestDir = $DestDir }
}

# ---------------------------------------------------------------------------
# 错误分类与原子安装
# ---------------------------------------------------------------------------

function Get-RtErrorCategory {
    param([object]$Exception)
    $msg = [string]$Exception
    if ($msg -match '哈希|hash|SHA256|mismatch') { return 'hash' }
    if ($msg -match '空间|disk|FreeSpace|Insufficient') { return 'disk' }
    if ($msg -match '权限|permission|AccessDenied|Unauthorized') { return 'permission' }
    if ($msg -match '网络|network|连接|timeout|下载|download|404|500') { return 'network' }
    if ($msg -match '解压|extract|zip|tar|entry') { return 'extract' }
    if ($msg -match 'Python|venv|依赖|dependency|VC\+\+|redist') { return 'system-dependency' }
    return 'unknown'
}

# 幂等：已安装且版本/哈希匹配则跳过；否则先暂存到同级临时目录，校验通过后原子替换。
# 失败时保留旧目录，暂存目录清理；失败记录写 .failed-<时间戳> 旁证，不破坏当前可用引擎。
function Install-RtComponentAtomic {
    param(
        [string]$Id,
        [string]$SourceDir,
        [string]$TargetDir,
        [hashtable]$State,
        [string]$ExpectedVersion = '',
        [string]$ExpectedSha256 = '',
        [string]$LogPath = '',
        [string]$ExpectedFingerprint = '',
        [switch]$Force
    )
    $existing = Get-RtInstallRecord $State $Id
    if ($null -ne $existing -and [string]$existing.status -eq 'installed' -and -not $Force) {
        if (-not [string]::IsNullOrWhiteSpace($ExpectedFingerprint)) {
            # 包指纹一致才允许幂等跳过；不同内容必须走原子替换。
            if ([string]$existing.fingerprint -eq $ExpectedFingerprint) {
                return [pscustomobject]@{ Ok = $true; Action = 'skip-installed'; Category = ''; Reason = '包指纹一致，幂等跳过'; TargetDir = $TargetDir }
            }
        } elseif ([string]::IsNullOrWhiteSpace($ExpectedSha256) -or [string]$existing.version -eq $ExpectedVersion) {
            return [pscustomobject]@{ Ok = $true; Action = 'skip-installed'; Category = ''; Reason = '已安装且版本匹配，幂等跳过'; TargetDir = $TargetDir }
        }
    }
    if (-not (Test-Path -LiteralPath $SourceDir)) {
        return [pscustomobject]@{ Ok = $false; Category = 'extract'; Stage = 'source'; Reason = "源目录不存在：$SourceDir"; TargetDir = $TargetDir }
    }
    $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
    $staging = $TargetDir + ".staging-$ts"
    $backup = $TargetDir + ".old-$ts"
    try {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
        New-Item -ItemType Directory -Path $staging -Force | Out-Null
        Copy-Item -Path (Join-Path $SourceDir '*') -Destination $staging -Recurse -Force
        # 暂存内可执行文件哈希抽查（若提供）。
        $fileHashes = @{}
        if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            $exe = Get-ChildItem -LiteralPath $staging -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($exe) {
                $h = Get-FileSha256Hex $exe.FullName
                $fileHashes[$exe.Name] = $h
                if ($h -ne $ExpectedSha256.Trim().ToLowerInvariant()) { throw "哈希不匹配：$h != $ExpectedSha256" }
            }
        }
        # 原子替换：先把现有目录改名留底，再把暂存目录转正。
        if (Test-Path -LiteralPath $TargetDir) {
            Move-Item -LiteralPath $TargetDir -Destination $backup -Force
        }
        Move-Item -LiteralPath $staging -Destination $TargetDir -Force
        if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Recurse -Force }
        $record = [pscustomobject]@{
            id = $Id; version = $ExpectedVersion; targetDir = $TargetDir; fileHashes = $fileHashes
            installedAt = (Get-Date).ToString('s'); logPath = $LogPath; status = 'installed'
            errorCategory = ''; reason = ''; fingerprint = $ExpectedFingerprint
        }
        Set-RtInstallRecord $State $Id $record
        Save-RtInstallState $State
        return [pscustomobject]@{ Ok = $true; Action = 'installed'; Category = ''; Reason = '原子安装完成'; TargetDir = $TargetDir }
    } catch {
        $cat = Get-RtErrorCategory $_.Exception
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
        # 旧目录若已改名留底则复原；失败旁证目录保留。
        if (Test-Path -LiteralPath $backup) {
            if (Test-Path -LiteralPath $TargetDir) { Remove-Item -LiteralPath $TargetDir -Recurse -Force }
            Move-Item -LiteralPath $backup -Destination $TargetDir -Force
        }
        $failedMark = $TargetDir + ".failed-$ts"
        try { New-Item -ItemType Directory -Path $failedMark -Force | Out-Null } catch {}
        $record = [pscustomobject]@{
            id = $Id; version = $ExpectedVersion; targetDir = $TargetDir; fileHashes = @{}
            installedAt = (Get-Date).ToString('s'); logPath = $LogPath; status = 'failed'
            errorCategory = $cat; reason = [string]$_.Exception.Message
        }
        Set-RtInstallRecord $State $Id $record
        Save-RtInstallState $State
        return [pscustomobject]@{ Ok = $false; Category = $cat; Stage = 'install'; Reason = [string]$_.Exception.Message; TargetDir = $TargetDir }
    }
}

# ---------------------------------------------------------------------------
# 任务队列规划器（消费 RuntimePlan / 外部探测结果；不自动执行下载）
# ---------------------------------------------------------------------------

function New-RtTask {
    param(
        [string]$Id, [string]$Title, [string]$Action, [string[]]$DependsOn = @(),
        [string]$Scope = 'required', [double]$EstimatedDownloadMB = 0,
        [bool]$NeedsToken = $false, [bool]$NeedsAdmin = $false,
        [string]$RetryAction = '', [string]$LogPath = '', [string]$Reason = '',
        [string]$Source = '', [string]$Status = 'pending'
    )
    return [pscustomobject]@{
        Id = $Id; Title = $Title; Action = $Action; DependsOn = @($DependsOn)
        Scope = $Scope; EstimatedDownloadMB = $EstimatedDownloadMB; NeedsToken = [bool]$NeedsToken
        NeedsAdmin = [bool]$NeedsAdmin; RetryAction = $RetryAction; LogPath = $LogPath
        Reason = $Reason; Source = $Source; Status = $Status
    }
}

# 纯参数构造：解释器 + venv 目录 → venv 命令数组；不做探测、不触网。
function Get-VenvPythonArgs {
    param([string]$PythonExe, [string]$VenvDir)
    if ([string]::IsNullOrWhiteSpace($PythonExe)) { return [pscustomobject]@{ Exe = ''; Args = @() } }
    return [pscustomobject]@{ Exe = $PythonExe; Args = @('-m', 'venv', $VenvDir) }
}

# 实测解释器版本：执行 `<exe> --version`，要求 3.10/3.11；返回版本与是否可用。
function Test-RtPythonVersion {
    param([string]$Exe, [int]$Major = 3, [int]$MinMinor = 10, [int]$MaxMinor = 11)
    if ([string]::IsNullOrWhiteSpace($Exe) -or -not (Test-Path -LiteralPath $Exe)) {
        return [pscustomobject]@{ Ok = $false; Version = ''; Reason = '解释器不存在或路径为空' }
    }
    $out = (& $Exe --version 2>&1 | Out-String)
    $ver = ($out -replace 'Python\s*', '').Trim()
    if ($ver -match '^(\d+)\.(\d+)') {
        $mj = [int]$Matches[1]; $mi = [int]$Matches[2]
        $ok = ($mj -eq $Major -and $mi -ge $MinMinor -and $mi -le $MaxMinor)
        return [pscustomobject]@{ Ok = [bool]$ok; Version = $ver; Reason = $(if ($ok) { '' } else { "版本 $ver 不在 3.10/3.11 范围" }) }
    }
    return [pscustomobject]@{ Ok = $false; Version = $ver; Reason = '无法解析 Python 版本号' }
}

# venv / Python 环境规划：显式 exe 先实测版本；否则依次探测 py -3.11 / py -3.10。
# 版本不符或缺失返回 Available=false 与指引，不静默改系统 Python。
function Get-VenvPythonPlan {
    param([string]$PythonExe = '', [string]$VenvDir = 'runtime\venv-converter')
    $builder = Get-VenvPythonArgs $PythonExe $VenvDir
    $plan = [pscustomobject]@{ PythonExe = $builder.Exe; VenvArgs = $builder.Args; VenvDir = $VenvDir; Available = $false; Guidance = '' }
    if (-not [string]::IsNullOrWhiteSpace($PythonExe)) {
        $v = Test-RtPythonVersion $PythonExe
        if ($v.Ok) { $plan.Available = $true; $plan.PythonExe = $PythonExe }
        else { $plan.Guidance = $v.Reason + '；请改用 3.10/3.11 解释器，或由 python.org 安装后再建 venv。' }
        return $plan
    }
    $py = Get-Command py -ErrorAction SilentlyContinue
    if (-not $py) {
        $plan.Guidance = '未发现 py 启动器；请先安装 Python 3.11（发布前补齐固定安装包 URL/SHA256），再在项目内创建 venv；不在系统 Python 上强装旧锁版本。'
        return $plan
    }
    foreach ($tag in @('-3.11', '-3.10')) {
        $out = (& py $tag --version 2>&1 | Out-String)
        if ($LASTEXITCODE -eq 0 -and $out -match 'Python\s*3\.(10|11)') {
            $plan.Available = $true; $plan.PythonExe = $py.Source; $plan.VenvArgs = @($tag, '-m', 'venv', $VenvDir)
            return $plan
        }
    }
    $plan.Guidance = 'py 启动器存在但未找到 3.10/3.11 解释器；请安装对应版本后再建 venv。'
    return $plan
}

# HF → GGUF 转换任务参数构造（dry-run / 假 converter / 假 Python 均可验证；不下载 torch、不转大模型）。
# 与 convert-hf-to-gguf.ps1 / llama.cpp 转换器口径一致：源目录 + --outtype + --outfile <文件>；
# 输出项必须是文件路径，不能是目录。
function New-ConvertHfTaskPlan {
    param(
        [string]$SourceDir, [string]$VenvPython, [string]$ConverterScript,
        [string]$OutputDir, [string]$OutFileName = '', [string]$OutType = 'q8_0',
        [switch]$DryRun, [string]$SourceSha256 = ''
    )
    $srcName = [IO.Path]::GetFileName($SourceDir.TrimEnd('\'))
    if ([string]::IsNullOrWhiteSpace($srcName)) { $srcName = 'model' }
    if ([string]::IsNullOrWhiteSpace($OutFileName)) { $OutFileName = $srcName + '.gguf' }
    $outputFile = Join-Path $OutputDir $OutFileName
    $argv = @()
    if (-not [string]::IsNullOrWhiteSpace($VenvPython)) { $argv += $VenvPython }
    if (-not [string]::IsNullOrWhiteSpace($ConverterScript)) { $argv += $ConverterScript }
    $argv += $SourceDir
    $argv += '--outtype', $OutType
    $argv += '--outfile', $outputFile
    return [pscustomobject]@{
        SourceDir = $SourceDir; OutputDir = $OutputDir; OutputFile = $outputFile
        ConverterScript = $ConverterScript; VenvPython = $VenvPython; Argv = $argv
        DryRun = [bool]$DryRun; OutType = $OutType
        SourceSha256 = $(if ([string]::IsNullOrWhiteSpace($SourceSha256)) { 'skipped-dry-run' } else { $SourceSha256 })
        FailureCategories = @('disk', 'python', 'architecture', 'weights-incomplete')
        RetryAction = '复核 Python 版本/转换器脚本/源权重完整性后重试'
    }
}

# 配套任务：仅当必备配套被判定缺失才生成；默认 optional，保留“完整 checkpoint 可能已内置”的理由。
# 下载 gated：来源明确/用户确认后才执行；不把 VAE/CLIP/T5 当强制下载。
function Get-RtCompanionTask {
    param([object]$Plan)
    if ($null -eq $Plan) { return $null }
    $missing = @($Plan.RequiredCompanions)
    if ($missing.Count -eq 0) { return $null }
    $companionIds = ($missing -join '、')
    return New-RtTask -Id 'companion-models' -Title "补齐模型配套：$companionIds" -Action 'prepare-companion' `
        -Scope optional -EstimatedDownloadMB 0 -NeedsToken $false `
        -Reason "必备配套缺失：$companionIds；完整 checkpoint 可能已内置，先核对旁挂资产；仅在来源明确/用户确认后再下载，不强制拉取。" `
        -Source 'model-side' -RetryAction '确认配套来源后重试'
}

# 主规划器：检测计划 + 外部探测结果 → 有序任务队列。任务状态初始 pending；执行器在别处。
function Get-ModelRepairPlan {
    param([object]$Det, [object]$Plan, [object[]]$ExternalPlans = @(), [hashtable]$InstallState = $null)
    if ($null -eq $InstallState) { $InstallState = Get-RtInstallState }
    $tasks = @()
    $order = 0

    # 1) 系统前置（可选）：VC++ Redist / WebView2。
    $order++; $tasks += (New-RtTask -Id 'system-prereq' -Title '系统前置检查（VC++ 运行库 / WebView2）' -Action 'check-system-prereq' `
        -Scope optional -NeedsAdmin $false -Reason '核对本机运行库；WebView2 已随包携带，VC++ Redist 按需补装（需 UAC，本轮不静默安装）。')

    # 2) 引擎就位检查。
    $runtime = [string]$Plan.Runtime
    $status = [string]$Plan.Status
    $order++; $engineTask = New-RtTask -Id 'engine-check' -Title '本地引擎就位检查' -Action 'check-engine' `
        -DependsOn @('system-prereq') -Scope required -Reason "当前计划 runtime=$runtime / status=$status；命中内置 llama.cpp 494d0f4、sd.cpp 52491bd、Piper、API Hub。"
    $tasks += $engineTask

    # 3) 需转换：venv → 转换器 → 锁定依赖 → 转换。
    # 仅在计划明确为可转换/缺转换器/缺依赖，或适配器就是 HF Transformers 目录时生成；
    # 原生 GGUF（llamacpp-gguf-llm / embedding / rerank / mmproj）不得被要求转换。
    $needConvert = ($status -in @('convertable', 'needs-converter', 'needs-deps')) -or ([string]$Plan.AdapterId -eq 'hf-transformers-dir')
    if ($needConvert) {
        $order++; $venv = New-RtTask -Id 'venv-python' -Title '准备项目内 Python 3.11 venv' -Action 'prepare-venv' `
            -DependsOn @('engine-check') -Scope required -Reason '转换环境隔离在项目内 venv；优先 py -3.11，缺失时只给指引，不改系统 Python。'
        $tasks += $venv
        $order++; $depTask = New-RtTask -Id 'conversion-deps' -Title '安装锁定转换依赖（dry-run 不下载）' -Action 'install-conversion-deps' `
            -DependsOn @('venv-python') -Scope required -EstimatedDownloadMB 340 -Reason '锁定 transformers/gguf/torch(CPU)/safetensors 等；默认 dry-run，依赖清单与体积见 manifest conversion-deps。'
        $tasks += $depTask
        $order++; $convTask = New-RtTask -Id 'convert-model' -Title '转换模型到 GGUF' -Action 'convert-hf-to-gguf' `
            -DependsOn @('venv-python', 'conversion-deps') -Scope required -Reason '复用 scripts\model-adapters\convert-hf-to-gguf.ps1；记录源 SHA256、产物哈希、日志与失败分类；本轮 dry-run，不转大模型。'
        $tasks += $convTask
    }

    # 4) 配套（可选，不强制下载）。
    $companion = Get-RtCompanionTask $Plan
    if ($null -ne $companion) {
        $companion.DependsOn = @('engine-check')
        $tasks += $companion
    }

    # 5) 外部运行时任务（探测/命令计划；不自动托管进程）。
    foreach ($ext in @($ExternalPlans)) {
        if ($null -eq $ext) { continue }
        $eid = [string]$ext.RuntimeId
        $order++; $extTask = New-RtTask -Id ('external-' + $eid) -Title "外部运行时：$eid（$([string]$ext.Status)）" -Action 'check-external-runtime' `
            -DependsOn @('engine-check') -Scope optional -NeedsToken $false `
            -Reason "探测结果：$([string]$ext.Status)；$([string]$ext.Boundary)"
        $tasks += $extTask
    }

    # 6) 启动探活（最后一步）：只依赖必需任务；可选配套/外部任务作为并行建议，不成为启动前置。
    $requiredIds = @($tasks | Where-Object { $_.Scope -eq 'required' } | ForEach-Object { $_.Id })
    $order++; $probeTask = New-RtTask -Id 'launch-probe' -Title '启动前探活与参数构造' -Action 'probe-launch' `
        -DependsOn $requiredIds -Scope required -Reason '命中 BlockLaunch 时只返回阻塞原因，不创建引擎进程；配套缺失仅警告。'
    $tasks += $probeTask

    $summary = [pscustomobject]@{
        TaskCount = $tasks.Count; RequiredCount = @($tasks | Where-Object { $_.Scope -eq 'required' }).Count
        OptionalCount = @($tasks | Where-Object { $_.Scope -eq 'optional' }).Count
        BlockLaunch = [bool]$Plan.BlockLaunch; Warning = [string]$Plan.LaunchWarning
    }
    return [pscustomobject]@{ Summary = $summary; Tasks = $tasks }
}

# 拓扑排序：按 DependsOn 输出执行顺序；检测到环时回落到输入顺序并标注。
function Get-BootstrapTaskOrder {
    param([object[]]$Tasks)
    $list = @($Tasks)
    $byId = @{}
    foreach ($t in $list) { $byId[$t.Id] = $t }
    $ordered = @()
    $done = @{}
    $guard = 0
    while ($ordered.Count -lt $list.Count -and $guard -lt ($list.Count * 3)) {
        $guard++
        foreach ($t in $list) {
            if ($done.ContainsKey($t.Id)) { continue }
            $ready = $true
            foreach ($dep in @($t.DependsOn)) {
                if (-not [string]::IsNullOrWhiteSpace($dep) -and -not $done.ContainsKey($dep)) { $ready = $false; break }
            }
            if ($ready) { $ordered += $t; $done[$t.Id] = $true }
        }
    }
    $cyclic = @($list | Where-Object { -not $done.ContainsKey($_.Id) })
    if ($cyclic.Count -gt 0) { $ordered += $cyclic }
    return [pscustomobject]@{ Order = $ordered; Cyclic = $cyclic }
}

# ---------------------------------------------------------------------------
# 外部运行时进程记录（PID / 端口 / 日志 / 停止策略 / 防重复启动）
# ---------------------------------------------------------------------------

function New-RtExternalLaunchRecord {
    param([string]$RuntimeId, [object]$Install, [int]$Port, [string]$LogPath, [string]$Command, [string]$WorkDir = '', [string]$ExecPath = '')
    $workDir = $WorkDir
    if ([string]::IsNullOrWhiteSpace($workDir) -and $null -ne $Install) { $workDir = [string]$Install.WorkDir }
    return [pscustomobject]@{
        RuntimeId = $RuntimeId; Pid = 0; Port = $Port; LogPath = $LogPath; Command = $Command
        ExecPath = $ExecPath; WorkDir = $workDir; State = 'planned'; StartedAt = ''
        StopStrategy = '结束对应 PID；停止前校验进程路径，避免误杀复用 PID'
        DuplicateChecked = $true
    }
}

function Test-RtExternalDuplicate {
    param([object[]]$ExistingRecords, [string]$RuntimeId, [int]$Port)
    foreach ($r in @($ExistingRecords)) {
        if ($null -eq $r) { continue }
        if ([string]$r.RuntimeId -eq $RuntimeId -and [int]$r.Port -eq $Port -and [string]$r.State -eq 'running') {
            return [pscustomobject]@{ Duplicate = $true; Existing = $r }
        }
    }
    return [pscustomobject]@{ Duplicate = $false; Existing = $null }
}

function Read-RtExternalState {
    param([string]$StatePath)
    if (-not (Test-Path -LiteralPath $StatePath)) { return $null }
    try { return (Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Write-RtExternalState {
    param([string]$StatePath, [object]$Record)
    $dir = Split-Path -Parent $StatePath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = $StatePath + '.tmp'
    ($Record | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $StatePath -Force
}

# 启动外部进程：先 PID/端口重复检查；ArgumentList 数组传参；重定向日志；写 state 记录。
# 本轮测试用本机临时长进程（Start-Sleep）验证；不启动真实 Ollama/ComfyUI 等大服务。
function Start-RtExternalRuntimeProcess {
    param(
        [string]$RuntimeId, [string]$ExecPath, [string[]]$Arguments = @(),
        [string]$WorkDir = '', [int]$Port = 0, [string]$LogPath = '',
        [object[]]$ExistingRecords = @(), [string]$StatePath = ''
    )
    $dup = Test-RtExternalDuplicate $ExistingRecords $RuntimeId $Port
    if ($dup.Duplicate) {
        return [pscustomobject]@{ Ok = $false; Category = 'permission'; Reason = '同名运行时已在运行：' + $RuntimeId; Existing = $dup.Existing; Record = $null }
    }
    if ([string]::IsNullOrWhiteSpace($ExecPath) -or -not (Test-Path -LiteralPath $ExecPath)) {
        return [pscustomobject]@{ Ok = $false; Category = 'system-dependency'; Reason = '可执行文件不存在：' + $ExecPath; Existing = $null; Record = $null }
    }
    $hasLog = -not [string]::IsNullOrWhiteSpace($LogPath)
    if ($hasLog) {
        $logDir = Split-Path -Parent $LogPath
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $ExecPath
    foreach ($a in @($Arguments)) { [void]$psi.ArgumentList.Add([string]$a) }
    if (-not [string]::IsNullOrWhiteSpace($WorkDir)) { $psi.WorkingDirectory = $WorkDir }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    # 只有提供日志路径时才重定向输出，避免无人读取的管道阻塞子进程。
    $psi.RedirectStandardOutput = $hasLog
    $psi.RedirectStandardError = $hasLog
    $proc = [Diagnostics.Process]::Start($psi)
    $reader = $null
    if ($hasLog) {
        # 后台线程直读标准流并写文件：线程池委托在 PS 进程里没有 runspace，不能用事件回调。
        if (-not ('RtLogReader' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Diagnostics;
using System.Text;
using System.Threading;
public class RtLogReader {
    private StreamWriter w; private Thread tOut; private Thread tErr; private Process p;
    public RtLogReader(string logPath) {
        w = new StreamWriter(logPath, true, new UTF8Encoding(false));
        w.AutoFlush = true;
    }
    public void Attach(Process proc) {
        p = proc;
        tOut = new Thread(() => { while (!p.StandardOutput.EndOfStream) { string l = p.StandardOutput.ReadLine(); if (l != null) { w.WriteLine(l); } } });
        tErr = new Thread(() => { while (!p.StandardError.EndOfStream) { string l = p.StandardError.ReadLine(); if (l != null) { w.WriteLine("[err] " + l); } } });
        tOut.IsBackground = true; tErr.IsBackground = true;
        tOut.Start(); tErr.Start();
    }
    public void Dispose() { try { w.Flush(); w.Dispose(); } catch { } }
}
"@
        }
        $reader = New-Object RtLogReader($LogPath)
        $reader.Attach($proc)
    }
    $commandLine = ($ExecPath + ' ' + (($Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' ')).Trim()
    $record = New-RtExternalLaunchRecord -RuntimeId $RuntimeId -Install $null -Port $Port -LogPath $LogPath -Command $commandLine -WorkDir $WorkDir -ExecPath $ExecPath
    $record.Pid = $proc.Id
    $record.State = 'running'
    $record.StartedAt = (Get-Date).ToString('s')
    if (-not [string]::IsNullOrWhiteSpace($StatePath)) { Write-RtExternalState $StatePath $record }
    return [pscustomobject]@{ Ok = $true; Category = ''; Reason = ''; Existing = $null; Record = $record; Pid = $proc.Id }
}

# 停止外部进程：校验 PID 存在且进程路径与记录一致，避免误杀复用 PID；关闭窗口失败再结束进程。
function Stop-RtExternalRuntimeProcess {
    param([object]$Record, [string]$StatePath = '')
    if ($null -eq $Record) { return [pscustomobject]@{ Ok = $false; Reason = '空进程记录' } }
    $procId = [int]$Record.Pid
    if ($procId -le 0) { return [pscustomobject]@{ Ok = $true; Reason = '无 PID，视为未运行' } }
    $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($null -eq $proc) {
        $Record.State = 'stopped'
        if (-not [string]::IsNullOrWhiteSpace($StatePath)) { Write-RtExternalState $StatePath $Record }
        return [pscustomobject]@{ Ok = $true; Reason = '进程已不存在' }
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Record.ExecPath) -and [string]$proc.Path -ne [string]$Record.ExecPath) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PID ' + $procId + ' 已被其他进程复用（路径不符），拒绝结束'; Pid = $procId }
    }
    $closed = $proc.CloseMainWindow()
    if (-not $proc.WaitForExit(3000)) {
        if (-not $closed) { $proc.Kill() }
        $proc.WaitForExit(3000) | Out-Null
    }
    $Record.State = 'stopped'
    if (-not [string]::IsNullOrWhiteSpace($StatePath)) { Write-RtExternalState $StatePath $Record }
    return [pscustomobject]@{ Ok = $true; Reason = '已停止'; Pid = $procId }
}

# ---------------------------------------------------------------------------
# 权重 / 用户数据排除模式：整目录离线导出时跳过，不打包数 GB 模型与槽位数据。
$script:RtWeightExcludePatterns = @('*.gguf', '*.safetensors', '*.onnx', '*.bin', '*.pt', '*.pth', '*.ckpt', '*.onnx_data', '*.gguf.data')

# 校验清单 localPaths：每条相对路径必须存在于项目根内，且记录的 SHA256 与本机文件一致。
function Test-RtLocalPaths {
    param([object]$comp)
    $errors = @()
    foreach ($lp in @($comp.localPaths)) {
        $rel = [string]$lp.relPath
        $src = Get-RtLocalFilePath $rel
        if ([string]::IsNullOrWhiteSpace($src)) { $errors += "$($comp.id) 本地路径非法：$rel"; continue }
        if (-not (Test-Path -LiteralPath $src)) { $errors += "$($comp.id) 本地文件缺失：$rel"; continue }
        if (-not [string]::IsNullOrWhiteSpace([string]$lp.sha256)) {
            $actual = Get-FileSha256Hex $src
            if ($actual -ne [string]$lp.sha256) { $errors += "$($comp.id) 哈希不符：$rel" }
        }
    }
    return [pscustomobject]@{ Ok = ($errors.Count -eq 0); Errors = $errors }
}

# 有效组件状态：优先安装缓存记录（失败/已安装），其次按 manifest installStatus + localPaths 实际核验。
# 空 InstallState 时不得把内置组件误报为缺失；返回 installed-local / installed-record / partial / missing / unverified / failed。
function Get-RtEffectiveComponentStatus {
    param([object]$Comp, [hashtable]$InstallState = $null)
    if ($null -eq $InstallState) { $InstallState = Get-RtInstallState }
    $rec = Get-RtInstallRecord $InstallState ([string]$Comp.id)
    if ($null -ne $rec) {
        if ([string]$rec.status -eq 'failed') { return 'failed' }
        if ([string]$rec.status -in @('installed', 'installed-local', 'partial')) {
            $hasLocalRec = @($Comp.localPaths).Count -gt 0
            if ($hasLocalRec) {
                $lpRec = Test-RtLocalPaths $Comp
                if (-not $lpRec.Ok) { return 'stale' }
            }
            if ([string]$rec.status -eq 'partial') { return 'partial' }
            return 'installed-record'
        }
    }
    $hasLocal = @($Comp.localPaths).Count -gt 0
    $lp = Test-RtLocalPaths $Comp
    if ($hasLocal -and $lp.Ok) {
        if ([string]$Comp.installStatus -eq 'installed-local') { return 'installed-local' }
        return 'partial'
    }
    if ([string]$Comp.hashStatus -eq 'unverified') { return 'unverified' }
    return 'missing'
}

# 离线包导出：localPaths 小文件模式 + 可选整目录导出；跳过权重/用户数据；不导出 Token。
# 安全子路径解析：拒绝穿越/绝对/UNC，并把结果限定在 Root 内。
function Resolve-RtSafeChildPath {
    param([string]$Root, [string]$Rel)
    if ([string]::IsNullOrWhiteSpace($Rel)) { throw '空相对路径' }
    if (-not (Test-RtArchiveEntrySafe $Rel)) { throw "路径不安全：$Rel" }
    $full = [IO.Path]::GetFullPath((Join-Path $Root $Rel))
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    if (-not $full.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) { throw "路径逃逸：$Rel" }
    return $full
}

# 离线包导出：localPaths 零散文件覆盖包（file-overlay）或整目录包（directory-full）；剔除权重/用户数据。
function Export-RtOfflinePackage {
    param([string[]]$Ids, [string]$DestDir, [object]$Manifest, [hashtable]$InstallState = $null, [switch]$WholeDir)
    if ($null -eq $Manifest) { $Manifest = Get-RtManifest }
    if ($null -eq $InstallState) { $InstallState = Get-RtInstallState }
    if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
    $entries = @()
    $skipped = @()
    $comps = @($Manifest.components)
    $kind = if ($WholeDir) { 'directory-full' } else { 'file-overlay' }
    foreach ($id in @($Ids)) {
        $comp = $comps | Where-Object { [string]$_.id -eq $id } | Select-Object -First 1
        if ($null -eq $comp) { $skipped += "$id：清单未登记"; continue }
        $installDir = [string]$comp.installDir
        $seen = @{}
        # 1) localPaths 显式登记文件。
        foreach ($lp in @($comp.localPaths)) {
            $relFull = [string]$lp.relPath
            $rel = Strip-RtRelPrefix $relFull $installDir
            $src = Get-RtLocalFilePath $relFull
            if (-not (Test-Path -LiteralPath $src)) { $skipped += "$id：文件缺失 $relFull"; continue }
            if ($seen.ContainsKey($rel)) { continue }
            $archivePath = Join-Path (Join-Path $id $installDir) $rel
            $dest = Join-Path $DestDir $archivePath
            $destParent = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destParent)) { New-Item -ItemType Directory -Path $destParent -Force | Out-Null }
            Copy-Item -LiteralPath $src -Destination $dest -Force
            $hash = Get-FileSha256Hex $dest
            $size = (Get-Item -LiteralPath $dest).Length
            $entries += [pscustomobject]@{ id = $id; packageKind = $kind; installDir = $installDir; relPath = $rel; archivePath = $archivePath; source = $src; sha256 = $hash; bytes = $size; category = [string]$comp.category }
            $seen[$rel] = $true
        }
        # 2) 整目录导出（可选）：按 installDir 递归，排除权重与用户数据；已登记路径去重。
        if ($WholeDir -and -not [string]::IsNullOrWhiteSpace($installDir)) {
            $srcDir = Get-RtLocalFilePath $installDir
            if (Test-Path -LiteralPath $srcDir) {
                $files = Get-ChildItem -LiteralPath $srcDir -Recurse -File -ErrorAction SilentlyContinue
                foreach ($f in $files) {
                    $skip = $false
                    foreach ($pat in $script:RtWeightExcludePatterns) { if ($f.Name -like $pat) { $skip = $true; break } }
                    if ($skip) { continue }
                    $rel = $f.FullName.Substring($srcDir.TrimEnd('\').Length + 1)
                    if ($seen.ContainsKey($rel)) { continue }
                    $archivePath = Join-Path (Join-Path $id $installDir) $rel
                    $dest = Join-Path $DestDir $archivePath
                    $destParent = Split-Path -Parent $dest
                    if (-not (Test-Path -LiteralPath $destParent)) { New-Item -ItemType Directory -Path $destParent -Force | Out-Null }
                    Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
                    $hash = Get-FileSha256Hex $dest
                    $size = $f.Length
                    $entries += [pscustomobject]@{ id = $id; packageKind = $kind; installDir = $installDir; relPath = $rel; archivePath = $archivePath; source = $f.FullName; sha256 = $hash; bytes = $size; category = [string]$comp.category }
                    $seen[$rel] = $true
                }
            }
        }
    }
    # 按组件 id 计算包指纹并写到条目，供导入时幂等判断。
    foreach ($g in ($entries | Group-Object id)) {
        $fp = Get-RtPackageFingerprint $g.Group
        foreach ($e in $g.Group) { Add-Member -InputObject $e -NotePropertyName fingerprint -NotePropertyValue $fp -Force }
    }
    $manifestOut = [pscustomobject]@{
        exportedAt = (Get-Date).ToString('s'); root = $DestDir
        entries = $entries; skipped = $skipped
        excludedNotes = '不导出数 GB 模型权重；不导出用户 Token/密钥；密钥仅引用环境变量或安全输入。'
    }
    $manifestPath = Join-Path $DestDir 'offline-manifest.json'
    ($manifestOut | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    return [pscustomobject]@{ Ok = $true; ManifestPath = $manifestPath; Entries = $entries; Skipped = $skipped }
}

# 离线清单校验：archivePath 与 relPath 均拒绝穿越/绝对/UNC；物理路径必须在离线包目录内；逐文件比对哈希与字节。
function Test-RtOfflineManifest {
    param([string]$OfflineDir)
    $manifestPath = Join-Path $OfflineDir 'offline-manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath)) { return [pscustomobject]@{ Ok = $false; Missing = @('offline-manifest.json'); Mismatches = @(); Traversal = @() } }
    $man = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $missing = @(); $mismatches = @(); $traversal = @()
    $rootFull = [IO.Path]::GetFullPath($OfflineDir).TrimEnd('\')
    foreach ($e in @($man.entries)) {
        $arc = [string]$e.archivePath
        $rel = [string]$e.relPath
        if (-not (Test-RtArchiveEntrySafe $arc) -or -not (Test-RtArchiveEntrySafe $rel)) { $traversal += $arc; continue }
        $file = Join-Path $OfflineDir $arc
        $fileFull = [IO.Path]::GetFullPath($file)
        if (-not $fileFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) { $traversal += $arc; continue }
        if (-not (Test-Path -LiteralPath $file)) { $missing += $arc; continue }
        $actual = Get-FileSha256Hex $file
        if ($actual -ne [string]$e.sha256) { $mismatches += $arc }
        $size = (Get-Item -LiteralPath $file).Length
        if ($size -ne [int64]$e.bytes) { $mismatches += $arc + '（大小不符）' }
    }
    $ok = ($missing.Count -eq 0 -and $mismatches.Count -eq 0 -and $traversal.Count -eq 0)
    return [pscustomobject]@{ Ok = $ok; Missing = $missing; Mismatches = $mismatches; Traversal = $traversal; Manifest = $man }
}

# 零散文件覆盖安装（file-overlay）：逐文件合并覆盖到现有 installDir，保留未被列出的其他文件；
# 覆盖前把旧文件复制到时间戳备份目录；任一文件失败按备份回滚本次覆盖。不删除旧引擎目录。
function Install-RtOverlayFiles {
    param(
        [object[]]$Entries, [string]$OfflineDir, [string]$TargetDir,
        [hashtable]$InstallState, [string]$Id, [string]$BackupRoot = ''
    )
    if ([string]::IsNullOrWhiteSpace($BackupRoot)) { $BackupRoot = Join-Path (Join-Path $script:RtProjectRoot '配置备份') 'runtime-import-overlay' }
    $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupDir = Join-Path $BackupRoot ($Id + '-' + $ts)
    $existed = Test-Path -LiteralPath $TargetDir
    if (-not $existed) { New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null }
    $copied = @(); $hashes = @{}
    try {
        foreach ($e in $Entries) {
            $dest = Resolve-RtSafeChildPath $TargetDir ([string]$e.relPath)
            $destParent = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destParent)) { New-Item -ItemType Directory -Path $destParent -Force | Out-Null }
            $src = Join-Path $OfflineDir ([string]$e.archivePath)
            if (Test-Path -LiteralPath $dest) {
                $oldBackup = Join-Path $backupDir ([string]$e.relPath)
                $oldParent = Split-Path -Parent $oldBackup
                if (-not (Test-Path -LiteralPath $oldParent)) { New-Item -ItemType Directory -Path $oldParent -Force | Out-Null }
                Copy-Item -LiteralPath $dest -Destination $oldBackup -Force
            }
            Copy-Item -LiteralPath $src -Destination $dest -Force
            $h = Get-FileSha256Hex $dest
            if ($h -ne [string]$e.sha256 -or (Get-Item -LiteralPath $dest).Length -ne [int64]$e.bytes) { throw "离线条目校验失败：$($e.archivePath)" }
            $hashes[[string]$e.relPath] = $h
            $copied += $dest
        }
        $status = if ($existed) { 'installed-local' } else { 'partial' }
        $record = [pscustomobject]@{
            id = $Id; version = ''; targetDir = $TargetDir; fileHashes = $hashes
            installedAt = (Get-Date).ToString('s'); logPath = ''; status = $status
            errorCategory = ''; reason = ''; backupDir = $backupDir
        }
        Set-RtInstallRecord $InstallState $Id $record
        Save-RtInstallState $InstallState
        return [pscustomobject]@{ Ok = $true; Action = 'overlay'; TargetDir = $TargetDir; Status = $status; BackupDir = $backupDir }
    } catch {
        # 回滚：有备份的旧文件还原；无备份的新增文件删除。
        foreach ($d in $copied) {
            $rel = [string]$d.Substring($TargetDir.TrimEnd('\').Length + 1)
            $oldBackup = Join-Path $backupDir $rel
            if (Test-Path -LiteralPath $oldBackup) { Copy-Item -LiteralPath $oldBackup -Destination $d -Force }
            elseif (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Force }
        }
        $record = [pscustomobject]@{
            id = $Id; version = ''; targetDir = $TargetDir; fileHashes = @{}
            installedAt = (Get-Date).ToString('s'); logPath = ''; status = 'failed'
            errorCategory = 'extract'; reason = [string]$_.Exception.Message
        }
        Set-RtInstallRecord $InstallState $Id $record
        Save-RtInstallState $InstallState
        return [pscustomobject]@{ Ok = $false; Category = 'extract'; Stage = 'overlay'; Reason = [string]$_.Exception.Message; TargetDir = $TargetDir }
    }
}

# 导入：校验通过后按组件 installDir 映射；整目录包走暂存→原子替换，零散文件包走合并覆盖+备份回滚。
function Import-RtOfflinePackage {
    param([string]$OfflineDir, [hashtable]$InstallState, [string]$TargetRoot = '', [string]$BackupRoot = '')
    if ([string]::IsNullOrWhiteSpace($BackupRoot)) { $BackupRoot = Join-Path (Join-Path $script:RtProjectRoot '配置备份') 'runtime-import-overlay' }
    $check = Test-RtOfflineManifest $OfflineDir
    if (-not $check.Ok) {
        return [pscustomobject]@{ Ok = $false; Category = 'hash'; Stage = 'verify'; Reason = '离线包校验未通过：缺失 ' + ($check.Missing -join '、') + '；不符 ' + ($check.Mismatches -join '、') + '；穿越 ' + ($check.Traversal -join '、') }
    }
    if ([string]::IsNullOrWhiteSpace($TargetRoot)) { $TargetRoot = $script:RtProjectRoot }
    $results = @()
    $byId = @{}
    foreach ($e in @($check.Manifest.entries)) {
        $id = [string]$e.id
        if (-not $byId.ContainsKey($id)) { $byId[$id] = @() }
        $byId[$id] += $e
    }
    foreach ($id in $byId.Keys) {
        $entries = $byId[$id]
        $installDir = [string]$entries[0].installDir
        $targetDir = if ([string]::IsNullOrWhiteSpace($installDir)) { Join-Path $TargetRoot ("runtime-" + $id) } else { Resolve-RtSafeChildPath $TargetRoot $installDir }
        $kind = [string]$entries[0].packageKind
        if ([string]::IsNullOrWhiteSpace($kind)) { $kind = 'file-overlay' }
        # 逐条目再次校验 relPath 安全并限定在目标根内。
        foreach ($e in $entries) {
            Resolve-RtSafeChildPath $targetDir ([string]$e.relPath) | Out-Null
        }
        if ($kind -eq 'directory-full') {
            # 整目录包：先复制到暂存，核对文件数/总字节与清单一致，再原子替换。
            $staging = $targetDir + ".staging-import"
            if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
            New-Item -ItemType Directory -Path $staging -Force | Out-Null
            $stagedBytes = 0; $stagedCount = 0
            foreach ($e in $entries) {
                $src = Join-Path $OfflineDir ([string]$e.archivePath)
                $dest = Resolve-RtSafeChildPath $staging ([string]$e.relPath)
                Copy-Item -LiteralPath $src -Destination $dest -Force
                $h = Get-FileSha256Hex $dest
                if ($h -ne [string]$e.sha256 -or (Get-Item -LiteralPath $dest).Length -ne [int64]$e.bytes) { throw "离线条目校验失败：$($e.archivePath)" }
                $stagedBytes += (Get-Item -LiteralPath $dest).Length; $stagedCount++
            }
            $manifestBytes = (@($entries | ForEach-Object { [int64]$_.bytes }) | Measure-Object -Sum).Sum
            if ($stagedCount -ne $entries.Count -or $stagedBytes -ne $manifestBytes) {
                throw "整目录包文件数/字节与清单不符：$stagedCount/$stagedBytes"
            }
            $fp = Get-RtPackageFingerprint $entries
            $r = Install-RtComponentAtomic -Id $id -SourceDir $staging -TargetDir $targetDir -State $InstallState -LogPath '' -ExpectedFingerprint $fp
            $results += $r
            if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
        } else {
            $r = Install-RtOverlayFiles -Entries $entries -OfflineDir $OfflineDir -TargetDir $targetDir -InstallState $InstallState -Id $id -BackupRoot $BackupRoot
            $results += $r
        }
    }
    $failed = @($results | Where-Object { -not $_.Ok })
    return [pscustomobject]@{ Ok = ($failed.Count -eq 0); Results = $results; Failed = $failed }
}

# ---------------------------------------------------------------------------
# UI 动作映射（不做真实 GUI 点击；只输出可被界面调用的动作描述与目标）
# ---------------------------------------------------------------------------

function Get-RtUIActions {
    param([object]$Plan)
    $actions = @()
    if ($null -eq $Plan) {
        $actions += [pscustomobject]@{ Id = 'retry'; Label = '重试检测'; Action = 'retry-detect'; Target = ''; RequiresConfirm = $false; Status = 'script-only' }
        return $actions
    }
    if ([bool]$Plan.BlockLaunch) {
        $actions += [pscustomobject]@{ Id = 'repair'; Label = '一键修复 / 查看阻塞原因'; Action = 'repair-plan'; Target = [string]$Plan.NextStep; RequiresConfirm = $false; Status = 'script-only' }
    } elseif (-not [bool]$Plan.Ready) {
        $actions += [pscustomobject]@{ Id = 'retry'; Label = '重试启动'; Action = 'retry-launch'; Target = [string]$Plan.NextStep; RequiresConfirm = $false; Status = 'script-only' }
    } else {
        $actions += [pscustomobject]@{ Id = 'load'; Label = '一键加载'; Action = 'launch'; Target = [string]$Plan.NextStep; RequiresConfirm = $false; Status = 'script-only' }
    }
    $actions += [pscustomobject]@{ Id = 'import-offline'; Label = '选择离线包'; Action = 'import-offline'; Target = ''; RequiresConfirm = $true; Status = 'script-only' }
    $actions += [pscustomobject]@{ Id = 'open-log'; Label = '打开日志'; Action = 'open-log'; Target = ''; RequiresConfirm = $false; Status = 'script-only' }
    $actions += [pscustomobject]@{ Id = 'advanced'; Label = '高级参数'; Action = 'show-advanced'; Target = ''; RequiresConfirm = $false; Status = 'script-only' }
    return $actions
}

function Format-RtQueueSummary {
    param([object]$RepairPlan)
    if ($null -eq $RepairPlan) { return '无任务计划。' }
    $s = $RepairPlan.Summary
    $lines = @()
    $lines += "任务共 $($s.TaskCount) 项（必需 $($s.RequiredCount) / 可选 $($s.OptionalCount)）"
    if ([bool]$s.BlockLaunch) { $lines += '状态：结构性阻塞，未进入启动；' + [string]$s.Warning }
    elseif (-not [string]::IsNullOrWhiteSpace($s.Warning)) { $lines += '警告：' + [string]$s.Warning }
    foreach ($t in @($RepairPlan.Tasks)) {
        $scopeMark = $(if ($t.Scope -eq 'required') { '[必需]' } else { '[可选]' })
        $lines += "$scopeMark $($t.Id)：$($t.Title)"
    }
    return ($lines -join "`r`n")
}
