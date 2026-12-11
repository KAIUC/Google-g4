using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace ColabControl
{
    internal sealed class SparklineCanvas : Control
    {
        private const int MaxTickCount = 4;
        private static readonly double[] TickFactors = { 1.0, 2.0, 2.5, 5.0, 10.0 };
        private const TextFormatFlags AxisText = TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix;
        private static readonly Color LineColor = Color.FromArgb(67, 135, 205);
        private static readonly Color FillColor = UiTheme.BlueTint;
        private static readonly Color GridColor = Color.FromArgb(234, 234, 240);
        private static readonly Color AxisColor = Color.FromArgb(221, 222, 229);
        private static readonly Color TextColor = Color.FromArgb(83, 83, 92);
        private static readonly Font AxisFont = new Font("Microsoft YaHei UI", 11f, FontStyle.Regular, GraphicsUnit.Pixel);

        private double[] _values = new double[0];

        public SparklineCanvas()
        {
            SetStyle(
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true);
            BackColor = Color.White;
        }

        public void SetValues(double[] values)
        {
            _values = values ?? new double[0];
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);

            double peak = 0.0;
            foreach (double sample in _values)
            {
                peak = Math.Max(peak, PlotValue(sample));
            }

            int plotHeight = Height - 30;
            int divisions = plotHeight >= 64 ? MaxTickCount : (plotHeight >= 32 ? 2 : 1);
            double step = TickStep(peak, divisions);
            string topTick = (step * divisions).ToString("N0");
            int left = Math.Max(42, TextRenderer.MeasureText(e.Graphics, topTick, AxisFont, Size.Empty, AxisText).Width + 10);
            Rectangle plot = Rectangle.FromLTRB(left, 21, Width - 2, Height - 9);
            if (plot.Width <= 0 || plot.Height <= 0) return;

            Graphics g = e.Graphics;
            PointF[] points = null;
            if (_values.Length >= 2 && peak > 0.0)
            {
                points = new PointF[_values.Length];
                for (int i = 0; i < points.Length; i++)
                {
                    float x = plot.Left + (float)plot.Width * i / (points.Length - 1);
                    float ratio = (float)(PlotValue(_values[i]) / step / divisions);
                    points[i] = new PointF(x, plot.Bottom - plot.Height * ratio);
                }

                using (GraphicsPath area = new GraphicsPath())
                {
                    area.AddLines(points);
                    area.AddLine(points[points.Length - 1].X, plot.Bottom, plot.Left, plot.Bottom);
                    area.CloseFigure();
                    using (SolidBrush fill = new SolidBrush(FillColor))
                        g.FillPath(fill, area);
                }
            }

            using (Pen grid = new Pen(GridColor))
            using (Pen axis = new Pen(AxisColor))
            {
                for (int tick = 0; tick <= divisions; tick++)
                {
                    int y = plot.Bottom - plot.Height * tick / divisions;
                    g.DrawLine(tick == 0 ? axis : grid, plot.Left, y, plot.Right, y);
                    Rectangle textBounds = new Rectangle(0, y - 8, plot.Left - 8, 16);
                    TextRenderer.DrawText(g, (step * tick).ToString("N0"), AxisFont, textBounds, TextColor,
                        AxisText | TextFormatFlags.Right | TextFormatFlags.VerticalCenter);
                }
                g.DrawLine(axis, plot.Left, plot.Top, plot.Left, plot.Bottom);
            }

            if (points != null)
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                using (Pen line = new Pen(LineColor, 2f))
                    g.DrawLines(line, points);

                if (peak >= 1.0 && Width >= 120)
                {
                    TextRenderer.DrawText(g, string.Format("峰值 {0:N0} t/s", peak), AxisFont,
                        new Rectangle(plot.Left, 0, plot.Width, 18), TextColor,
                        AxisText | TextFormatFlags.Right | TextFormatFlags.VerticalCenter);
                }
            }
            else if (peak == 0.0)
            {
                using (Pen baseline = new Pen(Color.FromArgb(150, 150, 160)))
                    g.DrawLine(baseline, plot.Left, plot.Bottom, plot.Right, plot.Bottom);
            }
        }

        private static double PlotValue(double sample)
        {
            return sample > 0.0 && !double.IsInfinity(sample) ? sample : 0.0;
        }

        private static double TickStep(double peak, int divisions)
        {
            if (peak <= 0.0) return 1000.0 / divisions;

            double roughStep = Math.Max(1.0, peak / divisions);
            double magnitude = Math.Pow(10.0, Math.Floor(Math.Log10(roughStep)));
            foreach (double factor in TickFactors)
                if (magnitude * factor >= roughStep) return magnitude * factor;

            return roughStep;
        }
    }

    internal sealed class CloudHardwareCanvas : Control
    {
        private const TextFormatFlags InlineText = TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix;
        private static readonly Font LabelFont = new Font("Microsoft YaHei UI", 12f, FontStyle.Regular, GraphicsUnit.Pixel);
        private static readonly Font ValueFont = new Font("Consolas", 12f, FontStyle.Bold, GraphicsUnit.Pixel);
        private static readonly Color TrackColor = Color.FromArgb(240, 240, 244);

        private double _vramUsedGb;
        private double _vramTotalGb;
        private double _ramUsedGb;
        private double _ramAvailGb;
        private double _ramTotalGb;
        private bool _hasData;

        internal CloudHardwareCanvas()
        {
            SetStyle(
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true);
            BackColor = Color.White;
        }

        internal void SetHardware(double vramUsedGb, double vramTotalGb, double ramAvailGb, double ramTotalGb, bool hasData)
        {
            _vramUsedGb = Math.Max(0.0, vramUsedGb);
            _vramTotalGb = Math.Max(0.0, vramTotalGb);
            _ramAvailGb = Math.Max(0.0, ramAvailGb);
            _ramTotalGb = Math.Max(0.0, ramTotalGb);
            _ramUsedGb = Math.Max(0.0, _ramTotalGb - _ramAvailGb);
            _hasData = hasData;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            Graphics g = e.Graphics;
            g.Clear(Color.White);
            if (Width < 40 || Height < 40) return;
            g.SmoothingMode = SmoothingMode.AntiAlias;

            if (!_hasData)
            {
                TextRenderer.DrawText(g, "正在采集云端显存与内存水位...", LabelFont,
                    new Rectangle(0, 0, Width, Height), UiTheme.MutedText,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                return;
            }

            double vramRatio = _vramTotalGb > 0 ? Math.Min(1.0, Math.Max(0.0, _vramUsedGb / _vramTotalGb)) : 0.0;
            double ramRatio = _ramTotalGb > 0 ? Math.Min(1.0, Math.Max(0.0, _ramUsedGb / _ramTotalGb)) : 0.0;

            Color vramColor = vramRatio >= 0.96 ? UiTheme.Red : UiTheme.Blue;
            Color ramColor = (_ramTotalGb > 0 && _ramAvailGb < 30.0) ? UiTheme.Red : UiTheme.Deploy;

            int rowH = Math.Max(34, (Height - 8) / 2);
            int y1 = Math.Max(6, (Height - rowH * 2) / 2);
            int y2 = y1 + rowH + 2;

            DrawBarRow(g, y1, "显存 VRAM",
                string.Format("{0:N1} / {1:N1} GB ({2:N0}%)", _vramUsedGb, _vramTotalGb, vramRatio * 100.0),
                vramRatio, vramColor);
            DrawBarRow(g, y2, "主机内存 RAM",
                string.Format("可用 {0:N0} / {1:N0} GiB ({2:N0}% 已用)", _ramAvailGb, _ramTotalGb, ramRatio * 100.0),
                ramRatio, ramColor);
        }

        private void DrawBarRow(Graphics g, int y, string label, string valText, double ratio, Color fillColor)
        {
            Rectangle labelRect = new Rectangle(0, y, Width / 2, 16);
            Rectangle valRect = new Rectangle(0, y, Width, 16);
            TextRenderer.DrawText(g, label, LabelFont, labelRect, UiTheme.SecondaryText, InlineText | TextFormatFlags.Left);
            TextRenderer.DrawText(g, valText, ValueFont, valRect, UiTheme.Text, InlineText | TextFormatFlags.Right);

            int barY = y + 20;
            int barH = 8;
            RectangleF track = new RectangleF(0f, barY, Math.Max(10f, Width - 1f), barH);
            using (GraphicsPath tp = UiTheme.RoundedRectangle(track, 4f))
            using (SolidBrush tb = new SolidBrush(TrackColor))
            {
                g.FillPath(tb, tp);
            }

            float fillW = (float)(track.Width * ratio);
            if (fillW >= 4f)
            {
                RectangleF fillRect = new RectangleF(track.X, track.Y, Math.Min(track.Width, fillW), track.Height);
                using (GraphicsPath fp = UiTheme.RoundedRectangle(fillRect, 4f))
                using (SolidBrush fb = new SolidBrush(fillColor))
                {
                    g.FillPath(fb, fp);
                }
            }
        }
    }

    internal sealed class MetricCardPanel : Panel
    {
        private const TextFormatFlags InlineText = TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix;
        private static readonly Color TextPrimary = Color.FromArgb(29, 29, 34);
        private static readonly Color TextSecondary = Color.FromArgb(83, 83, 92);
        private static readonly Color Muted = Color.FromArgb(110, 110, 120);
        private static readonly Color OfflineFill = Color.FromArgb(239, 239, 242);
        private static readonly Font TitleFont = new Font("Microsoft YaHei UI", 16f, FontStyle.Bold, GraphicsUnit.Pixel);
        private static readonly Font CompactTitleFont = new Font("Microsoft YaHei UI", 15f, FontStyle.Bold, GraphicsUnit.Pixel);
        private static readonly Font PortFont = new Font("Consolas", 12f, FontStyle.Regular, GraphicsUnit.Pixel);
        private static readonly Font CompactPortFont = new Font("Consolas", 11f, FontStyle.Regular, GraphicsUnit.Pixel);
        private static readonly Font ModelFont = new Font("Microsoft YaHei UI", 12f, FontStyle.Regular, GraphicsUnit.Pixel);
        private static readonly Font CompactModelFont = new Font("Microsoft YaHei UI", 11f, FontStyle.Regular, GraphicsUnit.Pixel);
        private static readonly Font TightModelFont = new Font("Microsoft YaHei UI", 10.5f, FontStyle.Regular, GraphicsUnit.Pixel);
        private static readonly Font BadgeFont = new Font("Microsoft YaHei UI", 12f, FontStyle.Bold, GraphicsUnit.Pixel);
        private static readonly Font CompactBadgeFont = new Font("Microsoft YaHei UI", 11f, FontStyle.Bold, GraphicsUnit.Pixel);
        private static readonly Font RateFont = new Font("Consolas", 38f, FontStyle.Bold, GraphicsUnit.Pixel);
        private static readonly Font UnitFont = new Font("Consolas", 16f, FontStyle.Regular, GraphicsUnit.Pixel);

        private readonly Label _lblTitle;
        private readonly Label _lblPort;
        private readonly Label _lblBadge;
        private readonly Label _lblModel;
        private readonly Label _lblTps;
        private readonly Label _lblMeta;
        private readonly SparklineCanvas _sparkline;
        private readonly CloudHardwareCanvas _cloudCanvas;
        private readonly string _defaultTitle;
        private readonly int _defaultPort;
        private readonly Color _accentColor;

        public MetricCardPanel(string title, int port, Color accentColor)
        {
            _defaultTitle = title;
            _defaultPort = port;
            _accentColor = accentColor;
            DoubleBuffered = true;
            ResizeRedraw = true;
            BackColor = Color.White;

            _lblTitle = new MetricHeaderLabel
            {
                Text = title,
                Font = TitleFont,
                ForeColor = TextPrimary,
                TextAlign = ContentAlignment.MiddleLeft,
                UseMnemonic = false
            };
            _lblPort = new MetricHeaderLabel
            {
                Text = string.Format("(:{0})", port),
                Font = PortFont,
                ForeColor = Muted,
                TextAlign = ContentAlignment.MiddleLeft
            };
            _lblBadge = new SoftBadge
            {
                Text = "● 离线",
                Font = BadgeFont,
                ForeColor = TextSecondary,
                BackColor = OfflineFill,
                TextAlign = ContentAlignment.MiddleCenter,
                UseMnemonic = false
            };
            _lblModel = new MetricHeaderLabel
            {
                Text = "等待本地端口连接...",
                Font = ModelFont,
                ForeColor = TextSecondary,
                UseMnemonic = false
            };
            _lblTps = new MetricRateLabel
            {
                Text = "-- tok/s",
                Font = RateFont,
                ForeColor = Muted
            };
            _lblMeta = new Label
            {
                Text = "累计吐出 --  ·  缓存命中 --  ·  并发 0",
                Font = ModelFont,
                ForeColor = TextSecondary
            };
            _sparkline = new SparklineCanvas();
            _cloudCanvas = new CloudHardwareCanvas();
            _cloudCanvas.Visible = false;

            Controls.Add(_lblTitle);
            Controls.Add(_lblPort);
            Controls.Add(_lblBadge);
            Controls.Add(_lblModel);
            Controls.Add(_lblTps);
            Controls.Add(_lblMeta);
            Controls.Add(_sparkline);
            Controls.Add(_cloudCanvas);

            Resize += delegate { LayoutDynamicControls(); };
            LayoutDynamicControls();
        }

        private void LayoutDynamicControls()
        {
            using (Graphics graphics = Graphics.FromHwnd(IntPtr.Zero))
            {
                int cw = ClientSize.Width;
                int ch = ClientSize.Height;
                bool compact = cw < 490;
                int inset = compact ? 14 : 16;
                int gap = compact ? 5 : 10;
                int innerWidth = Math.Max(1, cw - inset * 2);
                int headerHeight = 25;

                _lblTitle.Font = compact ? CompactTitleFont : TitleFont;
                _lblPort.Font = compact ? CompactPortFont : PortFont;
                _lblBadge.Font = compact ? CompactBadgeFont : BadgeFont;
                _lblModel.Font = compact ? CompactModelFont : ModelFont;

                _lblTitle.SetBounds(inset, 12, InlineWidth(graphics, _lblTitle), headerHeight);
                _lblPort.SetBounds(_lblTitle.Right + gap, 12, InlineWidth(graphics, _lblPort), headerHeight);
                int badgeWidth = InlineWidth(graphics, _lblBadge) + (compact ? 12 : 19);
                _lblBadge.SetBounds(Math.Max(inset, cw - inset - badgeWidth), 12, badgeWidth, headerHeight);

                int modelLeft = _lblPort.Right + gap;
                int modelRoom = _lblBadge.Left - gap - modelLeft;
                if (InlineWidth(graphics, _lblModel) > modelRoom)
                {
                    _lblModel.Font = compact ? TightModelFont : CompactModelFont;
                }
                if (InlineWidth(graphics, _lblModel) <= modelRoom)
                {
                    _lblModel.TextAlign = ContentAlignment.MiddleLeft;
                    _lblModel.SetBounds(modelLeft, 12, modelRoom, headerHeight);
                }
                else
                {
                    _lblModel.Font = compact ? CompactModelFont : ModelFont;
                    _lblModel.TextAlign = ContentAlignment.TopLeft;
                    _lblModel.SetBounds(inset, 38, innerWidth, WrappedHeight(graphics, _lblModel, innerWidth));
                }

                _lblTps.SetBounds(inset, Math.Max(50, _lblModel.Bottom + 3), innerWidth, 43);
                int metaHeight = WrappedHeight(graphics, _lblMeta, innerWidth);
                _lblMeta.SetBounds(inset, Math.Max(_lblTps.Bottom, ch - metaHeight - 10), innerWidth, metaHeight);
                int chartTop = Math.Max(94, _lblTps.Bottom + 1);
                int chartHeight = Math.Max(0, _lblMeta.Top - chartTop - 2);
                _sparkline.SetBounds(inset, chartTop, innerWidth, chartHeight);
                _cloudCanvas.SetBounds(inset, chartTop, innerWidth, chartHeight);
            }
        }

        private static int InlineWidth(Graphics graphics, Label label)
        {
            return TextRenderer.MeasureText(graphics, label.Text, label.Font, Size.Empty, InlineText).Width;
        }

        private static int WrappedHeight(Graphics graphics, Label label, int width)
        {
            return TextRenderer.MeasureText(graphics, label.Text, label.Font, new Size(width, 0),
                TextFormatFlags.NoPrefix | TextFormatFlags.WordBreak | TextFormatFlags.TextBoxControl).Height + 2;
        }

        public void UpdateSnapshot(PortSnapshot snap, double[] history)
        {
            _lblTitle.Text = _defaultTitle;
            _lblPort.Text = string.Format("(:{0})", _defaultPort);
            _cloudCanvas.Visible = false;
            _sparkline.Visible = true;

            if (snap == null || !snap.Online)
            {
                _lblBadge.Text = "● 离线";
                _lblBadge.ForeColor = TextSecondary;
                _lblBadge.BackColor = OfflineFill;
                _lblModel.Text = "端口未监听（单跑或隧道未启动）";
                _lblTps.Text = "-- tok/s";
                _lblTps.ForeColor = Muted;
                _lblMeta.Text = "累计吐出 --  ·  缓存命中 --  ·  并发 0";
                _sparkline.SetValues(history);
                LayoutDynamicControls();
                Invalidate();
                return;
            }

            _lblBadge.Text = snap.ActiveRequests > 0
                ? string.Format("● {0} 生成中", snap.Engine)
                : string.Format("● {0} 在线", snap.Engine);
            _lblBadge.ForeColor = snap.ActiveRequests > 0
                ? UiTheme.ActiveText
                : Color.FromArgb(36, 115, 70);
            _lblBadge.BackColor = snap.ActiveRequests > 0
                ? UiTheme.BlueTint
                : Color.FromArgb(230, 245, 233);

            string ctxTag = snap.MaxContextTokens >= 1000000
                ? "1M 上下文"
                : (snap.MaxContextTokens > 0 ? string.Format("{0:N0}K 上下文", snap.MaxContextTokens / 1024.0) : "");
            _lblModel.Text = string.IsNullOrEmpty(ctxTag)
                ? snap.ModelId
                : string.Format("{0}  ·  {1}", snap.ModelId, ctxTag);

            string rateText = snap.DecodeTps.ToString("N1");
            _lblTps.Text = rateText + " tok/s";
            Color rateColor = _accentColor;
            double displayedRate;
            if (double.TryParse(rateText, out displayedRate))
            {
                if (snap.ActiveRequests == 0 && displayedRate <= 0.1)
                {
                    rateColor = Muted;
                }
                else if (displayedRate < 300)
                {
                    rateColor = UiTheme.Red;
                }
                else if (displayedRate > 500)
                {
                    rateColor = UiTheme.HighRate;
                }
            }
            _lblTps.ForeColor = rateColor;

            string cacheStr = snap.HasCacheHitPercent
                ? string.Format("{0:N1}%", snap.CacheHitPercent)
                : "--";
            string extraCtx = snap.ActiveContextTokens > 0
                ? string.Format("  ·  上下文 {0:N1}K", snap.ActiveContextTokens / 1000.0)
                : (snap.HasKvUsagePercent ? string.Format("  ·  KV {0:N1}%", snap.KvUsagePercent) : "");
            string extraSpec = snap.HasSpecAcceptRate
                ? string.Format("  ·  DFlash2 {0:N0}%", snap.SpecAcceptRatePercent)
                : "";
            _lblMeta.Text = string.Format(
                "累计 {0:N0}  ·  命中 {1}  ·  并发 {2}{3}{4}",
                snap.TotalGenTokens,
                cacheStr,
                snap.ActiveRequests,
                extraCtx,
                extraSpec);

            _sparkline.SetValues(history);
            LayoutDynamicControls();
            Invalidate();
        }

        public void UpdateCloudNodeSnapshot(CloudStatusSnapshot cs)
        {
            if (cs == null || cs.ActiveAssignments <= 0)
            {
                UpdateSnapshot(null, new double[0]);
                return;
            }

            _sparkline.Visible = false;
            _cloudCanvas.Visible = true;

            _lblTitle.Text = "云端节点监控";
            string hwTag = !string.IsNullOrEmpty(cs.HardwareName) ? cs.HardwareName : "GPU";
            _lblPort.Text = string.Format("({0})", hwTag);

            string region = !string.IsNullOrEmpty(cs.RegionLabel) ? cs.RegionLabel : "云端在线";
            _lblBadge.Text = "● " + region;
            _lblBadge.ForeColor = UiTheme.GreenText;
            _lblBadge.BackColor = UiTheme.GreenTint;

            if (cs.HasHardware)
            {
                string gpuShort = string.IsNullOrEmpty(cs.GpuName)
                    ? hwTag
                    : cs.GpuName.Replace("NVIDIA ", "").Replace(" Server Edition", "");
                _lblModel.Text = string.Format("{0}  ·  温度 {1}°C  ·  GPU {2}%", gpuShort, cs.GpuTempC, cs.GpuUtilPercent);

                double vramUsedGb = cs.VramUsedMib / 1024.0;
                double vramTotalGb = cs.VramTotalMib / 1024.0;
                _lblTps.Text = string.Format("{0:N1} GB", vramUsedGb);
                _lblTps.ForeColor = (vramTotalGb > 0 && vramUsedGb / vramTotalGb >= 0.96) ? UiTheme.Red : UiTheme.Blue;

                _cloudCanvas.SetHardware(vramUsedGb, vramTotalGb, cs.RamAvailGib, cs.RamTotalGib, true);
                string diskPart = cs.DiskAvailGb > 0 ? string.Format("磁盘剩余 {0} GB", cs.DiskAvailGb) : "磁盘 --";
                string ratePart = !string.IsNullOrEmpty(cs.BurnRateText) ? cs.BurnRateText : "--";
                _lblMeta.Text = string.Format("{0}  ·  计费 {1}  ·  单跑模式自动展示", diskPart, ratePart);
            }
            else
            {
                _lblModel.Text = !string.IsNullOrEmpty(cs.InstanceId) ? cs.InstanceId : cs.CompactSessionLabel;
                _lblTps.Text = "-- GB";
                _lblTps.ForeColor = Muted;
                _cloudCanvas.SetHardware(0, 0, 0, 0, false);
                string ratePart = !string.IsNullOrEmpty(cs.BurnRateText) ? cs.BurnRateText : "--";
                _lblMeta.Text = string.Format("计费 {0}  ·  点右上角「刷新云端」读取显存与内存", ratePart);
            }

            LayoutDynamicControls();
            Invalidate();
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            if (Width <= 2 || Height <= 2) return;

            e.Graphics.Clear(UiTheme.ParentColor(this));
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using (GraphicsPath shape = UiTheme.RoundedRectangle(new RectangleF(0.5f, 0.5f, Width - 1f, Height - 2f), 15f))
            using (SolidBrush fill = new SolidBrush(BackColor))
            using (Pen border = new Pen(Color.FromArgb(229, 229, 234)))
            {
                e.Graphics.FillPath(fill, shape);
                e.Graphics.DrawPath(border, shape);
            }
        }

        private sealed class MetricHeaderLabel : Label
        {
            protected override void OnPaint(PaintEventArgs e)
            {
                TextFormatFlags format = TextAlign == ContentAlignment.MiddleLeft
                    ? InlineText | TextFormatFlags.VerticalCenter
                    : TextFormatFlags.NoPadding | TextFormatFlags.WordBreak | TextFormatFlags.TextBoxControl | TextFormatFlags.NoPrefix;
                TextRenderer.DrawText(e.Graphics, Text, Font, ClientRectangle, ForeColor, format);
            }
        }

        private sealed class MetricRateLabel : Label
        {
            protected override void OnPaint(PaintEventArgs e)
            {
                string unit = "tok/s";
                string number = Text ?? "";
                if (number.EndsWith(" tok/s", StringComparison.Ordinal))
                {
                    unit = "tok/s";
                    number = number.Substring(0, number.Length - " tok/s".Length);
                }
                else if (number.EndsWith(" GB", StringComparison.Ordinal))
                {
                    unit = "GB 显存已用";
                    number = number.Substring(0, number.Length - " GB".Length);
                }
                Size numberSize = TextRenderer.MeasureText(e.Graphics, number, Font, Size.Empty, InlineText);
                Size unitSize = TextRenderer.MeasureText(e.Graphics, unit, UnitFont, Size.Empty, InlineText);
                TextRenderer.DrawText(e.Graphics, number, Font, new Point(0, 0), ForeColor, InlineText);
                TextRenderer.DrawText(e.Graphics, unit, UnitFont,
                    new Point(numberSize.Width + 8, Math.Max(0, numberSize.Height - unitSize.Height - 3)),
                    TextSecondary, InlineText);
            }
        }
    }
}
