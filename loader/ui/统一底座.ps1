# ---------- P2 统一 UI 底座：主题令牌 / 字体角色 / 尺寸角色 / 统一控件规则 ----------
# 目标：五页共用同一套字体层级、控件高度、圆角与间距；新控件只从这里取令牌，
# 不再在各页面里散落 8 / 8.5 / 9 / 9.5 / 10 / 10.5 等随手字号。
# 说明：$C_* 仍是调色板（loader/core/模型槽位.ps1 定义），这里只做语义别名，不复制颜色值。

if (-not $script:UiFont) { $script:UiFont = 'Microsoft YaHei UI' }

# 字体角色（单位 pt，WinForms 中以点为单位，随系统 DPI 自动缩放）
#   TitleBar    标题栏标题        10   粗体
#   PageTitle   页面主标题        15   粗体
#   Hero        卡片主信息        13   粗体
#   Section     分组/小节标题     10   粗体
#   Body        正文/标签/输入框  10   常规
#   Hint        说明文字          9    常规
#   Small       侧栏/紧凑元信息   8.5  常规
#   Button      常规按钮（34 高） 10   常规
#   SmallButton 小按钮（24 高）   9.5  常规
#   Mono        日志/地址等宽     9.5  Consolas
#   MonoSmall   预览/紧凑等宽     8.5  Consolas
$script:UiTokens = @{
    FontFamily = $script:UiFont
    MonoFamily = 'Consolas'
    FontSizes = @{
        TitleBar    = 10.0
        PageTitle   = 15.0
        Hero        = 13.0
        Section     = 10.0
        Body        = 10.0
        Hint        = 9.0
        Small       = 8.5
        Button      = 10.0
        SmallButton = 9.5
        Mono        = 9.5
        MonoSmall   = 8.5
        DialogBody  = 10.0
        DialogTitle = 12.0
        SplashTitle = 20.0
        SplashCount = 28.0
    }
    Heights = @{
        Input       = 28
        Combo       = 28
        Button      = 34
        SmallButton = 24
        Row         = 32
        PagePad     = 14
        PanelPad    = 16
    }
    Radius = @{
        Card        = 10
        CardSmall   = 6
        Control     = 6
        Button      = 8
        SmallButton = 6
    }
    Gap = @{
        XS = 4
        SM = 6
        MD = 8
        LG = 12
        XL = 16
    }
    Colors = @{
        PageBg      = $C_BG
        Card        = $C_PANEL
        CardAlt     = $C_PANEL2
        Border      = $C_BORDER
        Text        = $C_TEXT
        Title       = $C_TITLE
        Caption     = $C_CAP
        Hint        = $C_HINT
        Accent      = $C_ACCENT
        Accent2     = $C_ACCENT2
        Primary     = $C_PRIMARY
        Input       = $C_INPUT
        InputFocus  = $C_INPUT_FOCUS
        Danger      = $C_ERR
        Ok          = $C_OK
        Warn        = $C_WARN
    }
}

$script:UiMonoFontCache = @{}
function Get-UiMonoFont([double]$size = 9.5, [bool]$bold = $false) {
    $k = [string]$size + '|' + [string]$bold
    if ($script:UiMonoFontCache.ContainsKey($k)) { return $script:UiMonoFontCache[$k] }
    $style = $(if ($bold) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular })
    try { $f = [Drawing.Font]::new([string]$script:UiTokens.MonoFamily, [single]$size, $style) }
    catch { $f = Get-UIFont $size $bold }
    $script:UiMonoFontCache[$k] = $f
    return $f
}

# 角色取字体：调用方只写角色名，字号统一在 $script:UiTokens.FontSizes 一处维护
function Get-UiFontRole([string]$role = 'Body') {
    $r = [string]$role
    $sizes = $script:UiTokens.FontSizes
    $sz = 10.0
    $bold = $false
    switch ($r) {
        'TitleBar'    { $sz = [double]$sizes.TitleBar;    $bold = $true }
        'PageTitle'   { $sz = [double]$sizes.PageTitle;   $bold = $true }
        'Hero'        { $sz = [double]$sizes.Hero;        $bold = $true }
        'Section'     { $sz = [double]$sizes.Section;     $bold = $true }
        'Body'        { $sz = [double]$sizes.Body;        $bold = $false }
        'Hint'        { $sz = [double]$sizes.Hint;        $bold = $false }
        'Small'       { $sz = [double]$sizes.Small;       $bold = $false }
        'Button'      { $sz = [double]$sizes.Button;      $bold = $false }
        'SmallButton' { $sz = [double]$sizes.SmallButton; $bold = $false }
        'Mono'        { return Get-UiMonoFont ([double]$sizes.Mono) $false }
        'MonoSmall'   { return Get-UiMonoFont ([double]$sizes.MonoSmall) $false }
        'MonoBold'    { return Get-UiMonoFont ([double]$sizes.Mono) $true }
        'DialogBody'  { $sz = [double]$sizes.DialogBody;  $bold = $false }
        'DialogTitle' { $sz = [double]$sizes.DialogTitle; $bold = $true }
        'SplashTitle' { $sz = [double]$sizes.SplashTitle; $bold = $true }
        'SplashCount' { $sz = [double]$sizes.SplashCount; $bold = $true }
        default       { $sz = [double]$sizes.Body;        $bold = $false }
    }
    return Get-UIFont $sz $bold
}

# 统一文本输入框工厂：单行输入 10pt，正文多行/只读日志使用等宽 9.5pt
function New-UiTextBox([switch]$Multiline, [switch]$ReadOnly, [switch]$Mono, [switch]$NoTheme) {
    $t = [Windows.Forms.TextBox]::new()
    if ($Multiline) { $t.Multiline = $true; $t.WordWrap = $true }
    if ($ReadOnly) { $t.ReadOnly = $true }
    if ($Mono -or ($Multiline -and $ReadOnly)) { $t.Font = Get-UiFontRole 'Mono' }
    else { $t.Font = Get-UiFontRole 'Body' }
    if ($NoTheme) { $t.Tag = @{ NoLoaderTheme = $true } }
    return $t
}

# 统一按钮工厂（供 P3 页面与新弹窗使用；老调用 New-Button / New-SmallButton 已指向同一令牌）
function New-UiButton([string]$text, [int]$x, [int]$y, [int]$w, [bool]$primary = $false, [int]$h = 34) {
    $b = [Windows.Forms.Button]::new()
    $b.Text = $text
    $b.Location = [Drawing.Point]::new($x, $y)
    $b.Size = [Drawing.Size]::new($w, $h)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 1
    $b.FlatAppearance.BorderColor = $(if ($primary) { $C_BORDER_HI } else { $C_BTN_BORDER })
    $b.BackColor = $(if ($primary) { $C_PRIMARY } else { $C_BTN })
    $b.ForeColor = $(if ($primary) { [Drawing.Color]::White } else { $C_TEXT })
    $b.FlatAppearance.MouseOverBackColor = $(if ($primary) { [Drawing.Color]::FromArgb(59,155,255) } else { $C_BTN_HOVER })
    $b.FlatAppearance.MouseDownBackColor = $(if ($primary) { [Drawing.Color]::FromArgb(15,102,204) } else { [Drawing.Color]::FromArgb(207,228,248) })
    $b.UseVisualStyleBackColor = $false
    $b.Cursor = 'Hand'
    $b.Font = $(if ($h -le 26) { Get-UiFontRole 'SmallButton' } else { Get-UiFontRole 'Button' })
    $rad = $(if ($h -le 26) { [int]$script:UiTokens.Radius.SmallButton } else { [int]$script:UiTokens.Radius.Button })
    Set-RoundedWithResize $b $rad
    return $b
}

# 统一页面控件收口：替换掉各处硬编码字号/等宽字体，保证五页“同一角色=同一字号”。
# 各页面的尺寸与坐标仍由各自布局函数负责；这里只统一视觉令牌，不动业务逻辑。
function Sync-UiControlTheme($parent) {
    if (-not $parent) { return }
    foreach ($c in $parent.Controls) {
        try {
            if (($c.Tag -is [hashtable]) -and $c.Tag.NoLoaderTheme) { continue }
            if ($c -is [Windows.Forms.TextBox]) {
                if ([object]::ReferenceEquals($c, $lblTtsNote)) {
                    # TTS 底部说明由 Set-TtsDetailLayout 按可用高度动态选 8.5→7.0，不在这里覆盖
                } elseif ($c.Multiline) {
                    if ($c.Font -and $c.Font.FontFamily.Name -eq $script:UiTokens.MonoFamily) { $c.Font = Get-UiFontRole 'Mono' }
                } else {
                    $c.Font = Get-UiFontRole 'Body'
                }
            } elseif ($c -is [Windows.Forms.ComboBox]) {
                $c.Font = Get-UiFontRole 'Body'
                # 自绘下拉行高统一 22：与 10pt 正文字高匹配，且控件总高保持 28（与输入框同高）
                try { $c.ItemHeight = 22 } catch { }
            } elseif ($c -is [Windows.Forms.ListBox]) {
                $c.Font = Get-UiFontRole 'Mono'
            } elseif ($c -is [AdCtaButton]) {
                # 广告 CTA 胶囊自带字号（9.75 bold），保持原样
            } elseif ($c -is [Windows.Forms.Button]) {
                $c.Font = $(if ($c.Height -le 26) { Get-UiFontRole 'SmallButton' } else { Get-UiFontRole 'Button' })
            }
            if ($c.Controls.Count -gt 0) { Sync-UiControlTheme $c }
        } catch { }
    }
}