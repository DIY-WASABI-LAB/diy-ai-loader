# ---------- 界面 ----------
$form = [Windows.Forms.Form]::new()
$form.Text = 'DIY-AI模型装载器'
$script:UiTitleH = 34
$form.ClientSize = [Drawing.Size]::new(856,(790 + $script:UiTitleH))
$form.StartPosition = 'CenterScreen'
# 20261216：使用窗内自绘标题栏；缩放样式由 LoaderBorderHook 在句柄创建后补回。
$form.FormBorderStyle = 'None'
$form.MaximizeBox = $true
# 1.0.83：四页统一按客户区重排（见 Update-ViewLayout），窗口拉伸时内容跟着走。
# 不再用 AutoScroll 兜底：有了 MinimumSize 之后内容不会超出客户区，滚动条只会平白多出来一条。
$form.AutoScroll = $false
$form.BackColor = $C_BG
# 应用图标（图标\DIYAI.ico；找不到就用系统默认，不影响运行）
$script:AppIcon = $null
$icoPath = Join-Path $script:AppDir '图标\DIYAI.ico'
if (Test-Path -LiteralPath $icoPath) {
    try { $script:AppIcon = New-Object Drawing.Icon $icoPath; $form.Icon = $script:AppIcon; Write-StartLog '图标已加载' }
    catch { Write-StartLog ('图标读取失败（改用系统默认图标）：' + $_.Exception.Message) }
} else {
    Write-StartLog ('没有图标文件，用系统默认图标：' + $icoPath)
}
# 字体族名统一成一个常量：以前混着「微软雅黑」「Microsoft YaHei」「Microsoft YaHei UI」三种写法，
# 同一窗口里字重/字形对不齐，Get-UIFont 的缓存也各存一份
$script:UiFont = 'Microsoft YaHei UI'
try { $form.Font = [Drawing.Font]::new($script:UiFont,9) }
catch { Write-StartLog 'Microsoft YaHei UI 不可用，退回系统默认字体'; $form.Font = [Drawing.SystemFonts]::DefaultFont }

$script:FontCache = @{}
function Get-UIFont([double]$size,[bool]$bold) {
    $k = [string]$size + '|' + [string]$bold
    if ($script:FontCache.ContainsKey($k)) { return $script:FontCache[$k] }
    $f = [Drawing.Font]::new($script:UiFont, [single]$size, $(if ($bold) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular }))
    $script:FontCache[$k] = $f
    return $f
}
