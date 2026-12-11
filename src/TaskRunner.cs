using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace ColabControl
{
    internal static class TaskRunner
    {
        private const int SW_RESTORE = 9;

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);
        private static readonly Regex AnsiRegex = new Regex(@"\x1B\[[0-9;?]*[a-zA-Z]", RegexOptions.Compiled);
        private static readonly string[] ProxyKeys = new string[]
        {
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "WS_PROXY", "WSS_PROXY",
            "http_proxy", "https_proxy", "all_proxy", "ws_proxy", "wss_proxy",
            "BUNDLE_HTTP_PROXY", "BUNDLE_HTTPS_PROXY"
        };

        public static void ScrubProxyEnvironment(ProcessStartInfo psi)
        {
            for (int i = 0; i < ProxyKeys.Length; i++)
            {
                if (psi.EnvironmentVariables.ContainsKey(ProxyKeys[i]))
                {
                    psi.EnvironmentVariables.Remove(ProxyKeys[i]);
                }
            }
            psi.EnvironmentVariables["NO_PROXY"] = "*";
            psi.EnvironmentVariables["no_proxy"] = "*";
            psi.EnvironmentVariables["COLAB_CLI_REQUEST_TIMEOUT"] = "180";
        }

        public static string StripAnsi(string text)
        {
            if (string.IsNullOrEmpty(text)) return "";
            return AnsiRegex.Replace(text, "");
        }

        public static void StartDetachedSilentTunnel(Action<string, bool> log)
        {
            if (File.Exists(AppPaths.SilentTunnelVbs))
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = "wscript.exe";
                psi.Arguments = string.Format("//nologo \"{0}\"", AppPaths.SilentTunnelVbs);
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                ScrubProxyEnvironment(psi);
                Process.Start(psi);
                log("[隧道] 已通过无窗引擎后台静默拉起 tunnel-colab-llm.ps1（单实例自动接管）。", false);
            }
            else if (File.Exists(AppPaths.TunnelPs1))
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = "powershell.exe";
                psi.Arguments = string.Format("-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \"{0}\"", AppPaths.TunnelPs1);
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                ScrubProxyEnvironment(psi);
                Process.Start(psi);
                log("[隧道] 已后台隐藏启动 tunnel-colab-llm.ps1。", false);
            }
            else
            {
                log("[错误] 未找到 tunnel-colab-llm.ps1，请检查 colab-tools 目录。", true);
            }
        }

        public static Task<int> RunPowerShellCommandAsync(
            string command,
            Action<string, bool> onOutput,
            Action<Process> onProcessStarted,
            CancellationToken ct)
        {
            string flat = (command ?? "").Replace("\r\n", "; ").Replace("\n", "; ").Trim();
            string wrapped = "$ProgressPreference = 'SilentlyContinue'; [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); $OutputEncoding = [System.Text.UTF8Encoding]::new($false); " + flat;
            string escaped = wrapped.Replace("\"", "\\\"");
            return RunProcessAsync(
                "powershell.exe",
                "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \"" + escaped + "\"",
                AppPaths.ToolDir,
                onOutput,
                onProcessStarted,
                ct);
        }

        public static Task<int> RunPowerShellFileAsync(
            string scriptPath,
            string extraArgs,
            Action<string, bool> onOutput,
            Action<Process> onProcessStarted,
            CancellationToken ct)
        {
            string cmd = string.Format("& '{0}' {1}", scriptPath.Replace("'", "''"), extraArgs ?? "");
            return RunPowerShellCommandAsync(cmd, onOutput, onProcessStarted, ct);
        }

        public static Task<int> StopLocalTunnelOnlyAsync(Action<string, bool> onOutput, CancellationToken ct)
        {
            string envScript = Path.Combine(AppPaths.ToolDir, "colab-env.ps1").Replace("'", "''");
            string toolDir = AppPaths.ToolDir.Replace("'", "''");
            string cmd = string.Format(
                ". '{0}'; $res = Stop-ColabTunnelProcesses -ToolDir '{1}'; Write-Host ('[隧道] 已停止本地隧道进程数: ' + $res.StoppedCount)",
                envScript,
                toolDir);
            return RunPowerShellCommandAsync(cmd, onOutput, null, ct);
        }

        public static Task<int> RunProcessAsync(
            string fileName,
            string arguments,
            string workingDir,
            Action<string, bool> onOutput,
            Action<Process> onProcessStarted,
            CancellationToken ct)
        {
            return Task.Run(delegate
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = fileName;
                psi.Arguments = arguments;
                psi.WorkingDirectory = Directory.Exists(workingDir) ? workingDir : AppPaths.UserProfile;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.StandardOutputEncoding = Encoding.UTF8;
                psi.StandardErrorEncoding = Encoding.UTF8;
                ScrubProxyEnvironment(psi);

                using (Process proc = new Process())
                {
                    proc.StartInfo = psi;
                    proc.OutputDataReceived += delegate(object s, DataReceivedEventArgs e)
                    {
                        if (e.Data != null && onOutput != null)
                        {
                            onOutput(StripAnsi(e.Data), false);
                        }
                    };
                    proc.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e)
                    {
                        if (e.Data != null && onOutput != null)
                        {
                            string clean = StripAnsi(e.Data);
                            string trimmed = clean.Trim();
                            if (trimmed == "#< CLIXML" || trimmed.StartsWith("<Objs Version=\"1.1.0.1\""))
                            {
                                return;
                            }
                            onOutput(clean, true);
                        }
                    };

                    proc.Start();
                    if (onProcessStarted != null) onProcessStarted(proc);
                    proc.BeginOutputReadLine();
                    proc.BeginErrorReadLine();

                    while (!proc.WaitForExit(150))
                    {
                        if (ct.IsCancellationRequested)
                        {
                            KillProcessTree(proc.Id);
                            return -1;
                        }
                    }
                    proc.WaitForExit();
                    return proc.ExitCode;
                }
            });
        }

        public static void KillProcessTree(int pid)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo("taskkill.exe", string.Format("/PID {0} /T /F", pid));
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                using (Process p = Process.Start(psi))
                {
                    p.WaitForExit(3000);
                }
            }
            catch
            {
            }
        }

        public static bool IsOpenCodeRunning()
        {
            try
            {
                Process[] procs = Process.GetProcessesByName("OpenCode");
                bool running = procs != null && procs.Length > 0;
                if (procs != null)
                {
                    for (int i = 0; i < procs.Length; i++) procs[i].Dispose();
                }
                return running;
            }
            catch
            {
                return false;
            }
        }

        public static bool LaunchOpenCode(Action<string, bool> log)
        {
            if (TryFocusExistingOpenCode())
            {
                log("[OpenCode] 已将运行中的 OpenCode 桌面端拉回前台。", false);
                return true;
            }
            string exe = AppPaths.FindOpenCodeExe();
            if (!string.IsNullOrEmpty(exe))
            {
                ProcessStartInfo psi = new ProcessStartInfo(exe);
                psi.UseShellExecute = true;
                if (Directory.Exists(AppPaths.DefaultWorkspace))
                {
                    psi.WorkingDirectory = AppPaths.DefaultWorkspace;
                }
                Process.Start(psi);
                log("[OpenCode] 已启动桌面端: " + exe, false);
                return true;
            }
            log("[警告] 未在默认安装目录找到 OpenCode.exe，尝试用命令行方式启动。", true);
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo("cmd.exe", "/c start \"\" opencode");
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                if (Directory.Exists(AppPaths.DefaultWorkspace)) psi.WorkingDirectory = AppPaths.DefaultWorkspace;
                Process.Start(psi);
                return true;
            }
            catch (Exception ex)
            {
                log("[错误] 启动 OpenCode 失败: " + ex.Message, true);
                return false;
            }
        }

        private static bool TryFocusExistingOpenCode()
        {
            try
            {
                Process[] procs = Process.GetProcessesByName("OpenCode");
                if (procs == null || procs.Length == 0) return false;
                bool focused = false;
                for (int i = 0; i < procs.Length; i++)
                {
                    try
                    {
                        if (!focused)
                        {
                            IntPtr hwnd = procs[i].MainWindowHandle;
                            if (hwnd != IntPtr.Zero)
                            {
                                if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
                                SetForegroundWindow(hwnd);
                                focused = true;
                            }
                        }
                    }
                    finally
                    {
                        procs[i].Dispose();
                    }
                }
                return focused;
            }
            catch
            {
                return false;
            }
        }
    }
}
