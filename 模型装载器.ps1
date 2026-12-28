# DIY-AI模型装载（脚本版，不封装 EXE）
# 用法：右键「使用 PowerShell 运行」，或在 PowerShell 里执行
#       powershell -NoProfile -ExecutionPolicy Bypass -File ".\模型装载器.ps1"
#       （脚本按自身所在目录定位，不绑定具体盘符与安装路径）
# R5-W4-N19：-ExecutionPolicy Bypass 仅对本次进程/本脚本生效，不修改用户全局执行策略；
#   发布版本建议对 .ps1 做数字签名；终端用户无需也不应去改本机全局策略。

# ==================== 启动日志 & 出错自解释 ====================
# 目的：启动不起来时，别只是「一闪没了」。所有启动步骤都写进「启动日志.txt」，
# 出异常时弹窗说明「发生了什么 / 最可能的原因 / 可以怎么处理」，并把日志路径给出来。
$script:ScriptPath = $MyInvocation.MyCommand.Path
$script:StartLogPath = $null
$script:StartupPhase = $true
# L10 自检只读模式：在第一次写日志/配置之前识别，避免 -LayoutCheck/-SelfTest 污染副本
$script:ReadOnlyCheck = ($args -contains '-LayoutCheck') -or ($args -contains '-SelfTest') -or ($args -contains '-SelfTestPS2')

function Get-StartLogPath {
    if ($script:StartLogPath) { return $script:StartLogPath }
    $dir = $script:AppDir
    if (-not $dir) {
        if ($script:ScriptPath) { $dir = Split-Path -Parent $script:ScriptPath }
        elseif ($PSScriptRoot) { $dir = $PSScriptRoot }
        else { $dir = (Get-Location).Path }
    }
    $script:StartLogPath = Join-Path $dir '启动日志.txt'
    return $script:StartLogPath
}
function Write-StartLog([string]$msg) {
    if ($script:ReadOnlyCheck) { return }
    try {
        $p = Get-StartLogPath
        # 启动日志只增不减会拖慢启动；超过 2MB 滚动，固定保留 3 份（.1/.2/.3），旧份自动清理。
        try {
            if (Test-Path -LiteralPath $p) {
                $fi = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue
                if ($fi -and $fi.Length -gt 2MB) {
                    for ($ri = 3; $ri -ge 1; $ri--) {
                        $oldL = "$p.$ri"
                        if ($ri -eq 1) { $newL = $p } else { $newL = "$p.$($ri - 1)" }
                        if (Test-Path -LiteralPath $oldL) { Remove-Item -LiteralPath $oldL -Force -ErrorAction SilentlyContinue }
                        if (Test-Path -LiteralPath $newL) { Move-Item -LiteralPath $newL -Destination $oldL -Force -ErrorAction SilentlyContinue }
                    }
                }
            }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $line = ('[' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '] ' + $msg)
        [IO.File]::AppendAllText($p, $line + "
", (New-Object Text.UTF8Encoding $true))
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}
function Get-ErrorCauses([string]$msg) {
    $m = ''
    try { $m = $msg.ToLower() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($m -match '禁止运行脚本|execution_policy|disabled') {
        return "- 执行策略把脚本拦下了（组策略或安全软件强制 Restricted）。
  处理：管理员 PowerShell 里执行 Set-ExecutionPolicy RemoteSigned -Scope LocalMachine"
    }
    if ($m -match '无法加载|拒绝访问|access is denied|unauthorizedaccess') {
        return "- 权限不够，或被杀毒/安全软件拦了（360、火绒、Defender 都可能）。
  处理：右键「以管理员身份运行」；把本文件夹加进安全软件白名单后重试。"
    }
    if ($m -match 'add-type|程序集|system.windows.forms|system.drawing|assembly') {
        return "- 系统缺少 .NET Framework / WinForms 组件（Win7 精简版或镜像损坏时会这样）。
  处理：安装 .NET Framework 3.5（Win7）或 4.x，再运行「自检环境.cmd」看 WinForms 是否可用。"
    }
    if ($m -match 'outofmemory|内存不足') {
        return "- 内存不足，或上下文/显存占比设得太大。
  处理：关掉别的程序；把 ini 里的「上下文」临时改小（比如 8192），或删掉 ini 恢复默认。"
    }
    if ($m -match 'ico|图标') {
        return "- 图标文件读不出来（缺失或损坏）。程序会用系统默认图标继续跑，不影响使用；
  想恢复就重跑 源码\make-icon.ps1 重新生成 图标\DIYAI.ico。"
    }
    if ($m -match '路径|path|not found|找不到|does not exist') {
        return "- 路径不对：整个程序文件夹被移动/改名过，或者只搬了「模型装载器」这一层。
  处理：把 models 放回「模型装载器」的上一级；运行时（python/WebView2/llama.cpp）已在「模型装载器\runtime」内。"
    }
    return "- 具体原因看上面的信息和「启动日志.txt」。
  常见原因：安全软件拦截、权限不足、系统缺 .NET 组件、文件被移动过（models 找不到 / 模型装载器\runtime 缺失）。"
}
# 弹任何窗之前，先确保主窗是可见的：主窗收在托盘里时，挂在它下面的 MessageBox 会跟着变"隐形"却仍然锁住界面
function DlgOwner {
    # 只把主窗摆出来，不跑 DoEvents：避免在按钮回调里再抽一次消息，导致弹窗重入/被自己盖住
    try {
        if ($form -and -not $form.Visible) {
            $form.ShowInTaskbar = $true
            $form.Show()
            if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
        }
        if ($form) { $form.Activate() }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $form
}

function Show-StartError([string]$summary, [string]$causes) {
    $logPath = ''
    try { $logPath = Get-StartLogPath } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $body = "启动失败：$summary

可能的原因：
$causes

详细日志：$logPath"
    Write-StartLog ('启动失败：' + $summary)
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
        [void][Windows.Forms.MessageBox]::Show($body, 'DIY-AI模型装载 - 启动失败', 'OK', 'Error')
    } catch {
        try { Write-Host $body } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
}

# 脚本级 trap：启动阶段出错就弹窗并退出；进入消息循环后的偶发错误只记日志，不让整个程序退出
trap {
    $errMsg = ''
    try { $errMsg = $_.Exception.Message } catch { $errMsg = [string]$_ }
    try { Write-StartLog ('运行出错：' + $errMsg) } catch {
        # 极端情况：连日志函数都还没定义好，就直接写文件，绝不让原因消失
        try {
            if (-not $script:ReadOnlyCheck) {
            $dir2 = $script:AppDir
            if (-not $dir2) { $dir2 = Split-Path -Parent $script:ScriptPath }
            [IO.File]::AppendAllText((Join-Path $dir2 '启动日志.txt'), ('[' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '] 早期出错：' + $errMsg + "
"), (New-Object Text.UTF8Encoding $true)) }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
    try {
        $pos = $_.InvocationInfo.PositionMessage
        if ($pos) { try { Write-StartLog ('出错位置：' + ($pos -replace "
", ' ')) } catch {} }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($script:StartupPhase) {
        Show-StartError $errMsg (Get-ErrorCauses $errMsg)
        exit 1
    }
    continue
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# 流监控要靠 user32 的滚动条 API 判断「用户是不是往上翻走了」。
# 这个类型以前只被引用、从未定义，每次调用都抛异常又被 catch 吞掉，
# 结果 $atBottom 恒为 true：用户往上翻日志，每秒被拽回底部。
if (-not ('W32LOG' -as [type])) {
    try {
        Add-Type -Name 'W32LOG' -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool GetScrollRange(IntPtr hWnd, int nBar, out int lpMinPos, out int lpMaxPos);
[DllImport("user32.dll")] public static extern int GetScrollPos(IntPtr hWnd, int nBar);
'@ -ErrorAction Stop
    } catch { Write-StartLog ('滚动条 API 定义失败（流监控将始终自动滚到底）：' + $_.Exception.Message) }
}
# 界面线程里任何没接住的错误都不许"静默消失"：写日志 + 弹窗说清楚，按钮不会再"点了没反应"
[Windows.Forms.Application]::SetUnhandledExceptionMode([Windows.Forms.UnhandledExceptionMode]::CatchException)
[Windows.Forms.Application]::add_ThreadException({
    param($sender, $ev)
    $m = ''
    try { $m = $ev.Exception.Message } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try {
        $stk = ''
        try {
            $ex = $ev.Exception
            $stk = [string]$ex.StackTrace
            try { $pst = [string]$ex.ScriptStackTrace; if ($pst) { $stk = $pst + "`r`n" + $stk } } catch { }
        } catch { }
        Write-StartLog ('[界面异常] ' + $m + $(if ($stk) { "`r`n" + $stk } else { '' }))
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；写启动日志失败不影响界面
    try {
        [void][Windows.Forms.MessageBox]::Show((DlgOwner), ("界面出错了：" + $m + "

已写进 启动日志.txt；点「确定」后界面还能继续用。"), 'DIY-AI模型装载', 'OK', 'Error')
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
})

Write-StartLog ('开始启动：PowerShell ' + $PSVersionTable.PSVersion.ToString() + '，脚本 ' + $script:ScriptPath)

# 系统版本自检：界面本身在 Win7 起可用，XP / Vista / 32 位系统跑不了推理引擎，先说清楚
$script:OSMajor = 6; $script:OSMinor = 1; $script:OSLabel = '未知'
try {
    $v = [Environment]::OSVersion.Version
    $script:OSMajor = $v.Major; $script:OSMinor = $v.Minor
    $script:OSLabel = [Environment]::OSVersion.VersionString
    Write-StartLog ('系统版本：' + $script:OSLabel + '，64 位进程=' + [Environment]::Is64BitProcess)
    if ($v.Major -lt 6) {
        [void][Windows.Forms.MessageBox]::Show(
            ("检测到 Windows " + $v.Major + "." + $v.Minor + "（XP / Server 2003 这一代）。

" +
             "界面能打开，但推理引擎跑不起来，原因：
" +
             "  1. 引擎是 64 位程序，32 位 XP 无法加载；
" +
             "  2. 引擎要求 PE 子系统 6.0（最低 Vista），XP 的加载器会直接拒绝；
" +
             "  3. 引擎依赖 UCRT / VC++ 2015+ 运行库，XP 没有；
" +
             "  4. 引擎用到 WakeAllConditionVariable 等 Vista 才有的 API；
" +
             "  5. Vulkan 驱动从 Win7 起才有，XP 无 GPU 路径。
`n" +
             "支持的最低系统是 Windows 7 SP1 64 位。
" +
             "这台机器上可以继续配置，但「装载并切换」不会成功。"),
            'DIY-AI模型装载 - 系统版本过低', 'OK', 'Warning')
        Write-StartLog '系统版本过低（<6.0），已提示用户'
    }
} catch { Write-StartLog ('系统版本检测失败：' + $_.Exception.Message) }

# ==================== 环境兼容层（老系统 / 缺 cmdlet 时自动降级） ====================
# 注意：本脚本大量使用 [类型]::new() 这类 PowerShell 5 语法，Win7 自带的 PS 2.0 解析不了，
# 需要先装 PowerShell 5.1（Win7 可装）。这里的兼容层只是为了在没有 Get-NetTCPConnection /
# Get-NetFirewallRule / Invoke-RestMethod / ConvertFrom-Json 的机器上仍能按能力挑实现。
$script:PSMajor = 0
try { $script:PSMajor = [int]$PSVersionTable.PSVersion.Major } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
$script:IsOldPS = ($script:PSMajor -lt 3)

# 脚本所在目录：PS2 没有 $PSScriptRoot，用 $MyInvocation 兜底
$script:AppDir = $null
if ($PSScriptRoot) { $script:AppDir = $PSScriptRoot }
elseif ($MyInvocation.MyCommand.Path) { $script:AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
elseif ($MyInvocation.MyCommand.Definition) { $script:AppDir = Split-Path -Parent $MyInvocation.MyCommand.Definition }
if (-not $script:AppDir) { $script:AppDir = (Get-Location).Path }
# 允许外部指定程序目录（以后封成单文件 EXE 时，脚本会被解到临时目录，靠这个把「程序目录」传进来）。
# 必须在写第一条日志、拼 LogPath 之前解析，否则早期日志会落到解压出来的临时目录里。
for ($i = 0; $i -lt $args.Count; $i++) {
    if ($args[$i] -eq '-AppDir' -and $args.Count -gt ($i + 1)) { $script:AppDir = [string]$args[$i + 1] }
}
# 便携运行数据目录：WebView2 缓存、设备号等运行数据统一放在程序目录内，不再写入系统用户目录。
$script:RuntimeDataDir = Join-Path $script:AppDir '运行数据'
# 运行时交付层（scripts\runtime-bootstrap）：离线包校验/解压/本地覆盖/导入等本地能力保留在该开发与离线运维目录内。
# 产品边界（最终口径）：主脚本不 dot-source、不加载该模块，普通 UI/托盘/后台任务不接入其下载、安装、依赖获取或计划动作；
# 引擎/运行时随发行包集成，主流程与后台任务不自动下载、更新、替换 llama.cpp / sd.cpp / Piper / Python 或其他引擎依赖。
# 该目录仅供显式开发、打包与离线运维使用，用户未主动触发时不联网；模块函数不进入产品可达调用链。
# ==================== 模块路径归一（通用适配） ====================
# 装载器可能被 PowerShell 7、沙箱或其他宿主拉起；Windows PowerShell 5.1 会继承对方的
# PSModulePath，先命中 PowerShell 7 下的同名模块，出现「命令存在但模块加载失败」。
# 这里把本机 PowerShell 自己的模块目录放到最前，过滤明显的 PowerShell 7 / pwsh 路径；
# 用户自己的模块目录仍保留，不改变模块搜索的其余部分。
try {
    $isDesktopPS = $true
    try { $isDesktopPS = ($PSVersionTable.PSEdition -eq 'Desktop') } catch { $isDesktopPS = ($script:PSMajor -lt 6) }

    $preferred = @()
    if ($PSHOME) {
        $cand = Join-Path $PSHOME 'Modules'
        if (Test-Path -LiteralPath $cand -PathType Container) { $preferred += $cand }
    }
    if ($isDesktopPS) {
        $sysRoot = [string]$env:SystemRoot
        if (-not $sysRoot) { try { $sysRoot = [Environment]::GetFolderPath('Windows') } catch {} }
        if ($sysRoot) {
            $sysDir = 'System32'
            try { if (-not [Environment]::Is64BitProcess) { $sysDir = 'SysWOW64' } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $cand = Join-Path $sysRoot ($sysDir + '\WindowsPowerShell\v1.0\Modules')
            if (Test-Path -LiteralPath $cand -PathType Container) { $preferred += $cand }
        }
        $pf = ''
        try {
            if ([Environment]::Is64BitProcess) { $pf = [string]$env:ProgramFiles }
            else { $pf = [string]${env:ProgramFiles(x86)} }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if (-not $pf) { try { $pf = [string]$env:ProgramFiles } catch {} }
        if ($pf) {
            $cand = Join-Path $pf 'WindowsPowerShell\Modules'
            if (Test-Path -LiteralPath $cand -PathType Container) { $preferred += $cand }
        }
    }

    $inherited = @()
    try { $inherited = @($env:PSModulePath -split ';') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $filtered = @()
    foreach ($mp in $inherited) {
        $mp = [string]$mp
        if ([string]::IsNullOrWhiteSpace($mp)) { continue }
        if ($isDesktopPS -and ($mp -match '(?i)([\\/]PowerShell[\\/]7[\\/]Modules|[\\/]pwsh[\\/]Modules)')) { continue }
        $filtered += $mp
    }

    $seen = @{}
    $final = @()
    foreach ($mp in @($preferred + $filtered)) {
        if ([string]::IsNullOrWhiteSpace($mp)) { continue }
        $mp = ([string]$mp).Trim()
        if (-not (Test-Path -LiteralPath $mp -PathType Container)) { continue }
        $key = ($mp -replace '[\\/]$','').ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $final += $mp
    }
    if ($final.Count -gt 0) {
        $env:PSModulePath = ($final -join ';')
        Write-StartLog ('模块路径已归一：' + $final.Count + ' 条；PowerShell=' + $PSVersionTable.PSVersion.ToString())
    }
} catch { try { Write-StartLog ('模块路径归一失败：' + $_.Exception.Message) } catch {} }
# 界面异常日志先指到程序目录下的引擎日志：Select-Slot 之前也可能出错，
# 以前这个变量要到很后面才赋值，早期的界面异常只弹窗、日志里什么都没留
$script:LogPath = Join-Path $script:AppDir '引擎输出.log'   # 占位：Select-Slot 之后一律换成 $script:Cur.LogPath（这是引擎输出，不是启动日志）

# ==================== 模块装载（P1 拆分：按原执行顺序点源，共享同一脚本作用域） ====================
# 规则：点源子文件里 $args 为空、$PSScriptRoot 指向子目录；命令行参数统一用 $script:LaunchArgs。
# 含顶层 exit/return 的早退流程（自检/单实例/托盘自测/布局自检/使用须知）原样内联在本文件，保证退出语义不变。
$script:LaunchArgs = @($args)

. (Join-Path $PSScriptRoot 'loader\net\远程互联-基础.ps1')

. (Join-Path $PSScriptRoot 'loader\net\广告位.ps1')

# ---------- <入口内联:自检与单实例>（L1526-L1636 原样内联） ----------
# 自检：powershell -File 模型装载器.ps1 -SelfTest  → 只打印环境与各项能力，不开界面
# 加 -SelfTestPS2 会强制走 Win7/PS2 的兜底分支（netstat 解析、netsh 防火墙、JavaScriptSerializer），
# 用来在新机器上确认兜底路径也能跑通（Win11 上也能测，不需要真的装 PS2）
if (($args -contains '-SelfTest') -or ($args -contains '-SelfTestPS2')) {
    if ($args -contains '-SelfTestPS2') { $script:IsOldPS = $true }
    Write-Output ('PowerShell        ' + $PSVersionTable.PSVersion.ToString() + '  （走 PS2 兜底分支=' + $script:IsOldPS + '）')
    Write-Output ('脚本目录          ' + $script:AppDir)
    try { Write-Output ('CLR / .NET        ' + [System.Environment]::Version.ToString()) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Write-Output ('WinForms 可用      ' + [bool]([Windows.Forms.Form]::new())) } catch { Write-Output 'WinForms 不可用' }
    Write-Output ('本机 IPv4         ' + (Get-LanIPv4))
    # 端口不再写死：优先取 装载器设置.ini 的 端口1，再从 地址0 里解析，最后才回落 1234
    $stPort = 1234
    try {
        $stIni = Join-Path $script:AppDir '装载器设置.ini'
        if (Test-Path -LiteralPath $stIni) {
            $stMap = @{}
            foreach ($stLn in [IO.File]::ReadAllLines($stIni, [Text.Encoding]::UTF8)) {
                $stI = $stLn.IndexOf('=')
                if ($stI -gt 0) { $stMap[$stLn.Substring(0, $stI).Trim()] = $stLn.Substring($stI + 1).Trim() }
            }
            if ($stMap['端口1'] -match '^\d{1,5}$') { $stPort = [int]$stMap['端口1'] }
            elseif ($stMap['地址0'] -match ':(\d{2,5})(?:/|$)') { $stPort = [int]$Matches[1] }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    Write-Output ('槽位 1 端口       ' + $stPort)
    Write-Output ('TCP 连接数        ' + (Get-TcpEstablished $stPort).Count)
    Write-Output ('拉黑规则数        ' + (Get-BlockRuleNames).Count)
    Write-Output ('JSON 解析         ' + (ConvertFrom-JsonCompat '{"a":1,"b":{"c":[2,3]}}').b.c[1])
    try {
        $r = ConvertFrom-JsonCompat (Get-HttpText ('http://127.0.0.1:' + $stPort + '/v1/models') $null 3)
        Write-Output ('HTTP+JSON         ' + $r.data[0].id)
    } catch { Write-Output ('HTTP+JSON         没连上 ' + $stPort + '：' + $_.Exception.Message) }
    exit
}

# ---------- 单实例：已经有一个在托盘里跑，就别再开第二个（会互相覆盖设置） ----------
# 20261216（第十轮）：-LayoutCheck 是只读布局自检（不弹窗、不进消息循环、不写配置），不占 GUI 单实例锁，
# 这样用户已经把装载器开在桌面上时也能随时跑，不会弹「已经在托盘里运行了」。
$script:Mtx = $null
$gotMutex = $true
if (($args -notcontains '-LayoutCheck')) {
    $script:Mtx = New-Object Threading.Mutex($false, 'LocalAI_Loader_SingleInstance')
    $gotMutex = $false
    try { $gotMutex = $script:Mtx.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] {
        # 上次是被任务管理器强杀 / 崩溃退出的：锁被遗弃。这种情况要接管继续跑，
        # 否则下次启动会直接弹「启动失败」然后退出，用户以为程序坏了
        $gotMutex = $true
        Write-StartLog '上一个实例是被强制结束的（互斥锁被遗弃），本次直接接管'
    }
    if (-not $gotMutex) {
        Write-StartLog '已经有一个实例在托盘里运行，本次退出（exit 0）'
        [void][Windows.Forms.MessageBox]::Show(
            "装载器已经在托盘里运行了（看任务栏右下角的小图标）。

单击那个托盘图标就能回到界面（双击也行），不用再开一个。",
            'DIY-AI模型装载', 'OK', 'Information')
        exit 0
    }
    Write-StartLog ('单实例锁已拿到；程序目录=' + $script:AppDir)
}

# 模型根目录在程序目录的上一级（models\）；运行时在程序目录内（runtime\python / webview2 / llamacpp-vulkan），均按相对位置探测
# 引擎口径：只认发行目录内便携引擎；引擎版本与软件整包绑定，升级走新版本整包或经校验的离线运行时包，主流程不自动下载/更新引擎。
$script:BaseDir = Split-Path -Parent $script:AppDir
if (-not $script:BaseDir) { $script:BaseDir = $script:AppDir }
$EnginePath      = Join-Path $script:AppDir 'runtime\llamacpp-vulkan\llama-server.exe'
# 本机引擎目录：优先程序目录下的「引擎」，其次上一级（两种放置方式都认，换机器拷走哪个都能用）
$script:EngineRoot = Join-Path $script:AppDir '引擎'
if (-not (Test-Path -LiteralPath $script:EngineRoot)) { $script:EngineRoot = Join-Path $script:BaseDir '引擎' }
# 语音合成：本机装 Piper（ONNX）+ 一层 OpenAI 兼容小服务，不再依赖没装的 OmniVoice。
# 引擎路径指向 tts-server.cmd，参数和 llama.cpp 完全分开。
$TtsEnginePath   = Join-Path $script:EngineRoot 'piper\tts-server.cmd'
$TtsModelDir     = Join-Path $script:EngineRoot 'piper\voices'
# 语音识别（ASR）：本机离线转写，OpenAI 兼容 /v1/audio/transcriptions。
# 模型目录支持 faster-whisper（Whisper CTranslate2）、Whisper ONNX、SenseVoice、Paraformer、Zipformer/Transducer 等。
$AsrEnginePath   = Join-Path $script:EngineRoot 'asr\asr-server.cmd'
$AsrModelDir     = Join-Path $script:EngineRoot 'asr\models'
$OcrEnginePath   = Join-Path $script:EngineRoot 'ocr\ocr-server.cmd'
$OcrModelDir     = Join-Path $script:EngineRoot 'ocr\models'
$MusicEnginePath = Join-Path $script:EngineRoot 'music\music-server.cmd'
$MusicModelDir   = Join-Path $script:EngineRoot 'music\models'
# 实时变声（VC）：本机起 OpenAI 兼容的 VC 服务；模型目录由用户选择（MeanVC2 / Seed-VC / RVC 音色归装载器管）。
$VcEnginePath    = Join-Path $script:EngineRoot 'vc\vc-server.cmd'
$VcModelDir      = Join-Path $script:EngineRoot 'vc\models'
# 内置 Piper 原生可执行文件（嵌套 piper\piper\piper.exe，非 引擎\piper\piper.exe）；
# 存在时由 TTS 参数行显式传给服务，避免服务回退到内置 Python 内未安装的 pip 包 `python -m piper`。
$script:TtsPiperExe = Join-Path $script:EngineRoot 'piper\piper\piper.exe'
# 图像 / 视频：本机装 stable-diffusion.cpp 的 sd-server.exe（OpenAI 兼容 /v1/images/generations）。
$SdEnginePath    = Join-Path $script:EngineRoot 'sd\sd-server.exe'
$SdModelDir      = Join-Path $script:EngineRoot 'sd\models'
$SdVaePath       = Join-Path $SdModelDir 'wan-vae.safetensors'
$SdT5Path        = Join-Path $SdModelDir 'umt5-q4km.gguf'
# 20261215（模型4·API接入口）：槽位4 可以切成「API转发」类型——本机起一层 OpenAI 兼容聚合服务，
# 把请求出站转给线上大模型服务商；同时把槽位1–3 的本地模型聚合进同一份模型列表。
# 引擎就是 引擎\apihub\api-hub.cmd（.cmd 优先用 runtime\python 自带解释器，缺了才回落 PATH 上的 python）。
$HubEnginePath   = Join-Path $script:EngineRoot 'apihub\api-hub.cmd'
# 运行状态文件：装载器每 3 秒原子写一次，本机其它进程（书库 / hub 自身）只读它来发现「哪些槽位在跑、端口多少、模型名是什么」。
# 只放不含密钥的字段，密钥永远不进这个文件。
$script:RuntimeStatePath = Join-Path $script:AppDir '运行状态.json'
$script:CtlPort = 0
$script:CtlToken = ''
$script:CtlLoaderInstanceId = ''
$IniPath         = Join-Path $script:AppDir '装载器设置.ini'

# 9.3：首次启动由出厂模板生成用户 ini；已有 ini 一律不覆盖。模板与 ini 同为 UTF-8 无 BOM。
$iniTemplatePath = Join-Path $script:AppDir '装载器设置.ini.template'
if (-not (Test-Path -LiteralPath $IniPath) -and (Test-Path -LiteralPath $iniTemplatePath) -and -not $script:ReadOnlyCheck) {
    try { Copy-Item -LiteralPath $iniTemplatePath -Destination $IniPath -Force } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}


. (Join-Path $PSScriptRoot 'loader\core\显卡枚举.ps1')

. (Join-Path $PSScriptRoot 'loader\core\模型槽位.ps1')

. (Join-Path $PSScriptRoot 'loader\core\模型目录.ps1')

. (Join-Path $PSScriptRoot 'loader\core\装载记录.ps1')

. (Join-Path $PSScriptRoot 'loader\core\设置读写.ps1')

. (Join-Path $PSScriptRoot 'loader\net\内容安全策略.ps1')

. (Join-Path $PSScriptRoot 'loader\services\本地书库控制器.ps1')

. (Join-Path $PSScriptRoot 'loader\model\gguf层数.ps1')

. (Join-Path $PSScriptRoot 'loader\core\网络地址探测.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\界面初始化.ps1')
. (Join-Path $PSScriptRoot 'loader\ui\统一底座.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\主题与控件.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\视图-远程互联.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\视图-本地书库.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\视图-操作界面.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\布局.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\视图-流监控.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\视图-已连接信息.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\已连接与统计.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\显卡下拉.ps1')

. (Join-Path $PSScriptRoot 'loader\net\远程互联-桥接.ps1')

. (Join-Path $PSScriptRoot 'loader\net\远程互联-身份与信任.ps1')

. (Join-Path $PSScriptRoot 'loader\net\远程互联-离线库.ps1')

. (Join-Path $PSScriptRoot 'loader\net\远程互联-信令线路.ps1')
. (Join-Path $PSScriptRoot 'loader\net\DSH双向登记.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\地址模式.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\模型行.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\高级参数弹窗.ps1')

. (Join-Path $PSScriptRoot 'loader\core\装载逻辑.ps1')

. (Join-Path $PSScriptRoot 'loader\model\模型族识别.ps1')

. (Join-Path $PSScriptRoot 'loader\model\模型自识别.ps1')

. (Join-Path $PSScriptRoot 'loader\core\软件更新检查.ps1')

. (Join-Path $PSScriptRoot 'loader\ui\关于.ps1')

. (Join-Path $PSScriptRoot 'loader\core\部署方式.ps1')

. (Join-Path $PSScriptRoot 'loader\core\模型切换与启动.ps1')

. (Join-Path $PSScriptRoot 'loader\core\初始化.ps1')

. (Join-Path $PSScriptRoot 'loader\core\托盘与预热.ps1')

# ---------- <入口内联:托盘自测/布局自检/须知>（L16293-L16569 原样内联） ----------

$script:StartupPhase = $false

# 托盘自测（不开界面正常用，只给改完托盘逻辑后验一遍）：
#   powershell -File 模型装载器.ps1 -TrayTest
# 走「显示 → 收起 → 单击还原 → 最小化后再还原 → 已显示时再点一次」，全部通过才说明不会「点开又收」
if ($args -contains '-TrayTest') {
    $res = @()
    try {
        $form.Show(); [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 300
        $res += ('show=' + $form.Visible + '/' + $form.WindowState)

        Hide-Loader ''
        Start-Sleep -Milliseconds 200
        $res += ('hidden=' + $form.Visible)

        Show-Loader
        Start-Sleep -Milliseconds 200
        $res += ('restore1=' + $form.Visible + '/' + $form.WindowState)

        # 旧版 bug 路径：窗口还停在 Minimized 时再 Show，会触发 Resize 立刻收回托盘
        Hide-Loader ''
        $form.WindowState = 'Minimized'
        Start-Sleep -Milliseconds 200
        Show-Loader
        Start-Sleep -Milliseconds 300
        $res += ('restore2_min=' + $form.Visible + '/' + $form.WindowState)

        # 已经正常显示时再点托盘图标：必须什么都不做，不能收起来
        Show-Loader
        Start-Sleep -Milliseconds 200
        $res += ('again=' + $form.Visible + '/' + $form.WindowState)

        # 点最小化按钮：应当只是普通最小化，窗口仍 Visible，任务栏按钮还在，点一下就能还原
        $form.WindowState = 'Minimized'
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 300
        $res += ('minimize=' + $form.Visible + '/' + $form.WindowState)
        $res += ('min_taskbar=' + $form.ShowInTaskbar)

        # 从最小化状态点托盘图标还原：必须回到 Normal 并且真的可见
        Show-Loader
        Start-Sleep -Milliseconds 300
        $res += ('restore_from_min=' + $form.Visible + '/' + $form.WindowState)

        # ✕ 关闭才收进托盘：Visible=False
        Hide-Loader ''
        Start-Sleep -Milliseconds 200
        $res += ('close_to_tray=' + $form.Visible)

        # 走一遍系统真实路径：任务栏「最小化按钮」发的是 WM_SYSCOMMAND / SC_MINIMIZE，
        # 托盘/任务栏点一下发的是 SC_RESTORE。这里直接发消息，等价于真按按钮
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class Win32MinTest {
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
}
"@ -ReferencedAssemblies 'System.Windows.Forms'
        Show-Loader
        Start-Sleep -Milliseconds 200
        $hw = $form.Handle
        [Win32MinTest]::SendMessage($hw, 0x0112, [IntPtr]0xF020, [IntPtr]::Zero) | Out-Null
        [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 300
        $res += ('os_minimize=' + $form.Visible + '/' + $form.WindowState + '/iconic=' + [Win32MinTest]::IsIconic($hw))
        [Win32MinTest]::SendMessage($hw, 0x0112, [IntPtr]0xF120, [IntPtr]::Zero) | Out-Null
        [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 300
        $res += ('os_restore=' + $form.Visible + '/' + $form.WindowState + '/iconic=' + [Win32MinTest]::IsIconic($hw))
    } catch {
        $res += ('ERR=' + $_.Exception.Message)
    }
    try { Write-StartLog ('托盘自测：' + ($res -join ' | ')) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $res -join "`n"
    $script:ReallyExit = $true
    try { if ($ni) { $ni.Visible = $false } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return
}

# ===== 20261216（第十轮）：统一布局重叠自检（只算坐标，不弹窗、不进消息循环）=====
#   powershell -NoProfile -STA -File 模型装载器.ps1 -LayoutCheck
# 遍历每个状态下「所有自己 Visible=true（且父链都可见）的控件」，在窗体客户区坐标系里两两求交（祖孙关系除外），
# 外加单行标签文字实测宽 > 控件宽的告警；856 与 1024 两档宽度、操作/流监控/已连接/远程互联/本地书库 +
# 广告带 单槽/双槽/隐藏 + 槽位1(LLM)/槽位4(API转发) 全部跑一遍。
if ($args -contains '-LayoutCheck') {
    $script:LC = New-Object System.Collections.ArrayList
    function LC-Add([string]$s) { [void]$script:LC.Add($s) }
    function LC-OwnVisible($c) {
        try {
            $m = [System.Windows.Forms.Control].GetMethod('GetState', [System.Reflection.BindingFlags]'NonPublic,Instance')
            return [bool]$m.Invoke($c, @([int]2))
        } catch { return [bool]$c.Visible }
    }
    $lcRoot = $(if ($script:TitleContent) { $script:TitleContent } else { $form })
    function LC-Rect($ctl) {
        $x = $ctl.Location.X; $y = $ctl.Location.Y; $p = $ctl.Parent
        while ($p -and -not [object]::ReferenceEquals($p, $lcRoot)) { $x += $p.Location.X; $y += $p.Location.Y; $p = $p.Parent }
        return @{ X=$x; Y=$y; R=($x + $ctl.Width); B=($y + $ctl.Height) }
    }
    function LC-Name($c) {
        $t = ''
        try { $t = [string]$c.Text } catch { }
        $t = ($t -replace "`r|`n", ' ')
        if ($t.Length -gt 12) { $t = $t.Substring(0,12) + '..' }
        return ($c.GetType().Name + '[' + $t + ']')
    }
    $script:LcAll = @()
    function LC-Walk($parent, $chain, [bool]$parentVis) {
        foreach ($c in $parent.Controls) {
            if (-not (LC-OwnVisible $c)) { continue }
            if (-not $parentVis) { continue }
            $r = LC-Rect $c
            $script:LcAll += [pscustomobject]@{ C=$c; Name=(LC-Name $c); X=$r.X; Y=$r.Y; W=$c.Width; H=$c.Height; R=$r.R; B=$r.B; Anc=$chain }
            LC-Walk $c ($chain + @($c)) $true
        }
    }
    function LC-SetAd([bool]$on, [bool]$two) {
        $pnlAd.Visible = $on
        if ($on) {
            $pnlAdA.Visible = $true
            $pnlAdB.Visible = $two
            $picAdA.Visible = $false; $picAdB.Visible = $false
            $lblAdAText.Visible = $true
            $lblAdAText.Text = '芥末的AI记录 · 模型、插件与工具箱持续更新'
            $lblAdBText.Visible = $two
            $lblAdBText.Text = '芥末的AI记录 · 双槽右位'
        }
    }
    function LC-SetView([int]$view) {
        foreach ($c in $script:SetControls) { try { $c.Visible = ($view -eq 0) } catch { } }
        foreach ($c in $script:SlotSidebarControls) { try { $c.Visible = ($view -eq 0) } catch { } }
        foreach ($c in (Get-TtsControls)) { try { $c.Visible = $false } catch { } }
        $isHub0 = ($view -eq 0) -and $script:Cur -and (Is-ApiHubSlot $script:Cur)
        if ($pnlHub) { $pnlHub.Visible = [bool]$isHub0 }
        $txtLog.Visible  = ($view -eq 1)
        $btnLatest.Visible = ($view -eq 1)
        $lblLogHint.Visible = ($view -eq 1)
        $txtConn.Visible = ($view -eq 2)
        $lstConn.Visible = ($view -eq 2); $lblConnTitle.Visible = ($view -eq 2)
        $lstBlock.Visible = ($view -eq 2); $lblBlockTitle.Visible = ($view -eq 2)
        foreach ($b in @($btnConnRefresh,$btnConnBlock,$btnConnUnblock,$btnConnKick)) { $b.Visible = ($view -eq 2) }
        $pnlRemote.Visible = ($view -eq 3)
        $pnlLib.Visible = ($view -eq 4)
        if ($view -eq 0) { try { Apply-SlotKindUI } catch { } }
    }
    try {
        LC-Add ('LayoutCheck start; form.ClientSize=' + $form.ClientSize.Width + 'x' + $form.ClientSize.Height + '; content=' + $(if ($script:TitleContent) { $script:TitleContent.Width.ToString() + 'x' + $script:TitleContent.Height } else { 'none' }) + '; font=' + $form.Font.Name)
        $cases = @(
            @{ Id='ops-slot1-llm-ad1';      Slot=0; View=0; Ad=$true;  Two=$false },
            @{ Id='ops-slot4-hub-ad1';      Slot=3; View=0; Ad=$true;  Two=$false },
            @{ Id='ops-slot4-hub-ad2';      Slot=3; View=0; Ad=$true;  Two=$true  },
            @{ Id='ops-slot4-hub-adHidden'; Slot=3; View=0; Ad=$false; Two=$false },
            @{ Id='ops-slot1-llm-adHidden'; Slot=0; View=0; Ad=$false; Two=$false },
            @{ Id='log-ad1';                Slot=0; View=1; Ad=$true;  Two=$false },
            @{ Id='conn-ad1';               Slot=0; View=2; Ad=$true;  Two=$false },
            @{ Id='remote-ad1';             Slot=0; View=3; Ad=$true;  Two=$false },
            @{ Id='remote-adHidden';        Slot=0; View=3; Ad=$false; Two=$false },
            @{ Id='lib-ad1';                Slot=0; View=4; Ad=$true;  Two=$false }
        )
        foreach ($W in @(856, 1024, 1366, 1600)) {
            $form.ClientSize = [Drawing.Size]::new($W, (790 + [int]$script:UiTitleH))
            try { Update-LoaderChromeLayout } catch { }
            foreach ($case in $cases) {
                $script:CurIdx = [int]$case.Slot + 1
                $script:Cur = $script:Slots[[int]$case.Slot]
                LC-SetAd ([bool]$case.Ad) ([bool]$case.Two)
                LC-SetView ([int]$case.View)
                try { Update-SlotUI } catch { }   # 让卡片正文（模型名/副行/状态）进入与实际运行时一致的状态
                Update-ViewLayout
                $script:LcAll = @()
                LC-Walk $lcRoot @() $true
                $ov = @()
                $n = $script:LcAll.Count
                for ($i = 0; $i -lt $n; $i++) {
                    $a = $script:LcAll[$i]
                    for ($j = $i + 1; $j -lt $n; $j++) {
                        $b = $script:LcAll[$j]
                        $anc = $false
                        foreach ($p in $b.Anc) { if ([object]::ReferenceEquals($p, $a.C)) { $anc = $true; break } }
                        if (-not $anc) { foreach ($p in $a.Anc) { if ([object]::ReferenceEquals($p, $b.C)) { $anc = $true; break } } }
                        if ($anc) { continue }
                        $ow = [Math]::Min($a.R, $b.R) - [Math]::Max($a.X, $b.X)
                        $oh = [Math]::Min($a.B, $b.B) - [Math]::Max($a.Y, $b.Y)
                        if ($ow -gt 0 -and $oh -gt 0) {
                            $ov += ('OVERLAP ' + $a.Name + '(' + $a.X + ',' + $a.Y + ',' + $a.R + ',' + $a.B + ') ∩ ' + $b.Name + '(' + $b.X + ',' + $b.Y + ',' + $b.R + ',' + $b.B + ') ' + $ow + 'x' + $oh)
                        }
                    }
                }
                $tw = @()
                foreach ($e in $script:LcAll) {
                    $c = $e.C
                    if ($c -is [Windows.Forms.Label] -and -not $c.AutoSize -and -not $c.AutoEllipsis -and $c.Height -le 24) {
                        $t = [string]$c.Text
                        if ([string]::IsNullOrEmpty($t)) { continue }
                        $sz = [Windows.Forms.TextRenderer]::MeasureText($t, $c.Font, [Drawing.Size]::new(4000,4000), [Windows.Forms.TextFormatFlags]::NoPadding)
                        if ($sz.Width -gt ($c.Width + 1)) { $tw += ('TEXT_W ' + $e.Name + ' need=' + $sz.Width + ' have=' + $c.Width) }
                    }
                }
                # 内容区越界：广告带子树 / 统计带(lblStats) / 标签栏(capView,pnlView 子树) 之外，任何可见控件底 > contentBottom 都算越界
                $overC = @()
                foreach ($e in $script:LcAll) {
                    $skip = [object]::ReferenceEquals($e.C, $lblStats) -or [object]::ReferenceEquals($e.C, $capView) -or [object]::ReferenceEquals($e.C, $pnlView) -or [object]::ReferenceEquals($e.C, $pnlAd)
                    foreach ($p in $e.Anc) {
                        if ([object]::ReferenceEquals($p, $pnlAd) -or [object]::ReferenceEquals($p, $pnlView)) { $skip = $true }
                    }
                    if ($skip) { continue }
                    if ($e.B -gt $script:ContentBottom) { $overC += ('OVER_CONTENT ' + $e.Name + ' bottom=' + $e.B + ' > contentBottom=' + $script:ContentBottom) }
                }
                LC-Add ('=== W=' + $W + ' case=' + $case.Id + ' kind=' + [string]$script:Cur.Kind + ' view=' + $case.View + ' ad=' + $case.Ad + ' two=' + $case.Two)
                LC-Add ('  visible=' + $n + '  adBand=' + $(if ($script:AdBandTop -ge 0) { $script:AdBandTop } else { 'hidden' }) + '  contentBottom=' + $script:ContentBottom + '  adBottom=' + $(if ($script:AdBandTop -ge 0) { $pnlAd.Bottom } else { '-' }) + '  navY=' + $pnlView.Top + '  lblStatus=' + $lblStatus.Top + '..' + $lblStatus.Bottom + '  overlaps=' + $ov.Count + '  overContent=' + $overC.Count + '  textW=' + $tw.Count)
                foreach ($o in $ov) { LC-Add ('  ' + $o) }
                foreach ($o in $tw) { LC-Add ('  ' + $o) }
                foreach ($o in $overC) { LC-Add ('  ' + $o) }
                if ($case.View -eq 0) {
                    $p = $script:SlotUI
                    if ($p.Count -ge 4) { LC-Add ('  slotCard1=' + $p[0].Panel.Top + '..' + $p[0].Panel.Bottom + '  slotCard4=' + $p[3].Panel.Top + '..' + $p[3].Panel.Bottom + ' x=' + $p[3].Panel.Left + '..' + $p[3].Panel.Right + '  btnLoad=' + $btnLoad.Top + '..' + $btnLoad.Bottom + '  btnRowBottom=' + $btnAbout.Bottom) }
                }
                if ($case.View -eq 3) { LC-Add ('  pnlRemote=' + $pnlRemote.Top + '..' + $pnlRemote.Bottom + ' x=' + $pnlRemote.Left + '..' + $pnlRemote.Right + '  pnlRemoteBody=' + $pnlRemoteBody.Top + '..' + $pnlRemoteBody.Bottom + '(in pnlRemote) autoScroll=' + $pnlRemote.AutoScroll) }
                if ($case.View -eq 1) { LC-Add ('  txtLog=' + $txtLog.Top + '..' + $txtLog.Bottom) }
                if ($case.View -eq 2) { LC-Add ('  txtConn=' + $txtConn.Top + '..' + $txtConn.Bottom + '  grid=' + $btnConnRefresh.Top + '..' + $btnConnUnblock.Bottom + '  lstBlock=' + $lstBlock.Top + '..' + $lstBlock.Bottom) }
                if ($case.View -eq 4) { LC-Add ('  pnlLib=' + $pnlLib.Top + '..' + $pnlLib.Bottom + '  txtLibLog=' + $txtLibLog.Top + '..' + $txtLibLog.Bottom) }
                if ($case.Id -eq 'ops-slot4-hub-ad1') {
                    LC-Add ('  pnlHub=' + $pnlHub.Left + ',' + $pnlHub.Top + '..' + $pnlHub.Right + ',' + $pnlHub.Bottom + '  cmbKind=' + $cmbKind.Left + ',' + $cmbKind.Top + '..' + $cmbKind.Right + ',' + $cmbKind.Bottom)
                    LC-Add ('  hubTitle=' + $hubTitle.Top + '..' + $hubTitle.Bottom + '  hubSub=' + $hubSub.Top + '..' + $hubSub.Bottom + '  hubNote=' + $hubNote.Top + '..' + $hubNote.Bottom)
                    foreach ($ri3 in 0..2) {
                        $r3 = $script:HubRows[$ri3]
                        LC-Add ('  row' + ($ri3 + 1) + ' chk=' + $r3.Chk.Left + '..' + $r3.Chk.Right + ' / ' + $r3.Chk.Top + '..' + $r3.Chk.Bottom + '  name=' + $r3.Name.Left + '..' + $r3.Name.Right + ' type=' + $r3.Name.GetType().Name + '  model=' + $r3.Model.Left + '..' + $r3.Model.Right + '  to=' + $r3.To.Left + '..' + $r3.To.Right + '  dn=' + $r3.Dn.Left + '..' + $r3.Dn.Right)
                    }
                }
            }
        }
        # 名称列行为自检（20261216 第十轮）：拉取选中/换选 → 名称=模型名；无模型 → 留空；ini 旧名称保留
        try {
            $rN = $script:HubRows[0]
            $rN.Model.Items.Clear(); [void]$rN.Model.Items.Add('mock-model-a'); $rN.Model.SelectedIndex = 0
            $n1 = [string]$rN.Name.Text
            $rN.Model.Items.Clear(); $rN.History = ''; $rN.OldName = ''
            Update-HubRowName $rN
            $n2 = [string]$rN.Name.Text
            $rN.OldName = '旧名称A'
            $c0n = (Collect-HubPanel)[0]
            $n3 = [string]$c0n.Name
            [void]$rN.Model.Items.Add('mock-model-b'); $rN.Model.SelectedIndex = 0
            $c0n = (Collect-HubPanel)[0]
            LC-Add ('NAMECHK select(mock-model-a) UI="' + $n1 + '" | no-model UI="' + $n2 + '" | legacy(no model) Collect="' + $n3 + '" | model-set UI="' + [string]$rN.Name.Text + '" Collect="' + [string]$c0n.Name + '"')
        } catch { LC-Add ('NAMECHK_ERR ' + $_.Exception.Message) }
        LC-Add ('NAME control=' + $script:HubRows[0].Name.GetType().Name + ',' + $script:HubRows[1].Name.GetType().Name + ',' + $script:HubRows[2].Name.GetType().Name + ' noInputBox=' + (-not ($script:HubRows[0].Name -is [Windows.Forms.TextBox])) + ' rowHidden=' + (-not $script:HubRows[0].Name.Visible) + ',' + (-not $script:HubRows[1].Name.Visible) + ',' + (-not $script:HubRows[2].Name.Visible) + ' headerHidden=' + (-not $script:HubHeaders[1].Visible))
        $mw = [Windows.Forms.TextRenderer]::MeasureText('共 120 个', $script:HubRows[0].Cnt.Font, [Drawing.Size]::new(4000,4000), [Windows.Forms.TextFormatFlags]::NoPadding)
        LC-Add ('CNT120 width=' + $mw.Width + ' col=' + $script:HubRows[0].Cnt.Width)
        Update-HubBindTip
        $hubTipLen = 0
        try { $hubTipLen = ([string]$tipHubBind.GetToolTip($cmbHubBind)).Length } catch { }
        LC-Add ('HUBBIND keys=' + ($script:HubBindKeys -join ',') + ' items=' + $cmbHubBind.Items.Count + ' selected=' + $cmbHubBind.SelectedIndex + ' key1=' + $script:HubBindKeys[1] + ' key2=' + $script:HubBindKeys[2] + ' tipLen=' + $hubTipLen + ' v6=' + [bool](Get-V6IP))
        $hubTokenBtnOk = ($btnHubToken -and $pnlHub.Controls.Contains($btnHubToken) -and $btnHubToken.Left -ge 0 -and ($btnHubToken.Right -le $pnlHub.ClientSize.Width) -and $btnHubToken.Top -ge 0 -and ($btnHubToken.Bottom -le $pnlHub.ClientSize.Height))
        $tk1 = New-HubAccessToken
        $tk2 = New-HubAccessToken
        $tokenShapeOk = ($tk1 -match '^[A-Za-z0-9_-]{43}$' -and $tk2 -match '^[A-Za-z0-9_-]{43}$' -and $tk1 -ne $tk2)
        LC-Add ('HUBTOKEN btn=' + [bool]$btnHubToken + ' child=' + [bool]($btnHubToken -and $pnlHub.Controls.Contains($btnHubToken)) + ' boundsInPanel=' + [bool]$hubTokenBtnOk + ' pos=' + $(if ($btnHubToken) { "$($btnHubToken.Left),$($btnHubToken.Top),$($btnHubToken.Width)x$($btnHubToken.Height)" } else { '' }) + ' text=' + [string]($btnHubToken.Text) + ' rngShape=' + [bool]$tokenShapeOk)
    } catch {
        LC-Add ('LAYOUTCHECK_ERROR ' + $_.Exception.Message + ' @' + [string]$_.InvocationInfo.ScriptLineNumber)
    }
    ($script:LC -join "`n")
    $script:ReallyExit = $true
    return
}

# 进消息循环之前先弹使用须知：不同意 / 关窗口 = 直接退出，界面、托盘、引擎一概不启动
if (-not (Show-Disclaimer)) {
    try { $script:ReallyExit = $true } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { if ($ni) { $ni.Visible = $false; $ni.Dispose() } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { if ($script:Mtx) { $script:Mtx.ReleaseMutex(); $script:Mtx.Dispose() } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 拒绝须知路径同样走统一书库收尾（此路径一般无子进程，这里是兜底，避免旁路 return 漏回收）。
    try { Stop-LibraryOnExit } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Write-StartLog '用户未同意使用须知，按拒绝处理，直接退出' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return
}


. (Join-Path $PSScriptRoot 'loader\services\控制面服务.ps1')
