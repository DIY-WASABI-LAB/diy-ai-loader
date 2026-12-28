# ---------- 本地书库控制器（原独立「本地书库.exe」面板并入装载器，作为独立页） ----------
# 端口口径与 serve.py / 原 Runner.cs 一致：环境变量 OFFLINE_LIB_PORT > 库根 ini「端口」> 默认 8765
$script:LibServerProc = $null
$script:LibUpdateProc = $null
$script:LibProcessJob = [IntPtr]::Zero
# 本装载器登记在册的书库进程树根 PID（label -> pid）：启动拉起的 serve.py / daily_update.py、
# 以及本任接管的旧正式实例都记入这里；退出收尾时优先按这个集合逐棵 tree-kill，不依赖归属闸门反查。
$script:LibOwnedPids = @{}
$script:LibChecking  = $false
$script:LibStarting  = $false
$script:LibNextRefresh = [DateTime]::MinValue

function Get-LibEffectivePort {
    $n = 0
    try {
        $envv = [string]$env:OFFLINE_LIB_PORT
        if ($envv.Trim() -and [int]::TryParse($envv.Trim(), [ref]$n) -and $n -ge 1 -and $n -le 65535) { return $n }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $p = Get-LibPort
    if ($p -ge 1) { return $p }
    return 8765
}
function Get-LibBaseUrl    { return 'http://127.0.0.1:' + (Get-LibEffectivePort).ToString() }
function Get-LibHomeUrl    { return (Get-LibBaseUrl) + '/site/index.html' }
function Get-LibAdminUrl   { return (Get-LibBaseUrl) + '/site/admin.html' }

# 槽位4 Hub 的回环地址：书库由装载器拉起时通过 DIYAI_HUB_BASE_URL 显式拿到当前端口，
# 不依赖书库猜默认 1237；Get-SlotPortOf 同时兼容根 ini 端口4 与旧槽位 ini。
function Get-HubLoopbackPort {
    $hp = 1237
    try {
        if ($script:Slots -and $script:Slots.Count -ge 4 -and $script:Slots[3]) {
            $hp = [int](Get-SlotPortOf $script:Slots[3])
        } else {
            $hp = [int](Get-SlotPortDefault 4)
        }
    } catch { $hp = 1237 }
    if ($hp -lt 1 -or $hp -gt 65535) { $hp = 1237 }
    return $hp
}
function Get-HubLoopbackBaseUrl { return ('http://127.0.0.1:' + (Get-HubLoopbackPort).ToString()) }

# 端口是否真的在监听：250ms 内连不上就当没开。
# 20261212 修：Windows 上对已关闭端口发 HttpWebRequest 要等约 2 秒才抛异常（实测 5 次共 10.2 秒），
# 而 lib-req 是在 WebView2 消息回调里同步处理的（UI 线程），一页要发十几个 /lib/site 请求，
# 服务没起来时就是 2 秒 × N 的全窗假死。先做一次 TCP 探测，把这条路径压到 250ms 以内。
# 20261217 修：loopback 双地址都探——服务只绑 IPv4 时走 127.0.0.1；localhost 在本机解析为
# 127.0.0.1 + ::1，先试 IPv4 再试主机名，避免 ::1 不可达把在跑的服务误判成未启动。
function Test-LibPortOpen([int]$port) {
    if ($port -lt 1) { return $false }
    foreach ($host0 in @('127.0.0.1', 'localhost')) {
        $c = $null
        try {
            $c = New-Object Net.Sockets.TcpClient
            $ar = $c.BeginConnect($host0, $port, $null, $null)
            if (-not $ar.AsyncWaitHandle.WaitOne(250)) { continue }
            $c.EndConnect($ar)
            return $true
        } catch { continue } finally { try { if ($c) { $c.Close() } } catch {} }
    }
    return $false
}

# 健康探测候选地址：127.0.0.1 优先，localhost 回退，再取 netstat 实际绑定的非通配地址。
# 服务只绑 IPv4 时 [::1] 不可达；任一回环地址成功即视为活，不要求所有地址都通。
function Get-LibHealthHosts {
    $list = New-Object System.Collections.Generic.List[string]
    $list.Add('127.0.0.1'); $list.Add('localhost')
    try {
        $port0 = [int](Get-LibEffectivePort)
        foreach ($ln in (& (Get-SysExe 'netstat.exe') -ano -p tcp)) {
            if ($ln -notmatch 'LISTENING') { continue }
            $parts = @($ln.Trim() -split '\s+' | Where-Object { $_ })
            if ($parts.Count -lt 5) { continue }
            $local = [string]$parts[1]
            if ($local -match ':(\d{1,5})$' -and [int]$Matches[1] -eq $port0) {
                $addr = $local -replace ':\d{1,5}$', ''
                if ($addr -and $addr -ne '0.0.0.0' -and $addr -ne '::') {
                    if (-not $list.Contains($addr)) { $list.Add($addr) }
                }
            }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $list
}

# 健康响应判定：HTTP 200 且 body 语义为活。
# 兼容旧字段：ok=true / alive=true / running=true / status ∈ ok,online,ready,up；
# body 为空或字段缺失时按 200 保守判活（对齐旧 serve.py 只回状态码、不带索引计数的口径）。
function Test-LibHealthBody([string]$body) {
    if ([string]::IsNullOrWhiteSpace($body)) { return $true }
    try {
        $j = $body | ConvertFrom-Json
        if ($null -ne $j.ok) { return [bool]$j.ok }
        if ($null -ne $j.alive) { return [bool]$j.alive }
        if ($null -ne $j.running) { return [bool]$j.running }
        $st = [string]$j.status
        if ($st) { return ($st.ToLowerInvariant() -in @('ok', 'online', 'ready', 'up')) }
        return $true
    } catch { return $true }
}

# 健康探测：1500ms 超时，不走系统代理；不通一律返回 $false，不抛异常。
# 20261217 修：存活口径 = TCP 已监听，或任一回环地址 /api/health 返回 200 且语义为活；
# 归属校验（formal/foreign/unknown）只作为处置备注写入 $script:LibOwnerStatus，
# 不再作为进程存活前提——admin 登录、Hub 1237、预热 ready 都不参与存活判定。
function Test-LibHealth {
    $port0 = [int](Get-LibEffectivePort)
    $info = Get-LibOwnerProcessInfo $port0
    $script:LibOwnerStatus = $info
    $tcpUp = Test-LibPortOpen $port0
    foreach ($host0 in (Get-LibHealthHosts)) {
        try {
            $url = 'http://' + $host0 + ':' + $port0.ToString() + '/api/health'
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.Method = 'GET'
            try { $req.Proxy = $null } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $req.Timeout = 1500; $req.ReadWriteTimeout = 1500
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            $body = ''
            try { $sr = New-Object IO.StreamReader($resp.GetResponseStream()); $body = $sr.ReadToEnd() } catch { }
            $resp.Close()
            if ($code -eq 200 -and (Test-LibHealthBody $body)) { return $true }
        } catch { continue }
    }
    return $tcpUp
}

# 端口监听者 PID：netstat 扫 LISTENING 行最后一列（可指定端口，供归属校验复用）
function Get-PortOwnerPidNumber([int]$Port) {
    # C-04/C-26：netstat 按列结构化解析（Proto/Local/Foreign/State/PID），
    # 只在「本地地址」列末尾做端口精确匹配，避免 :8765 子串命中 :18765 等邻近端口；IPv6 带方括号也不错位。
    try {
        $out = & (Get-SysExe 'netstat.exe') -ano -p tcp
        foreach ($ln in ($out -split "`r?`n")) {
            if ($ln -notmatch 'LISTENING') { continue }
            $parts = @($ln.Trim() -split '\s+' | Where-Object { $_ })
            if ($parts.Count -lt 5) { continue }
            $local = [string]$parts[1]
            $portInLocal = 0
            if ($local -match ':(\d{1,5})$') { $portInLocal = [int]$Matches[1] }
            if ($portInLocal -ne $Port) { continue }
            $pid0 = 0
            if ([int]::TryParse($parts[$parts.Count - 1], [ref]$pid0)) { return $pid0 }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return 0
}
function Get-LibPortPid { return (Get-PortOwnerPidNumber ([int](Get-LibEffectivePort))) }

# 8765 归属校验（功能 P1-1）：端口 PID → Win32_Process 命令行 → 正式书库根。
# Status: formal=本实例正式书库；foreign=其他实例/测试版/非本书库根；unknown=命令行取不到；none=无监听。
# 只读查询，不杀进程、不停服务、不重复拉起。
$script:LibOwnerStatus = [pscustomobject]@{ Status='unknown'; Pid=0; CommandLine=''; Note='' }
function Get-LibOwnerProcessInfo {
    param([int]$Port)
    $pid0 = Get-PortOwnerPidNumber $Port
    if ($pid0 -le 0) {
        return [pscustomobject]@{ Status='none'; Pid=0; CommandLine=''; Note='端口无监听' }
    }
    $cmdLine = ''
    try {
        $pr = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $pid0) -ErrorAction Stop
        if ($pr) { $cmdLine = [string]$pr.CommandLine }
    } catch { $cmdLine = $null }
    if ([string]::IsNullOrWhiteSpace($cmdLine)) {
        return [pscustomobject]@{ Status='unknown'; Pid=$pid0; CommandLine=''; Note='进程命令行取不到，无法确认归属' }
    }
    $formalRoots = New-Object System.Collections.Generic.List[string]
    try { $lr = Get-LibRoot; if (-not [string]::IsNullOrWhiteSpace($lr)) { $formalRoots.Add([IO.Path]::GetFullPath($lr).TrimEnd('\').ToLowerInvariant()) } } catch { }
    $formalRoots.Add([IO.Path]::GetFullPath((Join-Path $script:AppDir '本地书库')).TrimEnd('\').ToLowerInvariant())
    $clLow = $cmdLine.ToLowerInvariant()
    foreach ($r in $formalRoots) {
        if (-not [string]::IsNullOrWhiteSpace($r) -and $clLow.Contains($r)) {
            return [pscustomobject]@{ Status='formal'; Pid=$pid0; CommandLine=$cmdLine; Note='归属正式书库' }
        }
    }
    # 20261217 补：相对路径启动（scripts\serve.py，命令行不带书库根全路径）的兜底识别——
    # 自带 runtime\python 且命令行跑 serve.py / daily_update.py，也归正式书库；
    # 命令行里只有 python.exe 而无脚本名时仍按 unknown 处理，不据此误杀。
    try {
        $appDirLow = [IO.Path]::GetFullPath($script:AppDir).TrimEnd('\').ToLowerInvariant()
        if ($appDirLow -and $clLow.Contains($appDirLow) -and ($clLow -match 'serve\.py|daily_update\.py')) {
            return [pscustomobject]@{ Status='formal'; Pid=$pid0; CommandLine=$cmdLine; Note='归属正式书库（自带 runtime Python + 书库脚本）' }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return [pscustomobject]@{ Status='foreign'; Pid=$pid0; CommandLine=$cmdLine; Note='端口被其他实例占用（非本书库根）' }
}

# 找 Python：R7-D-N05 优先固定安装目录/常见安装位顺序枚举，再回退 PATH 枚举；
# Authenticode 签名/哈希验签属本地权限机制（同 N20 卡点），本轮只注释标注依赖、不实施验签。
function Find-LibPython {
    # 0) 优先使用程序目录内自带的内嵌 Python（runtime\python）：目标机没装 Python 也能起书库/TTS 服务。
    $bundled = Join-Path $script:AppDir 'runtime\python'
    foreach ($nm in @('pythonw.exe', 'python.exe')) {
        $cand = Join-Path $bundled $nm
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    # 1) 常见安装根与 3.10~3.14 多个版本（Program Files + 用户目录），优先 pythonw，退回 python.exe。
    $roots = @()
    $roots += 'C:\Program Files'
    $roots += 'C:\Program Files (x86)'
    $localPy = [IO.Path]::Combine([string]$env:LOCALAPPDATA, 'Programs', 'Python')
    if ($localPy) { $roots += $localPy }
    foreach ($root in $roots) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        foreach ($ver in @('Python314', 'Python313', 'Python312', 'Python311', 'Python310')) {
            foreach ($nm in @('pythonw.exe', 'python.exe')) {
                $cand = Join-Path (Join-Path $root $ver) $nm
                if (Test-Path -LiteralPath $cand) { return $cand }
            }
        }
    }
    # 2) 回退 PATH 枚举 pyw/pythonw/py/python。
    $names = @('pyw.exe', 'pythonw.exe', 'py.exe', 'python.exe')
    $path = [string]$env:PATH
    foreach ($nm in $names) {
        foreach ($dir in ($path -split ';')) {
            if ([string]::IsNullOrWhiteSpace($dir)) { continue }
            $cand = Join-Path $dir.Trim() $nm
            if (Test-Path -LiteralPath $cand) { return $cand }
        }
    }
    return $null
}

function Write-LibLog([string]$msg) {
    $box = $script:LibLogBox
    if (-not $box) { return }
    if ($box.InvokeRequired) {
        try { $box.BeginInvoke([Action[string]]{ param($m) Write-LibLog $m }, $msg) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return
    }
    try { $box.AppendText('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $msg + "`r`n") } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

# 第6条：把 lib-boot.log 尾部回显到主界面日志框（默认 20 行）
function Show-LibBootTail([string]$path, [int]$lines = 20) {
    if (-not $path) { return }
    try {
        if (-not (Test-Path -LiteralPath $path)) {
            Write-LibLog ('（未生成 ' + (Split-Path -Leaf $path) + '）')
            return
        }
        $tail = @(Get-Content -LiteralPath $path -Tail $lines -Encoding UTF8 -ErrorAction Stop)
        if ($tail.Count -eq 0) { Write-LibLog ('（' + (Split-Path -Leaf $path) + ' 为空）'); return }
        Write-LibLog ('--- ' + (Split-Path -Leaf $path) + ' 最后 ' + $tail.Count + ' 行 ---')
        foreach ($l in $tail) { Write-LibLog ([string]$l) }
    } catch {
        Write-LibLog ('读取启动日志失败：' + $_.Exception.Message)
    }
}

if (-not ('DiyaiLibProcessJob' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DiyaiLibProcessJob {
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;
    private const int JobObjectExtendedLimitInformation = 9;
    private const uint PROCESS_TERMINATE = 0x0001;
    private const uint PROCESS_SET_QUOTA = 0x0100;

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetInformationJobObject(
        IntPtr hJob, int jobObjectInfoClass,
        ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION lpJobObjectInfo, int cbJobObjectInfoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle, int dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr hObject);

    public static IntPtr CreateKillOnCloseJob() {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) { return IntPtr.Zero; }

        JOBOBJECT_EXTENDED_LIMIT_INFORMATION info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        int size = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, ref info, size)) {
            CloseHandle(job);
            return IntPtr.Zero;
        }
        return job;
    }

    public static bool AssignProcessId(IntPtr job, int processId) {
        if (job == IntPtr.Zero || processId <= 0) { return false; }
        IntPtr process = OpenProcess(PROCESS_TERMINATE | PROCESS_SET_QUOTA, false, processId);
        if (process == IntPtr.Zero) { return false; }
        try {
            return AssignProcessToJobObject(job, process);
        } finally {
            CloseHandle(process);
        }
    }

    public static void CloseJob(IntPtr job) {
        if (job != IntPtr.Zero) { CloseHandle(job); }
    }
}
'@
}

function Initialize-LibProcessJob {
    if ($script:LibProcessJob -ne [IntPtr]::Zero) { return $script:LibProcessJob }
    $job = [DiyaiLibProcessJob]::CreateKillOnCloseJob()
    if ($job -eq [IntPtr]::Zero) {
        $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "CreateKillOnCloseJob failed, Win32Error=$err"
    }
    $script:LibProcessJob = $job
    return $job
}

function Register-LibProcessId([int]$processId, [string]$label) {
    if ($processId -le 0) { return }
    # 记入本任登记集合：退出收尾时这些 PID 视为本进程树所有，归属闸门不再拦截。
    try { $script:LibOwnedPids[[string]$processId] = $label } catch { }
    try {
        $job = Initialize-LibProcessJob
        if (-not [DiyaiLibProcessJob]::AssignProcessId($job, $processId)) {
            $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            Write-LibLog ($label + '进程作业绑定失败 PID ' + $processId + '（Win32=' + $err + '）；正常退出仍会执行进程树停止。')
        }
    } catch {
        Write-LibLog ($label + '进程作业初始化失败：' + $_.Exception.Message + '；正常退出仍会执行进程树停止。')
    }
}

function Register-LibChildProcess($proc) {
    if (-not $proc) { return }
    Register-LibProcessId ([int]$proc.Id) '书库子'
}

function Close-LibProcessJob {
    $job = $script:LibProcessJob
    $script:LibProcessJob = [IntPtr]::Zero
    if ($job -ne [IntPtr]::Zero) {
        try { [DiyaiLibProcessJob]::CloseJob($job) } catch { }
    }
}

function Start-LibScript([string]$python, [string]$script) {
    try {
        $root = Get-LibRoot
        $scriptPath = Join-Path (Join-Path $root 'scripts') $script
        # C-28：脚本路径经命令行参数转义（空格/引号/% 不拆段）；只有 serve.py 塞 --port。
        $argStr = (Esc-CmdArg $scriptPath)
        if ($script -ieq 'serve.py') { $argStr += ' --port ' + (Get-LibEffectivePort).ToString() }
        # C-28：标准输出/错误落盘到离线库 logs 目录，进程异常退出时可回溯报错。
        # 20261211 修复：原来用 RedirectStandardOutput + add_OutputDataReceived 注册 PowerShell 脚本块，
        # 回调在 .NET 线程池线程上触发，那里没有可用 Runspace（此刻主线程正卡在 Start-LibServer 的健康轮询里），
        # 脚本块执行不了就抛异常，异常在线程池上无人接管 → 整个装载器进程 fail-fast 终止（exit code 2）。
        # 现场表现就是「点启动服务，约 2 秒后装载器自己消失」。改为 Start-Process 的文件重定向，不注册任何事件回调。
        $logDir = Join-Path $root 'logs'
        if (-not (Test-Path -LiteralPath $logDir)) { try { New-Item -ItemType Directory -Path $logDir -Force | Out-Null } catch {} }
        # 第6条：启动期输出统一落 logs\lib-boot.log / lib-boot.err.log，失败时回显最后 20 行到主界面
        try { if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null } } catch { }
        $errLog = Join-Path $logDir 'lib-boot.log'
        $errLogErr = Join-Path $logDir 'lib-boot.err.log'
        # Start-Process 的重定向是覆盖写：上一轮的非空日志先挪成 .1，别让新建的 0 字节文件冲掉上次的报错现场
        foreach ($lf in @($errLog, $errLogErr)) {
            try {
                if ((Test-Path -LiteralPath $lf) -and (Get-Item -LiteralPath $lf).Length -gt 0) {
                    Move-Item -LiteralPath $lf -Destination ($lf + '.1') -Force
                }
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        $proc = $null
        $oldHubBase = $null
        $hadHubBase = Test-Path Env:DIYAI_HUB_BASE_URL
        if ($hadHubBase) { $oldHubBase = [string]$env:DIYAI_HUB_BASE_URL }
        $hubEnvInjected = $false
        try {
            # 书库 serve.py 的模型请求统一走槽位4 Hub；把当前回环端口随子进程注入，避免根 ini 改端口后仍猜 1237。
            if ($script -ieq 'serve.py') {
                $env:DIYAI_HUB_BASE_URL = Get-HubLoopbackBaseUrl
                $hubEnvInjected = $true
            }
            $proc = Start-Process -FilePath $python -ArgumentList @($argStr) -WorkingDirectory $root -WindowStyle Hidden -PassThru -RedirectStandardOutput $errLog -RedirectStandardError $errLogErr
        } catch {
            # 个别机器上 Start-Process 带重定向会失败（句柄/权限）：记录原因 + 回显尾部，再退回不落盘启动
            Write-LibLog ('启动 ' + $script + ' 时重定向失败：' + $_.Exception.Message)
            Show-LibBootTail $errLog
            Show-LibBootTail $errLogErr
            if ($script -ieq 'serve.py') {
                $env:DIYAI_HUB_BASE_URL = Get-HubLoopbackBaseUrl
                $hubEnvInjected = $true
            }
            $proc = Start-Process -FilePath $python -ArgumentList @($argStr) -WorkingDirectory $root -WindowStyle Hidden -PassThru
        } finally {
            # 环境变量只用于创建书库子进程，立即从装载器进程还原，不污染后续 Hub/其它引擎启动环境。
            if ($hubEnvInjected) {
                if ($hadHubBase) { $env:DIYAI_HUB_BASE_URL = $oldHubBase }
                else { Remove-Item Env:DIYAI_HUB_BASE_URL -ErrorAction SilentlyContinue }
            }
        }
        Register-LibChildProcess $proc
        return $proc
    } catch {
        Write-LibLog ('启动 ' + $script + ' 失败：' + $_.Exception.Message)
        return $null
    }
}

function Start-LibDailyUpdate {
    if ($script:LibUpdateProc -and -not $script:LibUpdateProc.HasExited) {
        Write-LibLog '每日更新已经在运行，不重复启动。'; return
    }
    $py = Find-LibPython
    if (-not $py) { Write-LibLog '未找到 Python，无法启动每日更新。'; return }
    $script:LibUpdateProc = Start-LibScript $py 'daily_update.py'
    if ($script:LibUpdateProc) { Write-LibLog ('每日更新进程已启动，PID ' + $script:LibUpdateProc.Id + '。') }
    else {
        Write-LibLog '每日更新进程启动失败（未返回进程句柄）。'
        $lr = Get-LibRoot
        if ($lr) { Show-LibBootTail (Join-Path (Join-Path $lr 'logs') 'lib-boot.err.log') }
    }
}

function Start-LibServer {
    # 归属闸门（功能 P1-1）：先查端口监听进程归属。foreign（测试版/其他实例）或 unknown（命令行取不到）时，
    # 不杀进程、不停测试版、不重复拉起制造端口冲突；给出用户可执行处置提示。
    $info = Get-LibOwnerProcessInfo ([int](Get-LibEffectivePort))
    $script:LibOwnerStatus = $info
    # 20261217 修：先过健康探测——服务实际在跑（TCP/health 任一成功）就判运行中，
    # 不再因命令行取不到/归属存疑把在跑的服务显示成未启动；归属闸门只用于避免在 foreign/unknown
    # 实例上重复拉起造成端口冲突，以及停止路径不越权杀别人进程。
    if (Test-LibHealth) {
        if ($info.Status -eq 'formal' -and $info.Pid) { Register-LibProcessId ([int]$info.Pid) '已运行的书库服务' }
        Write-LibLog '本地服务已经在运行，不重复启动。'
        return
    }
    if ($info.Status -eq 'foreign' -or $info.Status -eq 'unknown') {
        Write-LibLog ('端口 ' + (Get-LibEffectivePort) + ' 被其他实例占用（PID ' + $info.Pid + '，' + $info.Note + '）；为避免端口冲突，未停止该进程，也未重复拉起本书库。')
        Write-LibLog '处置：先关闭占用该端口的其他书库实例，或在设置里把本书库端口改为未被占用的端口，再启动。'
        Apply-LibStatus $false $info.Pid
        return
    }
    if ($script:LibStarting) { return }
    $script:LibStarting = $true
    try {
    $py = Find-LibPython
    if (-not $py) { Write-LibLog '未找到 Python，无法启动本地服务。'; return }
    $script:LibServerProc = Start-LibScript $py 'serve.py'
    if ($script:LibServerProc) {
        Write-LibLog ('本地服务进程已启动，PID ' + $script:LibServerProc.Id + '。')
        # C-03：启动后有限时健康轮询回填（最多 10 秒，20×500ms）；进程秒退/未监听时不要一直显示「运行中」。
        $up = $false
        for ($i = 0; $i -lt 20; $i++) {
            # 20261212 修：轮询在 UI 线程上跑，纯 Start-Sleep 会让整窗 10 秒不重绘（用户报「点启动服务像卡死」）。
            # 每轮泵一次消息，界面照常刷新、按钮照常响应；按钮在进来前已按 Set-LibButtons 置灰，不会重入。
            try { [Windows.Forms.Application]::DoEvents() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            Start-Sleep -Milliseconds 500
            if (Test-LibHealth) { $up = $true; break }
            try { if ($script:LibServerProc.HasExited) { break } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        Apply-LibStatus $up ($(if ($up) { Get-LibPortPid } else { 0 }))
        if (-not $up) {
            # 启动失败回滚：健康探测没过（秒退/未监听/起不来）就终止本次刚拉起的进程树，不留不健康孤儿占端口。
            Write-LibLog '本地服务启动后未通过健康探测（可能秒退），回滚终止本次拉起的进程树。'
            $rollbackPid = 0
            try { if ($script:LibServerProc) { $rollbackPid = [int]$script:LibServerProc.Id; if (-not $script:LibServerProc.HasExited) { [void](Kill-LibTree $rollbackPid) } } } catch { }
            if ($rollbackPid -gt 0) { try { $script:LibOwnedPids.Remove([string]$rollbackPid) } catch { } }
            $script:LibServerProc = $null
            $lr = Get-LibRoot
            if ($lr) {
                Show-LibBootTail (Join-Path (Join-Path $lr 'logs') 'lib-boot.log')
                Show-LibBootTail (Join-Path (Join-Path $lr 'logs') 'lib-boot.err.log')
            }
        }
    }
    } finally { $script:LibStarting = $false }
}

# 随装载器自启本地库服务：只负责拉起进程，不做健康轮询（轮询会卡启动）。
# 20261212 修：装载器启动时的孤儿清扫会把上一轮 serve.py 一起收掉（Kill-LibTree 覆盖整个库目录），
# 以前没有任何地方再拉起来 → 一进「本地书库」全是 503；手机开库还要等网关 30 秒超时，看着就是卡死。
function Start-LibBootServe {
    try {
        # 启动期归属闸门：端口已有监听（无论归属）都不重复拉起；foreign 实例留给用户在书库面板处置。
        $bi = Get-LibOwnerProcessInfo ([int](Get-LibEffectivePort))
        if ($bi.Status -ne 'none') {
            # 上一任装载器异常退出后留下的正式书库进程，在本任装载器接管时加入当前作业；
            # 之后本任被强杀/崩溃，OS 仍会回收它，避免“接管一次后又变成无主孤儿”。
            if ($bi.Status -eq 'formal' -and $bi.Pid) { Register-LibProcessId ([int]$bi.Pid) '接管的书库服务' }
            return
        }
        if (Test-LibHealth) { return }
    } catch { return }
    if (-not (Get-LibRoot)) { return }
    $py = Find-LibPython
    if (-not $py) { Write-LibLog '未找到 Python，无法启动本地服务。'; return }
    $script:LibServerProc = Start-LibScript $py 'serve.py'
    if ($script:LibServerProc) { Write-LibLog ('本地服务随装载器启动，PID ' + $script:LibServerProc.Id + '。') }
}

function Set-LibButtons([bool]$startEnabled, [bool]$stopEnabled) {
    try { $script:btnLibStart.Enabled = $startEnabled; $script:btnLibStop.Enabled = $stopEnabled } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

function Start-LibAll {
    if (Test-LibHealth) { Write-LibLog '本地服务已经在运行，未重复启动。'; Refresh-LibStatus $false; return }
    if (-not (Get-LibRoot)) { Write-LibLog '离线库目录未配置或不存在，无法启动。'; return }
    Set-LibButtons $false $true
    Write-LibLog '启动每日更新任务…'
    Start-LibDailyUpdate
    Write-LibLog '启动本地服务…'
    Start-LibServer
    Refresh-LibStatus $false
}

function Kill-LibTree([int]$pid0) {
    if ($pid0 -le 0) { return $true }
    # 目标已退出（PID 已回收）：视为成功，不再对复用 PID 的陌生进程动手。
    $stillAlive = $false
    try { $stillAlive = -not (Get-Process -Id $pid0 -ErrorAction Stop).HasExited } catch { $stillAlive = $false }
    if (-not $stillAlive) { return $true }
    try {
        # R7-D-N01：taskkill 经 Get-SysExe 锁 SystemDirectory 全路径，不回退裸名（对齐 Stop-ProcessTree 6531 口径）；$pid0 为 int，参数段无可注入字符。
        # 20261211 修复：原来写 New-Object ProcessStartInfo($tkExe, '/PID ' + $pid0 + ' /T /F')，
        # 逗号优先级高于 +，实际被拆成 4 个参数 → 没有匹配的重载 → 每次都抛「参数计数为 4」，
        # taskkill 从未真正执行，停止服务、端口回收、孤儿清扫三条路径全部空转。改用显式属性赋值。
        $tkExe = Get-SysExe 'taskkill.exe'
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $tkExe
        $psi.Arguments = '/PID ' + [string]$pid0 + ' /T /F'
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WindowStyle = 'Hidden'
        $psi.RedirectStandardError = $true; $psi.RedirectStandardOutput = $true
        $p = [Diagnostics.Process]::Start($psi)
        $stdErr = $p.StandardError.ReadToEnd(); $stdOut = $p.StandardOutput.ReadToEnd()
        if (-not $p.WaitForExit(2500)) { try { $p.Kill() } catch {} }
        # taskkill 退出码 128 = 进程已不存在，按成功处理；其余非零才记失败。
        if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 128) {
            $why = ($stdErr + ' ' + $stdOut).Trim()
            if (-not $why) { $why = '退出码 ' + $p.ExitCode }
            Write-LibLog ('终止进程 PID ' + $pid0 + ' 失败：' + $why)
        }
        # 兜底：taskkill 后仍存活则进程级 Kill 并等待退出，避免残留孙进程占着端口。
        Start-Sleep -Milliseconds 120
        try {
            $pr = Get-Process -Id $pid0 -ErrorAction Stop
            if (-not $pr.HasExited) { $pr.Kill(); [void]$pr.WaitForExit(2000) }
        } catch { }
        return $true
    } catch {
        Write-LibLog ('终止进程 PID ' + $pid0 + ' 异常：' + $_.Exception.Message)
        return $false
    }
}

function Stop-LibOrphansByCmd {
    # 按命令行兜底清扫：跟踪 PID / 端口 owner 都漏掉的孤儿 python（别的会话、旧本地书库.exe 残留），
    # 只要命令行跑的是本书库的 serve.py / daily_update.py，就连同其进程树一并终止。
    try {
        $roots = @()
        $lr = Get-LibRoot
        if ($lr) { $roots += $lr }
        foreach ($cand in @((Join-Path $script:AppDir '本地书库'))) {
            if ($cand) { $roots += $cand }
        }
        $rootNorm = @{}
        foreach ($r in $roots) {
            if (-not $r) { continue }
            try { $rootNorm[[IO.Path]::GetFullPath($r).TrimEnd('\').ToLowerInvariant()] = $true } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        $procs = @()
        if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) {
            $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
                       Where-Object { $_.Name -match '(?i)^(python|pythonw)(\.exe)?$' })
        } else {
            $procs = @(Get-WmiObject Win32_Process -ErrorAction SilentlyContinue |
                       Where-Object { $_.Name -match '(?i)^(python|pythonw)(\.exe)?$' })
        }
        foreach ($pr in $procs) {
            $cl = [string]$pr.CommandLine
            if ([string]::IsNullOrWhiteSpace($cl)) { continue }
            if ($cl -notmatch '(?i)(serve\.py|daily_update\.py)') { continue }
            # 必须落在本书库目录之下，避免误杀其他 python 脚本
            $ok = $false
            $clLow = $cl.ToLowerInvariant()
            foreach ($r in $rootNorm.Keys) { if ($clLow.Contains($r)) { $ok = $true; break } }
            if (-not $ok) { continue }
            try { [void](Kill-LibTree ([int]$pr.ProcessId)) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

# 终止前身份校验（防 PID 复用误杀）：仅登记 PID（接管实例等未持有进程句柄者）在 tree-kill 前调用。
# 校验要求：进程名 python/pythonw，命令行同时含本书库根目录与书库脚本名（label 可对应到具体脚本）。
# Verdict: match=可终止；exited=已退出/ PID 已回收；foreign/bad-name=身份不符；unknown-cim=CIM 不可读/命令行取不到（保守跳过，不强杀）。
function Test-LibProcessIdentity {
    param([int]$Pid0, [string]$Label)
    $result = [pscustomobject]@{ Verdict='unknown-cim'; Pid=$Pid0; Name=''; CommandLine=''; Reason='CIM 不可读，保守跳过' }
    $pr = $null
    try {
        $pr = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $Pid0) -ErrorAction Stop
    } catch {
        $result.Reason = 'CIM 查询失败：' + $_.Exception.Message
        return $result
    }
    if (-not $pr) { $result.Verdict = 'exited'; $result.Reason = '进程已退出，PID 可能已回收，跳过终止'; return $result }
    $result.Name = [string]$pr.Name
    $result.CommandLine = [string]$pr.CommandLine
    $nameLow = $result.Name.ToLowerInvariant()
    if ($nameLow -ne 'python.exe' -and $nameLow -ne 'pythonw.exe') {
        $result.Verdict = 'bad-name'; $result.Reason = ('进程名不是 python/pythonw：' + $result.Name); return $result
    }
    $cl = [string]$result.CommandLine
    if ([string]::IsNullOrWhiteSpace($cl)) { $result.Verdict = 'unknown-cim'; $result.Reason = '命令行取不到，保守跳过'; return $result }
    $clLow = $cl.ToLowerInvariant()
    $rootOk = $false
    try {
        $roots = @()
        $lr = Get-LibRoot
        if (-not [string]::IsNullOrWhiteSpace($lr)) { $roots += [IO.Path]::GetFullPath($lr).TrimEnd('\').ToLowerInvariant() }
        $roots += [IO.Path]::GetFullPath((Join-Path $script:AppDir '本地书库')).TrimEnd('\').ToLowerInvariant()
        foreach ($r in $roots) { if (-not [string]::IsNullOrWhiteSpace($r) -and $clLow.Contains($r)) { $rootOk = $true; break } }
    } catch { }
    if ($Label -match '更新') { $scriptOk = ($clLow -match 'daily_update\.py') } else { $scriptOk = ($clLow -match 'serve\.py|daily_update\.py') }
    if (-not $rootOk -or -not $scriptOk) {
        $result.Verdict = 'foreign'; $result.Reason = ('命令行不属于本书库（rootOk=' + $rootOk + ', scriptOk=' + $scriptOk + '）'); return $result
    }
    $result.Verdict = 'match'; $result.Reason = '身份校验通过'
    return $result
}

function Stop-LibAll([bool]$log) {
    if ($log) { Write-LibLog '正在停止服务…' }
    Set-LibButtons $false $false

    # 阶段1：先终止本装载器登记在册的进程树。分两类处置，避免 PID 复用误杀无关进程：
    #  (a) 持有 Start-Process 句柄的自有进程（服务/更新句柄）：句柄即归属凭证，未退出即按原逻辑 tree-kill。
    #  (b) 仅登记 PID（接管的旧正式实例等，未持有句柄）：终止前先做 CIM 身份校验；校验不通过、已退出、
    #      或 CIM 临时不可读时一律跳过不强杀，只记录原因；端口/孤儿清扫阶段仍保留 formal 归属闸门兜底。
    $handles = @{}
    if ($script:LibServerProc) { $handles[[int]$script:LibServerProc.Id] = @{ Label='服务句柄'; Proc=$script:LibServerProc } }
    if ($script:LibUpdateProc) { $handles[[int]$script:LibUpdateProc.Id] = @{ Label='更新句柄'; Proc=$script:LibUpdateProc } }
    $registered = @{}
    foreach ($k in @($script:LibOwnedPids.Keys)) {
        $pid0 = 0
        if ([int]::TryParse([string]$k, [ref]$pid0) -and $pid0 -gt 0 -and -not $handles.ContainsKey($pid0)) {
            $registered[$pid0] = [string]$script:LibOwnedPids[$k]
        }
    }
    foreach ($pid0 in @($handles.Keys | Sort-Object)) {
        $h = $handles[$pid0]
        try { if ($h.Proc -and -not $h.Proc.HasExited) { [void](Kill-LibTree $pid0) } } catch { }
    }
    foreach ($pid0 in @($registered.Keys | Sort-Object)) {
        $id = Test-LibProcessIdentity $pid0 $registered[$pid0]
        if ($id.Verdict -eq 'match') {
            try { [void](Kill-LibTree $pid0) } catch { }
        } else {
            Write-LibLog ('登记 PID ' + $pid0 + '（' + $registered[$pid0] + '）跳过终止：' + $id.Reason)
        }
    }

    # 阶段2：端口 owner 兜底轮询（6×200ms）；非本库归属跳过，避免误杀测试版/其他实例。
    for ($i = 0; $i -lt 6; $i++) {
        $pp = Get-LibPortPid
        if ($pp -le 0) { break }
        $po = Get-LibOwnerProcessInfo ([int](Get-LibEffectivePort))
        if ($po.Status -ne 'formal') {
            if ($log) { Write-LibLog ('端口占用 PID ' + $pp + ' 不属于本书库（' + $po.Note + '），已跳过终止。') }
            break
        }
        [void](Kill-LibTree $pp)
        Start-Sleep -Milliseconds 200
    }

    # 阶段3：命令行兜底：跨会话 / 旧控制器残留的 serve.py、daily_update.py 孤儿一并收掉，端口与跟踪 PID 漏网的也不放过。
    Stop-LibOrphansByCmd

    # 阶段4：等待端口释放（24×250ms ≈ 6 秒）；仍残留则二次清扫，并对正式归属 owner 再强杀一次，再复核 12×250ms。
    for ($i = 0; $i -lt 24 -and (Test-LibHealth); $i++) { Start-Sleep -Milliseconds 250 }
    if (Test-LibHealth) {
        Stop-LibOrphansByCmd
        $pp2 = Get-LibPortPid
        if ($pp2 -gt 0) {
            $po2 = Get-LibOwnerProcessInfo ([int](Get-LibEffectivePort))
            if ($po2.Status -eq 'formal') { [void](Kill-LibTree $pp2) }
        }
        for ($i = 0; $i -lt 12 -and (Test-LibHealth); $i++) { Start-Sleep -Milliseconds 250 }
    }

    if ($script:LibUpdateProc) { try { [void](Kill-LibTree $script:LibUpdateProc.Id) } catch {} }
    $script:LibUpdateProc = $null
    $script:LibServerProc = $null
    $script:LibOwnedPids = @{}

    $up = Test-LibHealth
    $remain = 0
    if ($up) { $remain = Get-LibPortPid }
    Apply-LibStatus $up ($(if ($up) { $remain } else { 0 }))
    if ($log) { if ($up) { Write-LibLog ('停止未完成：本地服务仍在运行（端口占用 PID ' + $remain + '）。') } else { Write-LibLog '本地服务已停止。' } }
}

# 退出统一收尾：停书库进程树并等待端口释放，最后关闭作业句柄。正常退出 / 异常退出 / 拒绝须知等路径复用，
# 避免旁路 return 或 finally 遗漏导致书库进程与端口残留。
function Stop-LibraryOnExit {
    try { Write-StartLog '退出收尾：开始停止本地书库服务与每日更新进程' } catch { }
    try { Stop-LibAll $false } catch { }
    try { Close-LibProcessJob } catch { }
    try { Write-StartLog '退出收尾：本地书库进程作业句柄已关闭' } catch { }
}

function Update-LibDailyLabel {
    try {
        if ($script:LibUpdateProc -and -not $script:LibUpdateProc.HasExited) { $script:lblLibUpdate.Text = '每日更新：运行中' }
        elseif ($script:LibUpdateProc -and $script:LibUpdateProc.HasExited) { $script:lblLibUpdate.Text = '每日更新：已结束' }
        else { $script:lblLibUpdate.Text = '每日更新：未启动' }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

function Apply-LibStatus([bool]$up, [int]$pid0) {
    try {
        if ($up) {
            $script:lblLibDot.ForeColor = $C_OK
            $script:lblLibTitle.Text = '本地服务：运行中'
            $script:lblLibTitle.ForeColor = $C_OK
            $script:lblLibPid.Text = $(if ($pid0 -gt 0) { 'PID：' + $pid0 } else { 'PID：运行中' })
            Set-LibButtons $false $true
        } else {
            $script:lblLibDot.ForeColor = $C_ERR
            $script:lblLibTitle.Text = '本地服务：未运行'
            $script:lblLibTitle.ForeColor = $C_ERR
            $script:lblLibPid.Text = 'PID：—'
            Set-LibButtons $true $false
        }
        Update-LibDailyLabel
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

function Refresh-LibStatus([bool]$log) {
    if ($script:LibChecking) { return }
    $script:LibChecking = $true
    if ($log) { Write-LibLog '正在检测服务状态…' }
    try {
        $up = Test-LibHealth
        $pid0 = $(if ($up) { Get-LibPortPid } else { 0 })
        Apply-LibStatus $up $pid0
    } catch {} finally { $script:LibChecking = $false }
}

function Open-LibUrl([string]$url) {
    try { [Diagnostics.Process]::Start([Diagnostics.ProcessStartInfo]@{ FileName = $url; UseShellExecute = $true }) | Out-Null }
    catch { Write-LibLog ('打开网址失败：' + $_.Exception.Message) }
}

# 写设置文件统一走「先写临时文件、再替换」：以前直接 WriteAllLines 覆盖，
# 写到一半被任务管理器杀掉/断电就留下半截 ini，下次启动端口、密钥全丢。
function Write-IniLines([string]$path, [object]$lines) {
    if ($script:ReadOnlyCheck) { return $true }
    # 临时名带上 pid：防抖 Flush 和 Save-CurSlot 同时写同一个 ini 时，不能互相覆盖同一个 .tmp
    # L3-185：临时名追加 GUID 分量，避免同机多实例并发写同一 ini 时撞临时文件。
    $tmp = $path + '.' + [string]$PID + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    try {
        # 不写 BOM：写 BOM 会让第一行的键名带上 U+FEFF，读回来就少一个键（见 Get-IniMap 的注释）
        $enc = New-Object Text.UTF8Encoding $false
        # 用 FileStream + Flush(true) 真正刷到磁盘；WriteAllLines 只保证进程缓冲写完，断电仍可能丢最后一次设置。
        $fs = [IO.File]::Open($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $sw = New-Object IO.StreamWriter($fs, $enc)
            foreach ($ln in @($lines)) { $sw.WriteLine([string]$ln) }
            $sw.Flush(); $fs.Flush($true); $sw.Dispose()
        } finally { try { $fs.Dispose() } catch {} }
        if (Test-Path -LiteralPath $path) {
            $done = $false
            $bak = $path + '.bak'
            try { [IO.File]::Replace($tmp, $path, $bak, $true); $done = $true } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            if (-not $done) {
                # Replace 在只读属性 / 目标被占用时会失败：退化成覆盖，至少内容完整
                try {
                    $it0 = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
                    if ($it0 -and ($it0.Attributes -band [IO.FileAttributes]::ReadOnly)) { $it0.Attributes = 'Normal' }
                } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
                [IO.File]::Copy($tmp, $path, $true)
                try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            }
        } else {
            [IO.File]::Move($tmp, $path)
        }
        return $true
    } catch {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { Write-StartLog ('写设置文件失败：' + $path + ' → ' + $_.Exception.Message) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return $false
    }
}
$script:IniBackupAt = @{}
function Backup-IniIfNeeded([string]$path) {
    if ($script:ReadOnlyCheck) { return }
    try {
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
        $last = [DateTime]::MinValue
        if ($script:IniBackupAt.ContainsKey($path)) { $last = [DateTime]$script:IniBackupAt[$path] }
        if ($last -ne [DateTime]::MinValue -and ((Get-Date) - $last).TotalSeconds -lt 180) { return }
        $bd = Join-Path $script:AppDir '配置备份'
        if (-not (Test-Path -LiteralPath $bd)) { New-Item -ItemType Directory -Path $bd -Force | Out-Null }
        $n = [IO.Path]::GetFileNameWithoutExtension($path)
        $dst = Join-Path $bd ($n + '_' + (Get-Date).ToString('yyyyMMdd_HHmmss') + '.bak')
        Copy-Item -LiteralPath $path -Destination $dst -Force
        $script:IniBackupAt[$path] = Get-Date
        # 只留最近 20 份，别把磁盘塞满
        $old = @(Get-ChildItem -LiteralPath $bd -Filter ($n + '_*.bak') -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 20)
        foreach ($o in $old) { try { Remove-Item -LiteralPath $o.FullName -Force } catch {} }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
function Test-ExtAddrTransport([string]$u, [bool]$interactive) {
    if (-not $u) { return $true }
    $uri = $null
    try { $uri = [Uri]$u } catch { return $true }
    if ($uri.Scheme -eq 'https') { return $true }
    if ($uri.Scheme -ne 'http') { return $true }
    $h = ([string]$uri.Host).ToLower()
    $local = ($h -eq 'localhost' -or $h -eq '::1' -or $h -match '^127\.' -or $h -match '^10\.' -or $h -match '^192\.168\.' -or $h -match '^172\.(1[6-9]|2[0-9]|3[0-1])\.' -or $h -match '^\.local$')
    if ($local) { return $true }
    if (-not $interactive) { return $false }
    $r = [Windows.Forms.MessageBox]::Show((DlgOwner),
        ('外部地址 ' + $u + " 使用明文 http。`n`nAPI Key 和聊天内容会在链路上明文传输，可能被中间人读取或改写。`n`n仍要继续吗？"),
        'DIY-AI模型装载 - 明文传输风险', 'YesNo', 'Warning')
    return ($r -eq 'Yes')
}

# C-12：写回 ini 前规范化值——去掉回车/换行（INI 单行不支持折行），首尾去空白；= 在首等号后属合法字符，不转义。
function Escape-IniValue([string]$v) {
    if ($null -eq $v) { return '' }
    $t = [string]$v -replace "[\r\n]+", ' '
    return $t.Trim()
}
# C-25：回写 ini 时保留注释行/空行原样；既有键原地替换值，新键追加末尾，不再整文件重排丢注释。
function Build-IniOutput([string]$path, [string]$key, [string]$value) {
    $map = @{}; $order = @(); $rawLines = New-Object Collections.Generic.List[string]; $lineHasKey = @{}
    if (Test-Path -LiteralPath $path) {
        $txt = ''
        try { $txt = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) } catch { $txt = '' }
        if ($txt.Length -gt 0 -and [int][char]$txt[0] -eq 0xFEFF) { $txt = $txt.Substring(1) }
        foreach ($l in ($txt -split "`r?`n")) {
            [void]$rawLines.Add($l)
            $i = $l.IndexOf('=')
            if ($i -gt 0) {
                $k = $l.Substring(0,$i).Trim()
                if (-not $map.ContainsKey($k)) { $order += $k; $map[$k] = $l.Substring($i+1).Trim(); $lineHasKey[$k] = $true }
            }
        }
    }
    if (-not $map.ContainsKey($key)) { $order += $key }
    $map[$key] = $value
    $out = New-Object Collections.Generic.List[string]
    foreach ($l in $rawLines) {
        $i = $l.IndexOf('=')
        if ($i -gt 0) {
            $k = $l.Substring(0,$i).Trim()
            if ($map.ContainsKey($k)) { [void]$out.Add(($k + '=' + (Escape-IniValue $map[$k]))); continue }
        }
        [void]$out.Add($l)
    }
    if (-not $lineHasKey.ContainsKey($key)) { [void]$out.Add(($key + '=' + (Escape-IniValue $map[$key]))) }
    return ,$out
}
function Set-IniValue([string]$key, [string]$value) {
    if ($script:ReadOnlyCheck) { return }
    # L3-183：读-改-写串行化，避免 TextChanged / 远程指令并发回写互相覆盖（与 TrustLock 互不相干）。
    if (-not $script:IniWriteLock) { $script:IniWriteLock = [Object]::new() }
    [Threading.Monitor]::Enter($script:IniWriteLock)
    try {
    if (Test-Path -LiteralPath $IniPath) {
        $readOK = $false
        try { $null = [IO.File]::ReadAllText($IniPath, [Text.Encoding]::UTF8); $readOK = $true } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        # 读失败时绝不能拿空表继续写：那会把整份 ini 覆盖成只剩当前一个键。
        if (-not $readOK) {
            $script:LastIniWriteError = $IniPath
            try { Write-StartLog ('读取设置文件失败，已放弃本次写入：' + $IniPath) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            return
        }
    }
    # 20261215 修复（P2）：密钥类键落盘前 DPAPI 密封；DPAPI 不可用时沿用现有降级（plain: 前缀）并由 Protect-Secret 记日志。
    # 20261215（模型4·API接入口）：判定扩到 Test-SecretIniKey，覆盖 API1..3密钥。
    if (Test-SecretIniKey $key) { $value = Protect-Secret $value }
    $out = Build-IniOutput $IniPath $key $value
    # 写失败时不抛异常（这个方法在 TextChanged 里被直接调用，抛出去会中断整条界面事件），
    # 也不提前删缓存，避免内存里是新值、磁盘上是旧值
    Backup-IniIfNeeded $IniPath
    if (Write-IniLines $IniPath $out) { $script:IniCache.Remove($IniPath) }
    else {
        # 磁盘满/只读/被占用时以前是完全静默的，用户以为设置已经保存
        $script:LastIniWriteError = $IniPath
        try { if ($lblStatus) { Set-Status ('配置写入失败：' + [IO.Path]::GetFileName($IniPath) + ' 可能只读或被占用') ([Drawing.Color]::FromArgb(235,120,120)) } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    } finally { [Threading.Monitor]::Exit($script:IniWriteLock) }
}

# 槽位自己的配置文件（每个槽位一个 槽位设置.ini，互不干扰）
function Get-SlotIni([object]$slot, [string]$key) {
    if (-not $slot) { return '' }
    if (-not (Test-Path -LiteralPath $slot.IniPath)) { return '' }
    $map = Get-IniMap $slot.IniPath
    if ($map.ContainsKey($key)) {
        # 20261215 修复（P2）：密钥类键走 DPAPI 密封读取；无前缀按明文（老配置兼容）。
        # 20261215（模型4·API接入口）：判定扩到 Test-SecretIniKey，覆盖 API1..3密钥。
        if (Test-SecretIniKey $key) { return Unprotect-Secret ([string]$map[$key]) }
        return $map[$key]
    }
    return ''
}
function Set-SlotIni([object]$slot, [string]$key, [string]$value) {
    if ($script:ReadOnlyCheck) { return }
    if (-not $slot) { return }
    # L3-184：槽位 ini 回写同一把串行锁，避免并发后写覆盖先写。
    if (-not $script:IniWriteLock) { $script:IniWriteLock = [Object]::new() }
    [Threading.Monitor]::Enter($script:IniWriteLock)
    try {
    # 20261215 修复（P2）：仅 API密钥 落盘前 DPAPI 密封；DPAPI 不可用时沿用现有降级（plain: 前缀）并由 Protect-Secret 记日志。
    # 20261215（模型4·API接入口）：判定扩到 Test-SecretIniKey，覆盖 API1..3密钥（3 条线上转发配置的 Key）。
    if (Test-SecretIniKey $key) { $value = Protect-Secret $value }
    $out = Build-IniOutput $slot.IniPath $key $value
    Backup-IniIfNeeded $slot.IniPath
    if (Write-IniLines $slot.IniPath $out) { $script:IniCache.Remove($slot.IniPath) }
    else {
        $script:LastIniWriteError = $slot.IniPath
        try { if ($lblStatus) { Set-Status ('槽位配置写入失败：' + [IO.Path]::GetFileName($slot.IniPath)) ([Drawing.Color]::FromArgb(235,120,120)) } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    } finally { [Threading.Monitor]::Exit($script:IniWriteLock) }
}
# 槽位类型以此处为准：ini 写了「槽位类型」就用它，没写过就沿用老规矩（2 号是声音模型，其余大模型），
# 老用户的配置升级后行为不变，新用户可以在界面上把任意槽位改成别的类型。
foreach ($s0 in $script:Slots) {
    $k0 = ''
    try { $k0 = [string](Get-SlotIni $s0 '槽位类型') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 20261215（模型4·API接入口）：apihub 只对槽位4 生效；其它槽位读到 apihub 一律回落成大模型。
    # 20261216（第八轮）：槽位4 的槽位类型锁定为 apihub（用户定稿：槽位4 不能选，默认 API转发）——
    # ini 里写的是别的类型也按 apihub 走，并回写 ini 免得下次读到旧值；界面上类型下拉同步禁用。
    if ([int]$s0.Idx -eq 4) { $k0 = 'apihub' }
    elseif ($k0 -eq 'apihub') { $k0 = 'llm' }
    if ($k0 -notin @('llm','tts','image','video','apihub','asr','ocr','music','vc')) { $k0 = $(if ($s0.Idx -eq 2) { 'tts' } else { 'llm' }) }
    Set-SlotKind $s0 $k0
    if ([int]$s0.Idx -eq 4) {
        try { if (([string](Get-SlotIni $s0 '槽位类型')) -ne 'apihub') { Set-SlotIni $s0 '槽位类型' 'apihub' } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
}
# 值没变就不写盘：Save-CurSlot 每 800ms 被防抖队列调一次，
# 8 个键 × 整文件重写 + 临时文件替换，纯粹在磨硬盘（机械盘上还能听到咔哒声）
function Set-SlotIniIfChanged([object]$slot, [string]$key, [string]$value) {
    if ($script:ReadOnlyCheck) { return }
    if (-not $slot) { return }
    if ((Get-SlotIni $slot $key) -eq $value) { return }
    Set-SlotIni $slot $key $value
}
# 输入框防抖：连续打字时把写盘推迟 800ms，只写最后一次。
# 以前 txtKey / txtLimit / txtPct / txtSteps 每敲一个字符就整文件「写临时文件 + Replace」一次，
# 30 位的 KEY 就是 30 次写盘（60 次文件系统操作），机械盘/杀软下输入明显发卡
$script:PendIni = @{}
$script:PendAt = $null
function Set-SlotIniSoon([object]$slot, [string]$key, [string]$value) {
    if ($script:ReadOnlyCheck) { return }
    if (-not $slot) { return }
    # R6-D-02：防抖队列存值在上游先过同一规范化函数（CR/LF 剥离、首尾去空白），与单值写回路径收敛口径一致。
    $script:PendIni['S|' + $slot.IniPath + '|' + $key] = @($slot, $key, (Escape-IniValue $value))
    $script:PendAt = (Get-Date).AddMilliseconds(800)
}
function Set-IniValueSoon([string]$key, [string]$value) {
    if ($script:ReadOnlyCheck) { return }
    # R6-D-02：同上，全局键入队前先规范化。
    $script:PendIni['G|' + $key] = @($null, $key, (Escape-IniValue $value))
    $script:PendAt = (Get-Date).AddMilliseconds(800)
}
function Set-IniValuesBatch([string]$path, $kv) {
    if ($script:ReadOnlyCheck) { return }
    if (-not $path -or -not $kv -or $kv.Count -eq 0) { return }
    $map = Get-IniMap $path
    if (-not $map) { $map = @{} }
    # 文件存在且不为空、却解析出 0 个键：说明读取/解析失败，不能拿空表覆盖整份配置。
    if (Test-Path -LiteralPath $path) {
        $len = 0
        try { $len = (Get-Item -LiteralPath $path).Length } catch { $len = -1 }
        if ($len -gt 0 -and $map.Count -eq 0) {
            $script:LastIniWriteError = $path
            try { Write-StartLog ('配置文件解析为空，已放弃批量写入：' + $path) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            return
        }
    }
    $work = @{}
    foreach ($k in $map.Keys) { $work[[string]$k] = $map[$k] }
    # R6-D-02：批量写回前每个值统一过 Escape-IniValue（CR/LF 剥离），与 Build-IniOutput 单值路径同一规范化函数。
    # 20261215 修复（P2）：仅 API密钥 批量落盘前 DPAPI 密封。
    # 20261215（模型4·API接入口）：判定扩到 Test-SecretIniKey，覆盖 API1..3密钥。
    foreach ($k in $kv.Keys) {
        $kvVal = [string]$kv[$k]
        if (Test-SecretIniKey ([string]$k)) { $kvVal = Protect-Secret $kvVal }
        $work[[string]$k] = (Escape-IniValue $kvVal)
    }
    $out = foreach ($k in $work.Keys) { "$k=$($work[$k])" }
    Backup-IniIfNeeded $path
    if (Write-IniLines $path $out) { $script:IniCache.Remove($path) }
    else {
        $script:LastIniWriteError = $path
        try { if ($lblStatus) { Set-Status ('配置写入失败：' + [IO.Path]::GetFileName($path) + ' 可能只读或被占用') ([Drawing.Color]::FromArgb(235,120,120)) } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
}
function Flush-PendIni {
    if ($script:ReadOnlyCheck) { return }
    if (-not $script:PendIni -or $script:PendIni.Count -eq 0) { $script:PendAt = $null; return }
    $items = @($script:PendIni.Values)
    $script:PendIni = @{}
    $script:PendAt = $null
    # 先按文件聚合：同一份 ini 的 5 个键只读一次、写一次，不再 5 次全文件 I/O
    $groups = @{}
    foreach ($it in $items) {
        try {
            $path = $(if ($it[0]) { [string]$it[0].IniPath } else { $IniPath })
            if (-not $path) { continue }
            if (-not $groups.ContainsKey($path)) { $groups[$path] = @{} }
            $groups[$path][[string]$it[1]] = [string]$it[2]
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    $failed = @{}
    foreach ($path in $groups.Keys) {
        $script:LastIniWriteError = ''
        try { Set-IniValuesBatch $path $groups[$path] } catch { $script:LastIniWriteError = $path }
        if ($script:LastIniWriteError -eq $path) { $failed[[string]$path] = $true }
    }
    # 写失败的键不能直接丢：放回防抖队列，2 秒后再试，避免“界面显示已保存、磁盘其实没写”。
    if ($failed.Count -gt 0) {
        foreach ($it in $items) {
            try {
                $p = $(if ($it[0]) { [string]$it[0].IniPath } else { $IniPath })
                if ($failed.ContainsKey($p)) {
                    $key = $(if ($it[0]) { 'S|' + $p + '|' + [string]$it[1] } else { 'G|' + [string]$it[1] })
                    $script:PendIni[$key] = $it
                }
            } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        if ($script:PendIni.Count -gt 0) { $script:PendAt = (Get-Date).AddSeconds(2) }
    }
}
# 「这个键到底存过没有」：区分「没存过」和「存了个空值」。# 空 API KEY 就靠它区分——空值表示「明确不鉴权」，没存过才回落到默认密钥。
function Test-SlotIniKey([object]$slot, [string]$key) {
    if (-not $slot) { return $false }
    if (-not (Test-Path -LiteralPath $slot.IniPath)) { return $false }
    return (Get-IniMap $slot.IniPath).ContainsKey($key)
}
function Test-IniKey([string]$key) {
    if (-not (Test-Path -LiteralPath $IniPath)) { return $false }
    return (Get-IniMap $IniPath).ContainsKey($key)
}
# 删掉一个键（声音模型槽位里混进来的 LLM 专用键要清掉）
function Remove-SlotIniKey([object]$slot, [string]$key) {
    if ($script:ReadOnlyCheck) { return }
    if (-not $slot) { return }
    if (-not (Test-Path -LiteralPath $slot.IniPath)) { return }
    $keep = @()
    $hit = $false
    foreach ($l in @(Get-Content -LiteralPath $slot.IniPath -Encoding UTF8)) {
        $i = $l.IndexOf('=')
        if ($i -gt 0 -and $l.Substring(0, $i).Trim() -eq $key) { $hit = $true; continue }
        $keep += $l
    }
    if (-not $hit) { return }
    if (Write-IniLines $slot.IniPath $keep) { $script:IniCache.Remove($slot.IniPath) }
}
# 这个模型最近一次装载记录（ini 还没写过时拿它当默认）
function Get-SlotRecInfo([object]$slot) {
    if (-not $slot) { return $null }
    # 传进来的可能是只带 IniPath 的临时对象（测试/内部调用），没有 RecPath 时直接返回，别让 Test-Path 抛空路径
    if (-not $slot.PSObject.Properties['RecPath'] -or -not $slot.RecPath) { return $null }
    if (-not (Test-Path -LiteralPath $slot.RecPath)) { return $null }
    $txt = ''
    try {
        $fs = New-Object IO.FileStream($slot.RecPath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object IO.StreamReader($fs,(New-Object Text.UTF8Encoding($false)))
            $txt = $sr.ReadToEnd()
        } finally { $fs.Dispose() }
    } catch { return $null }
    $lines = @(($txt -split "`r?`n") | Where-Object { $_.Trim() })
    if ($lines.Count -eq 0) { return $null }
    # 装载记录是「最新的写在第一行」（Add-LoadRecord 就是这样往前插的），
    # 所以这里必须取第一行；以前取最后一行，拿到的是最古老的一条记录
    $c = $lines[0].Split('|')
    if ($c.Count -lt 1 -or -not $c[0]) { return $null }
    # 装载记录里还带着上次的上下文/占比（LLM 记录是 Path|Alias|Ctx|Pct|Moe），
    # 以前只回 Path/Alias，切槽位时这段设置就丢了
    return [pscustomobject]@{
        Path = $c[0]
        Alias = $(if ($c.Count -gt 1) { $c[1] } else { '' })
        Ctx = $(if ($c.Count -gt 2) { $c[2] } else { '' })
        Pct = $(if ($c.Count -gt 3) { $c[3] } else { '' })
        Moe = $(if ($c.Count -gt 4) { $c[4] } else { '' })
    }
}

# 槽位端口的「出厂默认」：装载器设置.ini 的 端口1…端口4（分发时只改这几行就能整体换端口）
# 老 ini 没有这些键时回落 0（表示"没配"），由调用方决定回退，不写盘、不报错
function Get-SlotPortIniDefault([int]$idx) {
    $n = 0
    try {
        $v = [string](Get-IniValue ('端口' + [string]$idx))
        if ($v -match '^\s*\d{1,5}\s*$') { $n = [int]$v.Trim() }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($n -lt 1 -or $n -gt 65535) { return 0 }
    return $n
}

function Get-SlotPortDefault([int]$idx) {
    $n = Get-SlotPortIniDefault $idx
    if ($n -lt 1) { $n = 1233 + $idx }
    return $n
}

function Get-SlotPortOf([object]$slot) {
    $idx = 1
    try { $idx = [int]$slot.Idx } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 1) 装载器设置.ini 的 端口N 是唯一权威：分发换端口只动这一处
    $n = Get-SlotPortIniDefault $idx
    # 2) 老配置没有 端口N：沿用该槽位 ini 的 端口（向后兼容，行为与旧版一致）
    if ($n -lt 1) {
        try {
            $v = Get-SlotIni $slot '端口'
            if ($v -match '^\d+$') { $n = [int]$v }
            # C-27：端口填了非法值（非纯数字）时显式留痕，再回退默认端口，不再静默忽略。
            elseif ($v) { try { Write-StartLog ('槽位「' + $slot.Name + '」端口配置脏值已忽略：' + $v + '，回退默认端口') } catch {} }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    # 3) 都没有：按序号给出最终兜底
    if ($n -lt 1 -or $n -gt 65535) { $n = Get-SlotPortDefault $idx }
    if ($n -lt 1 -or $n -gt 65535) { $n = [int]$slot.Port }
    $slot.Port = $n
    return $n
}
# 程序一启动就把每个槽位自己 ini 里的端口读出来：右侧卡片的显示、启动、停止全靠它，
# 以前只有「切换到此」才读，没切过的槽位会一直用默认 1233+序号（改过端口的槽位会起错端口、停不掉）
foreach ($sl0 in $script:Slots) { [void](Get-SlotPortOf $sl0) }
# 路径不存在就照实留着，由界面提示「找不到模型文件」；不再跨盘或扫目录找同名文件。
# 装载器只负责装载用户配置好的模型，不负责猜用户把模型挪到哪了。

