# ---------- 流监控视图（整页） ----------
$script:MonTimer = [Windows.Forms.Timer]::new()
$script:MonTimer.Interval = 1000
$script:MonTimer.add_Tick({
    # 启动 5 秒倒计时预热期间：后台刷新一律让位，避免同步网络/磁盘探测拖慢倒计时和预热步骤
    if ($script:BootLoading -or $script:BootBusy) { return }
    # 收在托盘时没人看界面：日志/统计/连接列表全跳过，别每秒白占 UI 线程——
    # 这些活干在消息队列里，用户点托盘图标就得排队等它干完，点起来才显得「慢」
    if ($form.Visible) {
        Read-NewLog
        if ($txtLog.Visible) { Sync-LogBox }
        if ($txtConn.Visible) { Update-ConnInfo }
        Update-Stats
    }
    # 后台显卡枚举完成后收结果：首次打开界面时只显示「自动」，几秒后下拉框自己补上真卡
    if ($script:GpuJob -or $script:GpuNeedsRefresh) {
        [void](Get-GpuDevices)
        if ($script:GpuNeedsRefresh) {
            $script:GpuNeedsRefresh = $false
            if (-not $script:IsBusy) { try { Fill-GpuCombo } catch {} }
        }
    }
    # 右侧槽位状态 3 秒刷一次就够了（查端口要走一次 netstat，别每 1 秒都来一遍）；
    # 收在托盘时也跳过：还原后下一拍自然会补上
    if ($form.Visible) {
        if (-not $script:NextSlotUI -or (Get-Date) -gt $script:NextSlotUI) {
            Update-SlotUI
            $script:NextSlotUI = (Get-Date).AddSeconds(3)
        }
        # 本地书库页开着时同样 3 秒刷一次健康状态；页不可见就不查，省一次 netstat + HTTP 探测
        if ($pnlLib.Visible -and (-not $script:LibNextRefresh -or (Get-Date) -gt $script:LibNextRefresh)) {
            Refresh-LibStatus $false
            $script:LibNextRefresh = (Get-Date).AddSeconds(3)
        }
    }
    # 远程互联开着时把槽位状态推给页面（页面再广播给手机/平板），3 秒一次
    if ($script:WV) { Update-Remote }
    # 20261215（模型4·API接入口）：状态文件与 WebView2 无关，必须每 3 秒自己写——
    # API转发 的 python 子进程靠它认「槽位1–3 现在是什么模型、哪个活着」。
    if (-not $script:NextStateFile -or (Get-Date) -gt $script:NextStateFile) {
        Save-RuntimeState
        $script:NextStateFile = (Get-Date).AddSeconds(3)
    }
    # 广告位配置每 60 秒回拉一次：后台切单槽/双槽、改文案或换 SDK 后一分钟内自己变，不用重启
    if (-not $script:AdNextRefresh -or (Get-Date) -gt $script:AdNextRefresh) {
        Update-AdSlot
        $script:AdNextRefresh = (Get-Date).AddSeconds(60)
    }
    if ($script:AdImageBannerActive) {
        try {
            $ibCount = @($script:AdImageBannerBitmaps).Count
            $ibPaused = $false
            try {
                if ($pnlAdA) {
                    $ibRect = $pnlAdA.RectangleToScreen($pnlAdA.ClientRectangle)
                    if ($ibRect.Contains([Windows.Forms.Cursor]::Position)) { $ibPaused = $true }
                }
            } catch { }
            if ($btnAdCta -and $btnAdCta.Focused) { $ibPaused = $true }
            if ($ibPaused) {
                $script:AdImageBannerNext = (Get-Date).AddMilliseconds([int]$script:AdImageBannerIntervalMs)
            } elseif ($ibCount -gt 1 -and (Get-Date) -ge $script:AdImageBannerNext) {
                $nextIx = [int]$script:AdImageBannerIndex + 1
                if ($nextIx -ge $ibCount) { $nextIx = 0 }
                Show-AdImageBannerSlide $nextIx
                $script:AdImageBannerNext = (Get-Date).AddMilliseconds([int]$script:AdImageBannerIntervalMs)
            }
        } catch { }
    }
    # 兜底：消息窗没注册上时，窗口在托盘里就每分钟把图标重加一次（explorer 重启后能自己回来）
    if (-not $script:TrayRestoreOk -and $form.Visible -eq $false) {
        if (-not $script:NiCheckAt -or (Get-Date) -gt $script:NiCheckAt) {
            try { $ni.Visible = $false; $ni.Visible = $true } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            $script:NiCheckAt = (Get-Date).AddMinutes(1)
        }
    }
})
$script:MonTimer.Start()
# 防抖写盘用的小定时器：到点才真正写 ini，输入过程中不再每键写盘
$script:IniTimer = [Windows.Forms.Timer]::new()
$script:IniTimer.Interval = 300
$script:IniTimer.add_Tick({
    if ($script:PendAt -and (Get-Date) -ge $script:PendAt) { Flush-PendIni }
})
$script:IniTimer.Start()

# 「最新的」：跳回最后一行并继续跟随
$btnLatest.add_Click({
    $txtLog.SelectionStart = $txtLog.TextLength
    $txtLog.ScrollToCaret()
    $txtLog.Focus()
})

