# ---------- 20261216：科技感主题绘制与控件外观工具 ----------
# 原生 WinForms 控件本身偏素：这里用 GDI+ 圆角路径 + 深色输入面 + 聚焦高亮，统一包装成全套深色科技风。
$script:LoaderNativeReady = $false
function Ensure-LoaderNative {
    if ($script:LoaderNativeReady) { return }
    try {
        if (-not ('LoaderUiNative' -as [type])) {
            $nativeRefs = @('System.Windows.Forms','System.Drawing')
            $winFormsPrimitives = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'System.Windows.Forms.Primitives.dll'
            if (Test-Path -LiteralPath $winFormsPrimitives) { $nativeRefs += $winFormsPrimitives }
            Add-Type -ReferencedAssemblies $nativeRefs -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public static class LoaderUiNative {
    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    public static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);
    [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
    public static extern int SetWindowTheme(IntPtr h, string a, string b);
    public static void SetMargins(IntPtr h, int l, int r) {
        try { SendMessage(h, 0x0D3, (IntPtr)3, (IntPtr)(((r & 0xFFFF) << 16) | (l & 0xFFFF))); } catch { }
    }
    public static void EnableDarkTitle(IntPtr h) {
        // 20261216：已改为窗内标题栏；系统暗色标题属性关闭，避免无边框客户区边缘残留深色描边。
        try { int v = 0; DwmSetWindowAttribute(h, 20, ref v, 4); } catch { }
        try { int v = 0; DwmSetWindowAttribute(h, 19, ref v, 4); } catch { }
    }
    public static void DarkScroll(IntPtr h) {
        try { SetWindowTheme(h, "Explorer", null); } catch { }
    }
}
public class LoaderBorderHook : NativeWindow {
    private Form _form;
    private static readonly System.Collections.Generic.List<LoaderBorderHook> _alive =
        new System.Collections.Generic.List<LoaderBorderHook>();
    private const int GWL_STYLE = -16;
    private const long WS_THICKFRAME = 0x00040000L;
    private const long WS_MINIMIZEBOX = 0x00020000L;
    private const long WS_MAXIMIZEBOX = 0x00010000L;
    [DllImport("user32.dll")]
    private static extern bool ReleaseCapture();
    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    private static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")]
    private static extern IntPtr GetWindowLongPtr64(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")]
    private static extern IntPtr SetWindowLongPtr64(IntPtr hWnd, int nIndex, IntPtr dwNewLong);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")]
    private static extern int GetWindowLong32(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongW")]
    private static extern int SetWindowLong32(IntPtr hWnd, int nIndex, int dwNewLong);
    private static IntPtr GetStyle(IntPtr h) {
        if (IntPtr.Size == 8) return GetWindowLongPtr64(h, GWL_STYLE);
        return new IntPtr(GetWindowLong32(h, GWL_STYLE));
    }
    private static void SetStyle(IntPtr h, long style) {
        if (IntPtr.Size == 8) SetWindowLongPtr64(h, GWL_STYLE, new IntPtr(style));
        else SetWindowLong32(h, GWL_STYLE, (int)style);
    }
    public static void Attach(Form form) {
        if (form == null || !form.IsHandleCreated) return;
        foreach (var old in _alive) {
            try { if (old._form == form && old.Handle == form.Handle) return; } catch { }
        }
        var hook = new LoaderBorderHook();
        hook._form = form;
        hook.AssignHandle(form.Handle);
        _alive.Add(hook);
        try {
            long style = GetStyle(form.Handle).ToInt64();
            style |= WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX;
            SetStyle(form.Handle, style);
        } catch { }
        // 强制按新样式重算框架，保留阴影/贴靠和边缘缩放能力。
        SetWindowPos(form.Handle, IntPtr.Zero, 0, 0, 0, 0,
            0x0001 | 0x0002 | 0x0004 | 0x0020);
    }
    public void BeginDrag() {
        BeginDragForm(_form);
    }
    public static void BeginDragForm(Form form) {
        if (form == null || form.WindowState == FormWindowState.Maximized) return;
        try {
            ReleaseCapture();
            SendMessage(form.Handle, 0x00A1, (IntPtr)2, IntPtr.Zero);
        } catch { }
    }
    protected override void WndProc(ref Message m) {
        const int WM_NCCALCSIZE = 0x0083;
        // 保留 Sizable 窗口的原生缩放、阴影和贴靠能力，但不让系统再绘制旧标题栏。
        if (m.Msg == WM_NCCALCSIZE && m.WParam != IntPtr.Zero) {
            m.Result = IntPtr.Zero;
            return;
        }
        base.WndProc(ref m);
    }
}
public class TechCombo : ComboBox {
    public Color TechBorderColor = Color.FromArgb(197,216,236);
    public Color TechFocusColor = Color.FromArgb(22,132,245);
    public Color TechButtonColor = Color.FromArgb(238,245,252);
    public Color TechHoverColor = Color.FromArgb(220,238,255);
    public Color TechArrowColor = Color.FromArgb(78,99,121);
    private bool _hovered;
    protected override void OnMouseEnter(EventArgs e) { _hovered = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { _hovered = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnResize(EventArgs e) { base.OnResize(e); Invalidate(); }
    void PaintDecor() {
        if (!IsHandleCreated) return;
        try {
            using (var g = Graphics.FromHwnd(Handle)) {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                int w = Width, h = Height;
                if (w < 12 || h < 10) return;
                int bw = Math.Min(22, Math.Max(14, w / 6));
                bool en = Enabled;
                Color bc = !en ? Color.FromArgb(241,245,249) : (_hovered ? TechHoverColor : TechButtonColor);
                using (var br = new SolidBrush(bc)) g.FillRectangle(br, w - bw, 1, bw - 1, h - 2);
                using (var sp = new Pen(Color.FromArgb(120, TechBorderColor), 1)) g.DrawLine(sp, w - bw, 3, w - bw, h - 4);
                Color arrow = !en ? Color.FromArgb(160,174,192) : (Focused ? TechFocusColor : TechArrowColor);
                using (var pen = new Pen(arrow, 1.6f)) {
                    pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round; pen.LineJoin = LineJoin.Round;
                    float cx = w - bw / 2f; float cy = h / 2f;
                    g.DrawLines(pen, new PointF[] { new PointF(cx - 4f, cy - 2f), new PointF(cx, cy + 2f), new PointF(cx + 4f, cy - 2f) });
                }
                Color border = !en ? Color.FromArgb(226,232,240) : (Focused ? TechFocusColor : TechBorderColor);
                using (var bp = new Pen(border, 1f)) g.DrawRectangle(bp, 0, 0, w - 1, h - 1);
                if (Focused && en) { using (var bp2 = new Pen(Color.FromArgb(70, TechFocusColor), 1f)) g.DrawRectangle(bp2, 1, 1, w - 3, h - 3); }
            }
        } catch { }
    }
    protected override void WndProc(ref Message m) {
        base.WndProc(ref m);
        if (m.Msg == 0x000F || m.Msg == 0x0085 || m.Msg == 0x0317 || m.Msg == 0x0318) PaintDecor();
    }
}
public static class TechPaint {
    public static GraphicsPath RoundRect(RectangleF r, float rad) {
        var p = new GraphicsPath();
        float d = rad * 2f;
        if (r.Width < 2f || r.Height < 2f) { p.AddRectangle(r); return p; }
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
}
public class TechNameLabel : Label {
    public TechNameLabel() {
        SetStyle(ControlStyles.Selectable, false);
        TabStop = false;
    }
    protected override void OnGotFocus(EventArgs e) {
        base.OnGotFocus(e);
        try {
            TechNameLabel self = this;
            BeginInvoke((MethodInvoker)delegate {
                try { if (Parent != null) { Parent.SelectNextControl(self, true, true, true, true); } } catch { }
            });
        } catch { }
    }
}
public class TechMenuColorTable : ProfessionalColorTable {
    public override Color ToolStripDropDownBackground { get { return Color.FromArgb(255,255,255); } }
    public override Color ImageMarginGradientBegin { get { return Color.FromArgb(248,251,255); } }
    public override Color ImageMarginGradientMiddle { get { return Color.FromArgb(248,251,255); } }
    public override Color ImageMarginGradientEnd { get { return Color.FromArgb(248,251,255); } }
    public override Color MenuBorder { get { return Color.FromArgb(201,216,232); } }
    public override Color MenuItemBorder { get { return Color.FromArgb(22,132,245); } }
    public override Color MenuItemSelected { get { return Color.FromArgb(234,244,255); } }
    public override Color MenuItemSelectedGradientBegin { get { return Color.FromArgb(234,244,255); } }
    public override Color MenuItemSelectedGradientEnd { get { return Color.FromArgb(234,244,255); } }
}
public class TechMenuRenderer : ToolStripProfessionalRenderer {
    public TechMenuRenderer() : base(new TechMenuColorTable()) { }
    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) {
        e.TextColor = e.Item.Enabled ? Color.FromArgb(31,45,61) : Color.FromArgb(147,164,184);
        base.OnRenderItemText(e);
    }
}
public class TechCheckBox : CheckBox {
    public Color AccentColor = Color.FromArgb(22,132,245);
    public Color BoxBack = Color.FromArgb(247,250,254);
    public Color BoxBorder = Color.FromArgb(157,180,205);
    public Color CheckColor = Color.White;
    private bool _hover;
    public TechCheckBox() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor | ControlStyles.ResizeRedraw, true);
        BackColor = Color.Transparent;
    }
    protected override void OnMouseEnter(EventArgs e) { _hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { _hover = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnCheckedChanged(EventArgs e) { Invalidate(); base.OnCheckedChanged(e); }
    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaintBackground(e);
        try {
            var g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            float bs = 14f; float bx = 2f; float by = Math.Max(1f, (Height - bs) / 2f);
            var rect = new RectangleF(bx, by, bs, bs);
            using (var path = TechPaint.RoundRect(rect, 3f)) {
                Color fill = Checked ? AccentColor : BoxBack;
                Color edge = Checked ? AccentColor : (_hover ? Color.FromArgb(22,132,245) : BoxBorder);
                using (var br = new SolidBrush(fill)) g.FillPath(br, path);
                using (var pen = new Pen(edge, Focused ? 2f : 1f)) g.DrawPath(pen, path);
            }
            if (Checked == true && CheckState != CheckState.Indeterminate) {
                using (var pen = new Pen(CheckColor, 2f)) {
                    pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round; pen.LineJoin = LineJoin.Round;
                    g.DrawLines(pen, new PointF[] { new PointF(bx + 3.4f, by + 7.2f), new PointF(bx + 6.1f, by + 10f), new PointF(bx + 10.8f, by + 4.3f) });
                }
            } else if (CheckState == CheckState.Indeterminate) {
                using (var pen = new Pen(CheckColor, 2f)) g.DrawLine(pen, bx + 3.5f, by + 7f, bx + 10.5f, by + 7f);
            }
            if (!string.IsNullOrEmpty(Text)) {
                int tx = (int)(bx + bs + 6f);
                var tr = new Rectangle(tx, 0, Math.Max(1, Width - tx), Height);
                var flags = TextFormatFlags.VerticalCenter | TextFormatFlags.Left | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix;
                Color fg = Enabled ? ForeColor : Color.FromArgb(147,164,184);
                TextRenderer.DrawText(g, Text, Font, tr, fg, flags);
            }
        } catch { }
    }
}
public class TechRadioButton : RadioButton {
    public Color AccentColor = Color.FromArgb(0,168,142);
    public Color RingColor = Color.FromArgb(157,180,205);
    public Color FillColor = Color.FromArgb(247,250,254);
    private bool _hover;
    public TechRadioButton() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor | ControlStyles.ResizeRedraw, true);
        BackColor = Color.Transparent;
    }
    protected override void OnMouseEnter(EventArgs e) { _hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { _hover = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnCheckedChanged(EventArgs e) { Invalidate(); base.OnCheckedChanged(e); }
    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaintBackground(e);
        try {
            var g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            float d = 14f; float x = 2f; float y = Math.Max(1f, (Height - d) / 2f);
            var outer = new RectangleF(x, y, d, d);
            bool chk = Checked;
            bool en = Enabled;
            Color fill = !en ? Color.FromArgb(241,245,249) : (chk ? Color.FromArgb(234,244,255) : FillColor);
            Color ring = !en ? Color.FromArgb(201,216,232) : (chk ? Color.FromArgb(22,132,245) : (_hover ? Color.FromArgb(22,132,245) : RingColor));
            Color dot = !en ? Color.FromArgb(147,164,184) : AccentColor;
            using (var br = new SolidBrush(fill)) g.FillEllipse(br, outer);
            using (var pen = new Pen(ring, (chk || Focused) ? 1.8f : 1f)) g.DrawEllipse(pen, outer);
            if (chk) {
                var inner = new RectangleF(x + 4f, y + 4f, 6f, 6f);
                using (var br = new SolidBrush(dot)) g.FillEllipse(br, inner);
            }
            if (!string.IsNullOrEmpty(Text)) {
                int tx = (int)(x + d + 6f);
                var tr = new Rectangle(tx, 0, Math.Max(1, Width - tx), Height);
                var flags = TextFormatFlags.VerticalCenter | TextFormatFlags.Left | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix;
                Color textColor = Enabled ? ForeColor : Color.FromArgb(147,164,184);
                TextRenderer.DrawText(g, Text, Font, tr, textColor, flags);
            }
        } catch { }
    }
}
public class TechProgressBar : Control {
    private int _min = 0, _max = 100, _val = 0;
    public int Minimum { get { return _min; } set { _min = value; if (_max < _min) _max = _min; if (_val < _min) _val = _min; Invalidate(); } }
    public int Maximum { get { return _max; } set { _max = Math.Max(value, _min); if (_val > _max) _val = _max; Invalidate(); } }
    public int Value { get { return _val; } set { int v = value; if (v < _min) v = _min; if (v > _max) v = _max; if (_val != v) { _val = v; Invalidate(); } } }
    public TechProgressBar() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Color.FromArgb(232,240,249);
        ForeColor = Color.FromArgb(22,132,245);
    }
    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaintBackground(e);
        try {
            var g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            int w = Width, h = Height;
            if (w < 4 || h < 4) return;
            var tr = new RectangleF(0, 0, w - 1, h - 1);
            float rad = Math.Min(h / 2f, 5f);
            using (var path = TechPaint.RoundRect(tr, rad)) {
                using (var br = new SolidBrush(BackColor)) g.FillPath(br, path);
                using (var bp = new Pen(Color.FromArgb(201,216,232), 1f)) g.DrawPath(bp, path);
                double f = (_max > _min) ? (double)(_val - _min) / (_max - _min) : 0;
                f = Math.Max(0, Math.Min(1, f));
                if (f > 0) {
                    float fw = Math.Max(2f, (float)((w - 2) * f));
                    var fr = new RectangleF(1, 1, fw, h - 2f);
                    var st = g.Save();
                    g.SetClip(path);
                    using (var fb = new LinearGradientBrush(new RectangleF(0, 0, Math.Max(2, w), h), ForeColor, Color.FromArgb(0,168,142), LinearGradientMode.Horizontal))
                        g.FillRectangle(fb, fr);
                    using (var shine = new Pen(Color.FromArgb(90,255,255,255), 1f))
                        g.DrawLine(shine, fr.X + 2, fr.Y + 1, Math.Max(fr.X + 2, fr.Right - 2), fr.Y + 1);
                    g.Restore(st);
                }
            }
        } catch { }
    }
}
public class AdCtaButton : Button {
    private static readonly Color FillNormal = Color.FromArgb(107,138,26);
    private static readonly Color FillHover = Color.FromArgb(85,112,15);
    private static readonly Color FillDown = Color.FromArgb(76,100,12);
    private static readonly Color TextNormal = Color.FromArgb(16,26,6);
    private static readonly Color FocusOutline = Color.FromArgb(201,242,90);
    private bool _hover;
    private bool _down;
    public AdCtaButton() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        TabStop = true;
        Cursor = Cursors.Hand;
        BackColor = Color.White;
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        UseVisualStyleBackColor = false;
    }
    protected override void OnMouseEnter(EventArgs e) { _hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { _hover = false; _down = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { _down = true; Invalidate(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { _down = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnTextChanged(EventArgs e) { Invalidate(); base.OnTextChanged(e); }
    protected override void OnPaint(PaintEventArgs e) {
        try {
            var g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using (var bg = new SolidBrush(BackColor)) g.FillRectangle(bg, ClientRectangle);
            float rad = Math.Min(99f, Height / 2f);
            using (var path = TechPaint.RoundRect(new RectangleF(0f, 0f, Width, Height), rad)) {
                Color fill = !Enabled ? Color.FromArgb(160,165,155) : (_down ? FillDown : (_hover ? FillHover : FillNormal));
                using (var br = new SolidBrush(fill)) g.FillPath(br, path);
            }
            var flags = TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix;
            Color fg = Enabled ? TextNormal : Color.FromArgb(95,95,95);
            TextRenderer.DrawText(g, Text, Font, ClientRectangle, fg, flags);
            if (Focused) {
                float fr = Math.Max(1f, Math.Min(99f, (Height - 4f) / 2f));
                using (var fpath = TechPaint.RoundRect(new RectangleF(2f, 2f, Math.Max(1f, Width - 4f), Math.Max(1f, Height - 4f)), fr))
                using (var pen = new Pen(FocusOutline, 2f)) g.DrawPath(pen, fpath);
            }
        } catch { base.OnPaint(e); }
    }
}
public class LoaderTitleBar : Control {
    public Image IconImage;
    public string Title = "";
    public Color TitleColor = Color.FromArgb(31,45,61);
    public Color BgColor = Color.FromArgb(255,255,255);
    public Color LineColor = Color.FromArgb(201,216,232);
    public Color HoverColor = Color.FromArgb(234,244,255);
    public Color PressColor = Color.FromArgb(207,228,248);
    public Color GlyphColor = Color.FromArgb(78,99,121);
    public Color CloseHover = Color.FromArgb(232,17,35);
    public bool IsMaximized = false;
    private int _hot = -1;
    private bool _downOnButton = false;
    private bool _dragArmed = false;
    private Point _downPt;
    private Font _glyphFont;
    public event EventHandler MinClick;
    public event EventHandler MaxClick;
    public event EventHandler CloseClick;
    public event EventHandler ToggleMaxClick;
    [DllImport("user32.dll")]
    private static extern bool ReleaseCapture();
    [DllImport("user32.dll")]
    private static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    public LoaderTitleBar() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        try { Font = new Font("Microsoft YaHei UI", 10f, FontStyle.Bold); } catch { }
        try { _glyphFont = new Font("Segoe MDL2 Assets", 10f); } catch { _glyphFont = new Font("Microsoft YaHei UI", 10f); }
        TabStop = false;
    }
    public Rectangle ButtonRect(int idx) {
        int bw = 46, bh = 28, gap = 4;
        int x;
        if (idx == 2) x = Width - gap - bw;
        else if (idx == 1) x = Width - gap - bw * 2;
        else x = Width - gap - bw * 3;
        int y = Math.Max(0, (Height - bh) / 2);
        return new Rectangle(x, y, bw, bh);
    }
    private int HitButton(Point p) {
        for (int i = 0; i < 3; i++) { if (ButtonRect(i).Contains(p)) return i; }
        return -1;
    }
    protected override void OnPaint(PaintEventArgs e) {
        try {
            Graphics g = e.Graphics;
            using (SolidBrush bg = new SolidBrush(BgColor)) g.FillRectangle(bg, ClientRectangle);
            using (Pen lp = new Pen(LineColor, 1f)) g.DrawLine(lp, 0, Height - 1, Width, Height - 1);
            if (IconImage != null) {
                try { int iy = Math.Max(1, (Height - 16) / 2); g.DrawImage(IconImage, new Rectangle(13, iy, 16, 16)); } catch { }
            }
            int tw = Math.Max(40, Width - 190);
            Rectangle tr = new Rectangle(40, 0, tw, Height);
            TextRenderer.DrawText(g, Title, Font, tr, TitleColor, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            for (int i = 0; i < 3; i++) {
                Rectangle r = ButtonRect(i);
                if (i == _hot && i == 2) {
                    int rc = _downOnButton ? 200 : 232;
                    int gc = _downOnButton ? 14 : 17;
                    int bc = _downOnButton ? 30 : 35;
                    using (SolidBrush hb = new SolidBrush(Color.FromArgb(rc, gc, bc))) g.FillRectangle(hb, r);
                } else if (i == _hot) {
                    using (SolidBrush hb = new SolidBrush(_downOnButton ? PressColor : HoverColor)) g.FillRectangle(hb, r);
                }
                Color fg = (i == 2 && i == _hot) ? Color.White : GlyphColor;
                int code = (i == 0) ? 0xE921 : ((i == 1) ? (IsMaximized ? 0xE923 : 0xE922) : 0xE8BB);
                string glyph = ((char)code).ToString();
                TextRenderer.DrawText(g, glyph, _glyphFont, r, fg, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            }
        } catch { }
    }
    protected override void OnMouseMove(MouseEventArgs e) {
        base.OnMouseMove(e);
        if (_dragArmed) {
            if ((e.Button & MouseButtons.Left) == MouseButtons.Left) {
                if (Math.Abs(e.X - _downPt.X) >= 4 || Math.Abs(e.Y - _downPt.Y) >= 4) {
                    _dragArmed = false;
                    try { Capture = false; } catch { }
                    Form f = FindForm();
                    if (f != null && f.WindowState != FormWindowState.Maximized) {
                        try { ReleaseCapture(); SendMessage(f.Handle, 0x00A1, (IntPtr)2, IntPtr.Zero); } catch { }
                    }
                    Invalidate(); return;
                }
            } else { _dragArmed = false; }
        }
        int h = HitButton(e.Location);
        if (h != _hot) { _hot = h; Cursor = (h >= 0) ? Cursors.Hand : Cursors.Default; Invalidate(); }
    }
    protected override void OnMouseDown(MouseEventArgs e) {
        base.OnMouseDown(e);
        if (e.Button == MouseButtons.Left) {
            int h = HitButton(e.Location);
            if (h >= 0) { _hot = h; _downOnButton = true; Invalidate(); }
            else { _dragArmed = true; _downPt = e.Location; try { Capture = true; } catch { } }
        }
    }
    protected override void OnMouseUp(MouseEventArgs e) {
        base.OnMouseUp(e);
        if (e.Button == MouseButtons.Left) {
            int h = HitButton(e.Location);
            bool wasDown = _downOnButton;
            _downOnButton = false;
            _dragArmed = false;
            try { Capture = false; } catch { }
            if (wasDown && h >= 0 && h == _hot) {
                if (h == 0 && MinClick != null) MinClick(this, EventArgs.Empty);
                else if (h == 1 && MaxClick != null) MaxClick(this, EventArgs.Empty);
                else if (h == 2 && CloseClick != null) CloseClick(this, EventArgs.Empty);
            }
            Invalidate();
        }
    }
    protected override void OnMouseLeave(EventArgs e) {
        base.OnMouseLeave(e);
        if (!_dragArmed && !_downOnButton) { _hot = -1; Invalidate(); }
    }
    protected override void OnDoubleClick(EventArgs e) {
        base.OnDoubleClick(e);
        if (HitButton(PointToClient(Cursor.Position)) < 0 && ToggleMaxClick != null) ToggleMaxClick(this, EventArgs.Empty);
    }
    protected override void OnResize(EventArgs e) { base.OnResize(e); Invalidate(); }
    protected override void Dispose(bool disposing) {
        if (disposing && _glyphFont != null) { try { _glyphFont.Dispose(); } catch { } _glyphFont = null; }
        base.Dispose(disposing);
    }
}
'@
        }
        $script:LoaderNativeReady = $true
    } catch {
        $script:LoaderNativeReady = $false
        try {
            $nativeErrorLog = Join-Path $script:AppDir '启动日志.txt'
            Add-Content -LiteralPath $nativeErrorLog -Encoding UTF8 -Value ('[{0}] 自绘控件原生程序集编译失败：{1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $_.Exception.Message)
        } catch { }
    }
}
function New-RoundedPath([int]$w,[int]$h,[int]$r) {
    $p = [Drawing.Drawing2D.GraphicsPath]::new()
    if ($w -lt 2 -or $h -lt 2) { return $p }
    $rad = [Math]::Min($r, [int]([Math]::Min($w,$h) / 2))
    if ($rad -lt 1) { $p.AddRectangle([Drawing.Rectangle]::new(0,0,$w,$h)); return $p }
    $d = $rad * 2
    $p.AddArc(1, 1, $d, $d, 180, 90)
    $p.AddArc($w - $d - 2, 1, $d, $d, 270, 90)
    $p.AddArc($w - $d - 2, $h - $d - 2, $d, $d, 0, 90)
    $p.AddArc(1, $h - $d - 2, $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}
function Set-RoundedRegion($c,[int]$r) {
    try {
        if (-not $c) { return }
        $w = [int]$c.Width; $h = [int]$c.Height
        if ($w -lt 4 -or $h -lt 4) { return }
        $rad = [Math]::Min($r, [int]([Math]::Min($w,$h) / 2))
        if ($rad -lt 1) { return }
        $d = $rad * 2
        $p = [Drawing.Drawing2D.GraphicsPath]::new()
        $p.AddArc(0, 0, $d, $d, 180, 90)
        $p.AddArc($w - $d - 1, 0, $d, $d, 270, 90)
        $p.AddArc($w - $d - 1, $h - $d - 1, $d, $d, 0, 90)
        $p.AddArc(0, $h - $d - 1, $d, $d, 90, 90)
        $p.CloseFigure()
        $old = $c.Region
        $c.Region = [Drawing.Region]::new($p)
        $p.Dispose()
        if ($old) { try { $old.Dispose() } catch { } }
    } catch { }
}
function Set-RoundedWithResize($c,[int]$r) {
    if (-not $c) { return }
    $rad = $r
    Set-RoundedRegion $c $rad
    $c.add_Resize({ param($s,$e) try { Set-RoundedRegion $s $rad } catch { } }.GetNewClosure())
}
# 卡片面板：圆角裁剪 + 深色底 + 细描边 + 顶部一条渐变高光
function Set-CardSurface($p,[int]$radius,$fill,$border,[bool]$accentTop) {
    if (-not $p) { return }
    try { $p.BorderStyle = 'None' } catch { }
    $p.BackColor = $fill
    $p.Tag = @{ TechCard = $true; Radius = $radius; Fill = $fill; Border = $border; Accent = $accentTop; Glow = $false }
    Set-RoundedWithResize $p $radius
    $p.add_Paint({
        param($s,$e)
        try {
            $st = $s.Tag
            if (-not ($st -is [hashtable]) -or -not $st.TechCard) { return }
            $g = $e.Graphics
            $w = [int]$s.Width; $h = [int]$s.Height
            if ($w -lt 4 -or $h -lt 4) { return }
            $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $path = New-RoundedPath $w $h ([int]$st.Radius)
            if ($st.Accent) {
                try {
                    $oldClip = $g.Clip
                    $g.SetClip($path)
                    $rect = [Drawing.Rectangle]::new(8, 0, [Math]::Max(1, $w - 16), 2)
                    $br = [Drawing.Drawing2D.LinearGradientBrush]::new($rect, [Drawing.Color]$st.Border, [Drawing.Color]::FromArgb(0, [Drawing.Color]$st.Border), [Drawing.Drawing2D.LinearGradientMode]::Horizontal)
                    $g.FillRectangle($br, $rect)
                    $br.Dispose()
                    $g.Clip = $oldClip
                } catch { }
            }
            $pen = [Drawing.Pen]::new([Drawing.Color]$st.Border, 1)
            $g.DrawPath($pen, $path)
            $pen.Dispose()
            $path.Dispose()
        } catch { }
    }.GetNewClosure())
}
# 输入框：去掉系统灰色硬边框，换成深色柔光面 + 圆角 + 内边距 + 聚焦高亮
function Set-TextInputTheme($tb, [switch]$UseInputSurface) {
    if (-not $tb -or -not ($tb -is [Windows.Forms.TextBox])) { return }
    Ensure-LoaderNative
    try { $tb.BorderStyle = 'None' } catch { }
    $isLog = [bool]$tb.Multiline
    $base = $(if ($tb.ReadOnly -and -not $UseInputSurface) { $C_LOG_BG } else { $C_INPUT })
    $tb.BackColor = $base
    $tb.ForeColor = $C_TEXT
    $tb.Tag = @{ TechInput = $true; Base = $base }
    if (-not $tb.ReadOnly) {
        $tb.add_Enter({ param($s,$e) try { $s.BackColor = $C_INPUT_FOCUS } catch { } })
        $tb.add_Leave({ param($s,$e) try { $st = $s.Tag; if ($st -is [hashtable] -and $st.TechInput) { $s.BackColor = [Drawing.Color]$st.Base } } catch { } })
    }
    Set-RoundedWithResize $tb 5
    $ap = { param($s,$e) try { [LoaderUiNative]::SetMargins($s.Handle, 8, 8); if ($s.Multiline) { [LoaderUiNative]::DarkScroll($s.Handle) } } catch { } }
    if ($tb.IsHandleCreated) { try { & $ap $tb $null } catch { } }
    $tb.add_HandleCreated($ap)
}
function Set-ComboInputTheme($c) {
    if (-not $c -or -not ($c -is [Windows.Forms.ComboBox])) { return }
    Ensure-LoaderNative
    $c.FlatStyle = 'Flat'
    $c.BackColor = $C_INPUT
    $c.ForeColor = $C_TEXT
    try { $c.FlatAppearance.BorderColor = $C_BORDER; $c.FlatAppearance.BorderSize = 1 } catch { }
    if ($c -is [TechCombo]) {
        try { $c.TechBorderColor = $C_BTN_BORDER; $c.TechFocusColor = $C_ACCENT; $c.TechButtonColor = $C_BTN; $c.TechHoverColor = $C_BTN_HOVER; $c.TechArrowColor = $C_CAP } catch { }
    }
    $c.Tag = @{ TechInput = $true; Base = $C_INPUT }
    $c.add_Enter({ param($s,$e) try { $s.BackColor=$C_INPUT_FOCUS; $s.Invalidate() } catch { } })
    $c.add_Leave({ param($s,$e) try { $st=$s.Tag; if ($st -is [hashtable] -and $st.TechInput) { $s.BackColor=[Drawing.Color]$st.Base }; $s.Invalidate() } catch { } })
    try {
        $c.DrawMode = [Windows.Forms.DrawMode]::OwnerDrawFixed
        try { if ($c.ItemHeight -lt 20) { $c.ItemHeight = 22 } } catch { }
        $c.add_DrawItem({
            param($s,$e)
            try {
                $r = $e.Bounds
                if ($r.Width -le 0 -or $r.Height -le 0) { return }
                $g = $e.Graphics
                $idx = $e.Index
                $isEdit = (($e.State -band [Windows.Forms.DrawItemState]::ComboBoxEdit) -ne 0)
                $selected = (-not $isEdit) -and (($e.State -band [Windows.Forms.DrawItemState]::Selected) -ne 0)
                if ($idx -lt 0 -and $s.SelectedIndex -ge 0) { $idx = $s.SelectedIndex }
                $bg = $C_INPUT
                $fg = $C_TEXT
                if ($selected) { $bg = $C_PRIMARY; $fg = [Drawing.Color]::White }
                if (-not $s.Enabled) { $fg = $C_DISABLED }
                $br = [Drawing.SolidBrush]::new($bg); $g.FillRectangle($br,$r); $br.Dispose()
                if ($idx -ge 0 -and $idx -lt $s.Items.Count) {
                    $txt = [string]$s.Items[$idx]
                    $rr = [Drawing.Rectangle]::new($r.X + 6, $r.Y, [Math]::Max(1, $r.Width - 8), $r.Height)
                    $flags = [Windows.Forms.TextFormatFlags]::VerticalCenter -bor [Windows.Forms.TextFormatFlags]::Left -bor [Windows.Forms.TextFormatFlags]::EndEllipsis -bor [Windows.Forms.TextFormatFlags]::NoPrefix
                    [Windows.Forms.TextRenderer]::DrawText($g, $txt, $s.Font, $rr, $fg, $flags)
                }
            } catch { }
        })
    } catch { }
    Set-RoundedWithResize $c 5
}
function Set-ListInputTheme($lst) {
    if (-not $lst -or -not ($lst -is [Windows.Forms.ListBox])) { return }
    try { $lst.BorderStyle = 'None' } catch { }
    $lst.BackColor = $C_LOG_BG
    $lst.ForeColor = $C_TEXT
    $ap = { param($s,$e) try { [LoaderUiNative]::DarkScroll($s.Handle) } catch { } }
    if ($lst.IsHandleCreated) { try { & $ap $lst $null } catch { } }
    $lst.add_HandleCreated($ap)
    Set-RoundedWithResize $lst 5
}
function Style-LoaderControls($parent) {
    if (-not $parent) { return }
    foreach ($c in $parent.Controls) {
        try {
            if (($c.Tag -is [hashtable]) -and $c.Tag.NoLoaderTheme) {
                # 20261227：自绘圆角外框内的无边框 TextBox，主题由外框容器负责，跳过统一主题覆盖
            } elseif ($c -is [Windows.Forms.TextBox]) {
                if ([object]::ReferenceEquals($c, $lblTtsNote)) {
                    $c.BorderStyle = 'None'
                    $c.BackColor = $C_BG
                    $c.ForeColor = $C_HINT
                } else { Set-TextInputTheme $c }
            } elseif ($c -is [Windows.Forms.ComboBox]) { Set-ComboInputTheme $c }
            elseif ($c -is [Windows.Forms.ListBox]) { Set-ListInputTheme $c }
            elseif ($c -is [TechCheckBox]) {
                $c.BackColor = [Drawing.Color]::Transparent
                $c.ForeColor = $C_TEXT
                try { $c.AccentColor = $C_ACCENT; $c.BoxBack = $C_INPUT; $c.BoxBorder = $C_BTN_BORDER } catch { }
            } elseif ($c -is [TechRadioButton]) {
                $c.BackColor = [Drawing.Color]::Transparent
                $c.ForeColor = $C_TEXT
                try { $c.AccentColor = $C_ACCENT2; $c.RingColor = $C_BTN_BORDER; $c.FillColor = $C_INPUT } catch { }
            } elseif (($c -is [Windows.Forms.RadioButton]) -or ($c -is [Windows.Forms.CheckBox])) {
                $c.BackColor = [Drawing.Color]::Transparent
                $c.ForeColor = $C_TEXT
                try { $c.FlatStyle = 'Standard' } catch { }
                try { $c.UseVisualStyleBackColor = $false } catch { }
            } elseif ($c -is [Windows.Forms.Label]) {
                $c.BackColor = [Drawing.Color]::Transparent
            }
            if ($c.Controls.Count -gt 0) { Style-LoaderControls $c }
        } catch { }
    }
}
function Draw-LoaderBackdrop($s,$e) {
    try {
        $g = $e.Graphics
        $w = [int]$s.ClientSize.Width; $h = [int]$s.ClientSize.Height
        if ($w -lt 60 -or $h -lt 60) { return }
        $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
        # 阳光浅色底：只保留极淡的纵向层次，不再使用深色网格。
        $all = [Drawing.Rectangle]::new(0,0,$w,$h)
        $bgBr = [Drawing.Drawing2D.LinearGradientBrush]::new($all, [Drawing.Color]::FromArgb(248,251,255), [Drawing.Color]::FromArgb(238,246,253), [Drawing.Drawing2D.LinearGradientMode]::Vertical)
        $g.FillRectangle($bgBr, $all); $bgBr.Dispose()
        # 顶部标题带浅色渐变
        $head = [Drawing.Rectangle]::new(0,0,$w,66)
        $hBr = [Drawing.Drawing2D.LinearGradientBrush]::new($head, [Drawing.Color]::FromArgb(255,255,255), [Drawing.Color]::FromArgb(244,249,255), [Drawing.Drawing2D.LinearGradientMode]::Vertical)
        $g.FillRectangle($hBr, $head); $hBr.Dispose()
        $gridPen = [Drawing.Pen]::new([Drawing.Color]::FromArgb(8,22,132,245), 1)
        for ($gx = 26; $gx -lt $w - 20; $gx += 36) { $g.DrawLine($gridPen, $gx, 10, $gx, 58) }
        for ($gy = 20; $gy -lt 58; $gy += 19) { $g.DrawLine($gridPen, 20, $gy, $w - 20, $gy) }
        $gridPen.Dispose()
        # 标题左侧青色竖条 + 标题带底部渐变分隔线
        $barR = [Drawing.Rectangle]::new(12, 15, 4, 24)
        $barBr = [Drawing.Drawing2D.LinearGradientBrush]::new($barR, [Drawing.Color]::FromArgb(0,168,142), [Drawing.Color]::FromArgb(22,132,245), [Drawing.Drawing2D.LinearGradientMode]::Vertical)
        $g.FillRectangle($barBr, $barR); $barBr.Dispose()
        $lr = [Drawing.Rectangle]::new(24, 65, [Math]::Max(10, $w - 48), 1)
        $lg = [Drawing.Drawing2D.LinearGradientBrush]::new($lr, [Drawing.Color]::FromArgb(22,132,245), [Drawing.Color]::FromArgb(0,22,132,245), [Drawing.Drawing2D.LinearGradientMode]::Horizontal)
        $g.FillRectangle($lg, $lr); $lg.Dispose()
        # 操作页左侧参数区玻璃底板（绘画在控件下方，不参与布局与层级）
        $sx = 640; $cb = 650
        try { if ($script:SlotX) { $sx = [int]$script:SlotX } } catch { }
        try { if ($script:ContentBottom) { $cb = [int]$script:ContentBottom } } catch { }
        $cx = 14; $cy = 68
        $cw = [Math]::Max(220, $sx - 16 - $cx)
        $ch = [Math]::Max(120, $cb - $cy - 4)
        if ($cw -gt 60 -and $ch -gt 40) {
            $card = New-RoundedPath ($cw - 1) ($ch - 1) 10
            $g.Save()
            $g.TranslateTransform($cx, $cy)
            $cr = [Drawing.Rectangle]::new(0,0,$cw,$ch)
            $cBr = [Drawing.Drawing2D.LinearGradientBrush]::new($cr, [Drawing.Color]::FromArgb(255,255,255), [Drawing.Color]::FromArgb(248,251,255), [Drawing.Drawing2D.LinearGradientMode]::Vertical)
            $g.FillPath($cBr, $card); $cBr.Dispose()
            $cPen = [Drawing.Pen]::new([Drawing.Color]::FromArgb(201,216,232), 1)
            $g.DrawPath($cPen, $card); $cPen.Dispose()
            try {
                $g.SetClip($card)
                $topR = [Drawing.Rectangle]::new(10, 0, 120, 2)
                $tBr = [Drawing.Drawing2D.LinearGradientBrush]::new($topR, [Drawing.Color]::FromArgb(0,168,142), [Drawing.Color]::FromArgb(0,0,168,142), [Drawing.Drawing2D.LinearGradientMode]::Horizontal)
                $g.FillRectangle($tBr, $topR); $tBr.Dispose()
            } catch { }
            $g.Restore()
            $card.Dispose()
        }
    } catch { }
}
function Initialize-LoaderTheme {
    Ensure-LoaderNative
    try { $form.BackColor = $C_BG; $form.ForeColor = $C_TEXT } catch { }
    try { if ($form.IsHandleCreated) { [LoaderUiNative]::EnableDarkTitle($form.Handle) } } catch { }
    $form.add_HandleCreated({ param($s,$e) try { [LoaderUiNative]::EnableDarkTitle($s.Handle) } catch { } })
    $form.add_Paint({ param($s,$e) Draw-LoaderBackdrop $s $e })
    # 各视图主面板卡片化
    Set-CardSurface $pnlHub 6 $C_PANEL $C_BORDER $true
    Set-CardSurface $pnlRemote 10 $C_PANEL $C_BORDER $true
    Set-CardSurface $pnlLib 10 $C_PANEL $C_BORDER $true
    Set-CardSurface $pnlLibStatus 8 $C_PANEL2 $C_BORDER $false
    Set-CardSurface $pnlRemoteBody 6 $C_INPUT $C_BORDER $false
    Set-CardSurface $pnlPeers 6 $C_INPUT $C_BORDER $false
    Set-CardSurface $pnlAdA 8 $C_PANEL2 $C_BORDER $true
    Set-CardSurface $pnlAdB 8 $C_PANEL2 $C_BORDER $true
    try { $pnlAd.BackColor = $C_BG; $pnlAd.BorderStyle = 'None' } catch { }
    # 右侧槽位卡片：当前使用中的卡片带亮蓝描边和青色左侧条
    foreach ($u in $script:SlotUI) {
        try {
            $curCard = [bool]$u.IsCur
            Set-CardSurface $u.Panel 10 $(if ($curCard) { $C_CARD_ACTIVE } else { $C_CARD }) $(if ($curCard) { $C_ACCENT } else { $C_BORDER }) $true
            try { $u.Panel.Tag.Glow = $curCard } catch { }
            if ($u.Bar) { $u.Bar.BackColor = $C_ACCENT2; $u.Bar.Visible = $curCard }
            if ($u.Cap) {
                $u.Cap.ForeColor = $(if ($curCard) { $C_PRIMARY } else { $C_TITLE })
                try { $u.Cap.Font = $(if ($curCard) { Get-UiFontRole 'Section' } else { Get-UIFont ([double]$script:UiTokens.FontSizes.Section) $false }) } catch { }
            }
        } catch { }
    }
    # 启动倒计时覆盖层也统一成深色科技风
    try { $pnlBoot.BackColor = $C_BG } catch { }
    if ($pnlBootBox) { Set-CardSurface $pnlBootBox 14 $C_PANEL $C_BORDER $true }
    try { $lblBootTitle.ForeColor = $C_TITLE; $lblBootCount.ForeColor = $C_ACCENT2; $lblBootStep.ForeColor = $C_TEXT; $lblBootHint.ForeColor = $C_HINT } catch { }
    try { $pnlBootBar.BackColor = [Drawing.Color]::FromArgb(232,240,249); $pnlBootBar.ForeColor = $C_ACCENT } catch { }
    # 所有输入类控件与标签统一换肤
    Style-LoaderControls $form
    # P2：按统一 UI 令牌收口字体（输入框/下拉/列表/按钮），五页共用同一套字号角色
    Sync-UiControlTheme $form
    try { $script:UiThemeApplied = $true } catch { }
}

# 20261216：窗内标题栏。系统标题栏通过 LoaderBorderHook 收起，最小化/最大化/关闭与浅色界面一体绘制。
$script:ChromeInstalled = $false
$script:TitleBar = $null
$script:TitleContent = $null
$script:TitleBtnMin = $null
$script:TitleBtnMax = $null
$script:TitleBtnClose = $null
function Update-LoaderChromeLayout {
    if (-not $script:ChromeInstalled -or -not $script:TitleBar -or -not $script:TitleContent) { return }
    try {
        $w = [int]$form.ClientSize.Width
        $h = [int]$form.ClientSize.Height
        $th = [int]$script:UiTitleH
        if ($w -lt 80) { $w = 80 }
        if ($h -lt $th) { $h = $th }
        $script:TitleBar.SetBounds(0, 0, $w, $th)
        $script:TitleContent.SetBounds(0, $th, $w, ($h - $th))
        try { $script:TitleBar.IsMaximized = ($form.WindowState -eq 'Maximized') } catch { }
        try { $script:TitleBar.Invalidate() } catch { }
    } catch { }
}
function Install-LoaderChrome {
    if ($script:ChromeInstalled) { return }
    Ensure-LoaderNative
    $th = [int]$script:UiTitleH

    $content = [Windows.Forms.Panel]::new()
    $content.Name = 'LoaderContentHost'
    $content.BackColor = $C_BG
    $content.Location = [Drawing.Point]::new(0, $th)
    $content.Size = [Drawing.Size]::new([Math]::Max(80, $form.ClientSize.Width), [Math]::Max(80, $form.ClientSize.Height - $th))

    # 所有设计坐标仍以 790 高客户区为基准；只换父容器，不批量改写内部绝对坐标。
    $existing = @($form.Controls)
    foreach ($c in $existing) { [void]$content.Controls.Add($c) }

    # P2：标题栏收口为单个双缓冲自绘控件（LoaderTitleBar）：图标、标题、三按钮与命中测试都在同一控件内完成，
    # 不再用「PictureBox + 透明 Label + 三个原生 Button」叠在 Panel 上（透明底与主题双绘容易出重影/错位）。
    $bar = [LoaderTitleBar]::new()
    $bar.Name = 'LoaderCustomTitleBar'
    $bar.Title = 'DIY-AI 模型装载器'
    $bar.BgColor = [Drawing.Color]::White
    $bar.TitleColor = $C_TITLE
    $bar.LineColor = $C_BORDER
    $bar.HoverColor = $C_BTN_HOVER
    $bar.PressColor = [Drawing.Color]::FromArgb(207,228,248)
    $bar.GlyphColor = $C_CAP
    $bar.CloseHover = [Drawing.Color]::FromArgb(232,17,35)
    try { $bar.Font = Get-UiFontRole 'TitleBar' } catch { }
    try {
        $titleIconSource = if ($script:AppIcon) { $script:AppIcon } elseif ($form.Icon) { $form.Icon } else { [Drawing.SystemIcons]::Application }
        if ($titleIconSource) { $bar.IconImage = $titleIconSource.ToBitmap() }
    } catch { }
    $bar.add_MinClick({ try { $form.WindowState = 'Minimized' } catch { } })
    $toggleMax = {
        try {
            if ($form.WindowState -eq 'Maximized') { $form.WindowState = 'Normal' }
            else {
                try { $form.MaximizedBounds = [Windows.Forms.Screen]::FromControl($form).WorkingArea } catch { }
                $form.WindowState = 'Maximized'
            }
        } catch { }
    }
    $bar.add_MaxClick($toggleMax)
    $bar.add_ToggleMaxClick($toggleMax)
    $bar.add_CloseClick({ try { $form.Close() } catch { } })

    $form.Controls.Add($content)
    $form.Controls.Add($bar)

    # 标题栏的绘制、命中、拖动与双击最大化全部在 LoaderTitleBar 内完成（单一控件、双缓冲）。
    $script:TitleBar = $bar
    $script:TitleContent = $content
    $script:TitleIcon = $null
    $script:TitleLbl = $null
    $script:TitleBtnMin = $null
    $script:TitleBtnMax = $null
    $script:TitleBtnClose = $null
    $script:ChromeInstalled = $true
    try { $form.ControlBox = $false } catch { }
    try { if ($form.IsHandleCreated) { [LoaderBorderHook]::Attach($form) } } catch { }
    $form.add_HandleCreated({ param($s,$e) try { [LoaderBorderHook]::Attach($s) } catch { } })
    $form.add_Resize({ try { Update-LoaderChromeLayout } catch { } })
    Update-LoaderChromeLayout
}
function New-Label($text,$x,$y,$w,$h,$size,$bold,$color) {
    $l = [Windows.Forms.Label]::new()
    $l.Text = $text
    $l.Location = [Drawing.Point]::new($x,$y)
    $l.Size = [Drawing.Size]::new($w,$h)
    $l.Font = Get-UIFont $size $bold
    $l.ForeColor = $color
    $l.BackColor = [Drawing.Color]::Transparent
    $l.AutoSize = ($h -eq 0)
    return $l
}
function New-Button($text,$x,$y,$w,$primary) {
    $b = [Windows.Forms.Button]::new()
    $b.Text = $text
    $b.Location = [Drawing.Point]::new($x,$y)
    $b.Size = [Drawing.Size]::new($w,34)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 1
    $b.FlatAppearance.BorderColor = $(if($primary){$C_BORDER_HI}else{$C_BTN_BORDER})
    $b.BackColor = $(if($primary){$C_PRIMARY}else{$C_BTN})
    $b.ForeColor = $(if($primary){[Drawing.Color]::White}else{$C_TEXT})
    $b.FlatAppearance.MouseOverBackColor = $(if($primary){[Drawing.Color]::FromArgb(59,155,255)}else{$C_BTN_HOVER})
    $b.FlatAppearance.MouseDownBackColor = $(if($primary){[Drawing.Color]::FromArgb(15,102,204)}else{[Drawing.Color]::FromArgb(207,228,248)})
    $b.UseVisualStyleBackColor = $false
    $b.Cursor = 'Hand'
    try { $b.Font = Get-UiFontRole 'Button' } catch { }
    Set-RoundedWithResize $b ([int]$script:UiTokens.Radius.Button)
    return $b
}
function New-SmallButton($text,$x,$y,$w,$primary) {
    return New-UiButton $text ([int]$x) ([int]$y) ([int]$w) ([bool]$primary) ([int]$script:UiTokens.Heights.SmallButton)
}
function New-Radio($text,$x,$y,$w) {
    $r = [TechRadioButton]::new()
    $r.Text = $text
    $r.Location = [Drawing.Point]::new($x,$y)
    $r.Size = [Drawing.Size]::new($w,24)
    $r.Font = Get-UiFontRole 'Body'
    $r.ForeColor = $C_TEXT
    $r.BackColor = [Drawing.Color]::Transparent
    return $r
}

# 开机使用须知：不勾选同意就不让用。不同意 / 直接关窗口 / Alt+F4 一律算拒绝。
function Show-Disclaimer {
    $body = @(
        '一、软件说明',
        '本软件仅提供模型装载与配置功能，不提供模型服务。模型由用户自行选择、自行配置；推荐使用已依法备案的模型服务，或官方开源的模型权重。本软件不推荐、不内置、不提供任何去除内容安全限制的模型。',
        '本软件免费提供，不销售、不代购任何模型、算力或账号；赞助为自愿赠与，与功能、授权、更新无关，不构成购买服务。',
        '',
        '二、开发者与联系方式',
        '开发者：芥末（个人开发者）',
        'QQ：1057787214',
        '邮箱：1057787214@qq.com',
        '哔哩哔哩：454168353',
        '官方网站：jiemoai.work（更新、公告与条款以官网发布为准）',
        '',
        '三、本机数据',
        '聊天记录、设置、收藏、角色卡与站点凭证默认仅保存在本机，不上传开发者服务器，也不向第三方发送。API Key 由你本人填写并仅保存在本机配置中。',
        '',
        '四、会离开本机的信息',
        '1. 对话内容、系统提示词等：会按你配置的接口送往对应的模型服务商；如使用境外服务商，相关内容可能跨境传输，请自行确认服务商的隐私与合规政策。',
        '2. 互联标识（PeerId）：形如「PC-计算机名」，会随信令送往互联对端，对端可见该标识。',
        '3. 公网 IP 查询：仅在你主动点击查询时，才会访问第三方公网 IP 回显服务（ipify / icanhazip / ipinfo / ident.me）获取本机出口 IP；不主动、不常驻联网。',
        '4. 站点 Cookie / Token 等站点凭证：仅保存在本机，调用对应站点时按浏览器方式使用，不回传给开发者。',
        '5. 广告位与信令线路清单：装载器启动或连接时会向官方网站请求这两份清单（只上行请求，不带任何本机内容）。',
        '',
        '五、版权说明',
        '通过内置书库抓取、下载的小说、影视、角色卡等内容，版权均归原权利人所有；仅可用于个人离线阅读与研究，不得用于传播、售卖或其他侵权用途。请同时遵守各内容来源站点的服务条款与 robots 规则。',
        '',
        '六、内容与免责',
        '你通过本软件调用第三方模型所生成的全部内容，由你自行判断并承担相应责任；本软件及开发者不对生成内容的准确性、合法性、可用性作任何担保。成人向（NSFW）角色卡等内容需由你自行甄别，未成年人请在监护人陪同下谨慎使用。',
        '',
        '七、开源组件',
        '本软件内嵌的解释器、推理引擎、前端库等第三方开源组件，其版权与许可归各自权利人所有，组件清单与对应许可文本见成品内「第三方与许可」说明及各运行时目录下的 LICENSE 文件。',
        '',
        '八、其他',
        '继续使用本软件即视为你已阅读并同意上述条款。如对本软件有疑问、投诉或授权相关事宜，可通过上方联系方式与开发者协商；本说明适用中华人民共和国法律。'
    ) -join "`r`n"

    $d = [Windows.Forms.Form]::new()
    $d.Text = '使用须知 · 同意后才能使用'
    $d.ClientSize = [Drawing.Size]::new(680, 548)
    $d.StartPosition = 'CenterScreen'
    $d.FormBorderStyle = 'FixedDialog'
    $d.MaximizeBox = $false
    $d.MinimizeBox = $false
    $d.ShowInTaskbar = $true
    $d.TopMost = $true
    Ensure-LoaderNative
    $d.BackColor = $C_BG
    $d.Font = Get-UiFontRole 'DialogBody'
    $d.add_HandleCreated({ param($s,$e) try { [LoaderUiNative]::EnableDarkTitle($s.Handle) } catch { } })

    $lT = New-Label '使用须知与免责声明' 18 14 0 0 $script:UiTokens.FontSizes.PageTitle $true $C_TITLE
    $lH = New-Label '请完整阅读下列条款。勾选「我已阅读并同意」后点「同意」才能继续使用；点「不同意」或直接关闭本窗口，程序会直接退出。' 18 46 644 34 $script:UiTokens.FontSizes.Hint $false $C_HINT
    $lH.AutoSize = $false

    # 只读、可滚动：条款必须全部可见可读，不能被裁掉或改成别的字
    $t = [Windows.Forms.TextBox]::new()
    $t.Multiline = $true
    $t.ReadOnly = $true
    $t.ScrollBars = 'Vertical'
    $t.WordWrap = $true
    $t.BorderStyle = 'None'
    $t.BackColor = $C_INPUT
    $t.ForeColor = $C_TEXT
    $t.Font = Get-UiFontRole 'DialogBody'
    $t.Location = [Drawing.Point]::new(18, 86)
    $t.Size = [Drawing.Size]::new(644, 392)
    $t.Text = $body
    $t.Anchor = 'Top, Left, Right, Bottom'
    Set-TextInputTheme $t -UseInputSurface

    $chk = [TechCheckBox]::new()
    $chk.Text = '我已阅读并同意上述全部条款'
    $chk.Location = [Drawing.Point]::new(18, 492)
    $chk.Size = [Drawing.Size]::new(400, 28)
    $chk.Anchor = 'Left, Bottom'
    $chk.Font = Get-UiFontRole 'Body'
    $chk.FlatStyle = 'Flat'
    $chk.BackColor = [Drawing.Color]::Transparent
    $chk.ForeColor = $C_TEXT

    $ok = New-Button '同意' 462 486 96 $true
    $ok.Anchor = 'Right, Bottom'
    $ok.Enabled = $false          # 没勾选之前「同意」是灰的，防止手快点过去
    $ok.BackColor = [Drawing.Color]::FromArgb(26,44,72)
    $ok.ForeColor = $C_DISABLED

    $no = New-Button '不同意' 566 486 96 $false
    $no.Anchor = 'Right, Bottom'

    # 没勾选前「同意」是灰的，勾上才恢复蓝底白字，避免手快点过去
    $chk.add_CheckedChanged({
        $ok.Enabled = $chk.Checked
        $ok.BackColor = $(if ($chk.Checked) { [Drawing.Color]::FromArgb(30,112,255) } else { [Drawing.Color]::FromArgb(26,44,72) })
        $ok.ForeColor = $(if ($chk.Checked) { [Drawing.Color]::White } else { [Drawing.Color]::FromArgb(92,112,140) })
    })
    $ok.add_Click({ $d.Tag = 'ok'; $d.Close() })
    $no.add_Click({ $d.Tag = 'no'; $d.Close() })
    $d.AcceptButton = $ok
    $d.CancelButton = $no
    $d.add_FormClosing({ param($s, $e) if ($d.Tag -ne 'ok') { $d.Tag = 'no' } })

    $d.Controls.AddRange(@($lT, $lH, $t, $chk, $ok, $no))
    $d.ActiveControl = $chk
    [void]$d.ShowDialog()
    $agree = ($d.Tag -eq 'ok')
    $d.Dispose()
    return $agree
}

$lblTitle = New-Label 'DIY-AI模型装载' 24 14 0 0 $script:UiTokens.FontSizes.PageTitle $true $C_TITLE
$lblSub   = New-Label '选模型 → 选部署方式 → 设显存分配 → 点装载' 26 48 0 0 $script:UiTokens.FontSizes.Hint $false $C_HINT

$capModel = New-Label '装载源（大模型）' 26 74 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
# 槽位类型：每个槽位自己选，不写死在代码里。三端通用设计的基础——
# 别人拿去用，4 个槽可以任意装：文本/多模态、语音、图像、视频，各选各的。
# 四类都由本机引擎拉起（llama.cpp / Piper / sd.cpp），不再有「外部接口」这种转发槽位。
$capKind = New-Label '槽位类型' 360 74 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
Ensure-LoaderNative
$cmbKind = [TechCombo]::new()
$cmbKind.DropDownStyle = 'DropDownList'
$cmbKind.Location = [Drawing.Point]::new(424,72)
$cmbKind.Size = [Drawing.Size]::new(170,28)
$script:KindKeys  = @('llm','asr','tts','image','video','ocr','music','vc')
# 20261227：槽位类型下拉不再出现 apihub（API转发 固定写在槽位4，由槽位4 的锁分支单独显示）
$script:KindNames = @('大模型（文本 / 多模态）','语音识别（ASR）','语音合成','图像生成','视频生成','文字识别（OCR）','音乐/音频生成','实时变声（VC）')
foreach ($kn in $script:KindNames) { [void]$cmbKind.Items.Add($kn) }
$script:SyncKind = $false
$cmbKind.add_SelectedIndexChanged({
    if ($script:SyncKind) { return }
    $k = 'llm'
    try { $k = [string]$script:KindKeys[[int]$cmbKind.SelectedIndex] } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if (-not $script:Cur) { return }
    # 20261227：apihub 已从槽位类型下拉移除；槽位1-3 不可能再选到它，原来的「apihub 只允许槽位4」退回分支不再需要
    Set-SlotKind $script:Cur $k
    try { Set-SlotIni $script:Cur '槽位类型' $k } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Apply-SlotKindUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 换类型后模型行要立刻重画：否则还挂着上一种类型的下拉/文件，看着像没生效
    try { Update-ModelRow } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Update-SlotUI } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    Set-Status ('「' + $script:Cur.Name + '」类型已设为 ' + (Get-SlotKindLabel $k) + '（改动对这个槽位立即生效）') $C_TEXT
})
$cmbModel = [TechCombo]::new()
$cmbModel.DropDownStyle = 'DropDownList'
$cmbModel.Location = [Drawing.Point]::new(26,98)
$cmbModel.Size = [Drawing.Size]::new(568,28)
$script:ModelItems = @()
Rebuild-ModelList ''

$lblDetail = New-Label '' 26 127 568 34 $script:UiTokens.FontSizes.Hint $false $C_HINT
$lblDetail.AutoSize = $false

$txtModel = New-UiTextBox
$txtModel.Location = [Drawing.Point]::new(26,162)
$txtModel.Size = [Drawing.Size]::new(356,26)
$txtModel.ReadOnly = $true
$txtModel.BackColor = [Drawing.Color]::White
$txtModel.Visible = $false

$btnPickModel = New-Button '选 gguf...' 496 161 98 $false
$btnPickModel.Visible = $false
# 图像/视频槽位的扩散高级参数入口（弹窗）；仅 SD 槽位可见
$btnSdAdv = New-SmallButton '高级参数...' 392 163 96 $false
$btnSdAdv.Visible = $false

$capCtx  = New-Label '上下文' 26 201 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
$txtCtx  = New-UiTextBox
$txtCtx.Location = [Drawing.Point]::new(74,196)
$txtCtx.Size = [Drawing.Size]::new(96,28)
$lblCtxHint = New-Label '越大越吃显存' 180 201 104 22 $script:UiTokens.FontSizes.Hint $false $C_HINT

# D1：API 密钥只来自用户配置 / 槽位 ini；本机不预置任何弱占位或静态默认凭据。未配置即空串，
# 也不再接受历史遗留的弱占位密钥（本地不留兼容分支）。
$script:DefaultApiKey = ''
$capKey  = New-Label 'API KEY' 296 201 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
$txtKey  = New-UiTextBox
$txtKey.Location = [Drawing.Point]::new(356,196)
$txtKey.Size = [Drawing.Size]::new(238,28)

# --- 服务地址 ---
$capNet  = New-Label '服务地址（五种部署方式，地址可自己改）' 26 226 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP

$rdoLocal  = New-Radio '本地部署 —— 只在本机用' 26 248 270
$rdoLan    = New-Radio '局域网部署 —— 同网络可用' 306 248 260
$rdoWan    = New-Radio '外网 IPv4 直连' 26 272 150
$rdoV6     = New-Radio 'IPv6 直连' 180 272 104
# 远程互联也是部署方式之一：选它 = 引擎照局域网地址监听，同时把界面切到远程互联页
$rdoRemote = New-Radio '远程互联（P2P）' 292 272 196
# 模型2–4 可以整体跟随模型1；勾上后上面四个选项一起变灰
$chkFollow = [TechCheckBox]::new()
$chkFollow.Text = '跟随模型1（默认）'
$chkFollow.Location = [Drawing.Point]::new(26,296)
$chkFollow.Size = [Drawing.Size]::new(176,22)
$chkFollow.FlatStyle = 'Flat'
$chkFollow.Font = Get-UiFontRole 'Body'
$chkFollow.ForeColor = $C_TEXT
$lblFollowHint = New-Label '模型1 是基准；勾上后这五种方式跟着它走（变灰不可点）' 212 298 358 22 $script:UiTokens.FontSizes.Hint $false $C_HINT

# 连接上限：同时最多处理几路请求（引擎 -np / --parallel），大于 1 时上下文按路均分
$capConn = New-Label '连接上限' 26 328 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
$txtLimit = New-UiTextBox
$txtLimit.Location = [Drawing.Point]::new(150,324)
$txtLimit.Size = [Drawing.Size]::new(54,28)
$txtLimit.Text = '1'
$lblConnHint = New-Label '同时最多 16 路，改完要重新装载' 214 329 380 22 $script:UiTokens.FontSizes.Hint $false $C_HINT

$lblAddr = New-Label '完整连接地址' 26 358 0 0 $script:UiTokens.FontSizes.Body $false $C_TEXT
$txtAddr = New-UiTextBox
$txtAddr.Location = [Drawing.Point]::new(140,354)
$txtAddr.Size = [Drawing.Size]::new(454,28)

$lblAddrHint = New-Label '' 26 386 568 34 $script:UiTokens.FontSizes.Hint $false $C_HINT
$lblAddrHint.AutoSize = $false
$tipAddr = [Windows.Forms.ToolTip]::new()

# --- 显存 / 内存分配 ---
$capMem  = New-Label '显存 / 内存分配' 26 425 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP

# CPU / GPU 由谁跑这个模型（三选一，下面两个百分比只在「共同」时能改）
$cmbAlloc = [TechCombo]::new()
$cmbAlloc.Location = [Drawing.Point]::new(150,422)
$cmbAlloc.Size = [Drawing.Size]::new(268,28)
$cmbAlloc.DropDownStyle = 'DropDownList'
$cmbAlloc.FlatStyle = 'Flat'
$cmbAlloc.Items.AddRange(@('GPU 全权（全部上卡，CPU 不参与）','CPU + GPU 共同（按下面比例分）','CPU 全权（全部留内存，GPU 不参与）')) | Out-Null
$cmbAlloc.SelectedIndex = 1

# 显卡：把模型钉死在具体某一张卡上（按 Vulkan 设备号），「自动」= 有什么卡都能用
$cmbGpu = [TechCombo]::new()
$cmbGpu.Location = [Drawing.Point]::new(426,422)
$cmbGpu.Size = [Drawing.Size]::new(130,28)
$cmbGpu.DropDownStyle = 'DropDownList'
$cmbGpu.FlatStyle = 'Flat'
$cmbGpu.Font = Get-UiFontRole 'Body'
$cmbGpu.Items.Add('自动（全部）') | Out-Null
$lblGpuName = New-Label '' 560 424 64 22 $script:UiTokens.FontSizes.Hint $false $C_HINT
$tipGpu = [Windows.Forms.ToolTip]::new()

$lblPct  = New-Label '显存占比' 26 453 0 0 $script:UiTokens.FontSizes.Body $false $C_TEXT
$txtPct  = New-UiTextBox
$txtPct.Location = [Drawing.Point]::new(92,448)
$txtPct.Size = [Drawing.Size]::new(56,28)
$txtPct.Text = '100'
$lblPctUnit = New-Label '%' 152 453 0 0 $script:UiTokens.FontSizes.Body $false $C_TEXT
$lblCalc = New-Label '' 178 454 440 22 $script:UiTokens.FontSizes.Hint $false $C_HINT
$lblCalc.AutoEllipsis = $true
$tipCalc = [Windows.Forms.ToolTip]::new()

$lblMoe  = New-Label '内存占比' 26 483 0 0 $script:UiTokens.FontSizes.Body $false $C_TEXT
$txtMoe  = New-UiTextBox
$txtMoe.Location = [Drawing.Point]::new(92,478)
$txtMoe.Size = [Drawing.Size]::new(56,28)
$txtMoe.Text = '0'
$lblMoeUnit = New-Label '%' 152 483 0 0 $script:UiTokens.FontSizes.Body $false $C_TEXT
$lblMoeHint = New-Label '' 178 484 420 22 $script:UiTokens.FontSizes.Hint $false $C_HINT

# --- 声音模型（TTS）专用一栏：只在「声音模型」槽位下显示 ---
# OmniVoice 是扩散式 TTS + 独立编解码器，llama.cpp 的 -c/-ngl/-ncmoe/-np 一个都用不上，
# 它能吃的只有 --model(base) / --codec(tokenizer) / --device / --steps
$lblCodecCap = New-Label '编解码器' 26 196 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
$cmbCodec = [TechCombo]::new()
$cmbCodec.DropDownStyle = 'DropDownList'
$cmbCodec.FlatStyle = 'Flat'
$cmbCodec.Location = [Drawing.Point]::new(96,194)
$cmbCodec.Size = [Drawing.Size]::new(226,28)
$cmbCodec.Font = Get-UiFontRole 'Body'
$lblCodecHint = New-Label '' 330 196 260 22 $script:UiTokens.FontSizes.Hint $false $C_HINT

$lblDevCap = New-Label '推理设备' 26 326 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
$cmbDevice = [TechCombo]::new()
$cmbDevice.DropDownStyle = 'DropDownList'
$cmbDevice.FlatStyle = 'Flat'
$cmbDevice.Location = [Drawing.Point]::new(96,324)
$cmbDevice.Size = [Drawing.Size]::new(150,28)
$cmbDevice.Font = Get-UiFontRole 'Body'
$cmbDevice.Items.AddRange(@('Vulkan0（显卡）','CPU（纯处理器）')) | Out-Null
$cmbDevice.SelectedIndex = 0
$lblDevHint = New-Label '' 254 326 170 22 $script:UiTokens.FontSizes.Hint $false $C_HINT

$lblStepsCap = New-Label '步数' 430 326 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
$txtSteps = New-UiTextBox
$txtSteps.Location = [Drawing.Point]::new(472,324)
$txtSteps.Size = [Drawing.Size]::new(50,26)
$txtSteps.Text = '12'
$lblStepsHint = New-Label '' 26 446 568 22 $script:UiTokens.FontSizes.Hint $false $C_HINT

# 说明文字用「无边框只读多行 TextBox」而不是 Label：WinForms 的 Label 在 AutoSize=false 时
# 并不裁字，文案比框高就会把多出来的行直接画到下面的按钮行上（用户反馈的字体重叠就是这个）。
# TextBox 天然按自己的矩形裁剪，框给多大就只显示多大。
$lblTtsNote = [Windows.Forms.TextBox]::new()
$lblTtsNote.Multiline = $true
$lblTtsNote.ReadOnly = $true
$lblTtsNote.WordWrap = $true
$lblTtsNote.ScrollBars = 'None'
$lblTtsNote.BorderStyle = 'None'
$lblTtsNote.TabStop = $false
$lblTtsNote.BackColor = $C_BG
$lblTtsNote.ForeColor = $C_HINT
$lblTtsNote.Font = Get-UiFontRole 'Small'
$lblTtsNote.Location = [Drawing.Point]::new(26, 474)
$lblTtsNote.Size = [Drawing.Size]::new(560, 34)

foreach ($c in @($lblCodecCap,$cmbCodec,$lblCodecHint,$lblDevCap,$cmbDevice,$lblDevHint,$lblStepsCap,$txtSteps,$lblStepsHint,$lblTtsNote)) { $c.Visible = $false }

$btnLoad   = New-Button '装载并切换' 26 514 132 $true
$btnStop   = New-Button '停止服务' 168 514 96 $false
$btnFolder = New-Button '模型目录' 274 514 96 $false
$btnHelp   = New-Button '接口说明' 380 514 90 $false
$btnAbout  = New-Button '关于' 476 514 60 $false

$capView  = New-Label '界面' 26 670 0 0 $script:UiTokens.FontSizes.Section $true $C_CAP
# 视图单选放在独立容器里，避免和部署方式那三个单选互相取消
$pnlView = [Windows.Forms.Panel]::new()
$pnlView.Location = [Drawing.Point]::new(70,666)
$pnlView.Size = [Drawing.Size]::new(520,28)
$pnlView.BackColor = [Drawing.Color]::Transparent
$rdoViewOps = New-Radio '操作界面' 0 2 100
$rdoViewLog = New-Radio '流监控（引擎输出）' 106 2 170
$rdoViewConn = New-Radio '已连接信息' 282 2 118
$rdoViewRemote = New-Radio '远程互联' 406 2 122
$rdoViewLib = New-Radio '本地书库' 534 2 96
$pnlView.Controls.AddRange(@($rdoViewOps,$rdoViewLog,$rdoViewConn,$rdoViewRemote,$rdoViewLib))
$rdoViewOps.Checked = $true

$lblStatus = New-Label '' 26 554 568 106 $script:UiTokens.FontSizes.Body $false $C_TEXT
$lblStatus.AutoSize = $false

# 底部速度统计：首字延迟 / 当前 tok-s / 挂载以来平均 / 挂载时长
$lblStats = New-Label '' 26 694 568 46 $script:UiTokens.FontSizes.Hint $false $C_HINT
$lblStats.AutoSize = $false

# 流监控页专用：跳回最新一行（1.0.83 起放在日志上方的工具行，随宽度贴右）
$btnLatest = New-Button '最新' 498 662 90 $false
$btnLatest.Visible = $false
# 流监控页工具行左侧说明：只在流监控页显示，跟「最新」按钮同一行
$lblLogHint = New-Label '只显示当前槽位的引擎输出；往上翻过历史后点「最新」回到末尾' 14 22 480 20 $script:UiTokens.FontSizes.Hint $false $C_HINT
$lblLogHint.AutoSize = $false
$lblLogHint.Visible = $false

$txtLog = New-UiTextBox -Multiline -ReadOnly -Mono
$txtLog.Location = [Drawing.Point]::new(14,14)
$txtLog.Size = [Drawing.Size]::new(592,616)
$txtLog.ScrollBars = 'Vertical'
$txtLog.Visible = $false

# 已连接信息页：文本框和流监控页同尺寸（592×616），列表/按钮挪到右侧第二列，
# 以前这里是 592×300，两页切来切去整块内容高度差 300 多像素，看着像窗口跳了一下
$txtConn = New-UiTextBox -Multiline -ReadOnly -Mono
$txtConn.Location = [Drawing.Point]::new(14,14)
$txtConn.Size = [Drawing.Size]::new(592,616)
$txtConn.ScrollBars = 'Vertical'
$txtConn.Visible = $false

# 已连接信息页下半：左=当前连接，中=刷新/拉黑/解除/踢出，右=已拉黑的 IP
$lblConnTitle = New-Label '当前连接（点一条）' 620 14 222 20 $script:UiTokens.FontSizes.Section $true $C_CAP
$lblConnTitle.Visible = $false
$lblBlockTitle = New-Label '已拉黑的 IP（点一条可解除）' 620 316 222 20 $script:UiTokens.FontSizes.Section $true $C_CAP
$lblBlockTitle.Visible = $false

$lstConn = [Windows.Forms.ListBox]::new()
$lstConn.Location = [Drawing.Point]::new(620,36)
$lstConn.Size = [Drawing.Size]::new(222,272)
$lstConn.IntegralHeight = $false
$lstConn.Font = Get-UiFontRole 'Mono'
$lstConn.BackColor = [Drawing.Color]::White
$lstConn.ForeColor = $C_TEXT
$lstConn.BorderStyle = 'FixedSingle'
$lstConn.Visible = $false

$lstBlock = [Windows.Forms.ListBox]::new()
$lstBlock.Location = [Drawing.Point]::new(620,338)
$lstBlock.Size = [Drawing.Size]::new(222,272)
$lstBlock.IntegralHeight = $false
$lstBlock.Font = Get-UiFontRole 'Mono'
$lstBlock.BackColor = [Drawing.Color]::White
$lstBlock.ForeColor = $C_TEXT
$lstBlock.BorderStyle = 'FixedSingle'
$lstBlock.Visible = $false

# 纵向间距 44（按钮高 34 → 空隙 10）：原来间隔 36 只有 2px 空隙，手一抖就点到「停当前服务」
$btnConnRefresh = New-Button '刷新列表' 620 620 110 $false
$btnConnBlock   = New-Button '拉黑该 IP' 620 664 110 $false
$btnConnUnblock = New-Button '解除拉黑' 620 708 110 $false
$btnConnKick    = New-Button '停当前服务' 620 752 110 $false
foreach ($b in @($btnConnRefresh,$btnConnBlock,$btnConnUnblock,$btnConnKick)) { $b.Visible = $false }

