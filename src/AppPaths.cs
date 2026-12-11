using System;
using System.IO;

namespace ColabControl
{
    internal static class AppPaths
    {
        public static readonly string UserProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        public static readonly string OpenCodeConfigDir = Path.Combine(UserProfile, ".config", "opencode");
        public static readonly string OpenCodeConfigFile = Path.Combine(OpenCodeConfigDir, "opencode.json");
        public static readonly string ToolDir = ResolveToolDir();
        public static readonly string ProjectRoot = ResolveProjectRoot(ToolDir);
        public static readonly string ColabExe = ResolveColabExe();

        private static string ResolveColabExe()
        {
            string preferred = Path.Combine(UserProfile, ".local", "bin", "colab.exe");
            if (File.Exists(preferred))
            {
                return preferred;
            }
            string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
            string[] dirs = pathEnv.Split(new char[] { ';' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < dirs.Length; i++)
            {
                try
                {
                    string dir = dirs[i].Trim().Trim('"');
                    if (string.IsNullOrEmpty(dir)) continue;
                    string cand = Path.Combine(dir, "colab.exe");
                    if (File.Exists(cand))
                    {
                        return cand;
                    }
                }
                catch
                {
                }
            }
            return preferred;
        }
        public static readonly string SshExe = ResolveSshExe();

        private static string ResolveProjectRoot(string toolDir)
        {
            if (!string.IsNullOrEmpty(toolDir))
            {
                string trimmed = toolDir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                DirectoryInfo parent = Directory.GetParent(trimmed);
                if (parent != null)
                {
                    return parent.FullName;
                }
                return trimmed;
            }
            return AppDomain.CurrentDomain.BaseDirectory ?? "";
        }

        private static string ResolveSshExe()
        {
            string sysSsh = Path.Combine(Environment.SystemDirectory, "OpenSSH", "ssh.exe");
            if (File.Exists(sysSsh)) return sysSsh;
            return "ssh.exe";
        }

        internal static string DetectDefaultRelayServerFromSshConfig()
        {
            try
            {
                string sshConfig = Path.Combine(UserProfile, ".ssh", "config");
                if (!File.Exists(sshConfig)) return "";
                string[] lines = File.ReadAllLines(sshConfig);
                for (int i = 0; i < lines.Length; i++)
                {
                    string line = (lines[i] ?? "").Trim();
                    if (line.Length == 0 || line[0] == '#') continue;
                    if (line.Length > 5 &&
                        line.StartsWith("Host", StringComparison.OrdinalIgnoreCase) &&
                        char.IsWhiteSpace(line[4]))
                    {
                        string[] tokens = line.Substring(4).Split(new char[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
                        for (int j = 0; j < tokens.Length; j++)
                        {
                            if (string.Equals(tokens[j], "vps1", StringComparison.OrdinalIgnoreCase))
                            {
                                return "vps1";
                            }
                        }
                    }
                }
            }
            catch
            {
            }
            return "";
        }

        private static string ResolveToolDir()
        {
            string baseDir = (AppDomain.CurrentDomain.BaseDirectory ?? "").TrimEnd(
                Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (!string.IsNullOrEmpty(baseDir))
            {
                string direct = Path.Combine(baseDir, "colab-tools");
                if (Directory.Exists(direct))
                {
                    return direct;
                }

                DirectoryInfo parent = Directory.GetParent(baseDir);
                if (parent != null)
                {
                    string sibling = Path.Combine(parent.FullName, "colab-tools");
                    if (Directory.Exists(sibling))
                    {
                        return sibling;
                    }

                    DirectoryInfo grandParent = parent.Parent;
                    if (grandParent != null)
                    {
                        string upTwo = Path.Combine(grandParent.FullName, "colab-tools");
                        if (Directory.Exists(upTwo))
                        {
                            return upTwo;
                        }
                    }

                    return sibling;
                }

                return direct;
            }

            return Path.Combine(OpenCodeConfigDir, "colab-tools");
        }

        public static readonly string SilentTunnelVbs = Path.Combine(ToolDir, "launch-tunnel-silent.vbs");
        public static readonly string TunnelPs1 = Path.Combine(ToolDir, "tunnel-colab-llm.ps1");
        public static readonly string TunnelLog = Path.Combine(ToolDir, "tunnel.log");
        public static readonly string ClientBridgePs1 = Path.Combine(ProjectRoot, "linux-relay", "client-bridge.ps1");
        public static readonly string BridgePidFile = Path.Combine(ToolDir, "bridge.pid");
        public static readonly string BridgeLog = Path.Combine(ToolDir, "bridge.log");
        public static readonly string HealthPs1 = Path.Combine(ToolDir, "check-colab-health.ps1");
        public static readonly string TestPs1 = Path.Combine(ToolDir, "test-colab-llm.ps1");
        public static readonly string StartCyberFrostInfernixPs1 = Path.Combine(ToolDir, "start-colab-cyberfrost-infernix.ps1");
        public static readonly string PushCyberFrostHfPs1 = Path.Combine(ToolDir, "push-cyberfrost-hf.ps1");
        public static readonly string SyncGDrivePs1 = Path.Combine(ToolDir, "sync-models-to-gdrive.ps1");
        public static readonly string StartFastPs1 = Path.Combine(ToolDir, "start-colab-cyberfrost-fast.ps1");
        public static readonly string StartLlamaPs1 = Path.Combine(ToolDir, "start-colab-llm.ps1");
        public static readonly string SwitchModePs1 = Path.Combine(ToolDir, "switch-colab-mode.ps1");
        public static readonly string StopPs1 = Path.Combine(ToolDir, "stop-colab-llm.ps1");
        public static readonly string SettingsFile = Path.Combine(ToolDir, "colab-control-ui.ini");

        public static readonly string DefaultWorkspace = ResolveDefaultWorkspace();

        private static string ResolveDefaultWorkspace()
        {
            string envWs = (Environment.GetEnvironmentVariable("OPENCODE_WORKSPACE") ?? "").Trim();
            if (!string.IsNullOrEmpty(envWs))
            {
                return envWs;
            }
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "OpenCode");
        }

        public static string FindOpenCodeExe()
        {
            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string[] candidates = new string[]
            {
                Path.Combine(localApp, "Programs", "ai.opencode.desktop", "OpenCode.exe"),
                Path.Combine(localApp, "Programs", "OpenCode", "OpenCode.exe"),
                Path.Combine(localApp, "OpenCode", "OpenCode.exe")
            };
            for (int i = 0; i < candidates.Length; i++)
            {
                if (File.Exists(candidates[i]))
                {
                    return candidates[i];
                }
            }
            return null;
        }
    }
}
