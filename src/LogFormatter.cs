using System;
using System.Drawing;
using System.Globalization;
using System.Text.RegularExpressions;

namespace ColabControl
{
    internal sealed class LogEntry
    {
        public string Timestamp;
        public string ConciseText;
        public Color ConciseColor;
        public string RawText;
        public Color RawColor;
        public bool ShowInConcise;
    }

    internal static class LogFormatter
    {
        public static readonly Color ColText = Color.FromArgb(30, 41, 59);
        public static readonly Color ColMuted = Color.FromArgb(100, 116, 139);
        public static readonly Color ColInfo = Color.FromArgb(3, 105, 161);
        public static readonly Color ColSuccess = Color.FromArgb(21, 128, 61);
        public static readonly Color ColWarn = Color.FromArgb(180, 83, 9);
        public static readonly Color ColError = Color.FromArgb(185, 28, 28);

        private static readonly Regex TtftRegex = new Regex(
            @"TTFT:\s*([0-9.]+)\s*ms\s*\|\s*Completion:\s*(\d+)\s*tok\s*\|\s*Decode:\s*([0-9.]+)\s*tok/s\s*\|\s*Wall:\s*([0-9.]+)s",
            RegexOptions.Compiled);
        private static readonly Regex ModelsJsonRegex = new Regex(
            "\"id\"\\s*:\\s*\"([^\"]+)\".*?\"owned_by\"\\s*:\\s*\"([^\"]+)\"",
            RegexOptions.Compiled);
        private static readonly Regex PollRegex = new Regex(
            @"poll\s*#(\d+):\s*(.*)$",
            RegexOptions.Compiled | RegexOptions.IgnoreCase);
        private static readonly Regex HttpOkRegex = new Regex(
            @"\[OK\]\s+.*?127\.0\.0\.1:(\d+)\s*->\s*HTTP\s*200\s*\|\s*models:\s*(.+)$",
            RegexOptions.Compiled);
        private static readonly Regex HttpDownRegex = new Regex(
            @"\[DOWN\]\s+.*?127\.0\.0\.1:(\d+)\b",
            RegexOptions.Compiled);

        public static LogEntry FromAppMessage(string text, Color color)
        {
            LogEntry e = new LogEntry();
            e.Timestamp = DateTime.Now.ToString("HH:mm:ss");
            e.ConciseText = text;
            e.ConciseColor = color;
            e.RawText = text;
            e.RawColor = color;
            e.ShowInConcise = true;
            return e;
        }

        public static LogEntry FromScriptOutput(string rawLine, bool isErr)
        {
            LogEntry e = new LogEntry();
            e.Timestamp = DateTime.Now.ToString("HH:mm:ss");
            e.RawText = rawLine ?? "";
            e.RawColor = ClassifyRawColor(e.RawText, isErr);
            e.ShowInConcise = false;
            e.ConciseText = "";
            e.ConciseColor = ColText;

            string t = e.RawText.Trim();
            if (t.Length == 0) return e;
            if (t == "#< CLIXML" || t.StartsWith("<Objs Version=\"1.1.0.1\"")) return e;
            if (IsNoiseDivider(t)) return e;

            // 1. 测速核心指标
            Match mTtft = TtftRegex.Match(t);
            if (mTtft.Success)
            {
                double ttftMs;
                string ttftDisplay = mTtft.Groups[1].Value + " ms";
                if (double.TryParse(mTtft.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out ttftMs))
                {
                    ttftDisplay = ttftMs >= 1000.0
                        ? string.Format("{0:N2} 秒", ttftMs / 1000.0)
                        : string.Format("{0:N0} 毫秒", ttftMs);
                }
                e.ShowInConcise = true;
                e.ConciseText = string.Format(
                    "✓ 测速通过：吐字速度 {0} tok/s（首字响应 {1} · 生成 {2} 字 · 总耗时 {3} 秒）",
                    mTtft.Groups[3].Value,
                    ttftDisplay,
                    mTtft.Groups[2].Value,
                    mTtft.Groups[4].Value);
                e.ConciseColor = ColSuccess;
                return e;
            }

            if (t.StartsWith("TOOL_CALL_OK", StringComparison.OrdinalIgnoreCase))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ 工具调用正常：模型可正常触发代码读写工具";
                e.ConciseColor = ColSuccess;
                return e;
            }

            if (t.StartsWith("{\"object\":\"list\"") && t.IndexOf("\"data\"", StringComparison.Ordinal) >= 0)
            {
                Match mMod = ModelsJsonRegex.Match(t);
                if (mMod.Success)
                {
                    e.ShowInConcise = true;
                    e.ConciseText = string.Format("✓ 模型接口在线：{0}（{1} 引擎）", mMod.Groups[1].Value, mMod.Groups[2].Value);
                    e.ConciseColor = ColSuccess;
                }
                return e;
            }

            // 2. 健康巡检与云端摘要
            if (t.StartsWith("GPU:", StringComparison.OrdinalIgnoreCase))
            {
                e.ShowInConcise = true;
                e.ConciseText = "● 云端显卡：" + t.Substring(4).Trim();
                e.ConciseColor = ColText;
                return e;
            }
            if (t.IndexOf("云端可用内存", StringComparison.Ordinal) >= 0 && t.StartsWith("[OK]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ " + t.Substring(4).Trim();
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.IndexOf("仅本机监听校验通过", StringComparison.Ordinal) >= 0)
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ 安全校验通过：云端服务仅监听本机回环，不对外暴露";
                e.ConciseColor = ColSuccess;
                return e;
            }

            Match mHttpOk = HttpOkRegex.Match(t);
            if (mHttpOk.Success)
            {
                string port = mHttpOk.Groups[1].Value;
                string label = port == "8080" ? "8080 主力通道" : (port + " 扩展通道");
                e.ShowInConcise = true;
                e.ConciseText = string.Format("✓ {0}连通正常（模型：{1}）", label, mHttpOk.Groups[2].Value.Trim());
                e.ConciseColor = ColSuccess;
                return e;
            }

            Match mHttpDown = HttpDownRegex.Match(t);
            if (mHttpDown.Success)
            {
                string port = mHttpDown.Groups[1].Value;
                if (port == "8080")
                {
                    e.ShowInConcise = true;
                    e.ConciseText = "▲ 8080 主力通道未连通（请点「静默启动 / 重连隧道」）";
                    e.ConciseColor = ColWarn;
                }
                else
                {
                    e.ShowInConcise = true;
                    e.ConciseText = string.Format("● {0} 扩展通道未开启（单跑模式下属正常）", port);
                    e.ConciseColor = ColMuted;
                }
                return e;
            }

            if (t.IndexOf("未发现明显报错记录", StringComparison.Ordinal) >= 0)
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ 隧道近期日志正常，无异常断开记录";
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.IndexOf("条断开/报错记录", StringComparison.Ordinal) >= 0)
            {
                e.ShowInConcise = true;
                e.ConciseText = "▲ 隧道近期有闪断重连记录（可勾选右上角「详细日志」查看详情）";
                e.ConciseColor = ColWarn;
                return e;
            }

            // 3. 收工停卡与余额
            if (t.IndexOf("Active assignments: 0", StringComparison.OrdinalIgnoreCase) >= 0 && t.StartsWith("[OK]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ " + t.Substring(4).Trim();
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.IndexOf("已清理", StringComparison.Ordinal) >= 0 && t.IndexOf("隧道", StringComparison.Ordinal) >= 0)
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ " + t;
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.IndexOf("本机未发现运行中的 Colab 隧道", StringComparison.Ordinal) >= 0)
            {
                e.ShowInConcise = true;
                e.ConciseText = "● 本机无运行中的隧道进程";
                e.ConciseColor = ColMuted;
                return e;
            }
            if (t.StartsWith("[隧道]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ " + t.Substring(4).Trim();
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.StartsWith("[OpenCode]", StringComparison.OrdinalIgnoreCase))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ 已启动 OpenCode 桌面端";
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.StartsWith("[警告]", StringComparison.Ordinal) || t.StartsWith("[错误]", StringComparison.Ordinal))
            {
                bool err = t.StartsWith("[错误]", StringComparison.Ordinal);
                e.ShowInConcise = true;
                e.ConciseText = (err ? "✕ " : "▲ ") + t.Substring(4).Trim();
                e.ConciseColor = err ? ColError : ColWarn;
                return e;
            }
            if (t.StartsWith("Current balance:", StringComparison.OrdinalIgnoreCase))
            {
                string bal = t.Substring("Current balance:".Length).Trim().Replace(" compute units", " CU");
                e.ShowInConcise = true;
                e.ConciseText = "● 当前云端余额：" + bal;
                e.ConciseColor = ColInfo;
                return e;
            }

            if (t.StartsWith("[EXIT_GEO]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "● 抢卡出口：" + t.Substring("[EXIT_GEO]".Length).Trim();
                e.ConciseColor = ColInfo;
                return e;
            }
            if (t.StartsWith("[REGION_HIT]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ 命中机房：" + t.Substring("[REGION_HIT]".Length).Trim();
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.StartsWith("[FLASHINFER_CACHE]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ " + t.Substring("[FLASHINFER_CACHE]".Length).Trim();
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.StartsWith("[INFERNIX_CACHE]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ " + t.Substring("[INFERNIX_CACHE]".Length).Trim();
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (t.StartsWith("[FALLBACK_GPU]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "▲ " + t.Substring("[FALLBACK_GPU]".Length).Trim();
                e.ConciseColor = ColWarn;
                return e;
            }
            if (t.StartsWith("[FALLBACK_BACKEND]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "▲ " + t.Substring("[FALLBACK_BACKEND]".Length).Trim();
                e.ConciseColor = ColWarn;
                return e;
            }
            if (t.StartsWith("[HF_PUSH]", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "● " + t.Substring("[HF_PUSH]".Length).Trim();
                e.ConciseColor = ColInfo;
                return e;
            }

            // 4. 开机部署进度
            Match mAlloc = Regex.Match(t, @"尝试分配\s+(G4|H100|A100)\s+实例", RegexOptions.IgnoreCase);
            if (mAlloc.Success)
            {
                string gpu = mAlloc.Groups[1].Value.ToUpperInvariant();
                e.ShowInConcise = true;
                e.ConciseText = string.Format("▸ 云端未开机，正在申请全新 Colab {0} 显卡机器...", gpu);
                e.ConciseColor = ColInfo;
                return e;
            }
            if (t.StartsWith("上传完成:", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "▸ 已连接云端机器，开始安装并启动极速模型（全新机器约 8–15 分钟）...";
                e.ConciseColor = ColInfo;
                return e;
            }
            if (!isErr && (t.StartsWith("DEPLOY_OK", StringComparison.Ordinal) ||
                t.StartsWith("=== DEPLOY_OK", StringComparison.Ordinal) ||
                t.StartsWith("CYBERFROST_INFERNIX_DEPLOY_OK", StringComparison.Ordinal)))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ 云端极速模型已部署就绪！";
                e.ConciseColor = ColSuccess;
                return e;
            }
            if (!isErr && t.StartsWith("HF_PUSH_OK", StringComparison.Ordinal))
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ 云端转换产物已推送至私有 HuggingFace 仓库！";
                e.ConciseColor = ColSuccess;
                return e;
            }
            Match mPoll = PollRegex.Match(t);
            if (mPoll.Success)
            {
                int n;
                int.TryParse(mPoll.Groups[1].Value, out n);
                string detail = mPoll.Groups[2].Value;
                string stage = InferDeployStage(detail);
                if (n <= 2 || n % 2 == 1 || stage != null)
                {
                    e.ShowInConcise = true;
                    e.ConciseText = string.Format("▸ 部署进度（第 {0} 次检查）：{1}", n, stage ?? "云端服务启动中，请稍候...");
                    e.ConciseColor = ColMuted;
                }
                return e;
            }

            // 5. 明确的告警、错误或后端切换完成提示（绝不吞掉真实错误）
            if (t.IndexOf("[告警]", StringComparison.Ordinal) >= 0 ||
                t.IndexOf("[安全告警]", StringComparison.Ordinal) >= 0 ||
                t.IndexOf("[僵尸双槽抢速告警]", StringComparison.Ordinal) >= 0 ||
                t.IndexOf("[ERROR]", StringComparison.OrdinalIgnoreCase) >= 0 ||
                isErr)
            {
                e.ShowInConcise = true;
                e.ConciseText = "✕ " + t;
                e.ConciseColor = ColError;
                return e;
            }
            if (t.IndexOf("[WARN]", StringComparison.OrdinalIgnoreCase) >= 0 ||
                t.IndexOf("[warn]", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                e.ShowInConcise = true;
                e.ConciseText = "▲ " + t.Replace("[WARN]", "").Replace("[warn]", "").Trim();
                e.ConciseColor = ColWarn;
                return e;
            }
            if (t.IndexOf("切换完成", StringComparison.Ordinal) >= 0 ||
                t.IndexOf("已就绪", StringComparison.Ordinal) >= 0 ||
                t.IndexOf("启动成功", StringComparison.Ordinal) >= 0)
            {
                e.ShowInConcise = true;
                e.ConciseText = "✓ " + t;
                e.ConciseColor = ColSuccess;
                return e;
            }

            return e;
        }

        private static string InferDeployStage(string detail)
        {
            if (string.IsNullOrEmpty(detail)) return null;
            string low = detail.ToLowerInvariant();
            if (low.Contains("upload_folder") || low.Contains("uploading converted") || low.Contains("hf_push"))
            {
                return "正在将转换产物推送至私有 HuggingFace 仓库...";
            }
            if (low.Contains("tools.convert") || low.Contains("converting "))
            {
                return "正在将 Cyber-Frost NVFP4 转换为 Infernix 极速格式...";
            }
            if (low.Contains("pre-converted") || low.Contains("直拉预转换仓"))
            {
                return "正在从私有 HF 仓极速直拉预转换权重（约 2 分钟）...";
            }
            if (low.Contains("download") || low.Contains("safetensors") || low.Contains("fetching") || low.Contains("xet") || low.Contains("model"))
            {
                return "正在高速下载模型权重文件...";
            }
            if (low.Contains("infernix-serve") || low.Contains("cuda-compat") || low.Contains("cmake") || low.Contains("cyberfrost-infernix"))
            {
                return "正在启动云端 Infernix Blackwell 推理引擎...";
            }
            if (low.Contains("uv ") || low.Contains("pip ") || low.Contains("install") || low.Contains("venv") || low.Contains("sglang") || low.Contains("flashinfer") || low.Contains("ninja"))
            {
                return "正在配置云端推理环境...";
            }
            if (low.Contains("graph") || low.Contains("warm") || low.Contains("load") || low.Contains("uvicorn") || low.Contains("ready") || low.Contains("serving"))
            {
                return "正在加载显存并预热加速引擎，即将就绪...";
            }
            return null;
        }

        private static bool IsNoiseDivider(string t)
        {
            if (t.StartsWith("====") || t.StartsWith("----")) return true;
            if (t.StartsWith("===")) return true;
            return false;
        }

        private static Color ClassifyRawColor(string line, bool isErr)
        {
            if (isErr ||
                line.IndexOf("[ERROR]", StringComparison.OrdinalIgnoreCase) >= 0 ||
                line.IndexOf("[告警]", StringComparison.Ordinal) >= 0 ||
                line.IndexOf("FAIL", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return ColError;
            }
            if (line.IndexOf("[WARN]", StringComparison.OrdinalIgnoreCase) >= 0 ||
                line.IndexOf("[DOWN]", StringComparison.OrdinalIgnoreCase) >= 0 ||
                line.IndexOf("SLOWDOWN", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return ColWarn;
            }
            if (line.IndexOf("[OK]", StringComparison.OrdinalIgnoreCase) >= 0 ||
                line.IndexOf("TOOL_CALL_OK", StringComparison.OrdinalIgnoreCase) >= 0 ||
                line.IndexOf("DEPLOY_OK", StringComparison.OrdinalIgnoreCase) >= 0 ||
                line.IndexOf("HF_PUSH_OK", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return ColSuccess;
            }
            return ColText;
        }
    }
}
