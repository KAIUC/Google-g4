using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace ColabControl
{
    internal sealed class MainForm : Form
    {
        public static readonly int WM_SHOWME = RegisterWindowMessage("COLAB_CONTROL_SHOW_WINDOW_V1");

        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        private static extern int RegisterWindowMessage(string message);

        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        private static extern bool DestroyIcon(IntPtr handle);

        private static readonly Color BgApp = UiTheme.Window;
        private static readonly Color BgCard = UiTheme.Surface;
        private static readonly Color BgSubtle = UiTheme.Subtle;
        private static readonly Color BorderLight = UiTheme.Border;
        private static readonly Color TextPrimary = UiTheme.Text;
        private static readonly Color TextSecondary = UiTheme.SecondaryText;

        private readonly BackendMonitor _monitor = new BackendMonitor();
        private readonly System.Windows.Forms.Timer _pollTimer = new System.Windows.Forms.Timer();
        private readonly System.Windows.Forms.Timer _cloudTimer = new System.Windows.Forms.Timer();
        private readonly System.Windows.Forms.Timer _taskClockTimer = new System.Windows.Forms.Timer();
        private readonly List<LogEntry> _logHistory = new List<LogEntry>();

        private NotifyIcon _trayIcon;
        private Icon _iconOnline;
        private Icon _iconOffline;
        private Icon _iconBusy;

        private Label _lblCloudPill;
        private Label _lblChannelPill;
        private Label _lblBalancePill;
        private Button _btnRefreshCloud;

        private MetricCardPanel _card8080;
        private MetricCardPanel _card18080;

        private Button _btnDeployFast;
        private Button _btnStartTunnel;
        private Button _btnOpenCode;
        private Button _btnStopAll;

        private Button _btnHealth;
        private Button _btnBenchmark;
        private SoftSelect _cmbMode;
        private Button _btnSwitchMode;
        private SoftButton _btnMoreTools;
        private SoftContextMenuStrip _moreMenu;
        private ToolStripMenuItem _miGDriveStatus;
        private ToolStripMenuItem _miGDriveSync;
        private ToolStripMenuItem _miGDriveReauth;
        private ToolStripMenuItem _miRelayStart;
        private ToolStripMenuItem _miPushHf;
        private SoftButton _btnGpuSelect;
        private SoftContextMenuStrip _gpuMenu;
        private ToolStripMenuItem _miGpuAuto;
        private ToolStripMenuItem _miGpuG4;
        private ToolStripMenuItem _miGpuA100;
        private ToolStripMenuItem _miGpuH100;
        private string _selectedGpu = "G4";
        private string _cyberFrostHfRepo = "";
        private string _cyberFrostHfToken = "";
        private string _relayServer = "";
        private string _tunnelMode = "Auto";
        private string _activeTunnelChannel = "";

        private SoftCheckBox _chkVerboseLog;
        private SoftCheckBox _chkSlowAlert;
        private SoftCheckBox _chkCloseToTray;
        private Button _btnCancelTask;
        private Label _lblTaskState;
        private RichTextBox _txtLog;

        private CancellationTokenSource _taskCts;
        private bool _taskRunning;
        private bool _taskIsDeploy;
        private DateTime _taskStartedUtc;
        private string _taskStageText = "";
        private bool _startingTunnel;
        private bool _loadingSettings;
        private bool _pollingPort;
        private bool _pollingPort18080;
        private int _skip18080Polls;
        private bool _pollingCloud;
        private bool _allowRealExit;
        private bool _shownMinimizeHint;
        private int _slowStreak8080;
        private DateTime _lastSlowBalloonUtc = DateTime.MinValue;
        private CloudStatusSnapshot _lastCloud;
        private PortSnapshot _last8080;
        private PortSnapshot _last18080;

        public MainForm(bool startMinimized)
        {
            Text = "Colab 算力控制台";
            Width = 1180;
            Height = 740;
            MinimumSize = new Size(1060, 640);
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = BgApp;
            ForeColor = TextPrimary;
            Font = new Font("Microsoft YaHei UI", 9f);
            DoubleBuffered = true;

            try
            {
                Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            }
            catch
            {
            }

            _iconOnline = CreateStatusTrayIcon(Color.FromArgb(22, 163, 74));
            _iconBusy = CreateStatusTrayIcon(Color.FromArgb(2, 132, 199));
            _iconOffline = CreateStatusTrayIcon(Color.FromArgb(220, 38, 38));

            BuildUi();
            BuildTrayIcon();
            LoadSettings();

            _pollTimer.Interval = 2000;
            _pollTimer.Tick += delegate { TriggerPortPoll(); };
            _pollTimer.Start();

            _cloudTimer.Interval = 60000;
            _cloudTimer.Tick += delegate { TriggerCloudPoll(false); };
            _cloudTimer.Start();

            _taskClockTimer.Interval = 1000;
            _taskClockTimer.Tick += delegate { UpdateRunningTaskBadge(); };

            Shown += delegate
            {
                AppendAppLog("● 控制台已就绪。点右上角 × 会最小化到右下角托盘，不影响后台隧道运行。", LogFormatter.ColInfo);
                UpdateChannelBadge();
                TriggerPortPoll();
                TriggerCloudPoll(false);
                if (startMinimized)
                {
                    Hide();
                    ShowInTaskbar = false;
                }
            };
        }

        private void BuildUi()
        {
            TableLayoutPanel root = new TableLayoutPanel();
            root.Dock = DockStyle.Fill;
            root.ColumnCount = 1;
            root.RowCount = 4;
            root.Padding = new Padding(16, 10, 16, 16);
            root.BackColor = BgApp;
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 56f));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 254f));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 124f));
            root.RowStyles.Add(new RowStyle(SizeType.Percent, 100f));
            Controls.Add(root);

            // Header and cloud status
            Panel header = new Panel();
            header.Dock = DockStyle.Fill;
            header.BackColor = BgApp;
            header.Margin = new Padding(0, 0, 0, 12);
            header.Padding = new Padding(0, 4, 0, 0);
            root.Controls.Add(header, 0, 0);

            FlowLayoutPanel headerLeft = new FlowLayoutPanel();
            headerLeft.Dock = DockStyle.Left;
            headerLeft.AutoSize = true;
            headerLeft.WrapContents = false;
            headerLeft.BackColor = Color.Transparent;
            header.Controls.Add(headerLeft);

            Label lblBrand = new Label();
            lblBrand.Text = "Colab 算力控制台";
            lblBrand.Font = new Font("Microsoft YaHei UI", 16.5f, FontStyle.Bold);
            lblBrand.ForeColor = TextPrimary;
            lblBrand.AutoSize = true;
            lblBrand.Margin = new Padding(0, 4, 16, 0);
            headerLeft.Controls.Add(lblBrand);

            _lblCloudPill = new SoftBadge();
            _lblCloudPill.Text = "● 云端状态查询中...";
            _lblCloudPill.Font = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Bold);
            _lblCloudPill.ForeColor = TextSecondary;
            _lblCloudPill.BackColor = Color.FromArgb(239, 239, 242);
            _lblCloudPill.Padding = new Padding(10, 4, 10, 4);
            _lblCloudPill.AutoSize = true;
            _lblCloudPill.Margin = new Padding(0, 6, 8, 0);
            headerLeft.Controls.Add(_lblCloudPill);

            _lblChannelPill = new SoftBadge();
            _lblChannelPill.Text = "通道: 未连";
            _lblChannelPill.Font = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Bold);
            _lblChannelPill.ForeColor = TextSecondary;
            _lblChannelPill.BackColor = Color.FromArgb(239, 239, 242);
            _lblChannelPill.Padding = new Padding(10, 4, 10, 4);
            _lblChannelPill.AutoSize = true;
            _lblChannelPill.Margin = new Padding(0, 6, 0, 0);
            headerLeft.Controls.Add(_lblChannelPill);

            FlowLayoutPanel headerRight = new FlowLayoutPanel();
            headerRight.Dock = DockStyle.Right;
            headerRight.AutoSize = true;
            headerRight.WrapContents = false;
            headerRight.BackColor = Color.Transparent;
            header.Controls.Add(headerRight);

            _lblBalancePill = new Label();
            _lblBalancePill.Text = "余额 --  ·  速率 --";
            _lblBalancePill.Font = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Bold);
            _lblBalancePill.ForeColor = TextSecondary;
            _lblBalancePill.BackColor = BgApp;
            _lblBalancePill.Padding = new Padding(10, 5, 10, 5);
            _lblBalancePill.AutoSize = true;
            _lblBalancePill.Margin = new Padding(0, 6, 8, 0);
            headerRight.Controls.Add(_lblBalancePill);

            _btnRefreshCloud = MakeLightButton("刷新云端", 34);
            _btnRefreshCloud.Margin = new Padding(0, 2, 0, 0);
            _btnRefreshCloud.Click += delegate { TriggerCloudPoll(true); };
            headerRight.Controls.Add(_btnRefreshCloud);

            // 2. Dual metric cards
            TableLayoutPanel cards = new TableLayoutPanel();
            cards.Dock = DockStyle.Fill;
            cards.ColumnCount = 2;
            cards.RowCount = 1;
            cards.Margin = new Padding(0, 0, 0, 14);
            cards.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50f));
            cards.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50f));
            root.Controls.Add(cards, 0, 1);

            _card8080 = new MetricCardPanel("主力模型通道", 8080, UiTheme.Blue);
            _card8080.Dock = DockStyle.Fill;
            _card8080.Margin = new Padding(0, 0, 6, 0);
            cards.Controls.Add(_card8080, 0, 0);

            _card18080 = new MetricCardPanel("扩展模型通道", 18080, UiTheme.Blue);
            _card18080.Dock = DockStyle.Fill;
            _card18080.Margin = new Padding(6, 0, 0, 0);
            cards.Controls.Add(_card18080, 1, 0);

            // Primary actions and utility controls
            Panel deck = new SoftSurface(BgCard, 16, true);
            deck.Dock = DockStyle.Fill;
            deck.Margin = new Padding(0, 0, 0, 14);
            deck.Padding = new Padding(14, 10, 14, 10);
            root.Controls.Add(deck, 0, 2);

            TableLayoutPanel row1 = new TableLayoutPanel();
            row1.Dock = DockStyle.Top;
            row1.Height = 40;
            row1.ColumnCount = 4;
            row1.RowCount = 1;
            row1.BackColor = Color.Transparent;
            row1.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 25f));
            row1.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 25f));
            row1.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 25f));
            row1.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 25f));
            row1.RowStyles.Add(new RowStyle(SizeType.Percent, 100f));
            deck.Controls.Add(row1);

            _btnDeployFast = MakeGridButton("开机部署 + 启动 OpenCode", UiTheme.Deploy, UiTheme.DeployHover, Color.White, new Padding(0, 1, 5, 1), false);
            _btnDeployFast.Click += delegate { HandleDeployFast(); };

            _btnStartTunnel = MakeGridButton("静默启动 / 重连隧道", UiTheme.Blue, UiTheme.BlueHover, Color.White, new Padding(5, 1, 5, 1), false);
            _btnStartTunnel.Click += delegate { HandleStartSilentTunnel(); };

            _btnOpenCode = MakeGridButton("启动 OpenCode", UiTheme.Launch, UiTheme.LaunchHover, Color.White, new Padding(5, 1, 5, 1), false);
            _btnOpenCode.Click += delegate { TaskRunner.LaunchOpenCode(LogFromWorker); };

            _btnStopAll = MakeGridButton("收工停卡防扣点", UiTheme.Red, UiTheme.RedHover, Color.White, new Padding(5, 1, 0, 1), true);
            _btnStopAll.Click += delegate { HandleStopAllCloud(); };

            row1.Controls.Add(_btnDeployFast, 0, 0);
            row1.Controls.Add(_btnStartTunnel, 1, 0);
            row1.Controls.Add(_btnOpenCode, 2, 0);
            row1.Controls.Add(_btnStopAll, 3, 0);

            Panel dividerLine = new Panel();
            dividerLine.Dock = DockStyle.Top;
            dividerLine.Height = 12;
            dividerLine.BackColor = Color.Transparent;
            dividerLine.Paint += delegate(object s, PaintEventArgs e)
            {
                using (Pen p = new Pen(BorderLight, 1f))
                {
                    e.Graphics.DrawLine(p, 0, 6, dividerLine.Width, 6);
                }
            };
            deck.Controls.Add(dividerLine);
            dividerLine.BringToFront();

            Panel row2 = new Panel();
            row2.Dock = DockStyle.Bottom;
            row2.Height = 36;
            row2.BackColor = Color.Transparent;
            deck.Controls.Add(row2);

            FlowLayoutPanel row2Left = new FlowLayoutPanel();
            row2Left.Dock = DockStyle.Left;
            row2Left.AutoSize = true;
            row2Left.WrapContents = false;
            row2Left.BackColor = Color.Transparent;
            row2.Controls.Add(row2Left);

            FlowLayoutPanel row2Right = new FlowLayoutPanel();
            row2Right.Dock = DockStyle.Right;
            row2Right.AutoSize = true;
            row2Right.WrapContents = false;
            row2Right.BackColor = Color.Transparent;
            row2.Controls.Add(row2Right);

            _btnHealth = MakeLightButton("一键健康巡检", 30);
            _btnHealth.Click += delegate { RunNamedScript("一键健康巡检", AppPaths.HealthPs1, ""); };

            _btnBenchmark = MakeLightButton("8080 真机测速", 30);
            _btnBenchmark.Click += delegate { RunNamedScript("8080 真机测速", AppPaths.TestPs1, "-Port 8080"); };

            _moreMenu = new SoftContextMenuStrip(false);
            _moreMenu.Items.Add("读取最近隧道日志 (自动匹配通道)", null, delegate { ShowTunnelLogTail(); });
            _moreMenu.Items.Add("仅停止本地隧道（保留云端）", null, delegate { HandleStopLocalTunnelOnly(); });
            _moreMenu.Items.Add(new ToolStripSeparator());
            _moreMenu.Items.Add("配置中转服务器与隧道模式...", null, delegate { HandleConfigureRelay(); });
            _miRelayStart = new ToolStripMenuItem("通过中转服务器一键抢卡（自动桥接）...", null, delegate { HandleStartViaRelay(); });
            _moreMenu.Items.Add(_miRelayStart);
            _moreMenu.Items.Add("交接隧道给服务器保活（关电脑防回收）...", null, delegate { HandleHandoverTunnelToRelay(); });
            _moreMenu.Items.Add("打开服务器中转面板 (http://127.0.0.1:8787)", null, delegate { HandleOpenRelayWebPanel(); });
            _moreMenu.Items.Add(new ToolStripSeparator());
            _miGDriveStatus = new ToolStripMenuItem("查看 Google Drive 加速仓状态", null, delegate { RunNamedScript("查看 Google Drive 加速仓状态", AppPaths.SyncGDrivePs1, "-StatusOnly"); });
            _miGDriveSync = new ToolStripMenuItem("增量同步云端模型到 Google Drive...", null, delegate { HandleSyncGDrive(); });
            _miGDriveReauth = new ToolStripMenuItem("续期 Google Drive OAuth 授权（终端交互）", null, delegate { HandleReauthGDrive(); });
            _moreMenu.Items.Add(_miGDriveStatus);
            _moreMenu.Items.Add(_miGDriveSync);
            _moreMenu.Items.Add(_miGDriveReauth);
            _moreMenu.Items.Add(new ToolStripSeparator());
            _moreMenu.Items.Add("配置 Cyber-Frost 加速仓 (HF 私有仓)...", null, delegate { HandleConfigureHfRepo(); });
            _miPushHf = new ToolStripMenuItem("推送云端转换产物到私有 HF 仓...", null, delegate { HandlePushHfArtifacts(); });
            _moreMenu.Items.Add(_miPushHf);
            _moreMenu.Items.Add(new ToolStripSeparator());
            _moreMenu.Items.Add("打开 opencode.json 配置", null, delegate { OpenFileOrFolder(AppPaths.OpenCodeConfigFile); });
            _moreMenu.Items.Add("打开 colab-tools 脚本目录", null, delegate { OpenFileOrFolder(AppPaths.ToolDir); });

            _btnMoreTools = MakeDropdownButton("更多工具", 30);
            _btnMoreTools.Margin = new Padding(0, 2, 8, 2);
            _moreMenu.Opening += delegate { _btnMoreTools.SetMenuOpen(true); };
            _moreMenu.Closed += delegate { _btnMoreTools.SetMenuOpen(false); };
            _btnMoreTools.Click += delegate
            {
                if (_moreMenu.Visible) { _moreMenu.Close(); return; }
                if (_btnMoreTools.WasMenuJustClosed()) return;
                _moreMenu.MinPopupWidth = Math.Max(220, _btnMoreTools.Width);
                _moreMenu.Show(_btnMoreTools, new Point(0, _btnMoreTools.Height + 4));
            };

            _gpuMenu = new SoftContextMenuStrip(true);
            _miGpuAuto = new ToolStripMenuItem("智能阶梯（G4 优先 · 4 轮后自动兜底 H100/A100）", null, delegate { SelectGpu("AUTO", true); });
            _miGpuG4 = new ToolStripMenuItem("G4 · RTX PRO 6000 96G（默认 · Infernix NVFP4）", null, delegate { SelectGpu("G4", true); });
            _miGpuH100 = new ToolStripMenuItem("H100 · 80G HBM3（自动适配 SGLang FP8）", null, delegate { SelectGpu("H100", true); });
            _miGpuA100 = new ToolStripMenuItem("A100 · 40G/80G（自动适配 llama.cpp）", null, delegate { SelectGpu("A100", true); });
            _gpuMenu.Items.Add(_miGpuAuto);
            _gpuMenu.Items.Add(new ToolStripSeparator());
            _gpuMenu.Items.Add(_miGpuG4);
            _gpuMenu.Items.Add(_miGpuH100);
            _gpuMenu.Items.Add(_miGpuA100);

            _btnGpuSelect = MakeDropdownButton("显卡: G4", 30);
            _btnGpuSelect.Margin = new Padding(0, 2, 0, 2);
            _gpuMenu.Opening += delegate { _btnGpuSelect.SetMenuOpen(true); };
            _gpuMenu.Closed += delegate { _btnGpuSelect.SetMenuOpen(false); };
            _btnGpuSelect.Click += delegate
            {
                if (_gpuMenu.Visible) { _gpuMenu.Close(); return; }
                if (_btnGpuSelect.WasMenuJustClosed()) return;
                _gpuMenu.MinPopupWidth = Math.Max(310, _btnGpuSelect.Width);
                _gpuMenu.Show(_btnGpuSelect, new Point(0, _btnGpuSelect.Height + 4));
            };
            UpdateGpuMenuVisuals();

            row2Left.Controls.Add(_btnHealth);
            row2Left.Controls.Add(_btnBenchmark);
            row2Left.Controls.Add(_btnMoreTools);
            row2Left.Controls.Add(_btnGpuSelect);

            Label lblMode = new Label();
            lblMode.Text = "后端：";
            lblMode.Font = new Font("Microsoft YaHei UI", 8.8f, FontStyle.Regular);
            lblMode.ForeColor = TextSecondary;
            lblMode.AutoSize = true;
            lblMode.Margin = new Padding(0, 8, 4, 0);

            _cmbMode = new SoftSelect();
            _cmbMode.Font = new Font("Microsoft YaHei UI", 8.8f);
            _cmbMode.Height = 30;
            _cmbMode.Margin = new Padding(0, 2, 8, 2);
            _cmbMode.SetItems(new string[]
            {
                "Infernix 极速单跑 (Cyber-Frost NVFP4)",
                "SGLang 极速单跑 (NVFP4)",
                "llama.cpp 回退单跑 (Q8_0)",
                "Infernix 极速单跑 (Heretic)",
                "双模式共存 (llama + Infernix)"
            });
            _cmbMode.Width = _cmbMode.MeasurePreferredWidth(226);
            _cmbMode.SelectedIndex = 0;

            _btnSwitchMode = MakeLightButton("切换云端后端", 30);
            _btnSwitchMode.Margin = new Padding(0, 2, 0, 2);
            _btnSwitchMode.Click += delegate { HandleSwitchBackend(); };

            row2Right.Controls.Add(lblMode);
            row2Right.Controls.Add(_cmbMode);
            row2Right.Controls.Add(_btnSwitchMode);

            // Activity title, grouped preferences, and log actions
            Panel logCard = new SoftSurface(BgCard, 16, true);
            logCard.Dock = DockStyle.Fill;
            logCard.Margin = Padding.Empty;
            logCard.Padding = new Padding(14, 2, 14, 13);
            root.Controls.Add(logCard, 0, 3);

            TableLayoutPanel logHeader = new TableLayoutPanel();
            logHeader.Dock = DockStyle.Top;
            logHeader.Height = 43;
            logHeader.ColumnCount = 3;
            logHeader.RowCount = 1;
            logHeader.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            logHeader.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100f));
            logHeader.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            logHeader.RowStyles.Add(new RowStyle(SizeType.Percent, 100f));
            logHeader.BackColor = BgCard;
            logCard.Controls.Add(logHeader);

            FlowLayoutPanel logHeadLeft = new FlowLayoutPanel();
            logHeadLeft.Anchor = AnchorStyles.Left;
            logHeadLeft.AutoSize = true;
            logHeadLeft.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            logHeadLeft.WrapContents = false;
            logHeadLeft.Margin = Padding.Empty;
            logHeadLeft.BackColor = Color.Transparent;
            logHeader.Controls.Add(logHeadLeft, 0, 0);

            Label lblLogTitle = new Label();
            lblLogTitle.Text = "运行动态";
            lblLogTitle.Font = new Font("Microsoft YaHei UI", 11.2f, FontStyle.Bold);
            lblLogTitle.ForeColor = TextPrimary;
            lblLogTitle.AutoSize = true;
            lblLogTitle.Margin = new Padding(0, 4, 12, 0);
            logHeadLeft.Controls.Add(lblLogTitle);

            _lblTaskState = new SoftBadge();
            _lblTaskState.Text = "● 就绪";
            _lblTaskState.Font = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Bold);
            _lblTaskState.ForeColor = UiTheme.GreenText;
            _lblTaskState.BackColor = UiTheme.GreenTint;
            _lblTaskState.Padding = new Padding(8, 3, 8, 3);
            _lblTaskState.AutoSize = true;
            _lblTaskState.Margin = new Padding(0, 2, 0, 0);
            logHeadLeft.Controls.Add(_lblTaskState);

            FlowLayoutPanel logHeadRight = new FlowLayoutPanel();
            logHeadRight.Anchor = AnchorStyles.Right;
            logHeadRight.AutoSize = true;
            logHeadRight.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            logHeadRight.WrapContents = false;
            logHeadRight.Margin = Padding.Empty;
            logHeadRight.BackColor = Color.Transparent;

            _chkVerboseLog = MakeOptionCheck("详细日志", false);
            _chkVerboseLog.CheckedChanged += delegate { RebuildLogView(); SaveSettings(); };

            _chkSlowAlert = MakeOptionCheck("掉速提醒", true);
            _chkSlowAlert.CheckedChanged += delegate { SaveSettings(); };

            _chkCloseToTray = MakeOptionCheck("关闭进托盘", true);
            _chkCloseToTray.CheckedChanged += delegate { SaveSettings(); };

            _btnCancelTask = MakeLightButton("中止任务", 31);
            _btnCancelTask.ForeColor = UiTheme.Red;
            _btnCancelTask.Enabled = false;
            _btnCancelTask.Margin = new Padding(0, 0, 8, 0);
            _btnCancelTask.Click += delegate { CancelCurrentTask(); };

            Button btnClearLog = MakeLightButton("清空", 31);
            btnClearLog.Margin = Padding.Empty;
            btnClearLog.Click += delegate
            {
                _logHistory.Clear();
                _txtLog.Clear();
            };

            FlowLayoutPanel logChecks = new FlowLayoutPanel();
            logChecks.Dock = DockStyle.Fill;
            logChecks.WrapContents = false;
            logChecks.BackColor = BgSubtle;
            logChecks.Controls.Add(_chkVerboseLog);
            logChecks.Controls.Add(_chkSlowAlert);
            logChecks.Controls.Add(_chkCloseToTray);

            Panel logOptions = new SoftSurface(BgSubtle, 9, false);
            logOptions.Size = new Size(logChecks.GetPreferredSize(Size.Empty).Width + 24, 31);
            logOptions.Anchor = AnchorStyles.None;
            logOptions.Padding = new Padding(10, 3, 10, 2);
            logOptions.Margin = new Padding(8, 0, 8, 0);
            logOptions.Controls.Add(logChecks);
            logHeader.Controls.Add(logOptions, 1, 0);

            logHeadRight.Controls.Add(_btnCancelTask);
            logHeadRight.Controls.Add(btnClearLog);
            logHeader.Controls.Add(logHeadRight, 2, 0);

            Panel logBody = new SoftSurface(UiTheme.Log, 10, false);
            logBody.Dock = DockStyle.Fill;
            logBody.Padding = new Padding(12, 9, 12, 9);
            logCard.Controls.Add(logBody);
            logBody.BringToFront();

            _txtLog = new RichTextBox();
            _txtLog.Dock = DockStyle.Fill;
            _txtLog.ReadOnly = true;
            _txtLog.BorderStyle = BorderStyle.None;
            _txtLog.BackColor = UiTheme.Log;
            _txtLog.ForeColor = TextPrimary;
            _txtLog.Font = new Font("Microsoft YaHei UI", 9.5f);
            _txtLog.WordWrap = true;
            _txtLog.DetectUrls = false;
            logBody.Controls.Add(_txtLog);
        }

        private void BuildTrayIcon()
        {
            SoftContextMenuStrip menu = new SoftContextMenuStrip(false);
            menu.MinPopupWidth = 232;
            menu.Items.Add("打开 Colab 算力控制台", null, delegate { RestoreFromTray(); });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("静默启动 / 重连隧道", null, delegate { HandleStartSilentTunnel(); });
            menu.Items.Add("仅停止本地隧道（保留云端）", null, delegate { HandleStopLocalTunnelOnly(); });
            menu.Items.Add("启动 OpenCode 桌面端", null, delegate { TaskRunner.LaunchOpenCode(LogFromWorker); });
            menu.Items.Add("刷新云端余额与状态", null, delegate { TriggerCloudPoll(true); });
            menu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem stopItem = new ToolStripMenuItem("收工停卡（销毁云端 G4 防扣点）", null, delegate { RestoreFromTray(); HandleStopAllCloud(); });
            stopItem.Tag = "danger";
            menu.Items.Add(stopItem);
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("退出软件", null, delegate { ExitApplicationPrompt(); });

            _trayIcon = new NotifyIcon();
            _trayIcon.Icon = _iconOffline;
            _trayIcon.Text = "Colab 算力控制台 (初始化中...)";
            _trayIcon.ContextMenuStrip = menu;
            _trayIcon.Visible = true;
            _trayIcon.DoubleClick += delegate { RestoreFromTray(); };
        }

        private Button MakeGridButton(string text, Color bg, Color hoverBg, Color ink, Padding margin, bool stopIcon)
        {
            Button btn = new SoftButton(bg, hoverBg, ink, stopIcon);
            btn.Text = text;
            btn.Dock = DockStyle.Fill;
            btn.Font = new Font("Microsoft YaHei UI", 8.8f, ink == Color.White ? FontStyle.Bold : FontStyle.Regular);
            btn.Cursor = Cursors.Hand;
            btn.Margin = margin;
            return btn;
        }

        private Button MakeLightButton(string text, int height)
        {
            Button btn = new SoftButton(BgSubtle, UiTheme.Border, TextPrimary, false);
            btn.Text = text;
            btn.AutoSize = true;
            btn.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            btn.Padding = new Padding(9, 0, 9, 0);
            btn.MinimumSize = new Size(0, height);
            btn.Height = height;
            btn.Font = new Font("Microsoft YaHei UI", 8.8f);
            btn.Cursor = Cursors.Hand;
            btn.Margin = new Padding(0, 2, 6, 2);
            return btn;
        }

        private SoftButton MakeDropdownButton(string text, int height)
        {
            SoftButton btn = new SoftButton(BgSubtle, UiTheme.SubtleHover, TextPrimary, false, true);
            btn.Text = text;
            btn.AutoSize = true;
            btn.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            btn.Padding = new Padding(9, 0, 9, 0);
            btn.MinimumSize = new Size(0, height);
            btn.Height = height;
            btn.Font = new Font("Microsoft YaHei UI", 8.8f);
            btn.Cursor = Cursors.Hand;
            btn.Margin = new Padding(0, 2, 6, 2);
            return btn;
        }

        private SoftCheckBox MakeOptionCheck(string text, bool defaultChecked)
        {
            SoftCheckBox chk = new SoftCheckBox();
            chk.Text = text;
            chk.Checked = defaultChecked;
            chk.AutoSize = true;
            chk.ForeColor = TextSecondary;
            chk.Font = new Font("Microsoft YaHei UI", 8.5f);
            chk.Margin = new Padding(6, 1, 6, 0);
            chk.Size = chk.GetPreferredSize(Size.Empty);
            return chk;
        }

        private static Icon CreateStatusTrayIcon(Color dotColor)
        {
            using (Bitmap bmp = new Bitmap(32, 32))
            {
                using (Graphics g = Graphics.FromImage(bmp))
                {
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    g.Clear(Color.Transparent);
                    using (SolidBrush bg = new SolidBrush(Color.FromArgb(15, 23, 42)))
                    using (Pen border = new Pen(Color.FromArgb(56, 189, 248), 2f))
                    {
                        g.FillEllipse(bg, 1, 1, 29, 29);
                        g.DrawEllipse(border, 2, 2, 27, 27);
                    }
                    Point[] bolt = new Point[]
                    {
                        new Point(17, 5), new Point(9, 17), new Point(15, 17),
                        new Point(13, 27), new Point(23, 14), new Point(17, 14)
                    };
                    using (SolidBrush b = new SolidBrush(Color.FromArgb(56, 189, 248)))
                    {
                        g.FillPolygon(b, bolt);
                    }
                    using (SolidBrush rim = new SolidBrush(Color.White))
                    using (SolidBrush dot = new SolidBrush(dotColor))
                    {
                        g.FillEllipse(rim, 19, 19, 12, 12);
                        g.FillEllipse(dot, 21, 21, 9, 9);
                    }
                }
                IntPtr hIcon = bmp.GetHicon();
                try
                {
                    using (Icon temp = Icon.FromHandle(hIcon))
                    {
                        return (Icon)temp.Clone();
                    }
                }
                finally
                {
                    DestroyIcon(hIcon);
                }
            }
        }

        private void SetTaskBadge(string text, Color fg, Color bg)
        {
            _lblTaskState.Text = text;
            _lblTaskState.ForeColor = fg == LogFormatter.ColSuccess ? UiTheme.GreenText :
                (fg == LogFormatter.ColInfo ? UiTheme.ActiveText : fg);
            _lblTaskState.BackColor = fg == LogFormatter.ColSuccess ? UiTheme.GreenTint :
                (fg == LogFormatter.ColInfo ? UiTheme.BlueTint : bg);
        }

        private async void TriggerPortPoll()
        {
            if (_pollingPort) return;
            _pollingPort = true;
            try
            {
                bool is18080Online = _last18080 != null && _last18080.Online;
                if (is18080Online || _skip18080Polls <= 0)
                {
                    TriggerPort18080Poll();
                }
                else
                {
                    _skip18080Polls--;
                }

                _last8080 = await _monitor.PollPortAsync(8080);
                if (IsDisposed) return;

                _card8080.UpdateSnapshot(_last8080, _monitor.GetHistory(8080));
                if (!is18080Online)
                {
                    RefreshRightCard();
                }

                UpdateChannelBadge();
                UpdateTrayStatus();
                EvaluateSlowdownAlert(_last8080);
            }
            catch
            {
            }
            finally
            {
                _pollingPort = false;
            }
        }

        private async void TriggerPort18080Poll()
        {
            if (_pollingPort18080 || IsDisposed) return;
            _pollingPort18080 = true;
            try
            {
                PortSnapshot snap180 = await _monitor.PollPortAsync(18080);
                if (IsDisposed) return;

                _last18080 = snap180;
                _skip18080Polls = (snap180 != null && snap180.Online) ? 0 : 4;
                RefreshRightCard();
                UpdateChannelBadge();
                UpdateTrayStatus();
            }
            catch
            {
            }
            finally
            {
                _pollingPort18080 = false;
            }
        }

        private void UpdateTrayStatus()
        {
            if (_trayIcon == null) return;
            bool anyOnline = (_last8080 != null && _last8080.Online) || (_last18080 != null && _last18080.Online);
            bool anyBusy = (_last8080 != null && _last8080.ActiveRequests > 0) || (_last18080 != null && _last18080.ActiveRequests > 0);
            _trayIcon.Icon = !anyOnline ? _iconOffline : (anyBusy ? _iconBusy : _iconOnline);

            string p80 = (_last8080 != null && _last8080.Online)
                ? string.Format("8080:{0:N0}t/s", _last8080.DecodeTps)
                : "8080:离线";
            string bal = (_lastCloud != null && !string.IsNullOrEmpty(_lastCloud.BalanceText))
                ? _lastCloud.BalanceText.Replace(" compute units", "CU")
                : "--";
            string tip = string.Format("Colab控制台 | {0} | {1}", p80, bal);
            if (tip.Length > 63) tip = tip.Substring(0, 63);
            _trayIcon.Text = tip;
        }

        private void EvaluateSlowdownAlert(PortSnapshot s)
        {
            if (!_chkSlowAlert.Checked || s == null || !s.Online)
            {
                _slowStreak8080 = 0;
                return;
            }
            bool slowBySpeed = s.ActiveRequests > 0 && s.DecodeTps > 1.0 && s.DecodeTps < 150.0;
            bool slowByCtx = s.ActiveContextTokens >= 100000;
            if (slowBySpeed || slowByCtx)
            {
                _slowStreak8080++;
                if (_slowStreak8080 >= 3 && (DateTime.UtcNow - _lastSlowBalloonUtc).TotalMinutes >= 5)
                {
                    _lastSlowBalloonUtc = DateTime.UtcNow;
                    string reason = slowByCtx
                        ? string.Format("上下文已达 {0:N0} token", s.ActiveContextTokens)
                        : string.Format("当前吐字速度降至 {0:N1} tok/s", s.DecodeTps);
                    AppendAppLog("▲ 掉速提醒：" + reason + "，建议在 OpenCode 发送 /compact 压缩上下文。", LogFormatter.ColWarn);
                    _trayIcon.ShowBalloonTip(4000, "Colab 性能提醒", reason + "，建议在 OpenCode 中发送 /compact。", ToolTipIcon.Warning);
                }
            }
            else
            {
                _slowStreak8080 = 0;
            }
        }

        private async void TriggerCloudPoll(bool verbose)
        {
            if (_pollingCloud) return;
            _pollingCloud = true;
            _btnRefreshCloud.Enabled = false;
            try
            {
                if (verbose) AppendAppLog("▸ 正在刷新云端实例与点数余额...", LogFormatter.ColInfo);
                CloudStatusSnapshot cs = await BackendMonitor.QueryCloudStatusAsync();
                _lastCloud = cs;

                string compactCloud = !string.IsNullOrEmpty(cs.CompactSessionLabel) ? cs.CompactSessionLabel : cs.SessionSummary;
                if (cs.ActiveAssignments > 0)
                {
                    _lblCloudPill.Text = string.Format("● 云端在线 ({0}) · {1}", cs.ActiveAssignments, Shorten(compactCloud, 28));
                    _lblCloudPill.ForeColor = UiTheme.GreenText;
                    _lblCloudPill.BackColor = UiTheme.GreenTint;
                }
                else
                {
                    _lblCloudPill.Text = "● " + Shorten(compactCloud, 28);
                    _lblCloudPill.ForeColor = TextSecondary;
                    _lblCloudPill.BackColor = Color.FromArgb(239, 239, 242);
                }

                _lblBalancePill.Text = string.Format("余额 {0}  ·  速率 {1}", cs.BalanceText, cs.BurnRateText);
                RefreshRightCard();

                if (verbose)
                {
                    AppendAppLog(
                        string.Format("✓ 云端状态：{0} | 余额 {1} | 扣点速率 {2}", compactCloud, cs.BalanceText, cs.BurnRateText),
                        cs.QuerySucceeded ? LogFormatter.ColSuccess : LogFormatter.ColWarn);
                }
                UpdateTrayStatus();
            }
            finally
            {
                if (!IsDisposed) _btnRefreshCloud.Enabled = true;
                _pollingCloud = false;
            }
        }

        private void RefreshRightCard()
        {
            if (_card18080 == null || _card18080.IsDisposed) return;
            if (_last18080 != null && _last18080.Online)
            {
                _card18080.UpdateSnapshot(_last18080, _monitor.GetHistory(18080));
            }
            else if (_lastCloud != null && _lastCloud.ActiveAssignments > 0)
            {
                _card18080.UpdateCloudNodeSnapshot(_lastCloud);
            }
            else
            {
                _card18080.UpdateSnapshot(_last18080, _monitor.GetHistory(18080));
            }
        }

        private void UpdateRunningTaskBadge()
        {
            if (!_taskRunning || IsDisposed || _lblTaskState == null) return;
            TimeSpan elapsed = DateTime.UtcNow - _taskStartedUtc;
            string clock = elapsed.TotalHours >= 1.0
                ? string.Format("{0}:{1:D2}:{2:D2}", (int)elapsed.TotalHours, elapsed.Minutes, elapsed.Seconds)
                : string.Format("{0:D2}:{1:D2}", (int)elapsed.TotalMinutes, elapsed.Seconds);
            SetTaskBadge(string.Format("● {0} · {1}", _taskStageText, clock), LogFormatter.ColInfo, Color.FromArgb(224, 242, 254));
        }

        private void UpdateDeployStageFromLine(string raw)
        {
            if (!_taskRunning || !_taskIsDeploy || string.IsNullOrEmpty(raw)) return;
            string low = raw.ToLowerInvariant();
            string nextStage = null;
            if (raw.IndexOf("DEPLOY_OK", StringComparison.Ordinal) >= 0 && raw.IndexOf("未输出", StringComparison.Ordinal) < 0 && raw.IndexOf("超时", StringComparison.Ordinal) < 0)
            {
                nextStage = "4/4 连接静默隧道";
            }
            else if (low.Contains("waiting for http://127.0.0.1:18081") || low.Contains("capture ") || low.Contains("starting sglang attempt") || low.Contains("uvicorn") || low.Contains("starting cyberfrost infernix-serve") || low.Contains("tools.convert") || low.Contains("converting "))
            {
                nextStage = low.Contains("tools.convert") || low.Contains("converting ") ? "3/4 转换与加载显存" : "3/4 编译加载显存";
            }
            else if (raw.IndexOf("上传完成:", StringComparison.Ordinal) >= 0 || raw.IndexOf("[FLASHINFER_CACHE]", StringComparison.Ordinal) >= 0 || raw.IndexOf("[INFERNIX_CACHE]", StringComparison.Ordinal) >= 0 || low.Contains("download") || low.Contains("safetensors") || low.Contains("sglang-venv") || low.Contains("fetching") || low.Contains("infernix-serve-sm120a") || low.Contains("pre-converted"))
            {
                nextStage = "2/4 下载与装环境";
            }
            else if (raw.IndexOf("尝试分配", StringComparison.Ordinal) >= 0 || raw.IndexOf("显卡申请", StringComparison.Ordinal) >= 0 || raw.IndexOf("[EXIT_GEO]", StringComparison.Ordinal) >= 0 || raw.IndexOf("[FALLBACK_GPU]", StringComparison.Ordinal) >= 0)
            {
                nextStage = "1/4 抢占显卡";
            }
            if (!string.IsNullOrEmpty(nextStage) && nextStage != _taskStageText)
            {
                _taskStageText = nextStage;
                UpdateRunningTaskBadge();
            }
        }

        internal static string NormalizeTunnelMode(string mode)
        {
            if (string.Equals(mode, "Relay", StringComparison.OrdinalIgnoreCase)) return "Relay";
            if (string.Equals(mode, "Local", StringComparison.OrdinalIgnoreCase)) return "Local";
            return "Auto";
        }

        internal static int PickConnectedPort(PortSnapshot s8080, PortSnapshot s18080, int preferredPort)
        {
            bool ok80 = s8080 != null && s8080.Online;
            bool ok180 = s18080 != null && s18080.Online;
            if (preferredPort == 18080)
            {
                if (ok180) return 18080;
                if (ok80) return 8080;
                return 0;
            }
            if (ok80) return 8080;
            if (ok180) return 18080;
            return 0;
        }

        private async void HandleStartSilentTunnel()
        {
            bool hasActiveInference =
                (_last8080 != null && _last8080.ActiveRequests > 0) ||
                (_last18080 != null && _last18080.ActiveRequests > 0);
            if (hasActiveInference)
            {
                if (!Visible || WindowState == FormWindowState.Minimized)
                {
                    RestoreFromTray();
                }
                bool confirmed = SoftDialog.Confirm(
                    this,
                    "重连隧道确认",
                    "当前有正在生成的推理会话，重连隧道会中断本轮输出，是否继续？",
                    "继续重连",
                    "取消",
                    SoftDialogTone.Danger);
                if (!confirmed) return;
            }
            await StartSilentTunnelAndWaitAsync(30);
        }

        private async Task<bool> StartSilentTunnelAndWaitAsync(int waitSeconds, int targetPort = 8080)
        {
            if (_startingTunnel)
            {
                AppendAppLog("● 正在等待隧道连通，请稍候...", LogFormatter.ColWarn);
                return false;
            }
            _startingTunnel = true;
            _btnStartTunnel.Enabled = false;
            try
            {
                string mode = NormalizeTunnelMode(_tunnelMode);
                string relay = (_relayServer ?? "").Trim();
                bool hasRelay = TaskRunner.IsSafeSshTarget(relay);

                RelayProbeResult relayFast = null;
                RelayProbeResult relayFull = null;
                LocalColabProbeResult localProbe = null;

                if (string.Equals(mode, "Auto", StringComparison.OrdinalIgnoreCase))
                {
                    if (hasRelay)
                    {
                        AppendAppLog(string.Format("▸ [智能隧道] 正在并发探测本机 Colab GPU 会话与中转服务器 ({0}) 状态...", relay), LogFormatter.ColInfo);
                        Task<LocalColabProbeResult> tLocal = TaskRunner.ProbeLocalColabSessionsAsync();
                        Task<RelayProbeResult> tRelay = TaskRunner.ProbeRelayStatusFastAsync(relay, true, 6000);
                        await Task.WhenAll(tLocal, tRelay);
                        localProbe = tLocal.Result;
                        relayFast = tRelay.Result;
                        if ((!localProbe.QuerySucceeded || !localProbe.HasGpuSession) &&
                            relayFast != null && relayFast.SshReachable &&
                            !relayFast.HttpOnline && !relayFast.TunnelAlive && !relayFast.TaskRunning)
                        {
                            AppendAppLog(string.Format("▸ [智能隧道] 本机未检测到可用 GPU，正在通过中转服务器 ({0}) 核验云端状态...", relay), LogFormatter.ColInfo);
                            relayFull = await TaskRunner.ProbeRelayAsync(relay, false, 22000);
                        }
                    }
                    else
                    {
                        AppendAppLog("▸ [智能隧道] 正在探测本机 Colab GPU 会话...", LogFormatter.ColInfo);
                        localProbe = await TaskRunner.ProbeLocalColabSessionsAsync();
                    }
                }
                else if (string.Equals(mode, "Relay", StringComparison.OrdinalIgnoreCase) && hasRelay)
                {
                    AppendAppLog(string.Format("▸ [服务器桥接: {0}] 正在核验远端隧道状态...", relay), LogFormatter.ColInfo);
                    relayFast = await TaskRunner.ProbeRelayStatusFastAsync(relay, true, 6000);
                    if (relayFast == null || (!relayFast.HttpOnline && !relayFast.TunnelAlive && !relayFast.TaskRunning))
                    {
                        relayFull = await TaskRunner.ProbeRelayAsync(relay, false, 22000);
                    }
                }
                else if (string.Equals(mode, "Local", StringComparison.OrdinalIgnoreCase) && hasRelay)
                {
                    relayFast = await TaskRunner.ProbeRelayStatusFastAsync(relay, true, 4500);
                }

                TunnelRouteAction route = TaskRunner.DecideTunnelRoute(mode, relay, relayFast, localProbe, relayFull);
                if (route == TunnelRouteAction.ConfigMissing)
                {
                    AppendAppLog("▲ 当前设为「强制服务器桥接」但未配置中转服务器，请先点击「更多工具 ▾ -> 配置中转服务器与隧道模式...」。", LogFormatter.ColWarn);
                    return false;
                }
                if (route == TunnelRouteAction.WaitRelayTask)
                {
                    string runningTask = "";
                    if (relayFast != null && !string.IsNullOrEmpty(relayFast.TaskName)) runningTask = relayFast.TaskName;
                    else if (relayFull != null && !string.IsNullOrEmpty(relayFull.TaskName)) runningTask = relayFull.TaskName;
                    if (string.IsNullOrEmpty(runningTask)) runningTask = "云端任务";
                    AppendAppLog(
                        string.Format("▲ 中转服务器 ({0}) 正在执行任务「{1}」，为防与手机/服务器抢连已暂缓，完成后再点即可自动桥接。", relay, runningTask),
                        LogFormatter.ColWarn);
                    return false;
                }
                if (route == TunnelRouteAction.NoActiveGpu)
                {
                    AppendAppLog("▲ 云端当前无运行中 GPU 实例，请先点击「开机部署」或在手机 Telegram 抢卡（为防误建纯 CPU 实例已取消连接）。", LogFormatter.ColWarn);
                    return false;
                }

                string channelLabel;
                if (route == TunnelRouteAction.UseRelayExisting || route == TunnelRouteAction.UseRelayStartRemote)
                {
                    channelLabel = string.Format("[服务器桥接: {0}]", relay);
                    await TaskRunner.StopTunnelScopeAsync("all", null, CancellationToken.None);
                    if (route == TunnelRouteAction.UseRelayStartRemote)
                    {
                        AppendAppLog(string.Format("▸ {0} 远端隧道未启动，正在自动触发服务器重连 Colab 隧道...", channelLabel), LogFormatter.ColInfo);
                        bool triggered = await TaskRunner.TriggerRelayRemoteTunnelAsync(relay);
                        if (!triggered)
                        {
                            AppendAppLog(string.Format("▲ {0} 触发远端 /api/tunnel 未返回成功，将继续尝试桥接并等待连通。", channelLabel), LogFormatter.ColWarn);
                        }
                    }
                    else if (relayFast != null && !relayFast.HttpOnline && relayFast.TunnelAlive)
                    {
                        AppendAppLog(string.Format("▸ {0} 检测到服务器隧道正在建连过渡中，直接复用桥接并等待就绪（零互踢）...", channelLabel), LogFormatter.ColInfo);
                    }
                    else
                    {
                        AppendAppLog(string.Format("▸ {0} 检测到服务器隧道已在线，优先复用桥接（零互踢）...", channelLabel), LogFormatter.ColInfo);
                    }
                    if (!TaskRunner.StartDetachedBridgeTunnel(relay, LogFromWorker))
                    {
                        return false;
                    }
                    _activeTunnelChannel = "Relay";
                    UpdateChannelBadge();
                }
                else
                {
                    channelLabel = "[本机直连]";
                    bool shouldReleaseRemote = hasRelay &&
                        (relayFast == null || relayFast.HttpOnline || relayFast.TunnelAlive);
                    if (shouldReleaseRemote)
                    {
                        AppendAppLog(string.Format("▸ [本机直连] 检测到中转服务器 ({0}) 隧道可能在线，先通知其释放以防双端互踢...", relay), LogFormatter.ColInfo);
                        bool released = await TaskRunner.ReleaseRelayRemoteTunnelAsync(relay);
                        if (released)
                        {
                            AppendAppLog(string.Format("✓ [本机直连] 中转服务器 ({0}) 已释放隧道，正在优先切回电脑端直连...", relay), LogFormatter.ColSuccess);
                        }
                        else
                        {
                            AppendAppLog(string.Format("▲ [本机直连] 未能自动释放服务器 ({0}) 隧道，将继续启动本机直连（如出现断连请手动释放）。", relay), LogFormatter.ColWarn);
                        }
                    }
                    await TaskRunner.StopTunnelScopeAsync("bridge", null, CancellationToken.None);
                    AppendAppLog("▸ [本机直连] 正在后台静默启动 / 接管本地隧道（自动适配 [?] 孤儿 GPU，无黑窗）...", LogFormatter.ColInfo);
                    TaskRunner.StartDetachedSilentTunnel(LogFromWorker);
                    _activeTunnelChannel = "Local";
                    UpdateChannelBadge();
                }

                int totalWait = route == TunnelRouteAction.UseRelayStartRemote ? Math.Max(waitSeconds, 35) : waitSeconds;
                for (int i = 1; i <= totalWait; i++)
                {
                    await Task.Delay(1000);
                    Task<PortSnapshot> t80 = _monitor.PollPortAsync(8080);
                    Task<PortSnapshot> t180 = _monitor.PollPortAsync(18080);
                    await Task.WhenAll(t80, t180);

                    PortSnapshot s80 = t80.Result;
                    PortSnapshot s180 = t180.Result;
                    int hitPort = PickConnectedPort(s80, s180, targetPort);
                    if (hitPort > 0)
                    {
                        _last8080 = s80;
                        _last18080 = s180;
                        PortSnapshot primarySnap = (hitPort == 18080) ? s180 : s80;
                        PortSnapshot otherSnap = (hitPort == 18080) ? s80 : s180;
                        int otherPort = (hitPort == 18080) ? 8080 : 18080;

                        string extra = (otherSnap != null && otherSnap.Online)
                            ? string.Format(" | 副通道 :{0}（{1} · {2}）同步在线", otherPort, otherSnap.Engine, otherSnap.ModelId)
                            : "";
                        AppendAppLog(
                            string.Format("✓ {0} 隧道已静默连通：127.0.0.1:{1}（{2} · {3}）{4}",
                                channelLabel, hitPort, primarySnap.Engine, primarySnap.ModelId, extra),
                            LogFormatter.ColSuccess);
                        if (hitPort == 18080 || (s180 != null && s180.Online))
                        {
                            _skip18080Polls = 0;
                        }
                        UpdateChannelBadge();
                        TriggerPortPoll();
                        TriggerCloudPoll(false);
                        return true;
                    }
                }
                AppendAppLog(string.Format("▲ {0} {1} 秒内 8080/18080 尚未连通，可点「更多工具 ▾ -> 读取最近隧道日志」查看原因。", channelLabel, totalWait), LogFormatter.ColWarn);
                UpdateChannelBadge();
                return false;
            }
            finally
            {
                _startingTunnel = false;
                if (!IsDisposed) _btnStartTunnel.Enabled = true;
            }
        }

        private async void HandleStopLocalTunnelOnly()
        {
            if (_taskRunning)
            {
                AppendAppLog("▲ 当前有任务正在运行，请稍候或先点「中止任务」。", LogFormatter.ColWarn);
                return;
            }
            await ExecuteManagedTask("仅停止本地隧道", delegate(CancellationToken ct)
            {
                return TaskRunner.StopLocalTunnelOnlyAsync(LogFromWorker, ct);
            });
            _activeTunnelChannel = "";
            UpdateChannelBadge();
            TriggerPortPoll();
        }

        private void SelectGpu(string gpu, bool logChange)
        {
            string normalized = "G4";
            if (string.Equals(gpu, "AUTO", StringComparison.OrdinalIgnoreCase)) normalized = "AUTO";
            else if (string.Equals(gpu, "A100", StringComparison.OrdinalIgnoreCase)) normalized = "A100";
            else if (string.Equals(gpu, "H100", StringComparison.OrdinalIgnoreCase)) normalized = "H100";

            bool changed = !string.Equals(_selectedGpu, normalized, StringComparison.OrdinalIgnoreCase);
            _selectedGpu = normalized;
            UpdateGpuMenuVisuals();
            SaveSettings();

            if (logChange && changed)
            {
                string label = _selectedGpu == "AUTO" ? "智能阶梯" : _selectedGpu;
                string desc = GetGpuDeployDescription(_selectedGpu);
                AppendAppLog(string.Format("● 已切换开机首选显卡：{0}（{1}）", label, desc), LogFormatter.ColInfo);
            }
        }

        private void UpdateGpuMenuVisuals()
        {
            if (_btnGpuSelect != null)
            {
                _btnGpuSelect.Text = _selectedGpu == "AUTO" ? "显卡: 智能" : string.Format("显卡: {0}", _selectedGpu);
            }
            if (_miGpuAuto != null) _miGpuAuto.Checked = (_selectedGpu == "AUTO");
            if (_miGpuG4 != null) _miGpuG4.Checked = (_selectedGpu == "G4");
            if (_miGpuA100 != null) _miGpuA100.Checked = (_selectedGpu == "A100");
            if (_miGpuH100 != null) _miGpuH100.Checked = (_selectedGpu == "H100");
        }

        private string GetGpuDeployDescription(string gpu)
        {
            if (gpu == "AUTO") return "优先抢 G4（Infernix NVFP4），连续 4 轮无货自动兜底 H100 → A100";
            if (gpu == "H100") return "SGLang + Cyber-Frost-35B-FP8 原生加速";
            if (gpu == "A100") return "llama.cpp + Cyber-Frost-35B-GGUF 自动适配 40G/80G";
            if (_cmbMode != null && _cmbMode.SelectedIndex == 1)
            {
                return "SGLang + Cyber-Frost-35B-NVFP4 + DFlash2 + Vision";
            }
            return "Infernix + Cyber-Frost-35B-NVFP4 + DFlash2 + Vision (658–778 tok/s)";
        }

        private string GetGpuShortLabel(string gpu)
        {
            if (gpu == "AUTO") return "G4 → H100 → A100 自动适配";
            if (gpu == "H100") return "SGLang FP8";
            if (gpu == "A100") return "llama.cpp Q8_0";
            if (_cmbMode != null && _cmbMode.SelectedIndex == 1)
            {
                return "SGLang NVFP4";
            }
            return "Infernix Cyber-Frost NVFP4";
        }

        private async void HandleDeployFast()
        {
            string gpu = _selectedGpu;
            bool isAuto = gpu == "AUTO";
            bool useSglangOnG4 = (_cmbMode != null && _cmbMode.SelectedIndex == 1);
            bool useInfernixCf = (gpu == "G4" || isAuto) && !useSglangOnG4;
            string titleTag = isAuto ? "智能阶梯" : gpu;
            string g4BackendTag = useInfernixCf ? "Infernix Cyber-Frost NVFP4" : "SGLang NVFP4";
            string hfHint = (useInfernixCf && !string.IsNullOrEmpty(_cyberFrostHfRepo))
                ? string.Format("\n已配置加速仓：{0}（约 2 分钟直拉免转换）", _cyberFrostHfRepo)
                : "";
            string dialogBody = isAuto
                ? string.Format("将优先抢占 G4（{0}），4 轮无货自动兜底 H100 / A100，就绪后静默连隧道。{1}\n若当前有正在生成的会话，重启服务会中断本轮输出。", g4BackendTag, hfHint)
                : string.Format("将自动分配 {0} 并部署 {1}，就绪后静默连接隧道并打开 OpenCode。{2}\n若当前有正在生成的会话，重启服务会中断本轮输出。",
                    gpu, GetGpuShortLabel(gpu), hfHint);

            bool confirmed = SoftDialog.Confirm(
                this,
                string.Format("开机部署 ({0}) 并启动 OpenCode", titleTag),
                dialogBody,
                "开始部署",
                "取消",
                SoftDialogTone.Deploy);
            if (!confirmed) return;

            string cliGpu = isAuto ? "auto" : gpu;
            string scriptPath = useInfernixCf ? AppPaths.StartCyberFrostInfernixPs1 : AppPaths.StartFastPs1;
            string scriptArgs = useInfernixCf
                ? string.Format("-Gpu {0} -AllowAllocate -SkipTunnel -SkipTest", cliGpu)
                : string.Format("-Gpu {0} -AllowAllocate -Mode single -SkipTunnel -SkipTest", cliGpu);
            int exitCode = await RunNamedScriptAsync(string.Format("开机部署 ({0})", titleTag), scriptPath, scriptArgs);
            if (exitCode == 0)
            {
                PortSnapshot snap = await _monitor.PollPortAsync(8080);
                bool ready = snap.Online;
                if (!ready)
                {
                    SetTaskBadge("● 4/4 连接静默隧道...", LogFormatter.ColInfo, Color.FromArgb(224, 242, 254));
                    AppendAppLog("▸ 云端已就绪，正在自动静默拉起本地 8080 隧道...", LogFormatter.ColInfo);
                    ready = await StartSilentTunnelAndWaitAsync(35, 8080);
                    if (ready)
                    {
                        SetTaskBadge("✓ 已就绪：开机部署", LogFormatter.ColSuccess, Color.FromArgb(220, 252, 231));
                    }
                }
                if (ready)
                {
                    TriggerPortPoll();
                    TriggerCloudPoll(false);
                    if (TaskRunner.IsOpenCodeRunning())
                    {
                        AppendAppLog("✓ OpenCode 桌面端已在运行，8080 模型已就绪可直接使用。", LogFormatter.ColSuccess);
                    }
                    else
                    {
                        AppendAppLog("▸ 正在自动打开 OpenCode 桌面端...", LogFormatter.ColInfo);
                        TaskRunner.LaunchOpenCode(LogFromWorker);
                    }
                    if (_trayIcon != null)
                    {
                        _trayIcon.ShowBalloonTip(4000, "开机部署完成", string.Format("{0} 与 8080 隧道已就绪，OpenCode 可直接使用。", gpu), ToolTipIcon.Info);
                    }
                }
            }
        }

        private async void HandleSwitchBackend()
        {
            int idx = _cmbMode.SelectedIndex;
            string modeLabel = _cmbMode.SelectedItem ?? "";
            string hfHint = (idx == 0 && !string.IsNullOrEmpty(_cyberFrostHfRepo))
                ? string.Format("\n已配置加速仓：{0}（直拉免转换）", _cyberFrostHfRepo)
                : "";
            bool confirmed = SoftDialog.Confirm(
                this,
                "切换云端后端",
                string.Format("将切换至「{0}」并重启云端推理服务。{1}\n本地 OpenCode 历史对话不受影响。", modeLabel, hfHint),
                "确认切换",
                "取消",
                SoftDialogTone.Primary);
            if (!confirmed) return;

            int exitCode;
            if (idx == 0)
            {
                exitCode = await RunNamedScriptAsync("切换至 Infernix Cyber-Frost 极速单跑", AppPaths.StartCyberFrostInfernixPs1, "-SkipAllocate -ForceStopBusy -SkipTunnel -SkipTest");
            }
            else if (idx == 1)
            {
                exitCode = await RunNamedScriptAsync("切换至 SGLang 极速单跑", AppPaths.StartFastPs1, "-Mode single -ForceStopBusy -SkipTunnel -SkipTest");
            }
            else if (idx == 2)
            {
                exitCode = await RunNamedScriptAsync("回退至 llama.cpp Q8_0 单跑", AppPaths.SwitchModePs1, "-Mode llama -ForceRestartLlama");
            }
            else if (idx == 3)
            {
                exitCode = await RunNamedScriptAsync("切换至 Infernix 极速单跑 (Heretic)", AppPaths.SwitchModePs1, "-Mode infernix");
            }
            else
            {
                exitCode = await RunNamedScriptAsync("切换至双模式共存", AppPaths.SwitchModePs1, "-Mode both");
            }

            if (exitCode == 0)
            {
                int checkPort = (idx == 3) ? 18080 : 8080;
                PortSnapshot snap = await _monitor.PollPortAsync(checkPort);
                if (!snap.Online)
                {
                    AppendAppLog(string.Format("▸ 后端切换完成，正在自动静默连通本地 {0} 隧道...", checkPort), LogFormatter.ColInfo);
                    await StartSilentTunnelAndWaitAsync(30, checkPort);
                }
            }
        }

        private void HandleConfigureRelay()
        {
            string newServer;
            string newMode;
            if (!RelayConfigDialog.Edit(this, _relayServer, _tunnelMode, out newServer, out newMode))
            {
                return;
            }
            _relayServer = newServer;
            _tunnelMode = NormalizeTunnelMode(newMode);
            SaveSettings();
            UpdateChannelBadge();
            string srvDesc = string.IsNullOrEmpty(_relayServer) ? "未配置（仅本机直连）" : _relayServer;
            AppendAppLog(string.Format("✓ 已保存中转与隧道配置：服务器={0} | 模式={1}", srvDesc, _tunnelMode), LogFormatter.ColSuccess);
        }

        private async void HandleHandoverTunnelToRelay()
        {
            if (_taskRunning || _startingTunnel)
            {
                AppendAppLog("▲ 当前有任务或隧道操作正在进行，请稍候。", LogFormatter.ColWarn);
                return;
            }
            string relay = (_relayServer ?? "").Trim();
            if (!TaskRunner.IsSafeSshTarget(relay))
            {
                AppendAppLog("▲ 尚未配置有效中转服务器，请先点击「更多工具 ▾ -> 配置中转服务器与隧道模式...」。", LogFormatter.ColWarn);
                HandleConfigureRelay();
                relay = (_relayServer ?? "").Trim();
                if (!TaskRunner.IsSafeSshTarget(relay)) return;
            }

            bool hasActiveInference =
                (_last8080 != null && _last8080.ActiveRequests > 0) ||
                (_last18080 != null && _last18080.ActiveRequests > 0);
            string extraWarn = hasActiveInference ? "\n\n注意：当前存在活跃推理会话，交接会中断本轮输出。" : "";
            bool confirmed = SoftDialog.Confirm(
                this,
                "交接隧道给服务器 24h 保活",
                string.Format(
                    "将停止本机直连隧道，并立即由中转服务器 ({0}) 接管 Colab SSH 隧道持续保活，防止关电脑后云端 GPU 因空闲被回收。{1}\n\n下次重新打开电脑点「静默启动 / 重连隧道」会自动切回电脑直连。",
                    relay, extraWarn),
                "立即交接保活",
                "取消",
                SoftDialogTone.Primary);
            if (!confirmed) return;

            _startingTunnel = true;
            _btnStartTunnel.Enabled = false;
            try
            {
                AppendAppLog(string.Format("▸ [服务器保活] 正在停止本机隧道并交接给 {0} 24h 接管...", relay), LogFormatter.ColInfo);
                await TaskRunner.StopTunnelScopeAsync("all", null, CancellationToken.None);
                _activeTunnelChannel = "";
                UpdateChannelBadge();

                bool ok = await TaskRunner.TriggerRelayRemoteTunnelAsync(relay);
                if (!ok)
                {
                    AppendAppLog(string.Format("✕ [服务器保活] 通知 {0} 接管隧道失败，请检查服务器服务状态或在手机 Telegram 点「接管隧道」。", relay), LogFormatter.ColError);
                    return;
                }

                for (int i = 1; i <= 15; i++)
                {
                    await Task.Delay(1500);
                    RelayProbeResult pr = await TaskRunner.ProbeRelayAsync(relay, true, 6000);
                    if (pr != null && pr.HttpOnline)
                    {
                        AppendAppLog(string.Format("✓ [服务器保活] {0} 已成功接管 Colab 隧道（{1}）！现在可放心关闭电脑，下次开机点「静默启动 / 重连隧道」即可自动切回直连。", relay, string.IsNullOrEmpty(pr.ModelId) ? "8080 在线" : pr.ModelId), LogFormatter.ColSuccess);
                        TriggerPortPoll();
                        return;
                    }
                }
                AppendAppLog(string.Format("● [服务器保活] 已向 {0} 下发接管指令，稍后可在手机 Telegram 点「刷新状态」确认绿灯。", relay), LogFormatter.ColInfo);
                TriggerPortPoll();
            }
            finally
            {
                _startingTunnel = false;
                if (!IsDisposed) _btnStartTunnel.Enabled = true;
            }
        }

        private void HandleOpenRelayWebPanel()
        {
            if (TaskRunner.IsLocalTcpPortListening(8787, 200))
            {
                try
                {
                    Process.Start(new ProcessStartInfo("http://127.0.0.1:8787") { UseShellExecute = true });
                    AppendAppLog("▸ 已打开服务器中转面板：http://127.0.0.1:8787", LogFormatter.ColInfo);
                }
                catch (Exception ex)
                {
                    AppendAppLog("✕ 打开浏览器失败：" + ex.Message, LogFormatter.ColError);
                }
            }
            else
            {
                AppendAppLog("▲ 本地 127.0.0.1:8787 尚未桥接在线，请先点击「静默启动 / 重连隧道」连通服务器桥接。", LogFormatter.ColWarn);
            }
        }

        private void HandleConfigureHfRepo()
        {
            string newRepo;
            string newToken;
            if (!HfConfigDialog.Edit(this, _cyberFrostHfRepo, _cyberFrostHfToken, out newRepo, out newToken))
            {
                return;
            }
            _cyberFrostHfRepo = newRepo;
            _cyberFrostHfToken = newToken;
            SaveSettings();
            if (string.IsNullOrEmpty(_cyberFrostHfRepo))
            {
                AppendAppLog("● 已清空 Cyber-Frost 私有 HF 加速仓配置（后续新机将走自动下载转换模式）。", LogFormatter.ColInfo);
            }
            else
            {
                string tokTag = string.IsNullOrEmpty(_cyberFrostHfToken) ? "未填 Token（仅限公开仓）" : "已保存 Token";
                AppendAppLog(string.Format("✓ 已保存 Cyber-Frost 加速仓：{0}（{1}）", _cyberFrostHfRepo, tokTag), LogFormatter.ColSuccess);
            }
        }

        private async void HandlePushHfArtifacts()
        {
            if (_taskRunning)
            {
                AppendAppLog("▲ 已有任务在运行中，请等待完成或点击「中止任务」。", LogFormatter.ColWarn);
                return;
            }
            if (string.IsNullOrEmpty(_cyberFrostHfRepo) || string.IsNullOrEmpty(_cyberFrostHfToken))
            {
                HandleConfigureHfRepo();
                if (string.IsNullOrEmpty(_cyberFrostHfRepo) || string.IsNullOrEmpty(_cyberFrostHfToken))
                {
                    AppendAppLog("▲ 未填写目标 HF 仓库 ID 或写入 Token，已取消推送。", LogFormatter.ColWarn);
                    return;
                }
            }
            bool confirmed = SoftDialog.Confirm(
                this,
                "推送云端转换产物到私有 HF 仓",
                string.Format("将把当前云端 G4 上已转换的 .infernix + .ngram 权重上传至私有仓库：\n{0}\n\n上传在云端后台执行，不会中断当前运行中的推理服务与本地 8080 隧道。", _cyberFrostHfRepo),
                "开始推送",
                "取消",
                SoftDialogTone.Primary);
            if (!confirmed) return;

            await RunNamedScriptAsync("推送转换产物至私有 HF 仓", AppPaths.PushCyberFrostHfPs1, "");
        }

        private async void HandleSyncGDrive()
        {
            if (_taskRunning)
            {
                AppendAppLog("▲ 已有任务在运行中，请等待完成或点击「中止任务」。", LogFormatter.ColWarn);
                return;
            }
            bool confirmed = SoftDialog.Confirm(
                this,
                "增量同步云端模型到 Google Drive",
                "将把当前云端 G4 上已转换的模型权重、预编译包与分词器增量补传至 Google Drive（gdrive:Colab-Models）。\n\n同步期间不会中断当前运行中的推理服务与本地 8080 隧道，完成后自动清除云端临时 rclone 凭据。",
                "开始同步",
                "取消",
                SoftDialogTone.Primary);
            if (!confirmed) return;

            await RunNamedScriptAsync("增量同步模型至 Google Drive", AppPaths.SyncGDrivePs1, "");
        }

        private void HandleReauthGDrive()
        {
            if (!File.Exists(AppPaths.SyncGDrivePs1))
            {
                AppendAppLog("✕ 找不到脚本文件：" + AppPaths.SyncGDrivePs1, LogFormatter.ColError);
                return;
            }
            try
            {
                string relay = (_relayServer ?? "").Trim();
                bool syncRelay = TaskRunner.IsSafeSshTarget(relay);
                string extraRelay = syncRelay ? string.Format(" -RelayServer \"{0}\"", relay) : "";
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = "powershell.exe";
                psi.Arguments = string.Format("-NoLogo -NoExit -NoProfile -ExecutionPolicy Bypass -File \"{0}\" -Reauth{1}", AppPaths.SyncGDrivePs1, extraRelay);
                psi.WorkingDirectory = Directory.Exists(AppPaths.ToolDir) ? AppPaths.ToolDir : AppPaths.UserProfile;
                psi.UseShellExecute = true;
                Process.Start(psi);
                if (syncRelay)
                {
                    AppendAppLog(string.Format("▸ 已打开交互终端执行 Google Drive OAuth 授权续期（完成后自动同步凭据至中转服务器 {0}）。", relay), LogFormatter.ColInfo);
                }
                else
                {
                    AppendAppLog("▸ 已打开交互终端执行 Google Drive OAuth 授权续期（sync-models-to-gdrive.ps1 -Reauth），请在浏览器完成确认。", LogFormatter.ColInfo);
                }
            }
            catch (Exception ex)
            {
                AppendAppLog("✕ 拉起 OAuth 续期终端失败：" + ex.Message, LogFormatter.ColError);
            }
        }

        private async Task<RelayProbeResult> RunRelayRemoteTaskAndStreamAsync(
            string relay,
            string apiPath,
            string jsonBody,
            int maxWaitSeconds,
            int pollIntervalMs,
            CancellationToken ct)
        {
            RelayActionResult trigger = await TaskRunner.TriggerRelayRemoteActionAsync(relay, apiPath, jsonBody, 15000);
            if (!trigger.Ok)
            {
                string reason = string.IsNullOrEmpty(trigger.Message) ? ("HTTP " + trigger.StatusCode) : trigger.Message;
                LogFromWorker(string.Format("[错误] 中转服务器 ({0}) 触发 {1} 失败：{2}", relay, apiPath, reason), true);
                return null;
            }

            string via = trigger.ViaLocalLoopback ? "本地 8787 环回" : "SSH 免交互通道";
            LogFromWorker(string.Format("[中转: {0}] 已通过{1}触发 {2}，开始同步远端任务日志...", relay, via, apiPath), false);

            int logCursor = 0;
            bool sawRunning = false;
            RelayProbeResult lastStatus = null;
            DateTime deadline = DateTime.UtcNow.AddSeconds(Math.Max(15, maxWaitSeconds));
            int round = 0;

            while (DateTime.UtcNow < deadline)
            {
                try
                {
                    await Task.Delay(pollIntervalMs, ct);
                }
                catch (OperationCanceledException)
                {
                    LogFromWorker(string.Format("[告警] 已停止本机日志跟随（中转服务器 {0} 的远端任务如未结束将继续运行）。", relay), true);
                    return lastStatus;
                }

                round++;
                RelayProbeResult st = await TaskRunner.ProbeRelayStatusFastAsync(relay, true, 9000);
                if (st != null && st.ApiReachable)
                {
                    lastStatus = st;
                    List<string> newLogs = TaskRunner.ExtractIncrementalLogs(st.Logs, ref logCursor);
                    for (int i = 0; i < newLogs.Count; i++)
                    {
                        LogFromWorker("[远端] " + newLogs[i], false);
                    }
                    if (st.TaskRunning)
                    {
                        sawRunning = true;
                    }
                    else if (sawRunning || round >= 2)
                    {
                        return st;
                    }
                }
            }

            LogFromWorker(string.Format("[告警] 等待中转服务器 ({0}) {1} 完成超时（{2}s）。", relay, apiPath, maxWaitSeconds), true);
            return lastStatus;
        }

        private async void HandleStartViaRelay()
        {
            if (_taskRunning)
            {
                AppendAppLog("▲ 已有任务在运行中，请等待完成或点击「中止任务」。", LogFormatter.ColWarn);
                return;
            }
            string relay = (_relayServer ?? "").Trim();
            if (!TaskRunner.IsSafeSshTarget(relay))
            {
                HandleConfigureRelay();
                relay = (_relayServer ?? "").Trim();
                if (!TaskRunner.IsSafeSshTarget(relay))
                {
                    AppendAppLog("▲ 未配置有效中转服务器，已取消远端抢卡。", LogFormatter.ColWarn);
                    return;
                }
            }

            string gpu = string.IsNullOrEmpty(_selectedGpu) ? "G4" : _selectedGpu;
            bool isAuto = string.Equals(gpu, "AUTO", StringComparison.OrdinalIgnoreCase);
            string reqGpu = isAuto ? "auto" : gpu;
            string gpuDesc = isAuto ? "智能阶梯 (G4 → H100 → A100)" : gpu;

            bool confirmed = SoftDialog.Confirm(
                this,
                "通过中转服务器一键抢卡",
                string.Format(
                    "目标中转服务器：{0}\n首选显卡策略：{1}\n\n将由中转服务器在云端抢卡、按卡型自动分派部署并拉通远端隧道；完成后本机自动静默建立服务器桥接并按需启动 OpenCode。",
                    relay, gpuDesc),
                "立即远端抢卡",
                "取消",
                SoftDialogTone.Deploy);
            if (!confirmed) return;

            string payload = string.Format("{{\"gpu\":\"{0}\"}}", reqGpu);
            int code = await ExecuteManagedTask(string.Format("中转抢卡 ({0} @ {1})", gpu, relay), async delegate(CancellationToken ct)
            {
                RelayProbeResult finalSt = await RunRelayRemoteTaskAndStreamAsync(relay, "/api/start", payload, 900, 3000, ct);
                if (ct.IsCancellationRequested) return -1;
                if (finalSt == null) return 1;
                if (!finalSt.HttpOnline)
                {
                    await Task.Delay(2000, ct);
                    RelayProbeResult retrySt = await TaskRunner.ProbeRelayStatusFastAsync(relay, true, 9000);
                    if (retrySt != null && retrySt.ApiReachable) finalSt = retrySt;
                }
                if (finalSt != null && finalSt.HttpOnline)
                {
                    LogFromWorker(string.Format("[成功] 中转服务器 ({0}) 抢卡部署与远端隧道均已就绪。", relay), false);
                    return 0;
                }
                LogFromWorker(string.Format("[告警] 远端抢卡任务已结束，但服务器推理端口尚未在线，请检查上方远端日志。"), true);
                return 1;
            });

            if (code == 0)
            {
                SetTaskBadge("● 4/4 连接静默桥接...", LogFormatter.ColInfo, Color.FromArgb(224, 242, 254));
                AppendAppLog(string.Format("▸ 中转服务器 ({0}) 已就绪，正在自动建立本机静默桥接...", relay), LogFormatter.ColInfo);
                bool ready = await StartSilentTunnelAndWaitAsync(35, 8080);
                if (ready)
                {
                    SetTaskBadge("✓ 已就绪：中转桥接", LogFormatter.ColSuccess, Color.FromArgb(220, 252, 231));
                    TriggerPortPoll();
                    TriggerCloudPoll(false);
                    if (TaskRunner.IsOpenCodeRunning())
                    {
                        AppendAppLog("✓ OpenCode 桌面端已在运行，8080 模型已就绪可直接使用。", LogFormatter.ColSuccess);
                    }
                    else
                    {
                        AppendAppLog("▸ 正在自动打开 OpenCode 桌面端...", LogFormatter.ColInfo);
                        TaskRunner.LaunchOpenCode(LogFromWorker);
                    }
                    if (_trayIcon != null)
                    {
                        _trayIcon.ShowBalloonTip(4000, "中转抢卡完成", string.Format("已通过 {0} 桥接就绪（{1}），OpenCode 可直接使用。", relay, gpu), ToolTipIcon.Info);
                    }
                }
            }
            else
            {
                TriggerPortPoll();
                TriggerCloudPoll(false);
            }
        }

        private async void HandleStopAllCloud()
        {
            string relay = (_relayServer ?? "").Trim();
            StopCloudStrategy strategy = TaskRunner.DecideStopCloudStrategy(
                IsBridgeChannelActive(),
                TaskRunner.IsLocalTcpPortListening(8787, 120),
                relay);

            string detailMsg = strategy == StopCloudStrategy.RelayFirst
                ? string.Format("将联动中转服务器 ({0}) 与本机停止全部隧道，并销毁云端全部 Colab 实例，彻底停止计费。\n未保存的云端临时状态将被释放。", relay)
                : "将停止本地隧道并销毁云端全部 Colab 实例，彻底停止计费。\n未保存的云端临时状态将被释放。";

            bool confirmed = SoftDialog.Confirm(
                this,
                "收工停卡",
                detailMsg,
                "确认停卡",
                "取消",
                SoftDialogTone.Danger);
            if (!confirmed) return;

            await ExecuteManagedTask("收工停卡防扣点", async delegate(CancellationToken ct)
            {
                if (strategy == StopCloudStrategy.RelayFirst)
                {
                    RelayProbeResult stopRes = await RunRelayRemoteTaskAndStreamAsync(relay, "/api/stop", "{}", 90, 1500, ct);
                    await TaskRunner.StopTunnelScopeAsync("all", LogFromWorker, ct);
                    if (stopRes != null && !stopRes.TaskRunning)
                    {
                        return 0;
                    }
                    if (ct.IsCancellationRequested) return -1;
                    LogFromWorker(string.Format("[告警] 中转服务器 ({0}) 停卡未返回完成态，尝试本机 stop-colab-llm.ps1 兜底...", relay), true);
                    return await TaskRunner.RunPowerShellFileAsync(AppPaths.StopPs1, "", LogFromWorker, null, ct);
                }

                int localCode = await TaskRunner.RunPowerShellFileAsync(AppPaths.StopPs1, "", LogFromWorker, null, ct);
                if (localCode == 0 || strategy != StopCloudStrategy.LocalWithRelayFallback || ct.IsCancellationRequested)
                {
                    return localCode;
                }

                LogFromWorker(string.Format("[告警] 本机直连停卡失败 (exit={0})，自动回退通过中转服务器 ({1}) 兜底停卡防扣点...", localCode, relay), true);
                RelayProbeResult fbRes = await RunRelayRemoteTaskAndStreamAsync(relay, "/api/stop", "{}", 90, 1500, ct);
                await TaskRunner.StopTunnelScopeAsync("all", LogFromWorker, ct);
                return (fbRes != null && !fbRes.TaskRunning) ? 0 : localCode;
            });
            _activeTunnelChannel = "";
            UpdateChannelBadge();
            TriggerPortPoll();
            TriggerCloudPoll(true);
        }

        private async void RunNamedScript(string title, string scriptPath, string args)
        {
            await RunNamedScriptAsync(title, scriptPath, args);
        }

        private async Task<int> RunNamedScriptAsync(string title, string scriptPath, string args)
        {
            if (!File.Exists(scriptPath))
            {
                AppendAppLog("✕ 找不到脚本文件：" + scriptPath, LogFormatter.ColError);
                return -1;
            }
            int code = await ExecuteManagedTask(title, delegate(CancellationToken ct)
            {
                return TaskRunner.RunPowerShellFileAsync(scriptPath, args, LogFromWorker, null, ct);
            });
            TriggerPortPoll();
            TriggerCloudPoll(false);
            return code;
        }

        private async Task<int> ExecuteManagedTask(string title, Func<CancellationToken, Task<int>> action)
        {
            if (_taskRunning)
            {
                AppendAppLog("▲ 已有任务在运行中，请等待完成或点击「中止任务」。", LogFormatter.ColWarn);
                return -2;
            }

            _taskRunning = true;
            _taskIsDeploy = title.StartsWith("开机部署", StringComparison.Ordinal);
            _taskStartedUtc = DateTime.UtcNow;
            _taskStageText = _taskIsDeploy ? "1/4 检查与抢卡" : ("正在执行：" + title);
            _taskCts = new CancellationTokenSource();
            SetActionButtonsEnabled(false);
            _btnCancelTask.Enabled = true;
            UpdateRunningTaskBadge();
            _taskClockTimer.Start();
            AppendAppLog("▸ 开始执行：" + title + "...", LogFormatter.ColInfo);

            int code = -1;
            try
            {
                code = await action(_taskCts.Token);
                TimeSpan spent = DateTime.UtcNow - _taskStartedUtc;
                string spentStr = string.Format("{0:D2}:{1:D2}", (int)spent.TotalMinutes, spent.Seconds);
                if (code == 0)
                {
                    AppendAppLog(string.Format("✓ {0} 已完成（耗时 {1}）。", title, spentStr), LogFormatter.ColSuccess);
                    SetTaskBadge(string.Format("✓ 完成：{0} · {1}", title, spentStr), LogFormatter.ColSuccess, Color.FromArgb(220, 252, 231));
                }
                else
                {
                    AppendAppLog(string.Format("▲ {0} 结束（退出码 {1}，耗时 {2}），可勾选「详细日志」查看原因。", title, code, spentStr), LogFormatter.ColWarn);
                    SetTaskBadge(string.Format("▲ 异常结束：{0} · {1}", title, spentStr), LogFormatter.ColWarn, Color.FromArgb(254, 243, 199));
                }
            }
            catch (Exception ex)
            {
                AppendAppLog("✕ 执行异常：" + ex.Message, LogFormatter.ColError);
                SetTaskBadge("✕ 失败：" + title, LogFormatter.ColError, Color.FromArgb(254, 226, 226));
            }
            finally
            {
                _taskClockTimer.Stop();
                if (_taskCts != null)
                {
                    _taskCts.Dispose();
                    _taskCts = null;
                }
                _taskRunning = false;
                _taskIsDeploy = false;
                if (!IsDisposed)
                {
                    SetActionButtonsEnabled(true);
                    _btnCancelTask.Enabled = false;
                }
            }
            return code;
        }

        private void CancelCurrentTask()
        {
            if (_taskCts != null && !_taskCts.IsCancellationRequested)
            {
                AppendAppLog("▲ 正在中止当前任务...", LogFormatter.ColWarn);
                _taskCts.Cancel();
            }
        }

        private void SetActionButtonsEnabled(bool enabled)
        {
            _btnHealth.Enabled = enabled;
            _btnBenchmark.Enabled = enabled;
            _btnDeployFast.Enabled = enabled;
            _btnSwitchMode.Enabled = enabled;
            _btnStopAll.Enabled = enabled;
            if (_btnGpuSelect != null) _btnGpuSelect.Enabled = enabled;
            if (_cmbMode != null) _cmbMode.Enabled = enabled;
            if (_miGDriveStatus != null) _miGDriveStatus.Enabled = enabled;
            if (_miGDriveSync != null) _miGDriveSync.Enabled = enabled;
            if (_miGDriveReauth != null) _miGDriveReauth.Enabled = enabled;
            if (_miRelayStart != null) _miRelayStart.Enabled = enabled;
            if (_miPushHf != null) _miPushHf.Enabled = enabled;
        }

        private static bool IsPidFileProcessAlive(string pidFilePath)
        {
            if (string.IsNullOrEmpty(pidFilePath) || !File.Exists(pidFilePath)) return false;
            try
            {
                string raw = File.ReadAllText(pidFilePath, Encoding.UTF8).Trim();
                int pid;
                if (int.TryParse(raw, out pid) && pid > 0)
                {
                    using (Process p = Process.GetProcessById(pid))
                    {
                        if (!p.HasExited) return true;
                    }
                }
            }
            catch
            {
            }
            return false;
        }

        internal static string ResolveChannelBadgeText(
            string activeChannel,
            bool bridgePidAlive,
            bool tunnelPidAlive,
            bool anyPortOnline,
            string relayServer,
            out string channelKind)
        {
            string relay = (relayServer ?? "").Trim();
            if (bridgePidAlive || (string.Equals(activeChannel, "Relay", StringComparison.OrdinalIgnoreCase) && anyPortOnline))
            {
                channelKind = "Relay";
                return string.IsNullOrEmpty(relay) ? "通道: 桥接" : ("通道: 桥接 " + Shorten(relay, 18));
            }
            if (tunnelPidAlive || (string.Equals(activeChannel, "Local", StringComparison.OrdinalIgnoreCase) && anyPortOnline) || anyPortOnline)
            {
                channelKind = "Local";
                return "通道: 本机直连";
            }
            channelKind = "None";
            return "通道: 未连";
        }

        private void UpdateChannelBadge()
        {
            if (_lblChannelPill == null || _lblChannelPill.IsDisposed) return;
            bool bridgeAlive = IsPidFileProcessAlive(AppPaths.BridgePidFile);
            bool tunnelAlive = IsPidFileProcessAlive(Path.Combine(AppPaths.ToolDir, "tunnel.pid"));
            bool anyOnline = (_last8080 != null && _last8080.Online) || (_last18080 != null && _last18080.Online);

            string kind;
            string text = ResolveChannelBadgeText(_activeTunnelChannel, bridgeAlive, tunnelAlive, anyOnline, _relayServer, out kind);
            if (_lblChannelPill.Text != text)
            {
                _lblChannelPill.Text = text;
            }
            if (kind == "Relay")
            {
                _lblChannelPill.ForeColor = UiTheme.ActiveText;
                _lblChannelPill.BackColor = UiTheme.BlueTint;
            }
            else if (kind == "Local")
            {
                _lblChannelPill.ForeColor = UiTheme.GreenText;
                _lblChannelPill.BackColor = UiTheme.GreenTint;
            }
            else
            {
                _lblChannelPill.ForeColor = TextSecondary;
                _lblChannelPill.BackColor = Color.FromArgb(239, 239, 242);
            }
        }

        private bool IsBridgeChannelActive()
        {
            if (string.Equals(_activeTunnelChannel, "Relay", StringComparison.OrdinalIgnoreCase)) return true;
            if (string.Equals(_activeTunnelChannel, "Local", StringComparison.OrdinalIgnoreCase)) return false;
            if (IsPidFileProcessAlive(AppPaths.BridgePidFile)) return true;
            if (IsPidFileProcessAlive(Path.Combine(AppPaths.ToolDir, "tunnel.pid"))) return false;
            return TaskRunner.IsLocalTcpPortListening(8787, 120);
        }

        private void ShowTunnelLogTail()
        {
            bool preferBridge = IsBridgeChannelActive();
            string primaryPath = preferBridge ? AppPaths.BridgeLog : AppPaths.TunnelLog;
            string primaryLabel = preferBridge ? "服务器桥接 · bridge.log" : "本机直连 · tunnel.log";
            string fallbackPath = preferBridge ? AppPaths.TunnelLog : AppPaths.BridgeLog;
            string fallbackLabel = preferBridge ? "本机直连 · tunnel.log" : "服务器桥接 · bridge.log";

            string chosenPath = null;
            string chosenLabel = null;
            if (File.Exists(primaryPath))
            {
                chosenPath = primaryPath;
                chosenLabel = primaryLabel;
            }
            else if (File.Exists(fallbackPath))
            {
                chosenPath = fallbackPath;
                chosenLabel = fallbackLabel;
            }

            if (string.IsNullOrEmpty(chosenPath))
            {
                AppendAppLog(string.Format("● 尚未生成隧道日志（{0}）。", primaryLabel), LogFormatter.ColMuted);
                return;
            }
            try
            {
                string[] lines = File.ReadAllLines(chosenPath, Encoding.UTF8);
                int start = Math.Max(0, lines.Length - 15);
                AppendAppLog(string.Format("▸ 最近 15 条隧道日志（{0}）：", chosenLabel), LogFormatter.ColInfo);
                for (int i = start; i < lines.Length; i++)
                {
                    if (!string.IsNullOrWhiteSpace(lines[i]))
                    {
                        AppendAppLog("   " + lines[i].Trim(), LogFormatter.ColMuted);
                    }
                }
            }
            catch (Exception ex)
            {
                AppendAppLog("✕ 读取隧道日志失败：" + ex.Message, LogFormatter.ColError);
            }
        }

        private void OpenFileOrFolder(string path)
        {
            try
            {
                if (File.Exists(path) || Directory.Exists(path))
                {
                    Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
                }
                else
                {
                    AppendAppLog("▲ 路径不存在：" + path, LogFormatter.ColWarn);
                }
            }
            catch (Exception ex)
            {
                AppendAppLog("✕ 打开失败：" + ex.Message, LogFormatter.ColError);
            }
        }

        private void LogFromWorker(string line, bool isErr)
        {
            if (IsDisposed) return;
            LogEntry entry = LogFormatter.FromScriptOutput(line, isErr);
            AddLogEntry(entry);
        }

        private void AppendAppLog(string message, Color color)
        {
            AddLogEntry(LogFormatter.FromAppMessage(message, color));
        }

        private void AddLogEntry(LogEntry entry)
        {
            if (IsDisposed || _txtLog == null || _txtLog.IsDisposed) return;
            if (InvokeRequired)
            {
                try { BeginInvoke(new Action<LogEntry>(AddLogEntry), entry); } catch { }
                return;
            }

            if (entry != null && !string.IsNullOrEmpty(entry.RawText))
            {
                UpdateDeployStageFromLine(entry.RawText);
            }

            _logHistory.Add(entry);
            if (_logHistory.Count > 1000)
            {
                _logHistory.RemoveRange(0, 200);
                RebuildLogView();
                return;
            }

            RenderSingleEntry(entry);
        }

        private void RenderSingleEntry(LogEntry entry)
        {
            bool verbose = _chkVerboseLog != null && _chkVerboseLog.Checked;
            if (verbose)
            {
                if (string.IsNullOrWhiteSpace(entry.RawText)) return;
                AppendRichLine(entry.Timestamp, entry.RawText, entry.RawColor);
            }
            else
            {
                if (!entry.ShowInConcise || string.IsNullOrWhiteSpace(entry.ConciseText)) return;
                AppendRichLine(entry.Timestamp, entry.ConciseText, entry.ConciseColor);
            }
        }

        private void RebuildLogView()
        {
            if (_txtLog == null || _txtLog.IsDisposed) return;
            _txtLog.SuspendLayout();
            _txtLog.Clear();
            _txtLog.Font = _chkVerboseLog.Checked
                ? new Font("Consolas", 9f)
                : new Font("Microsoft YaHei UI", 9.5f);
            for (int i = 0; i < _logHistory.Count; i++)
            {
                RenderSingleEntry(_logHistory[i]);
            }
            _txtLog.ResumeLayout();
            _txtLog.ScrollToCaret();
        }

        private void AppendRichLine(string time, string text, Color color)
        {
            _txtLog.SelectionStart = _txtLog.TextLength;
            _txtLog.SelectionLength = 0;
            _txtLog.SelectionColor = LogFormatter.ColMuted;
            _txtLog.AppendText(time + "   ");

            _txtLog.SelectionStart = _txtLog.TextLength;
            _txtLog.SelectionLength = 0;
            _txtLog.SelectionColor = color == LogFormatter.ColInfo ? UiTheme.ActiveText : color;
            _txtLog.AppendText(text + "\r\n");

            _txtLog.SelectionColor = TextPrimary;
            _txtLog.ScrollToCaret();
        }

        private static string Shorten(string s, int maxLen)
        {
            if (string.IsNullOrEmpty(s)) return "";
            if (s.Length <= maxLen) return s;
            return s.Substring(0, maxLen - 3) + "...";
        }

        internal static void ParseRelaySettingsFromLines(string[] lines, out bool hasRelayKey, ref string relayServer, ref string tunnelMode)
        {
            hasRelayKey = false;
            if (lines == null) return;
            for (int i = 0; i < lines.Length; i++)
            {
                string ln = lines[i] ?? "";
                if (ln.StartsWith("RelayServer=", StringComparison.Ordinal))
                {
                    hasRelayKey = true;
                    relayServer = ln.Substring("RelayServer=".Length).Trim();
                }
                else if (ln.StartsWith("TunnelMode=", StringComparison.Ordinal))
                {
                    tunnelMode = NormalizeTunnelMode(ln.Substring("TunnelMode=".Length).Trim());
                }
            }
        }

        private void LoadSettings()
        {
            _loadingSettings = true;
            try
            {
                bool hasRelayKey = false;
                if (File.Exists(AppPaths.SettingsFile))
                {
                    string[] lines = File.ReadAllLines(AppPaths.SettingsFile, Encoding.UTF8);
                    for (int i = 0; i < lines.Length; i++)
                    {
                        if (lines[i] == "SlowAlert=0") _chkSlowAlert.Checked = false;
                        if (lines[i] == "CloseToTray=0") _chkCloseToTray.Checked = false;
                        if (lines[i] == "VerboseLog=1") _chkVerboseLog.Checked = true;
                        if (lines[i].StartsWith("PreferredGpu=", StringComparison.Ordinal))
                        {
                            string val = lines[i].Substring("PreferredGpu=".Length).Trim().ToUpperInvariant();
                            if (val == "AUTO" || val == "G4" || val == "A100" || val == "H100")
                            {
                                _selectedGpu = val;
                            }
                        }
                        if (lines[i].StartsWith("CyberFrostHfRepo=", StringComparison.Ordinal))
                        {
                            _cyberFrostHfRepo = lines[i].Substring("CyberFrostHfRepo=".Length).Trim();
                        }
                        if (lines[i].StartsWith("CyberFrostHfToken=", StringComparison.Ordinal))
                        {
                            _cyberFrostHfToken = lines[i].Substring("CyberFrostHfToken=".Length).Trim();
                        }
                    }
                    ParseRelaySettingsFromLines(lines, out hasRelayKey, ref _relayServer, ref _tunnelMode);
                }

                if (!hasRelayKey)
                {
                    _relayServer = AppPaths.DetectDefaultRelayServerFromSshConfig();
                }
                _tunnelMode = NormalizeTunnelMode(_tunnelMode);
                UpdateGpuMenuVisuals();
            }
            catch
            {
            }
            finally
            {
                _loadingSettings = false;
            }
        }

        private void SaveSettings()
        {
            if (_loadingSettings) return;
            try
            {
                if (!Directory.Exists(AppPaths.ToolDir)) return;
                StringBuilder sb = new StringBuilder();
                sb.AppendFormat("SlowAlert={0}\r\n", _chkSlowAlert.Checked ? "1" : "0");
                sb.AppendFormat("CloseToTray={0}\r\n", _chkCloseToTray.Checked ? "1" : "0");
                sb.AppendFormat("VerboseLog={0}\r\n", _chkVerboseLog.Checked ? "1" : "0");
                sb.AppendFormat("PreferredGpu={0}\r\n", _selectedGpu);
                sb.AppendFormat("RelayServer={0}\r\n", _relayServer ?? "");
                sb.AppendFormat("TunnelMode={0}\r\n", NormalizeTunnelMode(_tunnelMode));
                if (!string.IsNullOrEmpty(_cyberFrostHfRepo))
                {
                    sb.AppendFormat("CyberFrostHfRepo={0}\r\n", _cyberFrostHfRepo);
                }
                if (!string.IsNullOrEmpty(_cyberFrostHfToken))
                {
                    sb.AppendFormat("CyberFrostHfToken={0}\r\n", _cyberFrostHfToken);
                }
                File.WriteAllText(AppPaths.SettingsFile, sb.ToString(), new UTF8Encoding(false));
            }
            catch
            {
            }
        }

        public void RestoreFromTray()
        {
            ShowInTaskbar = true;
            Show();
            if (WindowState == FormWindowState.Minimized)
            {
                WindowState = FormWindowState.Normal;
            }
            bool prevTop = TopMost;
            TopMost = true;
            Activate();
            BringToFront();
            TopMost = prevTop;
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (!_allowRealExit && _chkCloseToTray.Checked && e.CloseReason == CloseReason.UserClosing)
            {
                e.Cancel = true;
                Hide();
                ShowInTaskbar = false;
                if (!_shownMinimizeHint)
                {
                    _shownMinimizeHint = true;
                    _trayIcon.ShowBalloonTip(3000, "已最小化到托盘", "后台隧道继续运行，双击托盘图标可恢复。", ToolTipIcon.Info);
                }
                return;
            }
            base.OnFormClosing(e);
        }

        protected override void OnFormClosed(FormClosedEventArgs e)
        {
            _pollTimer.Stop();
            _pollTimer.Dispose();
            _cloudTimer.Stop();
            _cloudTimer.Dispose();
            _taskClockTimer.Stop();
            _taskClockTimer.Dispose();
            if (_trayIcon != null)
            {
                _trayIcon.Visible = false;
                _trayIcon.Dispose();
                _trayIcon = null;
            }
            if (_iconOnline != null) { _iconOnline.Dispose(); _iconOnline = null; }
            if (_iconBusy != null) { _iconBusy.Dispose(); _iconBusy = null; }
            if (_iconOffline != null) { _iconOffline.Dispose(); _iconOffline = null; }
            base.OnFormClosed(e);
        }

        private void ExitApplicationPrompt()
        {
            if (_lastCloud != null && _lastCloud.ActiveAssignments > 0)
            {
                bool confirmed = SoftDialog.Confirm(
                    this,
                    "退出控制台",
                    string.Format("云端仍有 {0} 个实例在计费（{1}），退出界面不会停止云端与隧道。\n如需停止计费，请点取消并改用「收工停卡」。",
                        _lastCloud.ActiveAssignments, _lastCloud.BurnRateText),
                    "退出界面",
                    "取消",
                    SoftDialogTone.Primary);
                if (!confirmed) return;
            }
            _allowRealExit = true;
            Close();
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WM_SHOWME)
            {
                RestoreFromTray();
                return;
            }
            base.WndProc(ref m);
        }
    }
}
