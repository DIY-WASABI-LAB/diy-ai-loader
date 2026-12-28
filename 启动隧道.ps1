# 手机/外网访问本机推理服务的隧道启动器（出站模式，不需要公网入站）
# 用法：右键“使用 PowerShell 运行”，或 powershell -ExecutionPolicy Bypass -File 启动隧道.ps1
#
# C-08 加固：
# 1) 隧道进程与本脚本同生命周期：脚本退出/被中断时连带回收 cloudflared，不留下驻留公网入口；
# 2) 端口占用判定按 netstat 本地地址列末尾端口精确匹配，不用 ":端口" 子串；
# 3) 对外暴露要求非默认密钥：密钥取环境变量 TUNNEL_API_KEY 或装载器 ini 的 API密钥，
#    为空或弱默认值 local-ai-key 时拦截，需显式 -AllowWeakKey 才放行。
# R5-W4-N06：不再硬编码任何绝对路径；cloudflared / 日志 / ini 一律按
#    本脚本所在目录（装载器根目录）相对定位；启动前复核目标端口确实监听在本机回环上、
#    属本机进程（避免目录迁移/换盘后把错误目标暴露到公网）。
# R5-W4-N07：tunnel.log 按大小/份数轮转保留，不再启动即清空历史排障痕迹。
param(
    [int]$Port = 1234,
    [switch]$AllowWeakKey,
    [switch]$AllowUpstreamNotReady,
    [switch]$AllowTunnelTrustBoundaryRisk
)
$ErrorActionPreference = 'Stop'

# 相对定位基准：优先 $PSScriptRoot；脚本被以异常方式调起时退回脚本文件所在目录。
$scriptRoot = $PSScriptRoot
if (-not $scriptRoot) {
    $scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$ini = Join-Path $scriptRoot '装载器设置.ini'

# 20261215 修复（P1）：cloudflared 多候选定位，不再写死 ..\tools\cloudflared；
# 依次尝试：环境变量 TUNNEL_CLOUDFLARED → 脚本根目录 tools\cloudflared → 上级目录 tools → 上两级目录 tools
# → 脚本根目录裸名 → ini 键 隧道CLOUDFLARED → PATH 命令 → WinGet 链接目录；取第一个存在的。
$exe = $null
$candidates = @(
    [string]$env:TUNNEL_CLOUDFLARED,
    (Join-Path $scriptRoot 'tools\cloudflared\cloudflared.exe'),
    (Join-Path $scriptRoot '..\tools\cloudflared\cloudflared.exe'),
    (Join-Path $scriptRoot '..\..\tools\cloudflared\cloudflared.exe'),
    (Join-Path $scriptRoot 'cloudflared.exe')
)
try {
    $line = Get-Content -LiteralPath $ini -Encoding UTF8 | Where-Object { $_ -match '^隧道CLOUDFLARED=' } | Select-Object -First 1
    if ($line) { $candidates += (($line -replace '^隧道CLOUDFLARED=', '').Trim()) }
} catch {}
$cmd = Get-Command cloudflared.exe -ErrorAction SilentlyContinue
if ($cmd) { $candidates += $cmd.Source }
if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\cloudflared.exe') }
foreach ($cand in $candidates) {
    if (-not [string]::IsNullOrWhiteSpace($cand) -and (Test-Path -LiteralPath $cand)) { $exe = $cand; break }
}

# 20261215 修复（P1）：日志目录优先 cloudflared.exe 所在目录；不可写则回落到脚本根目录 logs（不存在即创建）。
$logDir = ''
if ($exe) { $logDir = Split-Path -Parent $exe }
if (-not $logDir) { $logDir = Join-Path $scriptRoot 'logs' }
try {
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
    $probe = Join-Path $logDir ('.write-probe-' + [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($probe, 'x'); Remove-Item -LiteralPath $probe -Force
} catch {
    $logDir = Join-Path $scriptRoot 'logs'
    try { New-Item -ItemType Directory -Force -Path $logDir | Out-Null } catch {}
}
$log = Join-Path $logDir 'tunnel.log'

# R6-D-04：系统命令经 SystemDirectory 全路径解析，找不到即报错，不回退裸名（与主 PS1 Get-SysExe 口径对齐）。
function Get-SysExe([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { throw '系统命令名为空' }
    $p = Join-Path ([Environment]::SystemDirectory) $name
    if (Test-Path -LiteralPath $p) { return $p }
    throw ('系统命令不存在：' + $p)
}

if (-not $exe) {
    Write-Host "找不到 cloudflared.exe：已尝试环境变量 TUNNEL_CLOUDFLARED、脚本根目录 tools\cloudflared、上级目录 tools、PATH 与 WinGet 链接目录。" -ForegroundColor Red
    Write-Host "处理：把 cloudflared.exe 放到 $scriptRoot\tools\cloudflared\，或设环境变量 TUNNEL_CLOUDFLARED 指向它。" -ForegroundColor Red
    exit 1
}

# 20261215 修复（P2）：与主 PS1 同一口径——ini 里 API密钥 可能是 dpapi: 密封值；这里负责解密，
# 否则隧道会把 dpapi:xxx 当密钥用。dpapi: 解密失败回退空串并告警；plain: 去前缀；无前缀按明文读（老配置兼容）。
function Unprotect-TunnelKey([string]$s) {
    if (-not $s) { return '' }
    if ($s.StartsWith('dpapi:')) {
        try {
            Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
            $enc = [Convert]::FromBase64String($s.Substring(6))
            $bytes = [Security.Cryptography.ProtectedData]::Unprotect($enc, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
            return [Text.Encoding]::UTF8.GetString($bytes)
        } catch {
            Write-Host '警告：API密钥 DPAPI 解密失败，已按空凭证降级，请重新填写密钥。' -ForegroundColor Yellow
            return ''
        }
    }
    if ($s.StartsWith('plain:')) { return $s.Substring(6) }
    return $s
}

# C-08 / D1：密钥优先环境变量，其次装载器 ini；为空即拦截。本机不预置任何静态/弱占位密钥，
# 也不接受历史遗留的弱占位值（本地不留兼容分支）。
$tunnelKey = [string]$env:TUNNEL_API_KEY
if (-not $tunnelKey) {
    try {
        $line = Get-Content -LiteralPath $ini -Encoding UTF8 | Where-Object { $_ -match '^API密钥=' } | Select-Object -First 1
        if ($line) { $tunnelKey = Unprotect-TunnelKey (($line -replace '^API密钥=', '').Trim()) }
    } catch {}
}
if ([string]::IsNullOrWhiteSpace($tunnelKey)) {
    if (-not $AllowWeakKey) {
        Write-Host "安全拦截：未配置 API 密钥。请设置环境变量 TUNNEL_API_KEY，或在装载器里填写密钥；确需放行请加 -AllowWeakKey 显式确认。" -ForegroundColor Red
        pause; exit 1
    }
}

# 上游鉴权是否可确认：非空且不在弱占位值清单内。空/弱值在信任边界闸门里仍按未确认处理。
$weakKeyList = @('local-ai-key')
$authVerified = (-not [string]::IsNullOrWhiteSpace($tunnelKey)) -and ($weakKeyList -notcontains $tunnelKey.Trim().ToLowerInvariant())

# 检查端口是否在监听（C-08：本地地址列末尾端口精确匹配；R5-W4-N06：必须是回环地址上的本机进程）
$listen = $false
$wildcardBind = $false
try {
    foreach ($ln in (& (Get-SysExe 'netstat.exe') -ano)) {
        if ($ln -notmatch 'LISTENING') { continue }
        $c = @($ln.Trim() -split '\s+' | Where-Object { $_ })
        if ($c.Count -ge 5 -and $c[1] -match ':(\d{1,5})$' -and [int]$Matches[1] -eq $Port) {
            $listen = $true
            $bindAddr = $c[1].Substring(0, $c[1].LastIndexOf(':'))
            $ownerPid = 0
            [void][int]::TryParse($c[4], [ref]$ownerPid)
            # R6-D-03：回环守卫拆三类：纯回环放行；通配绑定（0.0.0.0/[::]）单独标注「全网卡可达，非纯回环」，
            # 暂不拦截（现有本机桥接/组网桥接可能依赖该绑定形态），列为设计口径观察项；其余外部地址拦截。
            if ($bindAddr -match '^(127\.0\.0\.\d+|\[?::1\]?)$') {
                # 纯回环：可接受
            } elseif ($bindAddr -match '^(0\.0\.0\.0|\[?::\]?)$') {
                $wildcardBind = $true
                Write-Host "提示：端口 $Port 监听在通配地址 $bindAddr（全网卡可达，非纯回环）；隧道出站时局域网侧也可直连引擎，请留意暴露面。" -ForegroundColor Yellow
            } else {
                Write-Host "安全拦截：端口 $Port 监听在外部地址 $bindAddr（非回环）。隧道只应转发本机回环上的引擎，请先核对引擎监听地址。" -ForegroundColor Red
                pause; exit 1
            }
            # 复核占用进程确属本机（能解析出进程即可；解析不到仅提示，不阻断本机排障）。
            if ($ownerPid -gt 0) {
                try {
                    $owner = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
                    if ($owner) { Write-Host "端口 $Port 由本机进程 $($owner.ProcessName)（PID $ownerPid）监听。" -ForegroundColor DarkGray }
                } catch {}
            }
            break
        }
    }
} catch {}
if (-not $listen) {
    # L-127：上游未就绪前不暴露公网隧道。默认拦截退出；显式 -AllowUpstreamNotReady 才放行。
    if (-not $AllowUpstreamNotReady) {
        Write-Host "安全拦截：$Port 端口没有在监听。上游未就绪前不建立公网隧道；请先在装载器里点『装载并切换』，或加 -AllowUpstreamNotReady 显式放行。" -ForegroundColor Red
        pause; exit 1
    }
    Write-Host "警告：$Port 端口没有在监听，已按 -AllowUpstreamNotReady 放行" -ForegroundColor Yellow
}

# 信任边界风险闸门（安全 P1-2/P2-5）：通配绑定或上游鉴权无法确认时，非交互默认拒绝；
# 交互场景需明确输入 YES。确需放行须显式 -AllowTunnelTrustBoundaryRisk。不猜隧道凭据、不改 cloudflared 部署。
$trustRisk = @()
if ($wildcardBind) { $trustRisk += '目标端口监听在通配地址（全网卡可达，非纯回环）' }
if (-not $authVerified) { $trustRisk += '上游鉴权未确认（隧道密钥为空或弱占位值）' }
if ($trustRisk.Count -gt 0 -and -not $AllowTunnelTrustBoundaryRisk) {
    Write-Host '【信任边界风险闸门】检测到以下需要人工确认的暴露面：' -ForegroundColor Red
    foreach ($r in $trustRisk) { Write-Host (' - ' + $r) -ForegroundColor Red }
    if (-not [Environment]::UserInteractive) {
        Write-Host '非交互环境默认拒绝启动；如确需放行，请显式加参数 -AllowTunnelTrustBoundaryRisk。' -ForegroundColor Red
        exit 1
    }
    $ans = Read-Host '确认仍要建立公网隧道？输入 YES 继续，其它输入取消'
    if ($ans -ne 'YES') { Write-Host '已取消。' -ForegroundColor Yellow; exit 1 }
}

# R5-W4-N07：日志轮转——不再启动即清空；超过 2MB 或超过 7 天则滚动保留，最多 3 份。
function Rotate-TunnelLog([string]$logPath) {
    try {
        if (-not (Test-Path -LiteralPath $logPath)) { return }
        $fi = Get-Item -LiteralPath $logPath -ErrorAction SilentlyContinue
        $stale = $false
        if ($fi) {
            if ($fi.Length -gt 2MB) { $stale = $true }
            if (((Get-Date) - $fi.LastWriteTime).TotalDays -gt 7) { $stale = $true }
        }
        if (-not $stale) { return }
        for ($i = 3; $i -ge 1; $i--) {
            $older = "$logPath.$i"
            $newer = "$logPath.$($i - 1)"
            if ($i -eq 1) { $newer = $logPath }
            if (Test-Path -LiteralPath $older) { Remove-Item -LiteralPath $older -Force -ErrorAction SilentlyContinue }
            if ($i -gt 1 -and (Test-Path -LiteralPath $newer)) {
                Move-Item -LiteralPath $newer -Destination $older -Force -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $logPath) { Move-Item -LiteralPath $logPath -Destination "$logPath.1" -Force -ErrorAction SilentlyContinue }
    } catch {}
}
Rotate-TunnelLog $log

Write-Host "正在建立隧道，请稍候……" -ForegroundColor Cyan

$p = Start-Process -FilePath $exe -ArgumentList @(
    'tunnel', '--url', "http://127.0.0.1:$Port", '--no-autoupdate',
    '--protocol', 'http2', '--logfile', $log, '--loglevel', 'info'
) -PassThru -WindowStyle Hidden

try {
    $url = $null
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Seconds 1
        if (Test-Path $log) {
            $m = Select-String -Path $log -Pattern 'https://[a-z0-9-]+\.trycloudflare\.com' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($m) { $url = [regex]::Match($m.Line, 'https://[a-z0-9-]+\.trycloudflare\.com').Value; break }
        }
    }

    if (-not $url) {
        Write-Host "隧道没有拿到地址，检查网络或看日志：$log" -ForegroundColor Red
        pause; exit 1
    }

    Write-Host ""
    Write-Host "公网地址已就绪：" -ForegroundColor Green
    Write-Host "  $url" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "手机/客户端填写：" -ForegroundColor Green
    Write-Host "  Base URL : $url/v1"
    $tkShow = if ($tunnelKey.Length -le 6) { '****' } else { $tunnelKey.Substring(0,4) + '****' + $tunnelKey.Substring($tunnelKey.Length - 2) }
    Write-Host "  API Key  : $tkShow"
    Write-Host ""
    Write-Host "手机浏览器自检：$url/health  应显示 status=ok"
    Write-Host ""
    Write-Host "这个窗口别关，关掉隧道就断了。进程 PID = $($p.Id)"
    Write-Host "（快速隧道地址每次重启都会变；要固定地址需要绑域名做 named tunnel）"
    pause
} finally {
    # C-08：无论正常退出还是被中断，连带回收隧道进程，避免公网入口残留。
    try {
        if ($p -and -not $p.HasExited) {
            try { $tk = Get-SysExe 'taskkill.exe'; & $tk /PID $p.Id /T /F 2>$null | Out-Null } catch {}
            if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        }
    } catch {}
}
