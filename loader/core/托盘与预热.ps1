# ---------- 托盘图标：默认就把窗口收在托盘里 ----------
$script:ReallyExit = $false

$ni = [Windows.Forms.NotifyIcon]::new()
$ni.Icon = $(if ($script:AppIcon) { $script:AppIcon } else { [Drawing.SystemIcons]::Application })
$ni.Text = 'DIY-AI模型装载（单击打开界面）'
$ni.Visible = $true

# 资源管理器重启（更新/崩溃/taskkill explorer）会把通知区图标清掉，而窗口此时是隐藏的，
# 用户再也找不到它。注册 TaskbarCreated 消息，收到就把图标重新加回去；注册失败就退回
# 「每 60 秒强制刷新一次图标」的兜底。
try {
    if (-not ('TrayMsgHost' -as [type])) {
        # .NET 10 的 WinForms 把 Message 转到了 System.Windows.Forms.Primitives：
        # PowerShell 7 下不带这个引用会编译失败（托盘兜底就只剩 60 秒刷新）
        $refAsm = @('System','System.Drawing','System.Windows.Forms')
        try {
            $wfd = [Windows.Forms.Form].Assembly.Location
            if ($wfd) {
                $pd = Join-Path (Split-Path -Parent $wfd) 'System.Windows.Forms.Primitives.dll'
                if (Test-Path -LiteralPath $pd) { $refAsm += $pd }
            }
        } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        Add-Type -ReferencedAssemblies $refAsm -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class TrayMsgHost : NativeWindow {
    [DllImport("user32.dll", CharSet=CharSet.Auto)] static extern int RegisterWindowMessage(string s);
    public event EventHandler TaskbarCreated;
    private int _msg;
    public TrayMsgHost() {
        _msg = RegisterWindowMessage("TaskbarCreated");
        var cp = new CreateParams();
        cp.Caption = "DIYAI_TrayMsgHost";
        cp.X = -10; cp.Y = -10; cp.Width = 1; cp.Height = 1;
        CreateHandle(cp);
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == _msg && TaskbarCreated != null) { try { TaskbarCreated(this, EventArgs.Empty); } catch {} }
        base.WndProc(ref m);
    }
}
"@
    }
    $script:TrayMsg = New-Object TrayMsgHost
    $script:TrayMsg.add_TaskbarCreated({ try { $ni.Visible = $true } catch {} })
    $script:TrayRestoreOk = $true
} catch {
    $script:TrayRestoreOk = $false
    Write-StartLog ('托盘消息窗注册失败，改用 60 秒兜底刷新：' + $_.Exception.Message)
}

$menu = [Windows.Forms.ContextMenuStrip]::new()
Ensure-LoaderNative
try {
    $menu.Renderer = [TechMenuRenderer]::new()
    $menu.BackColor = $C_PANEL2
    $menu.ForeColor = $C_TEXT
    $menu.ShowImageMargin = $false
} catch { }
$miOpen   = $menu.Items.Add('打开界面')
$miReload = $menu.Items.Add('装载并切换（当前设置）')
$miStop   = $menu.Items.Add('停止推理服务')
$miOpenFolder = $menu.Items.Add('打开日志 / 模型目录')
$miExit   = $menu.Items.Add('退出装载器')
$ni.ContextMenuStrip = $menu

function Show-Loader {
    # 已经在前台且没最小化：只抢一下焦点就回来，不重复 Show/改状态（每次改都触发重排，点起来就慢）
    if ($form.Visible -and $form.WindowState -eq 'Normal') {
        try { $form.Activate(); $form.BringToFront() } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        return
    }
    # 还原期间先关掉「最小化就收托盘」：Show 时窗口可能还停在 Minimized，
    # 那条 Resize 会在显示出来的同一瞬间把人又收进托盘，看起来就是「点开又没了」
    $script:TrayRestoring = $true
    try {
        # 先复位窗口状态，再 Show：反过来会在 Minimized 状态下显示，任务栏按钮一按就弹回最小
        if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
        if (-not $form.Visible) { $form.Show() }
        if ($form.WindowState -ne 'Normal') { $form.WindowState = 'Normal' }
        $form.Activate()
        $form.BringToFront()
    } finally {
        $script:TrayRestoring = $false
    }
}
function Hide-Loader([string]$tip) {
    # 还原过程中不要被反过来收起来
    if ($script:TrayRestoring) { return }
    # 只 Hide 就够了：窗口不可见时任务栏按钮自己会消失。
    # 不能再动 ShowInTaskbar——在隐藏窗口上改它会重建窗口句柄，任务栏上留下一个
    # 点不动的「幽灵按钮」，就成了「最小化后只剩任务栏图标、怎么点都不回来」
    $form.Hide()
    if ($tip) { $ni.ShowBalloonTip(1500, 'DIY-AI模型装载', $tip, 'Info') }
}

$miOpen.add_Click({ Show-Loader })
$miReload.add_Click({
    if ($script:IsBusy) {
        Show-Loader
        Set-Status '正在装载/停止，等这一步完成再点装载。' $C_WARN
        return
    }
    Show-Loader
    $btnLoad.PerformClick()
})
$miStop.add_Click({
    if ($script:IsBusy) {
        # 装载中被托盘点「停止」会直接杀掉正在加载的引擎，随后 btnLoad 报「引擎自己退出了」
        $ni.ShowBalloonTip(2000, '请稍候', '正在装载/停止中，等这一步完成再操作。', 'Info')
        return
    }
    $msgT = Stop-SlotEngine $script:Cur
    if ($msgT) {
        $ni.ShowBalloonTip(2500, '停止失败', ($(if ($script:Cur) { $script:Cur.Name } else { '当前槽位' }) + '：' + $msgT), 'Warning')
    } else {
        $ni.ShowBalloonTip(3000, '已停止', ('「' + $(if ($script:Cur) { $script:Cur.Name } else { '当前槽位' }) + '」的推理服务已停止。'), 'Info')
    }
    Update-SlotUI
})
# 产品边界：托盘菜单不提供「运行时自检/修复计划」入口；运行时交付层模块属开发/离线运维目录，不被产品加载、不在普通 UI 暴露其下载/安装/计划动作。
$miOpenFolder.add_Click({
    # 真实可点动作：优先选中引擎输出日志；其次选中启动日志；日志都不存在时再打开模型/脚本目录。
    # 不启动引擎、不弹模态阻塞；explorer /select 用单独参数并引号包裹含空格路径。
    try {
        $targetFile = $null
        if ($script:LogPath -and (Test-Path -LiteralPath $script:LogPath)) { $targetFile = $script:LogPath }
        else {
            $startLog = Get-StartLogPath
            if ($startLog -and (Test-Path -LiteralPath $startLog)) { $targetFile = $startLog }
        }
        if ($targetFile) {
            Start-Process -FilePath explorer.exe -ArgumentList ('/select,"' + $targetFile + '"')
            return
        }
        $dir = $script:AppDir
        if ($script:Cur -and $script:Cur.Path) {
            $parent = Split-Path -Parent ([string]$script:Cur.Path)
            if ($parent) { $dir = $parent }
        }
        if ($dir -and (Test-Path -LiteralPath $dir)) { Start-Process -FilePath explorer.exe -ArgumentList $dir }
    } catch {
        Write-StartLog ('打开日志/目录失败：' + $_.Exception.Message)
    }
})
$miExit.add_Click({
    # C-15：装载/停止进行中拦截退出，避免中途强杀引擎留下脏状态。
    if ($script:IsBusy) {
        $ni.ShowBalloonTip(2000, '请稍候', '正在装载/停止中，等这一步完成再退出。', 'Info')
        return
    }
    # 退出前先问一句：还有模型在跑的话，是彻底停掉（释放显存/端口），还是只关界面
    $running = @()
    foreach ($o in $script:Slots) { try { if (Test-SlotAlive $o) { $running += $o.Name } } catch {} }
    if ($running.Count -gt 0) {
        $r = [Windows.Forms.MessageBox]::Show((DlgOwner),
            ('还有 ' + $running.Count + ' 个模型在运行（' + ($running -join '、') + '）。' + "

" +
             '是 = 先停掉这些推理服务再退出（彻底释放显存与端口）' + "
" +
             '否 = 保留服务，只关掉装载器界面' + "
" +
             '取消 = 不退出'),
            '退出装载器', 'YesNoCancel', 'Question')
        if ($r -eq [Windows.Forms.DialogResult]::Cancel) { return }
        if ($r -eq [Windows.Forms.DialogResult]::Yes) {
            # 并行停：先把所有引擎 pid 一次性 Kill（一个 Stop-Process 调用传 pid 数组，系统层面并行），
            # 再逐个走 Stop-SlotEngine 只做收尾（清 cmd、清缓存、写日志），不用一个等一个
            $aliveSlots = @()
            foreach ($o in $script:Slots) { try { if (Test-SlotAlive $o) { $aliveSlots += $o } } catch {} }
            $killIds = @()
            foreach ($o in $aliveSlots) {
                if ([int]$o.Pid -gt 0) { $killIds += [int]$o.Pid }
                if ($o.PSObject.Properties['CmdPid'] -and [int]$o.CmdPid -gt 0) { $killIds += [int]$o.CmdPid }
            }
            if ($killIds.Count -gt 0) { try { Stop-Process -Id $killIds -Force -ErrorAction SilentlyContinue } catch {} }
            foreach ($o in $aliveSlots) { try { [void](Stop-SlotEngine $o) } catch {} }
            Write-StartLog ('退出：已停止所有推理服务（' + [string]$aliveSlots.Count + ' 个槽位，并行结束）')
        }
    }
    $script:ReallyExit = $true
    $ni.Visible = $false
    $form.Close()
})
$script:TrayRestoring = $false       # 正在从托盘还原：这期间不响应任何自动收起
$script:LastTrayClick = [DateTime]::MinValue
$script:MinHintShown = $false

$ni.add_DoubleClick({
    # 双击只负责把窗口拉出来；窗口本来就正常显示时不做任何事（绝不再收起来）
    if (-not $form.Visible -or $form.WindowState -eq 'Minimized') { Show-Loader } else { try { $form.Activate() } catch {} }
})
$ni.add_MouseClick({
    param($sender, $e)
    if ($e.Button -ne [Windows.Forms.MouseButtons]::Left) { return }
    # 系统会把一次双击拆成 两次 MouseClick + 一次 DoubleClick：不防抖就会「开了又收」
    $now = Get-Date
    if (($now - $script:LastTrayClick).TotalMilliseconds -lt 600) { return }
    $script:LastTrayClick = $now
    # 单击只做「收起来了就还原」；界面已经正常显示就什么都不做，点图标不会把它收起来
    if (-not $form.Visible -or $form.WindowState -eq 'Minimized') { Show-Loader }
})

$form.add_Resize({
    if ($script:TrayRestoring) { return }
    if ($form.WindowState -eq 'Minimized') {
        # 最小化按钮 = 普通最小化：窗口留在任务栏，点任务栏图标就能还原。
        # 以前这里直接 Hide 进托盘，Visible=false 之后任务栏按钮或托盘都点不回来，
        # 看起来就是「点最小化窗口就没了」。收进托盘只留给右上角 ✕。
        if (-not $script:MinHintShown) {
            $script:MinHintShown = $true
            try { $ni.ShowBalloonTip(2500, '已最小化到任务栏', '点任务栏上的装载器图标即可还原；点窗口右上角 ✕ 才会收进托盘后台运行。', 'Info') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        return
    }
    # 1.0.83：窗口一改大小就把四页按新的客户区重排（内部有防重入）
    try { Update-ViewLayout } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
})
$form.add_FormClosing({
    param($sender, $e)
    Flush-PendIni   # 关窗/退出前把防抖队列里最后那点输入写下去
    # C-15：退出确认只在托盘菜单弹一次；这里不再二次弹窗（避免同一次退出连问两遍）。
    if ($script:ReallyExit) { $script:ExitConfirmed = $true }
    if (-not $script:ReallyExit) {
        $e.Cancel = $true
        Hide-Loader '窗口已收进托盘（要彻底退出请用托盘菜单里的「退出装载器」）。'
        # 第一次点关闭时提示一次怎么真正退出，之后不再弹（否则每次关都弹很烦）
        if (-not $script:CloseHinted) {
            $script:CloseHinted = $true
            try { $ni.ShowBalloonTip(4000, '已收进托盘', '关闭窗口只是收进托盘，模型推理与本地书库服务仍在后台运行；要彻底停止：右键托盘图标 →「退出装载器」。', 'Info') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    }
})
# ==================== 启动预热：5 秒倒计时（正在加载） ====================
# 20261216：主窗显示后先展示 5 秒「正在加载」倒计时，期间把 WebView2 / 显卡 / 本地书库 / 远程互联页 /
# 广告配置 / 日志统计 / 连接信息等全部预热完，倒计时结束自动进入主界面，避免进入后及首次切页卡顿。
# 倒计时与步骤都由 UI 定时器分步驱动；长步骤内部 DoEvents 时定时器可重入，只刷新倒计时读数不重复派发步骤。
$script:BootSecs = 5
$script:BootLoading = $false
$script:BootBusy = $false
$script:BootOverlayHidden = $false
$script:BootSw = $null
$script:BootTimer = $null
$script:BootStepIndex = 0
$script:BootStepTotal = 6
$script:BootStepText = '准备预热…'
$script:BootAdJob = $null
$script:BootLineJob = $null
$script:BootAdDone = $false
$script:BootLineDone = $false
$script:BootGpuDone = $false
$script:BootLibDone = $false
$script:BootTailUntil = $null
$script:BootNextLibPoll = [DateTime]::MinValue
$script:BootSkip = ($script:LaunchArgs -contains '-TrayTest') -or ($script:LaunchArgs -contains '-LayoutCheck') -or ($script:LaunchArgs -contains '-SelfTest') -or ($script:LaunchArgs -contains '-SelfTestPS2')

$pnlBoot = [Windows.Forms.Panel]::new()
$pnlBoot.Dock = [Windows.Forms.DockStyle]::Fill
$pnlBoot.BackColor = $C_BG
$pnlBoot.Visible = $false
$pnlBoot.TabStop = $false
$pnlBootBox = [Windows.Forms.Panel]::new()
$pnlBootBox.Size = [Drawing.Size]::new(620, 280)
$pnlBootBox.BackColor = $C_PANEL
$lblBootTitle = [Windows.Forms.Label]::new()
$lblBootTitle.Text = 'DIY-AI 模型装载'
$lblBootTitle.Location = [Drawing.Point]::new(0, 0)
$lblBootTitle.Size = [Drawing.Size]::new(620, 42)
$lblBootTitle.TextAlign = [Drawing.ContentAlignment]::MiddleCenter
$lblBootTitle.Font = Get-UiFontRole 'SplashTitle'
$lblBootTitle.ForeColor = $C_TITLE
$lblBootCount = [Windows.Forms.Label]::new()
$lblBootCount.Text = '正在加载… 5 秒'
$lblBootCount.Location = [Drawing.Point]::new(0, 58)
$lblBootCount.Size = [Drawing.Size]::new(620, 76)
$lblBootCount.TextAlign = [Drawing.ContentAlignment]::MiddleCenter
$lblBootCount.Font = Get-UiFontRole 'SplashCount'
$lblBootCount.ForeColor = $C_ACCENT2
$lblBootStep = [Windows.Forms.Label]::new()
$lblBootStep.Text = '正在预热各项功能…'
$lblBootStep.Location = [Drawing.Point]::new(0, 146)
$lblBootStep.Size = [Drawing.Size]::new(620, 28)
$lblBootStep.TextAlign = [Drawing.ContentAlignment]::MiddleCenter
$lblBootStep.Font = Get-UiFontRole 'DialogBody'
$lblBootStep.ForeColor = $C_TEXT
$pnlBootBar = [TechProgressBar]::new()
$pnlBootBar.Location = [Drawing.Point]::new(100, 186)
$pnlBootBar.Size = [Drawing.Size]::new(420, 14)
$pnlBootBar.Minimum = 0
$pnlBootBar.Maximum = 500
$pnlBootBar.Value = 0
$lblBootHint = [Windows.Forms.Label]::new()
$lblBootHint.Text = '倒计时结束后自动进入主界面'
$lblBootHint.Location = [Drawing.Point]::new(0, 216)
$lblBootHint.Size = [Drawing.Size]::new(620, 24)
$lblBootHint.TextAlign = [Drawing.ContentAlignment]::MiddleCenter
$lblBootHint.Font = Get-UiFontRole 'Hint'
$lblBootHint.ForeColor = $C_HINT
$pnlBootBox.Controls.AddRange(@($lblBootTitle,$lblBootCount,$lblBootStep,$pnlBootBar,$lblBootHint))
$pnlBoot.Controls.Add($pnlBootBox)
$form.Controls.Add($pnlBoot)
$pnlBoot.BringToFront()
Initialize-LoaderTheme
Install-LoaderChrome

function Set-BootOverlayCenter {
    try {
        if (-not $pnlBoot -or -not $pnlBootBox) { return }
        $x = [int](($pnlBoot.ClientSize.Width - $pnlBootBox.Width) / 2)
        $y = [int](($pnlBoot.ClientSize.Height - $pnlBootBox.Height) / 2)
        if ($x -lt 0) { $x = 0 }
        if ($y -lt 0) { $y = 0 }
        $pnlBootBox.Location = [Drawing.Point]::new($x, $y)
    } catch { }
}
$pnlBoot.add_Resize({ Set-BootOverlayCenter })

function Get-BootStepLabel([int]$n) {
    switch ($n) {
        0 { return '正在预热网络配置（广告位 / 信令线路）…' }
        1 { return '正在预热 WebView2 运行组件…' }
        2 { return '正在预热显卡枚举…' }
        3 { return '正在启动本地书库服务…' }
        4 { return '正在预热远程互联页面…' }
        5 { return '正在预热日志、统计与连接信息…' }
        default { return '正在预热各项功能…' }
    }
}

function Start-BootHttpTextJob([string]$Url, [int]$TimeoutSec) {
    try {
        return Start-Job -ScriptBlock {
            param($u, $to)
            try {
                try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
                $req = [System.Net.HttpWebRequest]::Create($u)
                try { $req.MaximumAutomaticRedirections = 3 } catch { }
                try { $req.MaximumResponseHeadersLength = 64 } catch { }
                try { $req.Timeout = [int]($to * 1000) } catch { }
                try { $req.ReadWriteTimeout = [int]($to * 1000) } catch { }
                try { $req.UserAgent = 'DIY-AI-Loader' } catch { }
                $resp = $req.GetResponse()
                try {
                    $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
                    try { return $sr.ReadToEnd() } finally { try { $sr.Close() } catch { } }
                } finally { try { $resp.Close() } catch { } }
            } catch { return '' }
        } -ArgumentList $Url, $TimeoutSec -ErrorAction Stop
    } catch { return $null }
}

function Complete-BootAdJob {
    $job = $script:BootAdJob
    $raw = ''
    if ($null -ne $job) {
        try { $raw = (@($job | Receive-Job -ErrorAction SilentlyContinue) -join '') } catch { $raw = '' }
        try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
        $script:BootAdJob = $null
    }
    try { Update-AdSlot -UsePreloaded -PreloadedJson $raw } catch { }
    $script:AdNextRefresh = (Get-Date).AddSeconds(60)
    $script:BootAdDone = $true
}

function Complete-BootLineJob {
    $job = $script:BootLineJob
    $raw = ''
    if ($null -ne $job) {
        try { $raw = (@($job | Receive-Job -ErrorAction SilentlyContinue) -join '') } catch { $raw = '' }
        try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
        $script:BootLineJob = $null
    }
    $lines = $null
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        try {
            $j = ConvertFrom-JsonCompat $raw
            $lines = ConvertTo-RemoteLineList $j
        } catch { $lines = $null }
    }
    try { Update-RemoteServers -UsePreloaded -PreloadedLines $lines } catch { }
    $script:RemoteServersReady = $true
    $script:BootLineDone = $true
}

function Invoke-BootTailPoll {
    # 显卡后台枚举：完成就刷新下拉与提示，不让它留到进界面后首次刷新才渲染
    if (-not $script:BootGpuDone) {
        try {
            [void](Get-GpuDevices)
            if ($script:GpuNeedsRefresh -and -not $script:IsBusy) {
                $script:GpuNeedsRefresh = $false
                try { Fill-GpuCombo } catch { }
            }
            if ($script:GpuProbed -or (-not $script:GpuJob -and $script:GpuProbeError)) { $script:BootGpuDone = $true }
        } catch { $script:BootGpuDone = $true }
    }
    # 本地书库：只做 250ms TCP 探测，端口起来后刷新一次状态；没配置库目录则不空等
    if (-not $script:BootLibDone) {
        try { if (-not (Get-LibRoot)) { $script:BootLibDone = $true } } catch { }
        if (-not $script:BootLibDone) {
            $nowL = Get-Date
            if ($nowL -ge $script:BootNextLibPoll) {
                $script:BootNextLibPoll = $nowL.AddMilliseconds(400)
                try {
                    if (Test-LibPortOpen (Get-LibEffectivePort)) {
                        Refresh-LibStatus $false
                        $script:BootLibDone = $true
                    }
                } catch { $script:BootLibDone = $true }
            }
        }
    }
    # 广告位配置后台拉取
    if (-not $script:BootAdDone) {
        $bj = $script:BootAdJob
        if ($null -eq $bj) { Complete-BootAdJob }
        elseif ($bj.State -eq 'Completed' -or $bj.State -eq 'Failed') { Complete-BootAdJob }
    }
    # 信令线路后台拉取
    if (-not $script:BootLineDone) {
        $lj = $script:BootLineJob
        if ($null -eq $lj) { Complete-BootLineJob }
        elseif ($lj.State -eq 'Completed' -or $lj.State -eq 'Failed') { Complete-BootLineJob }
    }
}

function Stop-BootPrewarm {
    try { if ($script:BootTimer) { $script:BootTimer.Stop() } } catch { }
    foreach ($bj in @($script:BootAdJob, $script:BootLineJob)) {
        if ($null -ne $bj) {
            try { Stop-Job -Job $bj -ErrorAction SilentlyContinue } catch { }
            try { Remove-Job -Job $bj -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    $script:BootAdJob = $null
    $script:BootLineJob = $null
    $script:BootLoading = $false
    $script:BootBusy = $false
    try { if ($pnlBoot -and $pnlBoot.Visible) { $pnlBoot.Visible = $false } } catch { }
}

# 20261226：API转发（槽位4）默认随装载器自动启动，不再等待用户先配置线上 API。
function Invoke-DefaultApiHubStart {
    try {
        if ($script:BootSkip) { return }
        if (-not $script:Slots -or $script:Slots.Count -lt 4) { return }
        $hubSlot = $script:Slots[3]
        if (-not (Is-ApiHubSlot $hubSlot)) { return }
        if ((Get-SlotPhase $hubSlot) -ne 'stop') { return }
        if ($script:IsBusy) { return }
        # 启动时尚未切到槽位4，先把 ini 配置回填到面板，避免 Save-HubPanel 用空白控件覆盖已存配置。
        try { Sync-HubPanel } catch { }
        $script:HubStartAllowSavedModels = $true
        try {
            $err = [string](Start-SlotQuick $hubSlot)
        } finally {
            $script:HubStartAllowSavedModels = $false
        }
        if ($err) {
            try { Write-StartLog ('API转发默认启动失败：' + $err) } catch { }
        } else {
            try { Write-StartLog 'API转发已自动启动（槽位4，默认）' } catch { }
        }
        try { Update-DshLoaderRegistrar } catch { }
    } catch {
        try { Write-StartLog ('API转发默认启动异常：' + $_.Exception.Message) } catch { }
    }
}

function Start-DefaultApiHubDeferred {
    if ($script:BootSkip) { return }
    if ($script:HubBootAutoScheduled) { return }
    $script:HubBootAutoScheduled = $true
    try {
        $script:HubBootAutoTimer = [Windows.Forms.Timer]::new()
        $script:HubBootAutoTimer.Interval = 800
        $script:HubBootAutoTimer.add_Tick({
            if ($script:IsBusy) { return }
            try { $script:HubBootAutoTimer.Stop(); $script:HubBootAutoTimer.Dispose() } catch { }
            $script:HubBootAutoTimer = $null
            Invoke-DefaultApiHubStart
        })
        $script:HubBootAutoTimer.Start()
    } catch {
        try { Write-StartLog ('API转发默认启动定时器创建失败：' + $_.Exception.Message) } catch { }
    }
}

function Invoke-BootTick {
    if (-not $script:BootSw) { return }
    $el = 0.0
    try { $el = $script:BootSw.Elapsed.TotalSeconds } catch { return }
    $remain = [int][Math]::Ceiling([Math]::Max(0.0, [double]$script:BootSecs - $el))
    if ($remain -lt 0) { $remain = 0 }
    try {
        $lblBootCount.Text = '正在加载… ' + [string]$remain + ' 秒'
        $v = [int][Math]::Floor(($el / [double]$script:BootSecs) * 500.0)
        if ($v -lt 0) { $v = 0 }
        if ($v -gt 500) { $v = 500 }
        if ($pnlBootBar.Value -ne $v) { $pnlBootBar.Value = $v }
        if ($lblBootStep) { $lblBootStep.Text = $script:BootStepText }
    } catch { }
    # 到 5 秒先收起加载层进入主界面（即使某个长步骤还在内部 DoEvents 里收尾，也不拖住倒计时）
    if (-not $script:BootOverlayHidden -and $el -ge [double]$script:BootSecs) {
        $script:BootOverlayHidden = $true
        $script:BootLoading = $false
        try { $pnlBoot.Visible = $false } catch { }
        $script:BootTailUntil = (Get-Date).AddSeconds(15)
        try { Write-StartLog ('启动预热：5 秒倒计时结束（' + [math]::Round($el, 2) + ' 秒），进入主界面') } catch { }
    }
    if ($script:BootBusy) { return }
    if ($script:BootStepIndex -lt $script:BootStepTotal) {
        $n = [int]$script:BootStepIndex
        $script:BootStepIndex++
        $script:BootStepText = Get-BootStepLabel $n
        try { $lblBootStep.Text = $script:BootStepText } catch { }
        $script:BootBusy = $true
        try {
            switch ($n) {
                0 {
                    try {
                        $adUrl = $script:AdConfigUrl + $(if ($script:AdConfigUrl -match '\?') { '&' } else { '?' }) + 't=' + [string][DateTime]::Now.Ticks
                        $script:BootAdJob = Start-BootHttpTextJob $adUrl 3
                    } catch { $script:BootAdJob = $null }
                    try { $script:BootLineJob = Start-BootHttpTextJob 'https://jiemoai.work/api/link-endpoints' 2 } catch { $script:BootLineJob = $null }
                }
                1 { try { [void](Initialize-WebView2) } catch { } }
                2 { try { [void](Get-GpuDevices) } catch { } }
                3 { try { Start-LibBootServe } catch { } }
                4 { try { Open-RemoteView } catch { } }
                5 {
                    try { Read-NewLog } catch { }
                    try { Update-Stats } catch { }
                    try { Update-SlotUI } catch { }
                    try { Update-LibDailyLabel } catch { }
                    try { Save-RuntimeState } catch { }
                }
            }
        } catch {
            try { Write-StartLog ('启动预热步骤失败（' + [string]$n + '）：' + $_.Exception.Message) } catch { }
        } finally { $script:BootBusy = $false }
        return
    }
    $script:BootStepText = '正在完成预热…'
    $script:BootBusy = $true
    try { Invoke-BootTailPoll } catch { try { Write-StartLog ('启动预热后台检查失败：' + $_.Exception.Message) } catch { } } finally { $script:BootBusy = $false }
    if (-not $script:BootOverlayHidden) { return }
    $allDone = ($script:BootAdDone -and $script:BootLineDone -and $script:BootGpuDone -and $script:BootLibDone)
    $expired = ($script:BootTailUntil -and (Get-Date) -gt $script:BootTailUntil)
    if ($allDone -or $expired) {
        if (-not $script:BootAdDone) {
            # 超时：停掉后台任务，用本机缓存兜底（不阻塞界面）
            $bj0 = $script:BootAdJob
            if ($bj0) { try { Stop-Job -Job $bj0 -ErrorAction SilentlyContinue } catch { }; try { Remove-Job -Job $bj0 -Force -ErrorAction SilentlyContinue } catch { }; $script:BootAdJob = $null }
            try { Update-AdSlot -UsePreloaded -PreloadedJson '' } catch { }
            $script:AdNextRefresh = (Get-Date).AddSeconds(60)
            $script:BootAdDone = $true
        }
        if (-not $script:BootLineDone) {
            $lj0 = $script:BootLineJob
            if ($lj0) { try { Stop-Job -Job $lj0 -ErrorAction SilentlyContinue } catch { }; try { Remove-Job -Job $lj0 -Force -ErrorAction SilentlyContinue } catch { }; $script:BootLineJob = $null }
            $script:BootLineDone = $true
        }
        try { Write-StartLog ('启动预热：后台预热收尾（广告=' + [string]$script:BootAdDone + ' 线路=' + [string]$script:BootLineDone + ' 显卡=' + [string]$script:BootGpuDone + ' 书库=' + [string]$script:BootLibDone + ' 超时=' + [string]$expired + '）') } catch { }
        Stop-BootPrewarm
        try { Start-DefaultApiHubDeferred } catch { try { Write-StartLog ('API转发默认启动调度失败：' + $_.Exception.Message) } catch { } }
    }
}

function Start-BootPrewarm {
    try { Set-BootOverlayCenter } catch { }
    $pnlBoot.Visible = $true
    $pnlBoot.BringToFront()
    $script:BootLoading = $true
    $script:BootBusy = $false
    $script:BootOverlayHidden = $false
    $script:BootStepIndex = 0
    $script:BootStepText = '准备预热…'
    $script:BootAdDone = $false
    $script:BootLineDone = $false
    $script:BootGpuDone = $false
    $script:BootLibDone = $false
    $script:BootTailUntil = $null
    $script:BootNextLibPoll = (Get-Date)
    $script:BootAdJob = $null
    $script:BootLineJob = $null
    $script:BootSw = [Diagnostics.Stopwatch]::StartNew()
    try { $lblBootCount.Text = '正在加载… ' + [string]$script:BootSecs + ' 秒' } catch { }
    try { $lblBootStep.Text = $script:BootStepText } catch { }
    try { $pnlBootBar.Value = 0 } catch { }
    # 先占住 60 秒广告刷新，避免预热后台任务返回前 MonTimer 又同步拉一次
    $script:AdNextRefresh = (Get-Date).AddSeconds(60)
    if ($null -ne $script:BootTimer) { try { $script:BootTimer.Stop(); $script:BootTimer.Dispose() } catch { } }
    $script:BootTimer = [Windows.Forms.Timer]::new()
    $script:BootTimer.Interval = 50
    $script:BootTimer.add_Tick({ Invoke-BootTick })
    $script:BootTimer.Start()
    try { Write-StartLog '启动预热：开始 5 秒倒计时并预热各项功能' } catch { }
}

# 第一次打开就正常显示窗口；什么时候最小化 / 收进托盘完全由人自己点（最小化按钮或关闭按钮）
$form.add_Shown({
    try {
        $form.Activate()
        $form.BringToFront()
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 1.0.83：最小尺寸就钉在「初始客户区 856×790」对应的外框上（按实际测量算，DPI 缩放也跟着变），
    # 再往下拉就会把参数区挤坏，所以直接从窗口层面挡住，不靠滚动条兜底。
    try {
        if ($form.MinimumSize.Width -lt 400) { $form.MinimumSize = $form.Size }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Update-ViewLayout } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $script:BootSkip) {
        try { Start-BootPrewarm } catch {
            try { Write-StartLog ('启动预热初始化失败，直接进入主界面：' + $_.Exception.Message) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { if ($pnlBoot) { $pnlBoot.Visible = $false } } catch { }
            $script:BootLoading = $false
            try { Start-LibBootServe } catch { }
        }
        # 启动后延迟一次性静默检查软件自身更新；仅提示，不自动下载/安装/强制更新。
        try { Register-StartupUpdateCheck } catch { }
    }
    # 写在这里而不是 Run 之前：Run 之前窗口还没真正显示，日志里那句「窗口已显示」是假的
    Write-StartLog '界面构建完成，窗口已显示，进入消息循环'
    try { Start-DshLoaderRegistrar } catch { }
})
