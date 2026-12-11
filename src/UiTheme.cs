using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace ColabControl
{
    internal static class UiTheme
    {
        private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
        private const int DWMWA_BORDER_COLOR = 34;
        private const int DWMWCP_ROUND = 2;

        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        internal static readonly Color Window = Color.White;
        internal static readonly Color Surface = Color.White;
        internal static readonly Color Subtle = Color.FromArgb(245, 245, 247);
        internal static readonly Color SubtleHover = Color.FromArgb(236, 236, 240);
        internal static readonly Color Log = Color.FromArgb(248, 248, 250);
        internal static readonly Color Border = Color.FromArgb(233, 233, 237);
        internal static readonly Color ButtonBorder = Color.FromArgb(229, 229, 233);
        internal static readonly Color PopupBorder = Color.FromArgb(216, 216, 224);
        internal static readonly Color Text = Color.FromArgb(29, 29, 34);
        internal static readonly Color SecondaryText = Color.FromArgb(83, 83, 92);
        internal static readonly Color MutedText = Color.FromArgb(124, 124, 134);
        internal static readonly Color Blue = Color.FromArgb(43, 115, 189);
        internal static readonly Color BlueHover = Color.FromArgb(35, 98, 165);
        internal static readonly Color BlueTint = Color.FromArgb(234, 243, 254);
        internal static readonly Color ActiveText = Color.FromArgb(43, 103, 162);
        internal static readonly Color ActiveSecondary = Color.FromArgb(88, 135, 186);
        internal static readonly Color GreenText = Color.FromArgb(36, 115, 70);
        internal static readonly Color GreenTint = Color.FromArgb(230, 245, 233);
        internal static readonly Color Deploy = Color.FromArgb(22, 163, 74);
        internal static readonly Color DeployHover = Color.FromArgb(21, 128, 61);
        internal static readonly Color Launch = Color.FromArgb(2, 132, 199);
        internal static readonly Color LaunchHover = Color.FromArgb(2, 111, 169);
        internal static readonly Color HighRate = Color.FromArgb(22, 132, 67);
        internal static readonly Color Red = Color.FromArgb(195, 38, 60);
        internal static readonly Color RedHover = Color.FromArgb(166, 27, 47);
        internal static readonly Color RedTint = Color.FromArgb(253, 236, 239);

        internal static bool ApplyRoundedPopup(IntPtr handle, Color borderColor)
        {
            if (handle == IntPtr.Zero) return false;
            try
            {
                int pref = DWMWCP_ROUND;
                int hrCorner = DwmSetWindowAttribute(handle, DWMWA_WINDOW_CORNER_PREFERENCE, ref pref, sizeof(int));
                int colorRef = ColorTranslator.ToWin32(borderColor);
                DwmSetWindowAttribute(handle, DWMWA_BORDER_COLOR, ref colorRef, sizeof(int));
                return hrCorner == 0;
            }
            catch
            {
                return false;
            }
        }

        internal static GraphicsPath RoundedRectangle(RectangleF rect, float radius)
        {
            GraphicsPath path = new GraphicsPath();
            float d = Math.Min(radius * 2, Math.Min(rect.Width, rect.Height));
            if (d < 1)
            {
                path.AddRectangle(rect);
                return path;
            }

            path.AddArc(rect.Left, rect.Top, d, d, 180, 90);
            path.AddArc(rect.Right - d, rect.Top, d, d, 270, 90);
            path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
            path.AddArc(rect.Left, rect.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        internal static Color ParentColor(Control control)
        {
            Control parent = control.Parent;
            while (parent != null)
            {
                if (parent.BackColor.A == 255) return parent.BackColor;
                parent = parent.Parent;
            }
            return Window;
        }

        internal static void DrawChevron(Graphics g, float cx, float cy, float size, Color color, bool upward)
        {
            float halfW = size * 0.5f;
            float halfH = size * 0.28f;
            PointF[] pts = upward
                ? new PointF[]
                {
                    new PointF(cx - halfW, cy + halfH),
                    new PointF(cx, cy - halfH),
                    new PointF(cx + halfW, cy + halfH)
                }
                : new PointF[]
                {
                    new PointF(cx - halfW, cy - halfH),
                    new PointF(cx, cy + halfH),
                    new PointF(cx + halfW, cy - halfH)
                };

            SmoothingMode prev = g.SmoothingMode;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using (Pen pen = new Pen(color, Math.Max(1.4f, size * 0.19f)))
            {
                pen.StartCap = LineCap.Round;
                pen.EndCap = LineCap.Round;
                pen.LineJoin = LineJoin.Round;
                g.DrawLines(pen, pts);
            }
            g.SmoothingMode = prev;
        }

        internal static void DrawCheckmark(Graphics g, RectangleF box, Color color)
        {
            PointF[] pts = new PointF[]
            {
                new PointF(box.Left + box.Width * 0.16f, box.Top + box.Height * 0.54f),
                new PointF(box.Left + box.Width * 0.41f, box.Top + box.Height * 0.78f),
                new PointF(box.Left + box.Width * 0.86f, box.Top + box.Height * 0.24f)
            };

            SmoothingMode prev = g.SmoothingMode;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using (Pen pen = new Pen(color, Math.Max(1.75f, box.Width * 0.16f)))
            {
                pen.StartCap = LineCap.Round;
                pen.EndCap = LineCap.Round;
                pen.LineJoin = LineJoin.Round;
                g.DrawLines(pen, pts);
            }
            g.SmoothingMode = prev;
        }

        internal static void SplitTwoTone(string text, out string mainPart, out string subPart)
        {
            mainPart = text ?? "";
            subPart = "";
            if (string.IsNullOrEmpty(text)) return;

            int idxFull = text.IndexOf('（');
            int idxHalf = text.IndexOf(" (", StringComparison.Ordinal);
            int split = -1;
            if (idxFull > 0 && idxHalf > 0) split = Math.Min(idxFull, idxHalf);
            else if (idxFull > 0) split = idxFull;
            else if (idxHalf > 0) split = idxHalf;

            if (split > 0)
            {
                mainPart = text.Substring(0, split);
                subPart = text.Substring(split);
            }
        }

        internal static void DrawTwoToneText(Graphics g, string text, Font font, Rectangle bounds,
            Color primaryColor, Color secondaryColor, bool endEllipsis)
        {
            const TextFormatFlags baseFlags = TextFormatFlags.Left | TextFormatFlags.VerticalCenter |
                TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;

            string mainPart;
            string subPart;
            SplitTwoTone(text, out mainPart, out subPart);

            if (string.IsNullOrEmpty(subPart))
            {
                TextFormatFlags flags = endEllipsis ? (baseFlags | TextFormatFlags.EndEllipsis) : baseFlags;
                TextRenderer.DrawText(g, mainPart, font, bounds, primaryColor, flags);
                return;
            }

            Size mainSize = TextRenderer.MeasureText(g, mainPart, font, Size.Empty, baseFlags);
            int mainWidth = Math.Min(mainSize.Width, bounds.Width);
            Rectangle mainRect = new Rectangle(bounds.X, bounds.Y, mainWidth, bounds.Height);
            TextRenderer.DrawText(g, mainPart, font, mainRect, primaryColor,
                endEllipsis && mainSize.Width > bounds.Width ? (baseFlags | TextFormatFlags.EndEllipsis) : baseFlags);

            int remX = bounds.X + mainSize.Width;
            int remW = bounds.Right - remX;
            if (remW > 4)
            {
                Rectangle subRect = new Rectangle(remX, bounds.Y, remW, bounds.Height);
                TextFormatFlags subFlags = endEllipsis ? (baseFlags | TextFormatFlags.EndEllipsis) : baseFlags;
                TextRenderer.DrawText(g, subPart, font, subRect, secondaryColor, subFlags);
            }
        }
    }

    internal sealed class SoftSurface : Panel
    {
        private readonly int _radius;
        private readonly bool _raised;

        internal SoftSurface(Color fill, int radius, bool raised)
        {
            BackColor = fill;
            _radius = radius;
            _raised = raised;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw | ControlStyles.UserPaint, true);
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.Clear(UiTheme.ParentColor(this));
            if (Width < 2 || Height < 4) return;
            g.SmoothingMode = SmoothingMode.AntiAlias;

            if (_raised)
            {
                using (GraphicsPath shadow = UiTheme.RoundedRectangle(new RectangleF(0.5f, 2.5f, Width - 1, Height - 3), _radius))
                using (SolidBrush brush = new SolidBrush(Color.FromArgb(15, 29, 29, 34)))
                    g.FillPath(brush, shadow);
            }

            using (GraphicsPath path = UiTheme.RoundedRectangle(new RectangleF(0.5f, 0.5f, Width - 1, Height - (_raised ? 3 : 1)), _radius))
            using (SolidBrush brush = new SolidBrush(BackColor))
            using (Pen border = new Pen(UiTheme.Border))
            {
                g.FillPath(brush, path);
                g.DrawPath(border, path);
            }
        }
    }

    internal sealed class SoftBadge : Label
    {
        internal SoftBadge()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw | ControlStyles.UserPaint, true);
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            e.Graphics.Clear(UiTheme.ParentColor(this));
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            if (Width < 2 || Height < 2) return;
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using (GraphicsPath path = UiTheme.RoundedRectangle(new RectangleF(0, 0, Width - 1, Height - 1), Height / 2f))
            using (SolidBrush brush = new SolidBrush(BackColor))
                e.Graphics.FillPath(brush, path);

            Rectangle textArea = new Rectangle(Padding.Left, 0, Width - Padding.Horizontal, Height);
            TextFormatFlags alignment = TextAlign == ContentAlignment.MiddleCenter ? TextFormatFlags.HorizontalCenter : TextFormatFlags.Left;
            TextRenderer.DrawText(e.Graphics, Text, Font, textArea, ForeColor,
                alignment | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
        }
    }

    internal sealed class SoftButton : Button
    {
        private readonly Color _hover;
        private readonly bool _stopIcon;
        private readonly bool _dropdownChevron;
        private bool _mouseOver;
        private bool _pressed;
        private bool _menuOpen;
        private DateTime _menuClosedUtc = DateTime.MinValue;

        internal SoftButton(Color fill, Color hover, Color ink, bool stopIcon)
            : this(fill, hover, ink, stopIcon, false)
        {
        }

        internal SoftButton(Color fill, Color hover, Color ink, bool stopIcon, bool dropdownChevron)
        {
            BackColor = fill;
            ForeColor = ink;
            _hover = hover;
            _stopIcon = stopIcon;
            _dropdownChevron = dropdownChevron;
            FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0;
            UseVisualStyleBackColor = false;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw | ControlStyles.UserPaint, true);
        }

        internal void SetMenuOpen(bool open)
        {
            if (_menuOpen && !open)
            {
                _menuClosedUtc = DateTime.UtcNow;
            }
            _menuOpen = open;
            Invalidate();
        }

        internal bool WasMenuJustClosed()
        {
            return (DateTime.UtcNow - _menuClosedUtc).TotalMilliseconds < 180;
        }

        public override Size GetPreferredSize(Size proposedSize)
        {
            Size baseSize = base.GetPreferredSize(proposedSize);
            if (!_dropdownChevron) return baseSize;

            const TextFormatFlags flags = TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
            Size textSize = TextRenderer.MeasureText(Text ?? "", Font, Size.Empty, flags);
            int chevronSpace = Math.Max(16, (int)Math.Round(Font.Height * 0.95f));
            int w = textSize.Width + Padding.Horizontal + chevronSpace + 4;
            int h = Math.Max(MinimumSize.Height, Math.Max(baseSize.Height, textSize.Height + 10));
            return new Size(w, h);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            if (Width < 2 || Height < 2) return;
            Graphics g = e.Graphics;
            g.Clear(UiTheme.ParentColor(this));
            g.SmoothingMode = SmoothingMode.AntiAlias;

            Color fill;
            if (!Enabled)
            {
                fill = Color.FromArgb(244, 244, 246);
            }
            else if (_menuOpen)
            {
                fill = Color.White;
            }
            else if (_mouseOver || _pressed)
            {
                fill = _hover;
            }
            else
            {
                fill = BackColor;
            }
            if (Enabled && _pressed && !_menuOpen) fill = ControlPaint.Dark(fill, 0.04f);

            Color ink = Enabled ? (_menuOpen && ForeColor != Color.White ? UiTheme.ActiveText : ForeColor) : Color.FromArgb(129, 129, 139);
            Color edge;
            float borderW = 1f;
            if (Enabled && _menuOpen)
            {
                edge = UiTheme.Blue;
                borderW = 1.4f;
            }
            else if (Focused && ShowFocusCues)
            {
                edge = UiTheme.Blue;
                borderW = 1.8f;
            }
            else
            {
                edge = Enabled && ForeColor == Color.White ? fill : UiTheme.ButtonBorder;
            }

            using (GraphicsPath path = UiTheme.RoundedRectangle(new RectangleF(0.75f, 0.75f, Width - 1.5f, Height - 1.5f), 9))
            using (SolidBrush brush = new SolidBrush(fill))
            using (Pen pen = new Pen(edge, borderW))
            {
                g.FillPath(brush, path);
                g.DrawPath(pen, path);
            }

            const TextFormatFlags flags = TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter |
                TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;

            if (_dropdownChevron)
            {
                float chevSize = Math.Max(7.5f, Font.GetHeight(g) * 0.45f);
                int rightMargin = Math.Max(10, Padding.Right);
                int leftMargin = Math.Max(10, Padding.Left);
                int chevronZone = (int)Math.Ceiling(chevSize) + 8;
                Rectangle textRect = new Rectangle(leftMargin, 0, Math.Max(1, Width - leftMargin - rightMargin - chevronZone + 4), Height);
                TextRenderer.DrawText(g, Text, Font, textRect, ink,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                float cx = Width - rightMargin - chevSize * 0.5f;
                float cy = Height / 2f + 0.5f;
                Color chevColor = Enabled ? (_menuOpen ? UiTheme.Blue : UiTheme.SecondaryText) : Color.FromArgb(156, 156, 166);
                UiTheme.DrawChevron(g, cx, cy, chevSize, chevColor, _menuOpen);
                return;
            }

            if (!_stopIcon)
            {
                TextRenderer.DrawText(g, Text, Font, ClientRectangle, ink, flags);
                return;
            }

            int size = Math.Max(9, (int)Math.Round(Font.GetHeight(g) * 0.59f));
            int textWidth = TextRenderer.MeasureText(g, Text, Font, Size.Empty, flags).Width;
            int x = (Width - textWidth - size - 9) / 2;
            using (GraphicsPath icon = UiTheme.RoundedRectangle(new RectangleF(x, (Height - size) / 2f, size, size), 1))
            using (SolidBrush brush = new SolidBrush(ink))
                g.FillPath(brush, icon);
            TextRenderer.DrawText(g, Text, Font, new Rectangle(x + size + 9, 0, textWidth, Height), ink, flags);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            base.OnMouseEnter(e);
            _mouseOver = true;
            Invalidate();
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            base.OnMouseLeave(e);
            _mouseOver = false;
            Invalidate();
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            if (e.Button == MouseButtons.Left) _pressed = true;
            Invalidate();
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            _pressed = false;
            Invalidate();
            base.OnMouseUp(e);
        }

        protected override void OnMouseCaptureChanged(EventArgs e)
        {
            base.OnMouseCaptureChanged(e);
            if (!Capture)
            {
                _pressed = false;
                Invalidate();
            }
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Space)
            {
                _pressed = true;
                Invalidate();
            }
            base.OnKeyDown(e);
        }

        protected override void OnKeyUp(KeyEventArgs e)
        {
            _pressed = false;
            Invalidate();
            base.OnKeyUp(e);
        }

        protected override void OnLostFocus(EventArgs e)
        {
            _pressed = false;
            Invalidate();
            base.OnLostFocus(e);
        }
    }

    internal sealed class SoftCheckBox : Control
    {
        private bool _checked;
        private bool _mouseOver;
        private bool _pressed;

        internal event EventHandler CheckedChanged;

        internal SoftCheckBox()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw | ControlStyles.UserPaint | ControlStyles.Selectable, true);
            BackColor = UiTheme.Subtle;
            ForeColor = UiTheme.SecondaryText;
            Font = new Font("Microsoft YaHei UI", 8.5f);
            Cursor = Cursors.Hand;
            TabStop = true;
            AutoSize = true;
        }

        internal bool Checked
        {
            get { return _checked; }
            set
            {
                if (_checked == value) return;
                _checked = value;
                Invalidate();
                EventHandler handler = CheckedChanged;
                if (handler != null) handler(this, EventArgs.Empty);
            }
        }

        public override Size GetPreferredSize(Size proposedSize)
        {
            const TextFormatFlags flags = TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
            Size textSz = TextRenderer.MeasureText(Text ?? "", Font, Size.Empty, flags);
            int box = Math.Max(15, (int)Math.Round(Font.Height * 0.92f));
            int gap = 6;
            int w = box + gap + textSz.Width + 4;
            int h = Math.Max(22, Math.Max(box + 4, textSz.Height + 6));
            return new Size(w, h);
        }

        protected override void OnTextChanged(EventArgs e)
        {
            base.OnTextChanged(e);
            if (AutoSize) Size = GetPreferredSize(Size.Empty);
            Invalidate();
        }

        protected override void OnFontChanged(EventArgs e)
        {
            base.OnFontChanged(e);
            if (AutoSize) Size = GetPreferredSize(Size.Empty);
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            if (Width < 2 || Height < 2) return;
            Graphics g = e.Graphics;
            g.Clear(UiTheme.ParentColor(this));
            g.SmoothingMode = SmoothingMode.AntiAlias;

            float box = Math.Max(14f, (float)Math.Round(Font.GetHeight(g) * 0.88f));
            float bx = 1f;
            float by = (Height - box) * 0.5f;
            RectangleF boxRect = new RectangleF(bx, by, box, box);

            Color fill;
            Color edge;
            if (_checked)
            {
                fill = _mouseOver || _pressed ? UiTheme.BlueHover : UiTheme.Blue;
                edge = fill;
            }
            else
            {
                fill = _pressed ? UiTheme.SubtleHover : Color.White;
                edge = (_mouseOver || (Focused && ShowFocusCues)) ? UiTheme.Blue : UiTheme.PopupBorder;
            }

            using (GraphicsPath path = UiTheme.RoundedRectangle(boxRect, 4.5f))
            using (SolidBrush br = new SolidBrush(fill))
            using (Pen pen = new Pen(edge, (Focused && ShowFocusCues) ? 1.5f : 1.1f))
            {
                g.FillPath(br, path);
                g.DrawPath(pen, path);
            }

            if (_checked)
            {
                RectangleF checkBox = new RectangleF(bx + box * 0.17f, by + box * 0.17f, box * 0.66f, box * 0.66f);
                UiTheme.DrawCheckmark(g, checkBox, Color.White);
            }

            int textX = (int)Math.Ceiling(bx + box) + 6;
            Rectangle textRect = new Rectangle(textX, 0, Math.Max(1, Width - textX), Height);
            Color ink = (_checked || _mouseOver) ? UiTheme.Text : ForeColor;
            TextRenderer.DrawText(g, Text ?? "", Font, textRect, ink,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            base.OnMouseEnter(e);
            _mouseOver = true;
            Invalidate();
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            base.OnMouseLeave(e);
            _mouseOver = false;
            _pressed = false;
            Invalidate();
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            if (e.Button == MouseButtons.Left)
            {
                Focus();
                _pressed = true;
                Invalidate();
            }
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            bool wasPressed = _pressed;
            _pressed = false;
            Invalidate();
            base.OnMouseUp(e);
            if (wasPressed && e.Button == MouseButtons.Left && ClientRectangle.Contains(e.Location))
            {
                Checked = !Checked;
            }
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Space)
            {
                e.Handled = true;
                Checked = !Checked;
                return;
            }
            base.OnKeyDown(e);
        }

        protected override void OnGotFocus(EventArgs e)
        {
            base.OnGotFocus(e);
            Invalidate();
        }

        protected override void OnLostFocus(EventArgs e)
        {
            base.OnLostFocus(e);
            _pressed = false;
            Invalidate();
        }
    }

    internal sealed class SoftContextMenuStrip : ContextMenuStrip
    {
        private readonly bool _showCheckColumn;
        private bool _dwmRounded;
        private int _minPopupWidth;

        internal SoftContextMenuStrip(bool showCheckColumn)
        {
            _showCheckColumn = showCheckColumn;
            ShowImageMargin = false;
            ShowCheckMargin = false;
            DropShadowEnabled = true;
            BackColor = UiTheme.Surface;
            ForeColor = UiTheme.Text;
            Font = new Font("Microsoft YaHei UI", 9f);
            Padding = new Padding(6, 6, 6, 6);
            Renderer = new SoftMenuRenderer();
        }

        internal bool ShowCheckColumn { get { return _showCheckColumn; } }
        internal bool HasDwmRoundedBorder { get { return _dwmRounded; } }
        internal int MinPopupWidth
        {
            get { return _minPopupWidth; }
            set { _minPopupWidth = value; }
        }

        internal int TextLeftPadding
        {
            get
            {
                int fh = Font != null ? Font.Height : 16;
                return _showCheckColumn ? (fh + 18) : 14;
            }
        }

        internal int TextRightPadding
        {
            get { return 18; }
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            _dwmRounded = UiTheme.ApplyRoundedPopup(Handle, UiTheme.PopupBorder);
        }

        protected override void OnOpening(CancelEventArgs e)
        {
            if (IsHandleCreated)
            {
                _dwmRounded = UiTheme.ApplyRoundedPopup(Handle, UiTheme.PopupBorder);
            }
            LayoutMenuItems();
            base.OnOpening(e);
        }

        private void LayoutMenuItems()
        {
            const TextFormatFlags measureFlags = TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
            int leftPad = TextLeftPadding;
            int rightPad = TextRightPadding;
            int sampleH = TextRenderer.MeasureText("测试Ag", Font, Size.Empty, measureFlags).Height;
            int itemH = Math.Max(32, sampleH + 14);
            int maxW = Math.Max(140, _minPopupWidth - Padding.Horizontal);

            for (int i = 0; i < Items.Count; i++)
            {
                ToolStripMenuItem mi = Items[i] as ToolStripMenuItem;
                if (mi != null)
                {
                    Size sz = TextRenderer.MeasureText(mi.Text ?? "", Font, Size.Empty, measureFlags);
                    int needed = sz.Width + leftPad + rightPad + 6;
                    if (needed > maxW) maxW = needed;
                }
            }

            for (int i = 0; i < Items.Count; i++)
            {
                ToolStripMenuItem mi = Items[i] as ToolStripMenuItem;
                if (mi != null)
                {
                    mi.AutoSize = false;
                    mi.Margin = new Padding(0, 1, 0, 1);
                    mi.Size = new Size(maxW, itemH);
                }
                else
                {
                    ToolStripSeparator sep = Items[i] as ToolStripSeparator;
                    if (sep != null)
                    {
                        sep.AutoSize = false;
                        sep.Margin = new Padding(0, 2, 0, 2);
                        sep.Size = new Size(maxW, 9);
                    }
                }
            }
        }
    }

    internal sealed class SoftMenuRenderer : ToolStripProfessionalRenderer
    {
        protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e)
        {
            using (SolidBrush brush = new SolidBrush(UiTheme.Surface))
            {
                e.Graphics.FillRectangle(brush, e.AffectedBounds);
            }
        }

        protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e)
        {
            SoftContextMenuStrip menu = e.ToolStrip as SoftContextMenuStrip;
            if (menu != null && menu.HasDwmRoundedBorder) return;

            Rectangle r = new Rectangle(0, 0, e.AffectedBounds.Width - 1, e.AffectedBounds.Height - 1);
            using (Pen pen = new Pen(UiTheme.PopupBorder, 1f))
            {
                e.Graphics.DrawRectangle(pen, r);
            }
        }

        protected override void OnRenderImageMargin(ToolStripRenderEventArgs e)
        {
        }

        protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e)
        {
        }

        protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
        {
            ToolStripMenuItem item = e.Item as ToolStripMenuItem;
            if (item == null) return;

            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            bool isDanger = string.Equals(item.Tag as string, "danger", StringComparison.OrdinalIgnoreCase);

            if (item.Selected && item.Enabled)
            {
                RectangleF pill = new RectangleF(2f, 1f, item.Width - 4f, item.Height - 2f);
                Color hoverBg = isDanger ? UiTheme.RedTint : UiTheme.BlueTint;
                using (GraphicsPath path = UiTheme.RoundedRectangle(pill, 7f))
                using (SolidBrush brush = new SolidBrush(hoverBg))
                {
                    g.FillPath(brush, path);
                }
            }

            SoftContextMenuStrip menu = e.ToolStrip as SoftContextMenuStrip;
            if (menu != null && menu.ShowCheckColumn && item.Checked)
            {
                float boxSize = Math.Max(11f, item.Height * 0.36f);
                float leftCenter = menu.TextLeftPadding * 0.54f;
                RectangleF checkBox = new RectangleF(
                    leftCenter - boxSize * 0.5f,
                    (item.Height - boxSize) * 0.5f,
                    boxSize,
                    boxSize);
                Color checkColor = isDanger ? UiTheme.Red : UiTheme.Blue;
                UiTheme.DrawCheckmark(g, checkBox, checkColor);
            }
        }

        protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
        {
            ToolStripMenuItem item = e.Item as ToolStripMenuItem;
            SoftContextMenuStrip menu = e.ToolStrip as SoftContextMenuStrip;
            if (item == null || menu == null)
            {
                base.OnRenderItemText(e);
                return;
            }

            bool isDanger = string.Equals(item.Tag as string, "danger", StringComparison.OrdinalIgnoreCase);
            Color primary;
            Color secondary;

            if (!item.Enabled)
            {
                primary = UiTheme.MutedText;
                secondary = UiTheme.MutedText;
            }
            else if (isDanger)
            {
                primary = UiTheme.Red;
                secondary = Color.FromArgb(196, 98, 112);
            }
            else if (item.Selected)
            {
                primary = UiTheme.ActiveText;
                secondary = UiTheme.ActiveSecondary;
            }
            else if (item.Checked)
            {
                primary = UiTheme.ActiveText;
                secondary = UiTheme.SecondaryText;
            }
            else
            {
                primary = UiTheme.Text;
                secondary = UiTheme.MutedText;
            }

            int leftPad = menu.TextLeftPadding;
            int rightPad = menu.TextRightPadding;
            Rectangle textRect = new Rectangle(leftPad, 0, Math.Max(1, item.Width - leftPad - rightPad), item.Height);
            UiTheme.DrawTwoToneText(e.Graphics, item.Text, e.TextFont, textRect, primary, secondary, true);
        }

        protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e)
        {
            int y = e.Item.Height / 2;
            using (Pen pen = new Pen(UiTheme.Border, 1f))
            {
                e.Graphics.DrawLine(pen, 10, y, e.Item.Width - 10, y);
            }
        }
    }

    internal sealed class SoftSelect : Control
    {
        private readonly List<string> _items = new List<string>();
        private readonly SoftContextMenuStrip _menu;
        private int _selectedIndex = -1;
        private bool _mouseOver;
        private bool _pressed;
        private bool _menuOpen;
        private DateTime _menuClosedUtc = DateTime.MinValue;

        internal event EventHandler SelectedIndexChanged;

        internal SoftSelect()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw | ControlStyles.UserPaint | ControlStyles.Selectable, true);
            BackColor = UiTheme.Subtle;
            ForeColor = UiTheme.Text;
            Font = new Font("Microsoft YaHei UI", 8.8f);
            Cursor = Cursors.Hand;
            Height = 30;
            TabStop = true;

            _menu = new SoftContextMenuStrip(true);
            _menu.Opening += delegate
            {
                _menuOpen = true;
                Invalidate();
            };
            _menu.Closed += delegate
            {
                _menuOpen = false;
                _menuClosedUtc = DateTime.UtcNow;
                Invalidate();
            };
        }

        internal int Count { get { return _items.Count; } }

        internal int SelectedIndex
        {
            get { return _selectedIndex; }
            set
            {
                if (value < -1 || value >= _items.Count) return;
                if (_selectedIndex == value) return;
                _selectedIndex = value;
                SyncMenuChecks();
                Invalidate();
                EventHandler handler = SelectedIndexChanged;
                if (handler != null) handler(this, EventArgs.Empty);
            }
        }

        internal string SelectedItem
        {
            get { return (_selectedIndex >= 0 && _selectedIndex < _items.Count) ? _items[_selectedIndex] : ""; }
        }

        internal void SetItems(string[] items)
        {
            _items.Clear();
            _menu.Items.Clear();
            if (items != null)
            {
                for (int i = 0; i < items.Length; i++)
                {
                    int idx = i;
                    string label = items[i] ?? "";
                    _items.Add(label);
                    ToolStripMenuItem mi = new ToolStripMenuItem(label);
                    mi.Click += delegate { SelectedIndex = idx; };
                    _menu.Items.Add(mi);
                }
            }
            _selectedIndex = _items.Count > 0 ? 0 : -1;
            SyncMenuChecks();
            Invalidate();
        }

        internal int MeasurePreferredWidth(int minWidth)
        {
            const TextFormatFlags flags = TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
            int maxW = minWidth;
            for (int i = 0; i < _items.Count; i++)
            {
                int w = TextRenderer.MeasureText(_items[i], Font, Size.Empty, flags).Width + 42;
                if (w > maxW) maxW = w;
            }
            return maxW;
        }

        private void SyncMenuChecks()
        {
            for (int i = 0; i < _menu.Items.Count; i++)
            {
                ToolStripMenuItem mi = _menu.Items[i] as ToolStripMenuItem;
                if (mi != null) mi.Checked = (i == _selectedIndex);
            }
        }

        private void TogglePopup()
        {
            if (!Enabled || _items.Count == 0) return;
            if (_menuOpen)
            {
                _menu.Close();
                return;
            }
            if ((DateTime.UtcNow - _menuClosedUtc).TotalMilliseconds < 180) return;

            SyncMenuChecks();
            _menu.MinPopupWidth = Width;
            _menu.Show(this, new Point(0, Height + 4));
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            if (Width < 2 || Height < 2) return;
            Graphics g = e.Graphics;
            g.Clear(UiTheme.ParentColor(this));
            g.SmoothingMode = SmoothingMode.AntiAlias;

            Color fill;
            if (!Enabled)
            {
                fill = Color.FromArgb(244, 244, 246);
            }
            else if (_menuOpen)
            {
                fill = Color.White;
            }
            else if (_pressed)
            {
                fill = UiTheme.Border;
            }
            else if (_mouseOver)
            {
                fill = UiTheme.SubtleHover;
            }
            else
            {
                fill = UiTheme.Subtle;
            }

            Color edge = !Enabled
                ? UiTheme.Border
                : (_menuOpen || (Focused && ShowFocusCues) ? UiTheme.Blue : UiTheme.ButtonBorder);
            float borderW = (_menuOpen || (Focused && ShowFocusCues)) ? 1.4f : 1f;

            using (GraphicsPath path = UiTheme.RoundedRectangle(new RectangleF(0.75f, 0.75f, Width - 1.5f, Height - 1.5f), 9f))
            using (SolidBrush brush = new SolidBrush(fill))
            using (Pen pen = new Pen(edge, borderW))
            {
                g.FillPath(brush, path);
                g.DrawPath(pen, path);
            }

            float chevSize = Math.Max(8f, Font.GetHeight(g) * 0.46f);
            int rightPad = 12;
            int chevronSpace = (int)Math.Ceiling(chevSize) + rightPad + 8;
            Rectangle textRect = new Rectangle(12, 0, Math.Max(1, Width - 12 - chevronSpace), Height);
            Color primary = Enabled ? UiTheme.Text : UiTheme.MutedText;
            Color secondary = Enabled ? UiTheme.MutedText : Color.FromArgb(160, 160, 170);
            UiTheme.DrawTwoToneText(g, SelectedItem, Font, textRect, primary, secondary, true);

            float cx = Width - rightPad - chevSize * 0.5f;
            float cy = Height / 2f + 0.5f;
            Color chevColor = Enabled ? (_menuOpen ? UiTheme.Blue : UiTheme.SecondaryText) : Color.FromArgb(160, 160, 170);
            UiTheme.DrawChevron(g, cx, cy, chevSize, chevColor, _menuOpen);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            base.OnMouseEnter(e);
            _mouseOver = true;
            Invalidate();
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            base.OnMouseLeave(e);
            _mouseOver = false;
            Invalidate();
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            if (e.Button == MouseButtons.Left)
            {
                Focus();
                _pressed = true;
                Invalidate();
            }
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            bool wasPressed = _pressed;
            _pressed = false;
            Invalidate();
            base.OnMouseUp(e);
            if (wasPressed && e.Button == MouseButtons.Left && ClientRectangle.Contains(e.Location))
            {
                TogglePopup();
            }
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter)
            {
                e.Handled = true;
                TogglePopup();
                return;
            }
            if (e.KeyCode == Keys.Down)
            {
                e.Handled = true;
                if (e.Alt) TogglePopup();
                else if (_selectedIndex + 1 < _items.Count) SelectedIndex = _selectedIndex + 1;
                return;
            }
            if (e.KeyCode == Keys.Up)
            {
                e.Handled = true;
                if (_selectedIndex > 0) SelectedIndex = _selectedIndex - 1;
                return;
            }
            base.OnKeyDown(e);
        }

        protected override void OnGotFocus(EventArgs e)
        {
            base.OnGotFocus(e);
            Invalidate();
        }

        protected override void OnLostFocus(EventArgs e)
        {
            base.OnLostFocus(e);
            _pressed = false;
            Invalidate();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing && _menu != null)
            {
                _menu.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    internal enum SoftDialogTone
    {
        Primary,
        Deploy,
        Danger
    }

    internal sealed class SoftDialog : Form
    {
        private const int CS_DROPSHADOW = 0x00020000;
        private readonly SoftDialogTone _tone;
        private readonly string _titleText;
        private readonly string _bodyText;
        private readonly Font _titleFont;
        private readonly Font _bodyFont;
        private readonly int _headerHeight;
        private readonly int _footerHeight;
        private readonly int _padX;
        private readonly int _padTop;
        private readonly int _iconSize;
        private readonly int _iconGap;
        private bool _dwmRounded;
        private bool _dragging;
        private Point _dragStart;

        private SoftDialog(string title, string message, string confirmText, string cancelText, SoftDialogTone tone)
        {
            _tone = tone;
            _titleText = title ?? "";
            _bodyText = message ?? "";

            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            MinimizeBox = false;
            MaximizeBox = false;
            BackColor = UiTheme.Surface;
            ForeColor = UiTheme.Text;
            DoubleBuffered = true;
            KeyPreview = true;

            float scale = 1f;
            using (Graphics g = Graphics.FromHwnd(IntPtr.Zero))
            {
                scale = Math.Max(1f, g.DpiX / 96f);
            }

            _titleFont = new Font("Microsoft YaHei UI", 11f, FontStyle.Bold);
            _bodyFont = new Font("Microsoft YaHei UI", 9.1f, FontStyle.Regular);

            int dialogW = (int)Math.Round(416 * scale);
            _padX = (int)Math.Round(22 * scale);
            _padTop = (int)Math.Round(20 * scale);
            int padBottom = (int)Math.Round(18 * scale);
            _iconSize = (int)Math.Round(34 * scale);
            _iconGap = (int)Math.Round(13 * scale);
            _footerHeight = (int)Math.Round(56 * scale);
            int btnH = (int)Math.Round(32 * scale);

            int textW = dialogW - _padX * 2 - _iconSize - _iconGap;
            TextFormatFlags titleFlags = TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
            TextFormatFlags bodyFlags = TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;

            Size titleSz = TextRenderer.MeasureText(_titleText, _titleFont, new Size(textW, 0), titleFlags);
            Size bodySz = TextRenderer.MeasureText(_bodyText, _bodyFont, new Size(textW, 0), bodyFlags);
            int gapTitleBody = (int)Math.Round(7 * scale);
            int contentH = Math.Max(_iconSize, titleSz.Height + gapTitleBody + bodySz.Height + 8);
            _headerHeight = _padTop + contentH + padBottom;

            ClientSize = new Size(dialogW, _headerHeight + _footerHeight);

            Panel footer = new Panel();
            footer.Dock = DockStyle.Bottom;
            footer.Height = _footerHeight;
            footer.BackColor = UiTheme.Log;
            footer.Paint += delegate(object s, PaintEventArgs pe)
            {
                using (Pen pen = new Pen(UiTheme.Border, 1f))
                {
                    pe.Graphics.DrawLine(pen, 0, 0, footer.Width, 0);
                }
            };
            Controls.Add(footer);

            Color primaryFill = tone == SoftDialogTone.Danger ? UiTheme.Red :
                (tone == SoftDialogTone.Deploy ? UiTheme.Deploy : UiTheme.Blue);
            Color primaryHover = tone == SoftDialogTone.Danger ? UiTheme.RedHover :
                (tone == SoftDialogTone.Deploy ? UiTheme.DeployHover : UiTheme.BlueHover);

            SoftButton btnConfirm = new SoftButton(primaryFill, primaryHover, Color.White, false);
            btnConfirm.Text = confirmText;
            btnConfirm.Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Bold);
            btnConfirm.Cursor = Cursors.Hand;
            btnConfirm.DialogResult = DialogResult.Yes;

            SoftButton btnCancel = new SoftButton(Color.White, UiTheme.SubtleHover, UiTheme.Text, false);
            btnCancel.Text = cancelText;
            btnCancel.Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Regular);
            btnCancel.Cursor = Cursors.Hand;
            btnCancel.DialogResult = DialogResult.Cancel;

            const TextFormatFlags btnFlags = TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
            int minBtnW = (int)Math.Round(86 * scale);
            int confirmW = Math.Max(minBtnW, TextRenderer.MeasureText(confirmText, btnConfirm.Font, Size.Empty, btnFlags).Width + (int)Math.Round(30 * scale));
            int cancelW = Math.Max(minBtnW, TextRenderer.MeasureText(cancelText, btnCancel.Font, Size.Empty, btnFlags).Width + (int)Math.Round(30 * scale));
            int btnGap = (int)Math.Round(10 * scale);
            int btnY = (_footerHeight - btnH) / 2;

            btnConfirm.Size = new Size(confirmW, btnH);
            btnConfirm.Location = new Point(dialogW - _padX - confirmW, btnY);
            btnCancel.Size = new Size(cancelW, btnH);
            btnCancel.Location = new Point(btnConfirm.Left - btnGap - cancelW, btnY);

            footer.Controls.Add(btnCancel);
            footer.Controls.Add(btnConfirm);

            CancelButton = btnCancel;
            AcceptButton = tone == SoftDialogTone.Danger ? (IButtonControl)btnCancel : btnConfirm;

            Shown += delegate
            {
                if (tone == SoftDialogTone.Danger) btnCancel.Focus();
                else btnConfirm.Focus();
            };
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ClassStyle |= CS_DROPSHADOW;
                return cp;
            }
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            _dwmRounded = UiTheme.ApplyRoundedPopup(Handle, UiTheme.PopupBorder);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;

            Color badgeBg = _tone == SoftDialogTone.Danger ? UiTheme.RedTint :
                (_tone == SoftDialogTone.Deploy ? UiTheme.GreenTint : UiTheme.BlueTint);
            Color badgeFg = _tone == SoftDialogTone.Danger ? UiTheme.Red :
                (_tone == SoftDialogTone.Deploy ? UiTheme.Deploy : UiTheme.Blue);

            RectangleF badgeRect = new RectangleF(_padX, _padTop, _iconSize, _iconSize);
            using (SolidBrush bg = new SolidBrush(badgeBg))
            {
                g.FillEllipse(bg, badgeRect);
            }

            float cx = badgeRect.X + badgeRect.Width * 0.5f;
            float cy = badgeRect.Y + badgeRect.Height * 0.5f;
            if (_tone == SoftDialogTone.Danger)
            {
                using (Pen pen = new Pen(badgeFg, Math.Max(2.2f, _iconSize * 0.075f)))
                using (SolidBrush dot = new SolidBrush(badgeFg))
                {
                    pen.StartCap = LineCap.Round;
                    pen.EndCap = LineCap.Round;
                    g.DrawLine(pen, cx, badgeRect.Top + _iconSize * 0.27f, cx, badgeRect.Top + _iconSize * 0.56f);
                    float d = Math.Max(3f, _iconSize * 0.1f);
                    g.FillEllipse(dot, cx - d * 0.5f, badgeRect.Top + _iconSize * 0.67f, d, d);
                }
            }
            else if (_tone == SoftDialogTone.Deploy)
            {
                PointF[] play = new PointF[]
                {
                    new PointF(cx - _iconSize * 0.13f, cy - _iconSize * 0.18f),
                    new PointF(cx + _iconSize * 0.21f, cy),
                    new PointF(cx - _iconSize * 0.13f, cy + _iconSize * 0.18f)
                };
                using (SolidBrush br = new SolidBrush(badgeFg))
                {
                    g.FillPolygon(br, play);
                }
            }
            else
            {
                using (Pen pen = new Pen(badgeFg, Math.Max(2.2f, _iconSize * 0.075f)))
                using (SolidBrush dot = new SolidBrush(badgeFg))
                {
                    pen.StartCap = LineCap.Round;
                    pen.EndCap = LineCap.Round;
                    float d = Math.Max(3f, _iconSize * 0.1f);
                    g.FillEllipse(dot, cx - d * 0.5f, badgeRect.Top + _iconSize * 0.24f, d, d);
                    g.DrawLine(pen, cx, badgeRect.Top + _iconSize * 0.44f, cx, badgeRect.Top + _iconSize * 0.72f);
                }
            }

            int textX = _padX + _iconSize + _iconGap;
            int textW = ClientSize.Width - textX - _padX;
            const TextFormatFlags wrapFlags = TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;

            Size titleSz = TextRenderer.MeasureText(g, _titleText, _titleFont, new Size(textW, 0), wrapFlags);
            Rectangle titleRect = new Rectangle(textX, _padTop, textW, titleSz.Height + 2);
            TextRenderer.DrawText(g, _titleText, _titleFont, titleRect, UiTheme.Text, wrapFlags);

            int bodyY = titleRect.Bottom + (int)Math.Round(_iconSize * 0.22f);
            Rectangle bodyRect = new Rectangle(textX, bodyY, textW, Math.Max(1, _headerHeight - bodyY - 8));
            TextRenderer.DrawText(g, _bodyText, _bodyFont, bodyRect, UiTheme.SecondaryText, wrapFlags);

            if (!_dwmRounded)
            {
                using (Pen border = new Pen(UiTheme.PopupBorder, 1f))
                {
                    g.DrawRectangle(border, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
                }
            }
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            if (e.Button == MouseButtons.Left && e.Y < _headerHeight)
            {
                _dragging = true;
                _dragStart = e.Location;
            }
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            base.OnMouseMove(e);
            if (_dragging)
            {
                Location = new Point(Left + e.X - _dragStart.X, Top + e.Y - _dragStart.Y);
            }
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            base.OnMouseUp(e);
            _dragging = false;
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Escape)
            {
                DialogResult = DialogResult.Cancel;
                Close();
                return;
            }
            base.OnKeyDown(e);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_titleFont != null) _titleFont.Dispose();
                if (_bodyFont != null) _bodyFont.Dispose();
            }
            base.Dispose(disposing);
        }

        internal static bool Confirm(IWin32Window owner, string title, string message,
            string confirmText, string cancelText, SoftDialogTone tone)
        {
            using (SoftDialog dlg = new SoftDialog(title, message, confirmText, cancelText, tone))
            {
                return dlg.ShowDialog(owner) == DialogResult.Yes;
            }
        }
    }

    internal sealed class HfConfigDialog : Form
    {
        private const int CS_DROPSHADOW = 0x00020000;
        private readonly TextBox _txtRepo;
        private readonly TextBox _txtToken;
        private readonly SoftCheckBox _chkShowToken;
        private bool _dwmRounded;
        private bool _dragging;
        private Point _dragStart;
        private int _headerHeight;

        private HfConfigDialog(string currentRepo, string currentToken)
        {
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            MinimizeBox = false;
            MaximizeBox = false;
            BackColor = UiTheme.Surface;
            ForeColor = UiTheme.Text;
            DoubleBuffered = true;
            KeyPreview = true;

            float scale = 1f;
            using (Graphics g = Graphics.FromHwnd(IntPtr.Zero))
            {
                scale = Math.Max(1f, g.DpiX / 96f);
            }

            int dialogW = (int)Math.Round(468 * scale);
            int padX = (int)Math.Round(22 * scale);
            int padTop = (int)Math.Round(18 * scale);
            int innerW = dialogW - padX * 2;
            int footerH = (int)Math.Round(56 * scale);
            int btnH = (int)Math.Round(32 * scale);

            Font titleFont = new Font("Microsoft YaHei UI", 11f, FontStyle.Bold);
            Font descFont = new Font("Microsoft YaHei UI", 8.6f);
            Font labelFont = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Bold);
            Font inputFont = new Font("Consolas", 9.5f);

            Label lblTitle = new Label();
            lblTitle.Text = "Cyber-Frost 私有 HF 加速仓配置";
            lblTitle.Font = titleFont;
            lblTitle.ForeColor = UiTheme.Text;
            lblTitle.AutoSize = true;
            lblTitle.Location = new Point(padX, padTop);
            Controls.Add(lblTitle);

            Label lblDesc = new Label();
            lblDesc.Text = "留空时新机自动下载并转换权重（约 10 分钟）；填写已上传预转换产物的私有 HF 仓后，约 2 分钟直拉免转换。";
            lblDesc.Font = descFont;
            lblDesc.ForeColor = UiTheme.SecondaryText;
            lblDesc.MaximumSize = new Size(innerW, 0);
            lblDesc.AutoSize = true;
            lblDesc.Location = new Point(padX, lblTitle.Bottom + (int)Math.Round(6 * scale));
            Controls.Add(lblDesc);

            int yRepoLbl = lblDesc.Bottom + (int)Math.Round(14 * scale);
            Label lblRepo = new Label();
            lblRepo.Text = "HuggingFace 仓库 ID（可选，如 username/cyber-frost-nvfp4-infernix）";
            lblRepo.Font = labelFont;
            lblRepo.ForeColor = UiTheme.Text;
            lblRepo.AutoSize = true;
            lblRepo.Location = new Point(padX, yRepoLbl);
            Controls.Add(lblRepo);

            _txtRepo = new TextBox();
            _txtRepo.Font = inputFont;
            _txtRepo.BorderStyle = BorderStyle.FixedSingle;
            _txtRepo.BackColor = UiTheme.Log;
            _txtRepo.ForeColor = UiTheme.Text;
            _txtRepo.Text = currentRepo ?? "";
            _txtRepo.SetBounds(padX, lblRepo.Bottom + (int)Math.Round(5 * scale), innerW, (int)Math.Round(26 * scale));
            Controls.Add(_txtRepo);

            int yTokLbl = _txtRepo.Bottom + (int)Math.Round(12 * scale);
            Label lblTok = new Label();
            lblTok.Text = "HF_TOKEN（私有仓拉取或上传产物时填写，仅保存在本机配置）";
            lblTok.Font = labelFont;
            lblTok.ForeColor = UiTheme.Text;
            lblTok.AutoSize = true;
            lblTok.Location = new Point(padX, yTokLbl);
            Controls.Add(lblTok);

            _txtToken = new TextBox();
            _txtToken.Font = inputFont;
            _txtToken.BorderStyle = BorderStyle.FixedSingle;
            _txtToken.BackColor = UiTheme.Log;
            _txtToken.ForeColor = UiTheme.Text;
            _txtToken.UseSystemPasswordChar = true;
            _txtToken.Text = currentToken ?? "";
            _txtToken.SetBounds(padX, lblTok.Bottom + (int)Math.Round(5 * scale), innerW, (int)Math.Round(26 * scale));
            Controls.Add(_txtToken);

            _chkShowToken = new SoftCheckBox();
            _chkShowToken.Text = "显示 Token 明文";
            _chkShowToken.BackColor = UiTheme.Surface;
            _chkShowToken.Location = new Point(padX, _txtToken.Bottom + (int)Math.Round(8 * scale));
            _chkShowToken.CheckedChanged += delegate
            {
                _txtToken.UseSystemPasswordChar = !_chkShowToken.Checked;
            };
            Controls.Add(_chkShowToken);

            _headerHeight = _chkShowToken.Bottom + (int)Math.Round(16 * scale);
            ClientSize = new Size(dialogW, _headerHeight + footerH);

            Panel footer = new Panel();
            footer.Dock = DockStyle.Bottom;
            footer.Height = footerH;
            footer.BackColor = UiTheme.Log;
            footer.Paint += delegate(object s, PaintEventArgs pe)
            {
                using (Pen pen = new Pen(UiTheme.Border, 1f))
                {
                    pe.Graphics.DrawLine(pen, 0, 0, footer.Width, 0);
                }
            };
            Controls.Add(footer);

            SoftButton btnSave = new SoftButton(UiTheme.Blue, UiTheme.BlueHover, Color.White, false);
            btnSave.Text = "保存配置";
            btnSave.Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Bold);
            btnSave.Cursor = Cursors.Hand;
            btnSave.DialogResult = DialogResult.OK;

            SoftButton btnCancel = new SoftButton(Color.White, UiTheme.SubtleHover, UiTheme.Text, false);
            btnCancel.Text = "取消";
            btnCancel.Font = new Font("Microsoft YaHei UI", 9f);
            btnCancel.Cursor = Cursors.Hand;
            btnCancel.DialogResult = DialogResult.Cancel;

            SoftButton btnClear = new SoftButton(Color.White, UiTheme.SubtleHover, UiTheme.SecondaryText, false);
            btnClear.Text = "清空";
            btnClear.Font = new Font("Microsoft YaHei UI", 9f);
            btnClear.Cursor = Cursors.Hand;
            btnClear.Click += delegate
            {
                _txtRepo.Text = "";
                _txtToken.Text = "";
            };

            int btnW = (int)Math.Round(90 * scale);
            int clearW = (int)Math.Round(70 * scale);
            int btnGap = (int)Math.Round(10 * scale);
            int btnY = (footerH - btnH) / 2;

            btnSave.Size = new Size(btnW, btnH);
            btnSave.Location = new Point(dialogW - padX - btnW, btnY);
            btnCancel.Size = new Size(btnW, btnH);
            btnCancel.Location = new Point(btnSave.Left - btnGap - btnW, btnY);
            btnClear.Size = new Size(clearW, btnH);
            btnClear.Location = new Point(padX, btnY);

            footer.Controls.Add(btnClear);
            footer.Controls.Add(btnCancel);
            footer.Controls.Add(btnSave);

            AcceptButton = btnSave;
            CancelButton = btnCancel;
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ClassStyle |= CS_DROPSHADOW;
                return cp;
            }
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            _dwmRounded = UiTheme.ApplyRoundedPopup(Handle, UiTheme.PopupBorder);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            if (!_dwmRounded)
            {
                using (Pen border = new Pen(UiTheme.PopupBorder, 1f))
                {
                    e.Graphics.DrawRectangle(border, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
                }
            }
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            if (e.Button == MouseButtons.Left && e.Y < _headerHeight)
            {
                _dragging = true;
                _dragStart = e.Location;
            }
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            base.OnMouseMove(e);
            if (_dragging)
            {
                Location = new Point(Left + e.X - _dragStart.X, Top + e.Y - _dragStart.Y);
            }
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            base.OnMouseUp(e);
            _dragging = false;
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Escape)
            {
                DialogResult = DialogResult.Cancel;
                Close();
                return;
            }
            base.OnKeyDown(e);
        }

        internal static bool Edit(IWin32Window owner, string currentRepo, string currentToken, out string newRepo, out string newToken)
        {
            newRepo = currentRepo ?? "";
            newToken = currentToken ?? "";
            using (HfConfigDialog dlg = new HfConfigDialog(currentRepo, currentToken))
            {
                if (dlg.ShowDialog(owner) == DialogResult.OK)
                {
                    newRepo = (dlg._txtRepo.Text ?? "").Trim();
                    newToken = (dlg._txtToken.Text ?? "").Trim();
                    return true;
                }
            }
            return false;
        }
    }

    internal sealed class RelayConfigDialog : Form
    {
        private const int CS_DROPSHADOW = 0x00020000;
        private readonly TextBox _txtServer;
        private readonly SoftSelect _cmbMode;
        private bool _dwmRounded;
        private bool _dragging;
        private Point _dragStart;
        private int _headerHeight;

        private RelayConfigDialog(string currentServer, string currentMode)
        {
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            MinimizeBox = false;
            MaximizeBox = false;
            BackColor = UiTheme.Surface;
            ForeColor = UiTheme.Text;
            DoubleBuffered = true;
            KeyPreview = true;

            float scale = 1f;
            using (Graphics g = Graphics.FromHwnd(IntPtr.Zero))
            {
                scale = Math.Max(1f, g.DpiX / 96f);
            }

            int dialogW = (int)Math.Round(468 * scale);
            int padX = (int)Math.Round(22 * scale);
            int padTop = (int)Math.Round(18 * scale);
            int innerW = dialogW - padX * 2;
            int footerH = (int)Math.Round(56 * scale);
            int btnH = (int)Math.Round(32 * scale);

            Font titleFont = new Font("Microsoft YaHei UI", 11f, FontStyle.Bold);
            Font descFont = new Font("Microsoft YaHei UI", 8.6f);
            Font labelFont = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Bold);
            Font inputFont = new Font("Consolas", 9.5f);

            Label lblTitle = new Label();
            lblTitle.Text = "中转服务器与隧道连接模式";
            lblTitle.Font = titleFont;
            lblTitle.ForeColor = UiTheme.Text;
            lblTitle.AutoSize = true;
            lblTitle.Location = new Point(padX, padTop);
            Controls.Add(lblTitle);

            Label lblDesc = new Label();
            lblDesc.Text = "Auto 智能模式：电脑在线且可见云端 GPU 时优先切回本机直连（自动通知服务器释放隧道防互踢）；若本机直连不可用则自动回退桥接服务器。";
            lblDesc.Font = descFont;
            lblDesc.ForeColor = UiTheme.SecondaryText;
            lblDesc.MaximumSize = new Size(innerW, 0);
            lblDesc.AutoSize = true;
            lblDesc.Location = new Point(padX, lblTitle.Bottom + (int)Math.Round(6 * scale));
            Controls.Add(lblDesc);

            int ySrvLbl = lblDesc.Bottom + (int)Math.Round(14 * scale);
            Label lblSrv = new Label();
            lblSrv.Text = "中转服务器 SSH 别名或 user@host（如 vps1，留空仅本机直连）";
            lblSrv.Font = labelFont;
            lblSrv.ForeColor = UiTheme.Text;
            lblSrv.AutoSize = true;
            lblSrv.Location = new Point(padX, ySrvLbl);
            Controls.Add(lblSrv);

            _txtServer = new TextBox();
            _txtServer.Font = inputFont;
            _txtServer.BorderStyle = BorderStyle.FixedSingle;
            _txtServer.BackColor = UiTheme.Log;
            _txtServer.ForeColor = UiTheme.Text;
            _txtServer.Text = currentServer ?? "";
            _txtServer.SetBounds(padX, lblSrv.Bottom + (int)Math.Round(5 * scale), innerW, (int)Math.Round(26 * scale));
            Controls.Add(_txtServer);

            int yModeLbl = _txtServer.Bottom + (int)Math.Round(12 * scale);
            Label lblMode = new Label();
            lblMode.Text = "静默启动 / 重连隧道模式";
            lblMode.Font = labelFont;
            lblMode.ForeColor = UiTheme.Text;
            lblMode.AutoSize = true;
            lblMode.Location = new Point(padX, yModeLbl);
            Controls.Add(lblMode);

            _cmbMode = new SoftSelect();
            _cmbMode.Font = new Font("Microsoft YaHei UI", 8.8f);
            _cmbMode.SetItems(new string[]
            {
                "Auto（优先电脑直连 · 自动释放服务器隧道 / 断连兜底桥接）",
                "Relay（强制服务器桥接 · 8080 / 18080 / 8787）",
                "Local（强制本机直连 · 仅走本机 Colab CLI）"
            });
            _cmbMode.SetBounds(padX, lblMode.Bottom + (int)Math.Round(5 * scale), innerW, (int)Math.Round(30 * scale));
            if (string.Equals(currentMode, "Relay", StringComparison.OrdinalIgnoreCase)) _cmbMode.SelectedIndex = 1;
            else if (string.Equals(currentMode, "Local", StringComparison.OrdinalIgnoreCase)) _cmbMode.SelectedIndex = 2;
            else _cmbMode.SelectedIndex = 0;
            Controls.Add(_cmbMode);

            _headerHeight = _cmbMode.Bottom + (int)Math.Round(18 * scale);
            ClientSize = new Size(dialogW, _headerHeight + footerH);

            Panel footer = new Panel();
            footer.Dock = DockStyle.Bottom;
            footer.Height = footerH;
            footer.BackColor = UiTheme.Log;
            footer.Paint += delegate(object s, PaintEventArgs pe)
            {
                using (Pen pen = new Pen(UiTheme.Border, 1f))
                {
                    pe.Graphics.DrawLine(pen, 0, 0, footer.Width, 0);
                }
            };
            Controls.Add(footer);

            SoftButton btnSave = new SoftButton(UiTheme.Blue, UiTheme.BlueHover, Color.White, false);
            btnSave.Text = "保存配置";
            btnSave.Font = new Font("Microsoft YaHei UI", 9f, FontStyle.Bold);
            btnSave.Cursor = Cursors.Hand;
            btnSave.DialogResult = DialogResult.OK;

            SoftButton btnCancel = new SoftButton(Color.White, UiTheme.SubtleHover, UiTheme.Text, false);
            btnCancel.Text = "取消";
            btnCancel.Font = new Font("Microsoft YaHei UI", 9f);
            btnCancel.Cursor = Cursors.Hand;
            btnCancel.DialogResult = DialogResult.Cancel;

            SoftButton btnClear = new SoftButton(Color.White, UiTheme.SubtleHover, UiTheme.SecondaryText, false);
            btnClear.Text = "清空";
            btnClear.Font = new Font("Microsoft YaHei UI", 9f);
            btnClear.Cursor = Cursors.Hand;
            btnClear.Click += delegate
            {
                _txtServer.Text = "";
                _cmbMode.SelectedIndex = 0;
            };

            int btnW = (int)Math.Round(90 * scale);
            int clearW = (int)Math.Round(70 * scale);
            int btnGap = (int)Math.Round(10 * scale);
            int btnY = (footerH - btnH) / 2;

            btnSave.Size = new Size(btnW, btnH);
            btnSave.Location = new Point(dialogW - padX - btnW, btnY);
            btnCancel.Size = new Size(btnW, btnH);
            btnCancel.Location = new Point(btnSave.Left - btnGap - btnW, btnY);
            btnClear.Size = new Size(clearW, btnH);
            btnClear.Location = new Point(padX, btnY);

            footer.Controls.Add(btnClear);
            footer.Controls.Add(btnCancel);
            footer.Controls.Add(btnSave);

            AcceptButton = btnSave;
            CancelButton = btnCancel;
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ClassStyle |= CS_DROPSHADOW;
                return cp;
            }
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            _dwmRounded = UiTheme.ApplyRoundedPopup(Handle, UiTheme.PopupBorder);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            if (!_dwmRounded)
            {
                using (Pen border = new Pen(UiTheme.PopupBorder, 1f))
                {
                    e.Graphics.DrawRectangle(border, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
                }
            }
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            if (e.Button == MouseButtons.Left && e.Y < _headerHeight)
            {
                _dragging = true;
                _dragStart = e.Location;
            }
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            base.OnMouseMove(e);
            if (_dragging)
            {
                Location = new Point(Left + e.X - _dragStart.X, Top + e.Y - _dragStart.Y);
            }
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            base.OnMouseUp(e);
            _dragging = false;
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Escape)
            {
                DialogResult = DialogResult.Cancel;
                Close();
                return;
            }
            base.OnKeyDown(e);
        }

        internal static bool Edit(IWin32Window owner, string currentServer, string currentMode, out string newServer, out string newMode)
        {
            newServer = currentServer ?? "";
            newMode = string.IsNullOrEmpty(currentMode) ? "Auto" : currentMode;
            using (RelayConfigDialog dlg = new RelayConfigDialog(currentServer, currentMode))
            {
                if (dlg.ShowDialog(owner) == DialogResult.OK)
                {
                    newServer = (dlg._txtServer.Text ?? "").Trim();
                    if (dlg._cmbMode.SelectedIndex == 1) newMode = "Relay";
                    else if (dlg._cmbMode.SelectedIndex == 2) newMode = "Local";
                    else newMode = "Auto";
                    return true;
                }
            }
            return false;
        }
    }
}
