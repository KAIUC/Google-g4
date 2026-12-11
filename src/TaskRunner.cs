using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace ColabControl
{
    internal sealed class RelayProbeResult
    {
        public bool SshReachable;
        public bool ApiReachable;
        public bool HttpOnline;
        public bool TaskRunning;
        public string TaskName = "";
        public bool TunnelAlive;
        public bool Remote8080Online;
        public bool Remote18080Online;
        public int ActiveAssignments = -1;
        public string ModelId = "";
        public string RawStatusJson = "";
        public string Error = "";
        public List<string> Logs = new List<string>();
    }

    internal sealed class RelayActionResult
    {
        public bool Ok;
        public bool ViaLocalLoopback;
        public int StatusCode;
        public string Message = "";
        public string RawBody = "";
    }

    internal enum StopCloudStrategy
    {
        RelayFirst,
        LocalWithRelayFallback,
        LocalOnly
    }

    internal sealed class LocalColabProbeResult
    {
        public bool QuerySucceeded;
        public bool HasGpuSession;
        public bool HasCpuOnly;
        public string Summary = "";
        public string Error = "";
    }

    internal enum TunnelRouteAction
    {
        UseRelayExisting,
        UseRelayStartRemote,
        UseLocalDirect,
        WaitRelayTask,
        NoActiveGpu,
        ConfigMissing
    }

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
            return StopTunnelScopeAsync("all", onOutput, ct);
        }

        public static Task<int> StopTunnelScopeAsync(string scope, Action<string, bool> onOutput, CancellationToken ct)
        {
            string normScope = "all";
            if (string.Equals(scope, "direct", StringComparison.OrdinalIgnoreCase)) normScope = "direct";
            else if (string.Equals(scope, "bridge", StringComparison.OrdinalIgnoreCase)) normScope = "bridge";

            string envScript = Path.Combine(AppPaths.ToolDir, "colab-env.ps1").Replace("'", "''");
            string toolDir = AppPaths.ToolDir.Replace("'", "''");
            string cmd = string.Format(
                ". '{0}'; $res = Stop-ColabTunnelProcesses -ToolDir '{1}' -Scope '{2}'; Write-Host ('[隧道] 已停止本地隧道进程数 (' + '{2}' + '): ' + $res.StoppedCount)",
                envScript,
                toolDir,
                normScope);
            return RunPowerShellCommandAsync(cmd, onOutput, null, ct);
        }

        public static bool IsLocalTcpPortListening(int port, int timeoutMs)
        {
            try
            {
                using (TcpClient client = new TcpClient())
                {
                    IAsyncResult ar = client.BeginConnect("127.0.0.1", port, null, null);
                    bool ok = ar.AsyncWaitHandle.WaitOne(timeoutMs, false);
                    if (ok && client.Connected)
                    {
                        try { client.EndConnect(ar); } catch { }
                        return true;
                    }
                }
            }
            catch
            {
            }
            return false;
        }

        public static bool IsSafeSshTarget(string target)
        {
            if (string.IsNullOrWhiteSpace(target)) return false;
            string t = target.Trim();
            if (t.StartsWith("-", StringComparison.Ordinal)) return false;
            for (int i = 0; i < t.Length; i++)
            {
                char c = t[i];
                if (char.IsWhiteSpace(c) || c == '"' || c == '\'' || c == ';' || c == '&' || c == '|' || c == '`' || c == '$')
                {
                    return false;
                }
            }
            return true;
        }

        public static bool StartDetachedBridgeTunnel(string relayServer, Action<string, bool> log)
        {
            if (!IsSafeSshTarget(relayServer))
            {
                if (log != null) log("[错误] 中转服务器名称无效，请检查「配置中转服务器与隧道模式」。", true);
                return false;
            }
            if (!File.Exists(AppPaths.ClientBridgePs1))
            {
                if (log != null) log("[错误] 未找到服务器桥接脚本：" + AppPaths.ClientBridgePs1, true);
                return false;
            }
            string srv = relayServer.Trim();
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = "powershell.exe";
            psi.Arguments = string.Format(
                "-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \"{0}\" -Server \"{1}\" -PidFile \"{2}\" -LogFile \"{3}\"",
                AppPaths.ClientBridgePs1,
                srv,
                AppPaths.BridgePidFile,
                AppPaths.BridgeLog);
            psi.WorkingDirectory = Directory.Exists(AppPaths.ToolDir) ? AppPaths.ToolDir : AppPaths.UserProfile;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            ScrubProxyEnvironment(psi);
            Process.Start(psi);
            if (log != null)
            {
                log(string.Format("[服务器桥接: {0}] 已后台无窗拉起 client-bridge.ps1（映射 8080 / 18080 / 8787）。", srv), false);
            }
            return true;
        }

        internal static bool IsSafeRelayApiPath(string apiPath)
        {
            if (string.IsNullOrWhiteSpace(apiPath)) return false;
            string p = apiPath.Trim();
            if (!p.StartsWith("/api/", StringComparison.Ordinal)) return false;
            for (int i = 0; i < p.Length; i++)
            {
                char c = p[i];
                bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                          c == '/' || c == '_' || c == '-' || c == '?' || c == '=' || c == '&' || c == '.';
                if (!ok) return false;
            }
            return true;
        }

        internal static StopCloudStrategy DecideStopCloudStrategy(
            bool isBridgeActive,
            bool local8787Listening,
            string relayServer)
        {
            bool hasRelay = IsSafeSshTarget(relayServer);
            if (hasRelay && (isBridgeActive || local8787Listening))
            {
                return StopCloudStrategy.RelayFirst;
            }
            if (hasRelay)
            {
                return StopCloudStrategy.LocalWithRelayFallback;
            }
            return StopCloudStrategy.LocalOnly;
        }

        private static string UnescapeJsonString(string raw)
        {
            if (string.IsNullOrEmpty(raw)) return "";
            StringBuilder sb = new StringBuilder(raw.Length);
            for (int i = 0; i < raw.Length; i++)
            {
                char c = raw[i];
                if (c == '\\' && i + 1 < raw.Length)
                {
                    char n = raw[++i];
                    if (n == '"') sb.Append('"');
                    else if (n == '\\') sb.Append('\\');
                    else if (n == '/') sb.Append('/');
                    else if (n == 'b') sb.Append('\b');
                    else if (n == 'f') sb.Append('\f');
                    else if (n == 'n') sb.Append('\n');
                    else if (n == 'r') sb.Append('\r');
                    else if (n == 't') sb.Append('\t');
                    else if (n == 'u' && i + 4 < raw.Length)
                    {
                        string hex = raw.Substring(i + 1, 4);
                        int code;
                        if (int.TryParse(hex, System.Globalization.NumberStyles.HexNumber, System.Globalization.CultureInfo.InvariantCulture, out code))
                        {
                            sb.Append((char)code);
                            i += 4;
                        }
                        else
                        {
                            sb.Append("\\u");
                        }
                    }
                    else
                    {
                        sb.Append(n);
                    }
                }
                else
                {
                    sb.Append(c);
                }
            }
            return sb.ToString();
        }

        internal static List<string> ParseLogsArrayFromStatusJson(string json)
        {
            List<string> list = new List<string>();
            if (string.IsNullOrEmpty(json)) return list;

            Match mKey = Regex.Match(json, "\"logs\"\\s*:\\s*\\[");
            if (!mKey.Success) return list;

            int idx = mKey.Index + mKey.Length;
            int len = json.Length;
            while (idx < len)
            {
                while (idx < len && (json[idx] == ' ' || json[idx] == '\t' || json[idx] == '\r' || json[idx] == '\n' || json[idx] == ','))
                {
                    idx++;
                }
                if (idx >= len || json[idx] == ']') break;
                if (json[idx] != '"')
                {
                    idx++;
                    continue;
                }
                idx++;
                int start = idx;
                while (idx < len)
                {
                    if (json[idx] == '\\')
                    {
                        idx += 2;
                        continue;
                    }
                    if (json[idx] == '"') break;
                    idx++;
                }
                if (idx <= len && idx >= start)
                {
                    string rawItem = json.Substring(start, idx - start);
                    list.Add(UnescapeJsonString(rawItem));
                }
                if (idx < len && json[idx] == '"') idx++;
            }
            return list;
        }

        internal static List<string> ExtractIncrementalLogs(List<string> remoteLogs, ref int cursor)
        {
            List<string> delta = new List<string>();
            if (remoteLogs == null || remoteLogs.Count == 0) return delta;
            if (cursor < 0 || remoteLogs.Count < cursor)
            {
                cursor = 0;
            }
            for (int i = cursor; i < remoteLogs.Count; i++)
            {
                string line = remoteLogs[i];
                if (!string.IsNullOrWhiteSpace(line))
                {
                    delta.Add(line);
                }
            }
            cursor = remoteLogs.Count;
            return delta;
        }

        private static void PopulateRelayResultFromJson(RelayProbeResult res, string json)
        {
            if (res == null || string.IsNullOrEmpty(json) || !json.StartsWith("{", StringComparison.Ordinal)) return;
            res.RawStatusJson = json;
            res.ApiReachable = true;
            if (Regex.IsMatch(json, "\"http_online\"\\s*:\\s*true", RegexOptions.IgnoreCase))
            {
                res.HttpOnline = true;
            }
            if (Regex.IsMatch(json, "\"task_running\"\\s*:\\s*true", RegexOptions.IgnoreCase))
            {
                res.TaskRunning = true;
            }
            Match mTask = Regex.Match(json, "\"task_name\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
            if (mTask.Success) res.TaskName = UnescapeJsonString(mTask.Groups[1].Value);
            if (Regex.IsMatch(json, "\"tunnel_alive\"\\s*:\\s*true", RegexOptions.IgnoreCase))
            {
                res.TunnelAlive = true;
            }
            Match mAct = Regex.Match(json, "\"active_assignments\"\\s*:\\s*(\\d+)");
            int act;
            if (mAct.Success && int.TryParse(mAct.Groups[1].Value, out act))
            {
                res.ActiveAssignments = act;
            }
            Match mMod = Regex.Match(json, "\"model_id\"\\s*:\\s*\"([^\"]+)\"");
            if (mMod.Success) res.ModelId = mMod.Groups[1].Value;
            res.Logs = ParseLogsArrayFromStatusJson(json);
        }

        internal static RelayProbeResult ParseRelayProbeOutput(string stdout)
        {
            RelayProbeResult res = new RelayProbeResult();
            res.SshReachable = true;
            if (string.IsNullOrEmpty(stdout)) return res;

            string[] lines = stdout.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < lines.Length; i++)
            {
                string ln = lines[i].Trim();
                if (ln.StartsWith("P80=", StringComparison.Ordinal))
                {
                    string code = ln.Substring(4).Trim();
                    if (code == "200") res.Remote8080Online = true;
                }
                else if (ln.StartsWith("P180=", StringComparison.Ordinal))
                {
                    string code = ln.Substring(5).Trim();
                    if (code == "200") res.Remote18080Online = true;
                }
                else if (ln.StartsWith("STATUS=", StringComparison.Ordinal))
                {
                    string json = ln.Substring(7).Trim();
                    PopulateRelayResultFromJson(res, json);
                }
            }
            if (res.Remote8080Online || res.Remote18080Online)
            {
                res.HttpOnline = true;
            }
            return res;
        }

        internal static RelayActionResult ParseRelayActionResponse(int statusCode, string body, bool viaLocal)
        {
            RelayActionResult res = new RelayActionResult();
            res.StatusCode = statusCode;
            res.RawBody = body ?? "";
            res.ViaLocalLoopback = viaLocal;
            if (!string.IsNullOrEmpty(body))
            {
                if (Regex.IsMatch(body, "\"ok\"\\s*:\\s*true", RegexOptions.IgnoreCase) && (statusCode == 0 || (statusCode >= 200 && statusCode < 300)))
                {
                    res.Ok = true;
                }
                Match mMsg = Regex.Match(body, "\"message\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
                if (mMsg.Success)
                {
                    res.Message = UnescapeJsonString(mMsg.Groups[1].Value);
                }
                else
                {
                    Match mErr = Regex.Match(body, "\"error\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
                    if (mErr.Success) res.Message = UnescapeJsonString(mErr.Groups[1].Value);
                }
            }
            return res;
        }

        internal static LocalColabProbeResult ParseLocalColabSessionsOutput(string stdout)
        {
            LocalColabProbeResult res = new LocalColabProbeResult();
            if (stdout == null) return res;
            res.QuerySucceeded = true;
            string[] lines = stdout.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < lines.Length; i++)
            {
                string t = lines[i].Trim();
                if (!t.StartsWith("[", StringComparison.Ordinal) || t.StartsWith("[colab]", StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }
                if (Regex.IsMatch(t, @"Variant:\s*GPU\b", RegexOptions.IgnoreCase))
                {
                    res.HasGpuSession = true;
                    if (string.IsNullOrEmpty(res.Summary)) res.Summary = t;
                }
                else if (Regex.IsMatch(t, @"Hardware:\s*(?:CPU|NONE)\b", RegexOptions.IgnoreCase))
                {
                    res.HasCpuOnly = true;
                    if (string.IsNullOrEmpty(res.Summary)) res.Summary = t;
                }
            }
            return res;
        }

        internal static TunnelRouteAction DecideTunnelRoute(
            string tunnelMode,
            string relayServer,
            RelayProbeResult relayFastProbe,
            LocalColabProbeResult localProbe,
            RelayProbeResult relayFullProbe)
        {
            bool hasRelay = IsSafeSshTarget(relayServer);
            if (string.Equals(tunnelMode, "Local", StringComparison.OrdinalIgnoreCase))
            {
                return TunnelRouteAction.UseLocalDirect;
            }

            if (string.Equals(tunnelMode, "Relay", StringComparison.OrdinalIgnoreCase))
            {
                if (!hasRelay) return TunnelRouteAction.ConfigMissing;
                if (relayFastProbe != null && relayFastProbe.TaskRunning)
                {
                    return TunnelRouteAction.WaitRelayTask;
                }
                if (relayFastProbe != null && (relayFastProbe.HttpOnline || relayFastProbe.TunnelAlive))
                {
                    return TunnelRouteAction.UseRelayExisting;
                }
                if (relayFullProbe != null && relayFullProbe.TaskRunning)
                {
                    return TunnelRouteAction.WaitRelayTask;
                }
                if (relayFullProbe != null && (relayFullProbe.HttpOnline || relayFullProbe.TunnelAlive))
                {
                    return TunnelRouteAction.UseRelayExisting;
                }
                if (relayFullProbe != null && relayFullProbe.ActiveAssignments > 0)
                {
                    return TunnelRouteAction.UseRelayStartRemote;
                }
                if (relayFullProbe != null && relayFullProbe.ActiveAssignments == 0)
                {
                    return TunnelRouteAction.NoActiveGpu;
                }
                if (relayFastProbe != null && relayFastProbe.SshReachable)
                {
                    return TunnelRouteAction.UseRelayStartRemote;
                }
                return TunnelRouteAction.NoActiveGpu;
            }

            // Auto 智能匹配（电脑在线且可见云端 GPU 时优先切回本机直连；本机不可用再自动回退服务器桥接）
            if (hasRelay && relayFastProbe != null && relayFastProbe.TaskRunning)
            {
                return TunnelRouteAction.WaitRelayTask;
            }
            if (localProbe != null && localProbe.QuerySucceeded && localProbe.HasGpuSession)
            {
                return TunnelRouteAction.UseLocalDirect;
            }
            if (hasRelay && relayFastProbe != null && (relayFastProbe.HttpOnline || relayFastProbe.TunnelAlive))
            {
                return TunnelRouteAction.UseRelayExisting;
            }
            if (hasRelay && relayFullProbe != null && relayFullProbe.TaskRunning)
            {
                return TunnelRouteAction.WaitRelayTask;
            }
            if (hasRelay && relayFullProbe != null && (relayFullProbe.HttpOnline || relayFullProbe.TunnelAlive))
            {
                return TunnelRouteAction.UseRelayExisting;
            }
            if (hasRelay && relayFullProbe != null && relayFullProbe.ActiveAssignments > 0)
            {
                return TunnelRouteAction.UseRelayStartRemote;
            }
            if (!hasRelay && (localProbe == null || !localProbe.QuerySucceeded))
            {
                return TunnelRouteAction.UseLocalDirect;
            }
            return TunnelRouteAction.NoActiveGpu;
        }

        public static Task<RelayProbeResult> ProbeRelayAsync(string relayServer, bool skipCloud, int timeoutMs)
        {
            return Task.Run(delegate
            {
                RelayProbeResult fail = new RelayProbeResult();
                if (!IsSafeSshTarget(relayServer))
                {
                    fail.Error = "未配置有效中转服务器";
                    return fail;
                }
                string srv = relayServer.Trim();
                int skipFlag = skipCloud ? 1 : 0;
                int curlMax = skipCloud ? 3 : 18;
                string remoteCmd = string.Format(
                    "p80=$(curl -s -o /dev/null -w '%{{http_code}}' --max-time 2 http://127.0.0.1:8080/v1/models 2>/dev/null || echo 000); " +
                    "p180=$(curl -s -o /dev/null -w '%{{http_code}}' --max-time 2 http://127.0.0.1:18080/v1/models 2>/dev/null || echo 000); " +
                    "echo \"P80=$p80\"; echo \"P180=$p180\"; printf 'STATUS='; " +
                    "curl -s --max-time {0} \"http://127.0.0.1:8787/api/status?skip_cloud={1}\" 2>/dev/null || true; echo ''",
                    curlMax,
                    skipFlag);
                string sshArgs = string.Format(
                    "-o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new {0} \"{1}\"",
                    srv,
                    remoteCmd.Replace("\"", "\\\""));

                int ec;
                string stdout;
                string stderr;
                bool ok = RunQuickCapture(AppPaths.SshExe, sshArgs, timeoutMs, out ec, out stdout, out stderr);
                if (!ok || ec != 0)
                {
                    fail.Error = string.IsNullOrEmpty(stderr) ? ("SSH 探测失败 (exit=" + ec + ")") : stderr.Trim();
                    return fail;
                }
                return ParseRelayProbeOutput(stdout);
            });
        }

        public static Task<RelayProbeResult> ProbeRelayStatusFastAsync(string relayServer, bool skipCloud, int timeoutMs)
        {
            return Task.Run(delegate
            {
                if (IsLocalTcpPortListening(8787, 120))
                {
                    try
                    {
                        string url = string.Format("http://127.0.0.1:8787/api/status?skip_cloud={0}", skipCloud ? 1 : 0);
                        HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
                        req.Method = "GET";
                        req.Proxy = null;
                        req.Timeout = Math.Min(timeoutMs, skipCloud ? 3000 : 15000);
                        req.ReadWriteTimeout = req.Timeout;
                        using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                        using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                        {
                            string json = (sr.ReadToEnd() ?? "").Trim();
                            if (json.StartsWith("{", StringComparison.Ordinal))
                            {
                                RelayProbeResult localRes = new RelayProbeResult();
                                localRes.SshReachable = true;
                                PopulateRelayResultFromJson(localRes, json);
                                return localRes;
                            }
                        }
                    }
                    catch
                    {
                    }
                }
                return ProbeRelayAsync(relayServer, skipCloud, timeoutMs).GetAwaiter().GetResult();
            });
        }

        public static Task<RelayActionResult> TriggerRelayRemoteActionAsync(
            string relayServer,
            string apiPath,
            string jsonBody,
            int timeoutMs)
        {
            return Task.Run(delegate
            {
                RelayActionResult fail = new RelayActionResult();
                if (!IsSafeRelayApiPath(apiPath))
                {
                    fail.Message = "非法的远端 API 路径";
                    return fail;
                }
                string path = apiPath.Trim();
                string payload = string.IsNullOrWhiteSpace(jsonBody) ? "{}" : jsonBody.Trim();

                // 优先走本地 127.0.0.1:8787 环回桥接，失败再回退免交互 SSH
                if (IsLocalTcpPortListening(8787, 120))
                {
                    try
                    {
                        byte[] bytes = Encoding.UTF8.GetBytes(payload);
                        HttpWebRequest req = (HttpWebRequest)WebRequest.Create("http://127.0.0.1:8787" + path);
                        req.Method = "POST";
                        req.Proxy = null;
                        req.ContentType = "application/json; charset=utf-8";
                        req.ContentLength = bytes.Length;
                        req.Timeout = Math.Min(timeoutMs, 8000);
                        req.ReadWriteTimeout = req.Timeout;
                        using (Stream s = req.GetRequestStream())
                        {
                            s.Write(bytes, 0, bytes.Length);
                        }
                        using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                        using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                        {
                            string body = sr.ReadToEnd() ?? "";
                            return ParseRelayActionResponse((int)resp.StatusCode, body, true);
                        }
                    }
                    catch (WebException wex)
                    {
                        HttpWebResponse errResp = wex.Response as HttpWebResponse;
                        if (errResp != null)
                        {
                            int code = (int)errResp.StatusCode;
                            string errBody = "";
                            try
                            {
                                using (StreamReader sr = new StreamReader(errResp.GetResponseStream(), Encoding.UTF8))
                                {
                                    errBody = sr.ReadToEnd() ?? "";
                                }
                            }
                            catch
                            {
                            }
                            finally
                            {
                                errResp.Dispose();
                            }
                            if (code == 400 || code == 401 || code == 403 || code == 404 || code == 409)
                            {
                                return ParseRelayActionResponse(code, errBody, true);
                            }
                        }
                    }
                    catch
                    {
                    }
                }

                if (!IsSafeSshTarget(relayServer))
                {
                    fail.Message = "未配置有效中转服务器";
                    return fail;
                }
                string srv = relayServer.Trim();
                string payloadB64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(payload));
                int curlSec = Math.Max(4, Math.Min(25, timeoutMs / 1000));
                string remoteCmd = string.Format(
                    "printf '%s' '{0}' | base64 -d | curl -sS --max-time {1} -w '\\nHTTP_CODE=%{{http_code}}' -X POST -H 'Content-Type: application/json' --data-binary @- 'http://127.0.0.1:8787{2}'",
                    payloadB64,
                    curlSec,
                    path);
                string sshArgs = string.Format(
                    "-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new {0} \"{1}\"",
                    srv,
                    remoteCmd.Replace("\"", "\\\""));
                int ec;
                string stdout;
                string stderr;
                bool ok = RunQuickCapture(AppPaths.SshExe, sshArgs, timeoutMs, out ec, out stdout, out stderr);
                if (!ok || ec != 0)
                {
                    fail.Message = string.IsNullOrEmpty(stderr) ? ("SSH 远端请求失败 (exit=" + ec + ")") : stderr.Trim();
                    return fail;
                }

                int httpCode = 0;
                string respBody = stdout ?? "";
                Match mCode = Regex.Match(respBody, @"(?:^|\r?\n)HTTP_CODE=(\d+)\s*$");
                if (mCode.Success)
                {
                    int.TryParse(mCode.Groups[1].Value, out httpCode);
                    respBody = respBody.Substring(0, mCode.Index).Trim();
                }
                RelayActionResult parsed = ParseRelayActionResponse(httpCode, respBody, false);
                if (!parsed.Ok && string.IsNullOrEmpty(parsed.Message))
                {
                    parsed.Message = string.IsNullOrEmpty(respBody) ? ("远端返回 HTTP " + httpCode) : respBody;
                }
                return parsed;
            });
        }

        public static Task<bool> TriggerRelayRemoteTunnelAsync(string relayServer)
        {
            return Task.Run(delegate
            {
                RelayActionResult res = TriggerRelayRemoteActionAsync(relayServer, "/api/tunnel", "{}", 14000).GetAwaiter().GetResult();
                return res.Ok;
            });
        }

        public static Task<bool> ReleaseRelayRemoteTunnelAsync(string relayServer)
        {
            return Task.Run(delegate
            {
                RelayActionResult res = TriggerRelayRemoteActionAsync(relayServer, "/api/stop-tunnel", "{}", 10000).GetAwaiter().GetResult();
                return res.Ok;
            });
        }

        public static Task<LocalColabProbeResult> ProbeLocalColabSessionsAsync()
        {
            return Task.Run(delegate
            {
                LocalColabProbeResult fail = new LocalColabProbeResult();
                if (!File.Exists(AppPaths.ColabExe))
                {
                    fail.Error = "未找到 colab.exe";
                    return fail;
                }
                int ec;
                string stdout;
                string stderr;
                bool ok = RunQuickCapture(AppPaths.ColabExe, "sessions", 10000, out ec, out stdout, out stderr);
                if (!ok || ec != 0)
                {
                    fail.Error = string.IsNullOrEmpty(stderr) ? ("colab sessions 失败 (exit=" + ec + ")") : stderr.Trim();
                    return fail;
                }
                return ParseLocalColabSessionsOutput(stdout);
            });
        }

        private static bool RunQuickCapture(string fileName, string arguments, int timeoutMs, out int exitCode, out string stdout, out string stderr)
        {
            exitCode = -1;
            stdout = "";
            stderr = "";
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = fileName;
                psi.Arguments = arguments;
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.StandardOutputEncoding = Encoding.UTF8;
                psi.StandardErrorEncoding = Encoding.UTF8;
                ScrubProxyEnvironment(psi);

                using (Process p = Process.Start(psi))
                {
                    Task<string> tOut = p.StandardOutput.ReadToEndAsync();
                    Task<string> tErr = p.StandardError.ReadToEndAsync();
                    if (!p.WaitForExit(timeoutMs))
                    {
                        try { p.Kill(); } catch { }
                        stderr = "timeout";
                        return false;
                    }
                    p.WaitForExit();
                    exitCode = p.ExitCode;
                    stdout = tOut.Result ?? "";
                    stderr = tErr.Result ?? "";
                    return true;
                }
            }
            catch (Exception ex)
            {
                stderr = ex.Message;
                return false;
            }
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
