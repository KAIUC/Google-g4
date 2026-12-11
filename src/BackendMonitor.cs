using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

namespace ColabControl
{
    internal sealed class PortSnapshot
    {
        public int Port;
        public bool Online;
        public string Engine;
        public string ModelId;
        public double DecodeTps;
        public double TotalGenTokens;
        public double DecodeTokens;
        public double DecodeExecSeconds;
        public bool HasDecodeExecSeconds;
        public double TotalPromptTokens;
        public double CacheHitPercent;
        public bool HasCacheHitPercent;
        public double KvUsagePercent;
        public bool HasKvUsagePercent;
        public double SpecAcceptRatePercent;
        public bool HasSpecAcceptRate;
        public double SpecAcceptLength;
        public int ActiveRequests;
        public int ActiveContextTokens;
        public double MaxContextTokens;
        public DateTime SampledAtUtc;
    }

    internal sealed class CloudStatusSnapshot
    {
        public bool QuerySucceeded;
        public string ErrorMessage;
        public int ActiveAssignments;
        public string SessionName;
        public string InstanceId;
        public string HardwareName;
        public string RegionLabel;
        public string SessionSummary;
        public string CompactSessionLabel;
        public string BalanceText;
        public string BurnRateText;
        public bool HasHardware;
        public string GpuName;
        public double VramUsedMib;
        public double VramTotalMib;
        public int GpuUtilPercent;
        public int GpuTempC;
        public double RamAvailGib;
        public double RamTotalGib;
        public int DiskAvailGb;
        public DateTime UpdatedAt;
    }

    internal sealed class BackendMonitor
    {
        private sealed class PortTracker
        {
            public bool HasPrev;
            public double PrevGenTokens;
            public double PrevDecodeTokens;
            public double PrevDecodeExecSeconds;
            public bool HasPrevDecodeExec;
            public double LastDecodeTps;
            public DateTime PrevTimeUtc;
            public bool HasModelsCache;
            public DateTime ModelsCachedAtUtc;
            public string CachedModelId;
            public string CachedEngine;
            public double CachedMaxContextTokens;
            public readonly List<double> TpsHistory = new List<double>();
        }

        static BackendMonitor()
        {
            if (ServicePointManager.DefaultConnectionLimit < 8)
            {
                ServicePointManager.DefaultConnectionLimit = 8;
            }
            ServicePointManager.Expect100Continue = false;
        }

        private readonly Dictionary<int, PortTracker> _trackers = new Dictionary<int, PortTracker>();
        private static readonly Regex MetricLineRegex = new Regex(
            @"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)",
            RegexOptions.Compiled);
        private static readonly Regex ModelIdRegex = new Regex("\"id\"\\s*:\\s*\"([^\"]+)\"", RegexOptions.Compiled);
        private static readonly Regex OwnedByRegex = new Regex("\"owned_by\"\\s*:\\s*\"([^\"]+)\"", RegexOptions.Compiled);
        private static readonly Regex MaxLenRegex = new Regex("\"(?:max_model_len|n_ctx)\"\\s*:\\s*(\\d+)", RegexOptions.Compiled);
        private static readonly Regex IsProcessingRegex = new Regex("\"is_processing\"\\s*:\\s*true", RegexOptions.Compiled);
        private static readonly Regex InfernixKeyRegex = new Regex("\"infernix\"\\s*:\\s*\\{", RegexOptions.Compiled);
        private static readonly Regex PromptTokensRegex = new Regex("\"prompt_tokens\"\\s*:\\s*(\\d+)", RegexOptions.Compiled);
        private static readonly Regex CachedTokensRegex = new Regex("\"cached_tokens\"\\s*:\\s*(\\d+)", RegexOptions.Compiled);
        private static readonly Regex ComputedPromptTokensRegex = new Regex("\"computed_prompt_tokens\"\\s*:\\s*(\\d+)", RegexOptions.Compiled);
        private static readonly Regex LlamaPromptTokensRegex = new Regex("\"n_prompt_tokens\"\\s*:\\s*(\\d+)", RegexOptions.Compiled);

        public BackendMonitor()
        {
            _trackers[8080] = new PortTracker();
            _trackers[18080] = new PortTracker();
        }

        public double[] GetHistory(int port)
        {
            PortTracker tr;
            if (!_trackers.TryGetValue(port, out tr))
            {
                return new double[0];
            }
            lock (tr.TpsHistory)
            {
                return tr.TpsHistory.ToArray();
            }
        }

        public Task<PortSnapshot> PollPortAsync(int port)
        {
            return Task.Run(delegate
            {
                return PollPortSync(port);
            });
        }

        private PortSnapshot PollPortSync(int port)
        {
            PortSnapshot snap = new PortSnapshot();
            snap.Port = port;
            snap.SampledAtUtc = DateTime.UtcNow;
            snap.Engine = "-";
            snap.ModelId = "未连接";

            PortTracker tr = _trackers[port];
            bool useCache = false;
            string cachedModelId = null;
            string cachedEngine = null;
            double cachedMaxCtx = 0.0;
            lock (tr)
            {
                if (tr.HasModelsCache && (snap.SampledAtUtc - tr.ModelsCachedAtUtc).TotalSeconds < 30.0)
                {
                    useCache = true;
                    cachedModelId = tr.CachedModelId;
                    cachedEngine = tr.CachedEngine;
                    cachedMaxCtx = tr.CachedMaxContextTokens;
                }
            }

            string metricsText = null;
            if (useCache)
            {
                metricsText = HttpGetLocal(string.Format("http://127.0.0.1:{0}/metrics", port), 2000);
                if (!string.IsNullOrEmpty(metricsText))
                {
                    snap.Online = true;
                    snap.ModelId = string.IsNullOrEmpty(cachedModelId) ? "在线" : cachedModelId;
                    snap.Engine = string.IsNullOrEmpty(cachedEngine) ? "-" : cachedEngine;
                    snap.MaxContextTokens = cachedMaxCtx;
                }
                else
                {
                    lock (tr)
                    {
                        tr.HasModelsCache = false;
                    }
                    useCache = false;
                }
            }

            if (!useCache)
            {
                string modelsJson = HttpGetLocal(string.Format("http://127.0.0.1:{0}/v1/models", port), 1800);
                if (string.IsNullOrEmpty(modelsJson))
                {
                    lock (tr)
                    {
                        tr.HasModelsCache = false;
                    }
                    RecordHistory(port, 0.0, false);
                    return snap;
                }

                snap.Online = true;
                Match mId = ModelIdRegex.Match(modelsJson);
                if (mId.Success) snap.ModelId = mId.Groups[1].Value;

                Match mOwn = OwnedByRegex.Match(modelsJson);
                if (mOwn.Success)
                {
                    string own = mOwn.Groups[1].Value.ToLowerInvariant();
                    if (own.Contains("sglang")) snap.Engine = "SGLang";
                    else if (own.Contains("llama")) snap.Engine = "llama.cpp";
                    else if (own.Contains("infernix")) snap.Engine = "Infernix";
                    else snap.Engine = mOwn.Groups[1].Value;
                }

                Match mCtx = MaxLenRegex.Match(modelsJson);
                double maxCtx;
                if (mCtx.Success && double.TryParse(mCtx.Groups[1].Value, out maxCtx))
                {
                    snap.MaxContextTokens = maxCtx;
                }

                lock (tr)
                {
                    tr.HasModelsCache = true;
                    tr.ModelsCachedAtUtc = snap.SampledAtUtc;
                    tr.CachedModelId = snap.ModelId;
                    tr.CachedEngine = snap.Engine;
                    tr.CachedMaxContextTokens = snap.MaxContextTokens;
                }

                metricsText = HttpGetLocal(string.Format("http://127.0.0.1:{0}/metrics", port), 2000);
            }

            if (!string.IsNullOrEmpty(metricsText))
            {
                ParseMetrics(metricsText, snap);
            }

            if (snap.Engine == "llama.cpp" || (snap.Engine == "Infernix" && snap.ActiveRequests > 0))
            {
                string slotsJson = HttpGetLocal(string.Format("http://127.0.0.1:{0}/slots", port), 1500);
                if (!string.IsNullOrEmpty(slotsJson))
                {
                    snap.ActiveContextTokens = ParseActiveContextTokensFromSlots(slotsJson, snap.Engine == "llama.cpp");
                }
            }

            ComputeRealtimeTps(port, snap);
            RecordHistory(port, snap.DecodeTps, true);
            return snap;
        }

        internal static int ParseActiveContextTokensFromSlots(string slotsJson, bool isLlama)
        {
            if (string.IsNullOrEmpty(slotsJson)) return 0;
            List<string> slotObjs = SplitTopLevelObjects(slotsJson);
            int maxActive = 0;
            int maxAny = 0;
            for (int i = 0; i < slotObjs.Count; i++)
            {
                string obj = slotObjs[i];
                int prompt = ExtractPromptTokensFromSlotObject(obj);
                if (prompt > maxAny) maxAny = prompt;
                if (IsProcessingRegex.IsMatch(obj) && prompt > maxActive)
                {
                    maxActive = prompt;
                }
            }
            if (maxActive > 0) return maxActive;
            return isLlama ? maxAny : 0;
        }

        private static int ExtractPromptTokensFromSlotObject(string slotObj)
        {
            if (string.IsNullOrEmpty(slotObj)) return 0;
            Match mInf = InfernixKeyRegex.Match(slotObj);
            if (mInf.Success)
            {
                int bracePos = slotObj.IndexOf('{', mInf.Index);
                string infObj = ExtractBalancedBraceObject(slotObj, bracePos);
                if (!string.IsNullOrEmpty(infObj))
                {
                    int pVal = MatchInt(PromptTokensRegex, infObj);
                    if (pVal > 0) return pVal;
                    int cVal = MatchInt(CachedTokensRegex, infObj);
                    int compVal = MatchInt(ComputedPromptTokensRegex, infObj);
                    if (cVal + compVal > 0) return cVal + compVal;
                }
            }
            return MatchInt(LlamaPromptTokensRegex, slotObj);
        }

        private static int MatchInt(Regex rx, string text)
        {
            Match m = rx.Match(text);
            int val;
            if (m.Success && int.TryParse(m.Groups[1].Value, out val))
            {
                return val;
            }
            return 0;
        }

        private static List<string> SplitTopLevelObjects(string json)
        {
            List<string> list = new List<string>();
            if (string.IsNullOrEmpty(json)) return list;
            int depth = 0;
            int start = -1;
            bool inString = false;
            bool escape = false;
            for (int i = 0; i < json.Length; i++)
            {
                char ch = json[i];
                if (inString)
                {
                    if (escape) { escape = false; }
                    else if (ch == '\\') { escape = true; }
                    else if (ch == '"') { inString = false; }
                    continue;
                }
                if (ch == '"')
                {
                    inString = true;
                }
                else if (ch == '{')
                {
                    if (depth == 0) start = i;
                    depth++;
                }
                else if (ch == '}')
                {
                    if (depth > 0)
                    {
                        depth--;
                        if (depth == 0 && start >= 0)
                        {
                            list.Add(json.Substring(start, i - start + 1));
                            start = -1;
                        }
                    }
                }
            }
            return list;
        }

        private static string ExtractBalancedBraceObject(string json, int openBraceIdx)
        {
            if (string.IsNullOrEmpty(json) || openBraceIdx < 0 || openBraceIdx >= json.Length || json[openBraceIdx] != '{')
            {
                return null;
            }
            int depth = 0;
            bool inString = false;
            bool escape = false;
            for (int i = openBraceIdx; i < json.Length; i++)
            {
                char ch = json[i];
                if (inString)
                {
                    if (escape) { escape = false; }
                    else if (ch == '\\') { escape = true; }
                    else if (ch == '"') { inString = false; }
                    continue;
                }
                if (ch == '"')
                {
                    inString = true;
                }
                else if (ch == '{')
                {
                    depth++;
                }
                else if (ch == '}')
                {
                    depth--;
                    if (depth == 0)
                    {
                        return json.Substring(openBraceIdx, i - openBraceIdx + 1);
                    }
                }
            }
            return null;
        }

        private void ParseMetrics(string raw, PortSnapshot snap)
        {
            double sglGen = 0, sglPrompt = 0, sglDevHit = 0, sglInput = 0, sglActive = 0, sglGaugeTps = 0;
            double sglDecodeSeqLens = 0, sglUsedTokens = 0, sglEvictableTokens = 0;
            double sglTokenUsage = 0, sglCacheHitRate = 0, sglSpecAccRate = 0, sglSpecAccLen = 0;
            bool hasSgl = false, hasSglGauge = false, hasSglTokenUsage = false, hasSglCacheHitRate = false, hasSglSpecRate = false;

            double llamaGen = 0, llamaPrompt = 0, llamaCached = 0, llamaGaugeTps = 0, llamaActive = 0;
            bool hasLlama = false;

            double infGen = 0, infDecode = 0, infDecodeSec = 0, infPrompt = 0, infCached = 0, infActive = 0;
            double infKvUsed = 0, infKvCap = 0, infSpecDraft = 0, infSpecAcc = 0, infSpecRounds = 0, infMaxCtx = 0;
            bool hasInf = false, hasInfDecode = false, hasInfDecodeSec = false;

            using (StringReader sr = new StringReader(raw))
            {
                string line;
                while ((line = sr.ReadLine()) != null)
                {
                    if (line.Length == 0 || line[0] == '#') continue;
                    Match m = MetricLineRegex.Match(line);
                    if (!m.Success) continue;

                    string name = m.Groups[1].Value;
                    string labels = m.Groups[2].Value ?? "";
                    double val;
                    if (!double.TryParse(m.Groups[3].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out val))
                    {
                        continue;
                    }
                    if (double.IsNaN(val) || double.IsInfinity(val)) continue;

                    if (name == "sglang:generation_tokens_total")
                    {
                        sglGen += val; hasSgl = true;
                    }
                    else if (name == "sglang:prompt_tokens_total")
                    {
                        sglPrompt += val; hasSgl = true;
                    }
                    else if (name == "sglang:prefill_effective_tokens_total")
                    {
                        if (labels.Contains("mode=\"device_hit\"")) sglDevHit += val;
                        else if (labels.Contains("mode=\"input\"")) sglInput += val;
                        hasSgl = true;
                    }
                    else if (name == "sglang:http_requests_active" && labels.Contains("/v1/chat/completions"))
                    {
                        sglActive += val; hasSgl = true;
                    }
                    else if (name == "sglang:num_running_reqs")
                    {
                        if (val > sglActive) sglActive = val;
                        hasSgl = true;
                    }
                    else if (name == "sglang:gen_throughput")
                    {
                        sglGaugeTps = val; hasSglGauge = true; hasSgl = true;
                    }
                    else if (name == "sglang:decode_sum_seq_lens")
                    {
                        sglDecodeSeqLens = val; hasSgl = true;
                    }
                    else if (name == "sglang:num_used_tokens")
                    {
                        sglUsedTokens = val; hasSgl = true;
                    }
                    else if (name == "sglang:kv_evictable_tokens")
                    {
                        sglEvictableTokens = val; hasSgl = true;
                    }
                    else if (name == "sglang:token_usage")
                    {
                        sglTokenUsage = val; hasSglTokenUsage = true; hasSgl = true;
                    }
                    else if (name == "sglang:cache_hit_rate")
                    {
                        sglCacheHitRate = val; hasSglCacheHitRate = true; hasSgl = true;
                    }
                    else if (name == "sglang:spec_accept_rate")
                    {
                        sglSpecAccRate = val; hasSglSpecRate = true; hasSgl = true;
                    }
                    else if (name == "sglang:spec_accept_length")
                    {
                        sglSpecAccLen = val; hasSgl = true;
                    }
                    else if (name == "llamacpp:tokens_predicted_total")
                    {
                        llamaGen = val; hasLlama = true;
                    }
                    else if (name == "llamacpp:prompt_tokens_total")
                    {
                        llamaPrompt = val; hasLlama = true;
                    }
                    else if (name == "llamacpp:prompt_tokens_cached_total")
                    {
                        llamaCached = val; hasLlama = true;
                    }
                    else if (name == "llamacpp:predicted_tokens_seconds")
                    {
                        llamaGaugeTps = val; hasLlama = true;
                    }
                    else if (name == "llamacpp:requests_processing")
                    {
                        llamaActive = val; hasLlama = true;
                    }
                    else if (name == "infernix_generation_tokens_total")
                    {
                        infGen = val; hasInf = true;
                    }
                    else if (name == "infernix_decode_tokens_total")
                    {
                        infDecode = val; hasInfDecode = true; hasInf = true;
                    }
                    else if (name == "infernix_execution_seconds_total" && labels.Contains("kind=\"decode\""))
                    {
                        infDecodeSec = val; hasInfDecodeSec = true; hasInf = true;
                    }
                    else if (name == "infernix_prompt_tokens_total")
                    {
                        infPrompt = val; hasInf = true;
                    }
                    else if (name == "infernix_prompt_tokens_cached_total")
                    {
                        infCached = val; hasInf = true;
                    }
                    else if (name == "infernix_requests_running" || name == "infernix_requests_decode_ready" || name == "infernix_requests_prefilling")
                    {
                        if (val > infActive) infActive = val;
                        hasInf = true;
                    }
                    else if (name == "infernix_device_kv_used_pages")
                    {
                        infKvUsed = val; hasInf = true;
                    }
                    else if (name == "infernix_device_kv_capacity_pages")
                    {
                        infKvCap = val; hasInf = true;
                    }
                    else if (name == "infernix_spec_decode_draft_tokens_total")
                    {
                        infSpecDraft = val; hasInf = true;
                    }
                    else if (name == "infernix_spec_decode_accepted_tokens_total")
                    {
                        infSpecAcc = val; hasInf = true;
                    }
                    else if (name == "infernix_spec_decode_rounds_total")
                    {
                        infSpecRounds = val; hasInf = true;
                    }
                    else if (name == "infernix_max_context_tokens")
                    {
                        infMaxCtx = val; hasInf = true;
                    }
                }
            }

            if (hasSgl)
            {
                snap.Engine = "SGLang";
                snap.TotalGenTokens = sglGen;
                snap.TotalPromptTokens = sglPrompt;
                snap.ActiveRequests = (int)Math.Round(sglActive);
                if (hasSglGauge && sglGaugeTps > 0.1) snap.DecodeTps = sglGaugeTps;
                double denom = sglDevHit + sglInput;
                if (denom > 0)
                {
                    snap.CacheHitPercent = (sglDevHit / denom) * 100.0;
                    snap.HasCacheHitPercent = true;
                }
                else if (hasSglCacheHitRate)
                {
                    snap.CacheHitPercent = sglCacheHitRate <= 1.0 ? (sglCacheHitRate * 100.0) : sglCacheHitRate;
                    snap.HasCacheHitPercent = true;
                }
                if (hasSglTokenUsage)
                {
                    snap.KvUsagePercent = sglTokenUsage <= 1.0 ? (sglTokenUsage * 100.0) : sglTokenUsage;
                    snap.HasKvUsagePercent = true;
                }
                if (hasSglSpecRate && sglSpecAccRate > 0.0)
                {
                    snap.SpecAcceptRatePercent = sglSpecAccRate <= 1.0 ? (sglSpecAccRate * 100.0) : sglSpecAccRate;
                    snap.HasSpecAcceptRate = true;
                    snap.SpecAcceptLength = sglSpecAccLen;
                }
                if (snap.ActiveRequests > 0)
                {
                    double nonEvict = Math.Max(0.0, sglUsedTokens - sglEvictableTokens);
                    snap.ActiveContextTokens = (int)Math.Round(Math.Max(sglDecodeSeqLens, nonEvict));
                }
            }
            else if (hasLlama)
            {
                snap.Engine = "llama.cpp";
                snap.TotalGenTokens = llamaGen;
                snap.TotalPromptTokens = llamaPrompt;
                snap.ActiveRequests = (int)Math.Round(llamaActive);
                if (llamaGaugeTps > 0.1) snap.DecodeTps = llamaGaugeTps;
                double denom = llamaPrompt + llamaCached;
                if (denom > 0)
                {
                    snap.CacheHitPercent = (llamaCached / denom) * 100.0;
                    snap.HasCacheHitPercent = true;
                }
            }
            else if (hasInf)
            {
                snap.Engine = "Infernix";
                snap.TotalGenTokens = infGen;
                snap.DecodeTokens = hasInfDecode ? infDecode : infGen;
                snap.DecodeExecSeconds = infDecodeSec;
                snap.HasDecodeExecSeconds = hasInfDecodeSec;
                snap.TotalPromptTokens = infPrompt;
                snap.ActiveRequests = (int)Math.Round(infActive);
                if (snap.MaxContextTokens <= 0.0 && infMaxCtx > 0.0)
                {
                    snap.MaxContextTokens = infMaxCtx;
                }
                if (infPrompt > 0)
                {
                    snap.CacheHitPercent = Math.Min(100.0, Math.Max(0.0, (infCached / infPrompt) * 100.0));
                    snap.HasCacheHitPercent = true;
                }
                if (infKvCap > 0.0)
                {
                    snap.KvUsagePercent = (infKvUsed / infKvCap) * 100.0;
                    snap.HasKvUsagePercent = true;
                }
                if (infSpecDraft > 0.0)
                {
                    snap.SpecAcceptRatePercent = (infSpecAcc / infSpecDraft) * 100.0;
                    snap.HasSpecAcceptRate = true;
                    if (infSpecRounds > 0.0)
                    {
                        snap.SpecAcceptLength = (infSpecAcc / infSpecRounds) + 1.0;
                    }
                }
            }
        }

        private void ComputeRealtimeTps(int port, PortSnapshot snap)
        {
            PortTracker tr = _trackers[port];
            lock (tr)
            {
                if (tr.HasPrev)
                {
                    double dt = (snap.SampledAtUtc - tr.PrevTimeUtc).TotalSeconds;
                    double dTok = snap.TotalGenTokens - tr.PrevGenTokens;
                    double dDecTok = snap.DecodeTokens - tr.PrevDecodeTokens;
                    double dDecSec = snap.DecodeExecSeconds - tr.PrevDecodeExecSeconds;
                    bool infCounterReset = snap.Engine == "Infernix" && snap.HasDecodeExecSeconds && tr.HasPrevDecodeExec && (dDecTok < 0 || dDecSec < 0);
                    if (dTok < 0 || infCounterReset)
                    {
                        tr.PrevGenTokens = snap.TotalGenTokens;
                        tr.PrevDecodeTokens = snap.DecodeTokens;
                        tr.PrevDecodeExecSeconds = snap.DecodeExecSeconds;
                        tr.HasPrevDecodeExec = snap.HasDecodeExecSeconds;
                        tr.PrevTimeUtc = snap.SampledAtUtc;
                        tr.LastDecodeTps = 0.0;
                        snap.DecodeTps = 0.0;
                        return;
                    }
                    if (dt < 1.5)
                    {
                        if (snap.DecodeTps <= 0.1)
                        {
                            snap.DecodeTps = tr.LastDecodeTps;
                        }
                        return;
                    }
                    if (snap.Engine == "Infernix" && snap.HasDecodeExecSeconds && tr.HasPrevDecodeExec && dDecTok > 0)
                    {
                        snap.DecodeTps = dDecSec > 0.05 ? (dDecTok / dDecSec) : (dDecTok / dt);
                    }
                    else if (dTok > 0)
                    {
                        double calcTps = dTok / dt;
                        if (snap.DecodeTps <= 0.1 || snap.Engine == "SGLang" || snap.Engine == "Infernix")
                        {
                            snap.DecodeTps = calcTps;
                        }
                    }
                    else if (snap.ActiveRequests == 0)
                    {
                        snap.DecodeTps = 0.0;
                    }
                }
                tr.HasPrev = true;
                tr.PrevGenTokens = snap.TotalGenTokens;
                tr.PrevDecodeTokens = snap.DecodeTokens;
                tr.PrevDecodeExecSeconds = snap.DecodeExecSeconds;
                tr.HasPrevDecodeExec = snap.HasDecodeExecSeconds;
                tr.PrevTimeUtc = snap.SampledAtUtc;
                tr.LastDecodeTps = snap.DecodeTps;
            }
        }

        private void RecordHistory(int port, double tps, bool online)
        {
            PortTracker tr;
            if (!_trackers.TryGetValue(port, out tr)) return;
            lock (tr.TpsHistory)
            {
                tr.TpsHistory.Add(online ? tps : 0.0);
                while (tr.TpsHistory.Count > 45)
                {
                    tr.TpsHistory.RemoveAt(0);
                }
            }
        }

        private static string HttpGetLocal(string url, int timeoutMs)
        {
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
                req.Method = "GET";
                req.Proxy = null;
                req.Timeout = timeoutMs;
                req.ReadWriteTimeout = timeoutMs;
                req.KeepAlive = true;
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                {
                    if ((int)resp.StatusCode != 200) return null;
                    using (Stream stream = resp.GetResponseStream())
                    {
                        if (stream == null) return null;
                        using (StreamReader reader = new StreamReader(stream, Encoding.UTF8))
                        {
                            return reader.ReadToEnd();
                        }
                    }
                }
            }
            catch
            {
                return null;
            }
        }

        public static Task<CloudStatusSnapshot> QueryCloudStatusAsync()
        {
            return Task.Run(delegate
            {
                CloudStatusSnapshot cs = new CloudStatusSnapshot();
                cs.UpdatedAt = DateTime.Now;
                cs.BalanceText = "--";
                cs.BurnRateText = "--";
                cs.SessionSummary = "查询中...";

                if (!File.Exists(AppPaths.ColabExe))
                {
                    if (TrySupplementFromLocalRelay8787(cs))
                    {
                        cs.QuerySucceeded = true;
                        return cs;
                    }
                    cs.ErrorMessage = "未找到 colab.exe";
                    cs.SessionSummary = "未安装 Colab CLI";
                    return cs;
                }

                string sessOut = RunColabQuick("sessions");
                string usageOut = RunColabQuick("usage");

                if (string.IsNullOrEmpty(sessOut) && string.IsNullOrEmpty(usageOut))
                {
                    if (TrySupplementFromLocalRelay8787(cs))
                    {
                        cs.QuerySucceeded = true;
                        return cs;
                    }
                    cs.ErrorMessage = "Colab 查询超时或网络闪断";
                    cs.SessionSummary = "查询失败（可重试）";
                    return cs;
                }

                cs.QuerySucceeded = true;
                if (!string.IsNullOrEmpty(sessOut))
                {
                    string[] lines = sessOut.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                    List<string> active = new List<string>();
                    for (int i = 0; i < lines.Length; i++)
                    {
                        string t = lines[i].Trim();
                        if (t.StartsWith("[") && !t.StartsWith("[colab]"))
                        {
                            active.Add(t);
                        }
                    }
                    if (active.Count > 0)
                    {
                        cs.SessionSummary = active[0];
                        cs.CompactSessionLabel = BuildCompactSessionLabel(active[0]);
                        cs.ActiveAssignments = active.Count;
                        ParseSessionDetails(active[0], cs);
                    }
                    else if (sessOut.IndexOf("No active sessions", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        cs.SessionSummary = "无运行中云端实例（0 扣点）";
                        cs.CompactSessionLabel = cs.SessionSummary;
                        cs.ActiveAssignments = 0;
                    }
                    else
                    {
                        cs.SessionSummary = "状态待复核";
                        cs.CompactSessionLabel = cs.SessionSummary;
                    }
                }

                if (!string.IsNullOrEmpty(usageOut))
                {
                    Match mBal = Regex.Match(usageOut, @"Current balance:\s*([^\r\n]+)");
                    if (mBal.Success) cs.BalanceText = mBal.Groups[1].Value.Trim().Replace(" compute units", " CU");

                    Match mRate = Regex.Match(usageOut, @"Usage rate:\s*([^\r\n]+)");
                    if (mRate.Success) cs.BurnRateText = mRate.Groups[1].Value.Trim();

                    Match mCnt = Regex.Match(usageOut, @"Active assignments:\s*(\d+)");
                    int cnt;
                    if (mCnt.Success && int.TryParse(mCnt.Groups[1].Value, out cnt))
                    {
                        cs.ActiveAssignments = cnt;
                    }
                }

                bool isOrphanSession = string.Equals(cs.SessionName, "?", StringComparison.Ordinal);
                if (cs.ActiveAssignments > 0 && !string.IsNullOrEmpty(cs.SessionName) && !isOrphanSession)
                {
                    QueryCloudHardwareSync(cs.SessionName, cs);
                }

                if (isOrphanSession || !cs.HasHardware || cs.ActiveAssignments == 0)
                {
                    TrySupplementFromLocalRelay8787(cs);
                }
                return cs;
            });
        }

        private static bool TrySupplementFromLocalRelay8787(CloudStatusSnapshot cs)
        {
            if (cs == null) return false;
            if (!TaskRunner.IsLocalTcpPortListening(8787, 120)) return false;
            string json = HttpGetLocal("http://127.0.0.1:8787/api/status?skip_cloud=0", 12000);
            if (string.IsNullOrEmpty(json)) return false;
            return ApplyRelayStatusJsonToCloudSnapshot(json, cs);
        }

        internal static bool ApplyRelayStatusJsonToCloudSnapshot(string json, CloudStatusSnapshot cs)
        {
            if (string.IsNullOrEmpty(json) || cs == null) return false;
            bool updated = false;

            Match mAct = Regex.Match(json, "\"active_assignments\"\\s*:\\s*(\\d+)");
            int act;
            if (mAct.Success && int.TryParse(mAct.Groups[1].Value, out act))
            {
                if (act > 0 || cs.ActiveAssignments <= 0)
                {
                    cs.ActiveAssignments = act;
                    updated = true;
                }
            }

            Match mBal = Regex.Match(json, "\"balance\"\\s*:\\s*\"([^\"]+)\"");
            if (mBal.Success && !string.IsNullOrWhiteSpace(mBal.Groups[1].Value))
            {
                cs.BalanceText = mBal.Groups[1].Value.Trim().Replace(" compute units", " CU");
                updated = true;
            }

            Match mRate = Regex.Match(json, "\"usage_rate\"\\s*:\\s*\"([^\"]+)\"");
            if (mRate.Success && !string.IsNullOrWhiteSpace(mRate.Groups[1].Value))
            {
                cs.BurnRateText = mRate.Groups[1].Value.Trim();
                updated = true;
            }

            Match mSessions = Regex.Match(json, "\"cloud_sessions\"\\s*:\\s*\\[([\\s\\S]*?)\\]");
            if (mSessions.Success)
            {
                List<string> sessObjs = SplitTopLevelObjects(mSessions.Groups[1].Value);
                string pickedObj = null;
                for (int i = 0; i < sessObjs.Count; i++)
                {
                    if (Regex.IsMatch(sessObjs[i], "\"is_gpu\"\\s*:\\s*true", RegexOptions.IgnoreCase))
                    {
                        pickedObj = sessObjs[i];
                        break;
                    }
                }
                if (pickedObj == null && sessObjs.Count > 0) pickedObj = sessObjs[0];

                if (!string.IsNullOrEmpty(pickedObj))
                {
                    Match mName = Regex.Match(pickedObj, "\"name\"\\s*:\\s*\"([^\"]+)\"");
                    Match mEp = Regex.Match(pickedObj, "\"endpoint\"\\s*:\\s*\"([^\"]+)\"");
                    Match mHw = Regex.Match(pickedObj, "\"hardware\"\\s*:\\s*\"([^\"]+)\"");
                    Match mVar = Regex.Match(pickedObj, "\"variant\"\\s*:\\s*\"([^\"]+)\"");

                    string sName = mName.Success ? mName.Groups[1].Value.Trim() : "";
                    string sEp = mEp.Success ? mEp.Groups[1].Value.Trim() : "";
                    string sHw = mHw.Success ? mHw.Groups[1].Value.Trim() : "";
                    string sVar = mVar.Success ? mVar.Groups[1].Value.Trim() : "";

                    if (!string.IsNullOrEmpty(sName) && (string.IsNullOrEmpty(cs.SessionName) || cs.SessionName == "?" || sName != "?"))
                    {
                        cs.SessionName = sName;
                    }
                    if (!string.IsNullOrEmpty(sHw)) cs.HardwareName = sHw;
                    if (!string.IsNullOrEmpty(sEp))
                    {
                        cs.InstanceId = sEp;
                        Match mZone = Regex.Match(sEp, @"gpu-[a-z0-9]+-[a-z0-9]+-([a-z0-9]+)-[a-z0-9]+", RegexOptions.IgnoreCase);
                        if (mZone.Success) cs.RegionLabel = ResolveZoneLabel(mZone.Groups[1].Value);
                    }
                    if (!string.IsNullOrEmpty(sName) && !string.IsNullOrEmpty(sHw))
                    {
                        string vPart = string.IsNullOrEmpty(sVar) ? "" : (" " + sVar);
                        cs.CompactSessionLabel = string.Format("{0} · {1}{2}", sName, sHw, vPart);
                        cs.SessionSummary = string.Format("[{0}] {1} | Hardware: {2} | Variant: {3}", sName, sEp, sHw, sVar);
                        updated = true;
                    }
                }
            }

            if (cs.ActiveAssignments == 0 && (string.IsNullOrEmpty(cs.SessionSummary) || cs.SessionSummary == "查询中..." || cs.SessionSummary == "查询失败（可重试）"))
            {
                cs.SessionSummary = "无运行中云端实例（0 扣点）";
                cs.CompactSessionLabel = cs.SessionSummary;
                updated = true;
            }

            Match mVram = Regex.Match(json, "\"vram\"\\s*:\\s*\"([^\"]+)\"");
            if (mVram.Success && !string.IsNullOrWhiteSpace(mVram.Groups[1].Value))
            {
                string[] parts = mVram.Groups[1].Value.Split(',');
                if (parts.Length >= 3)
                {
                    cs.GpuName = parts[0].Trim();
                    double vUsed = ParseLeadingNumber(parts[1]);
                    double vTot = ParseLeadingNumber(parts[2]);
                    if (vTot > 0)
                    {
                        cs.VramUsedMib = vUsed;
                        cs.VramTotalMib = vTot;
                        cs.HasHardware = true;
                        updated = true;
                    }
                    if (parts.Length >= 4)
                    {
                        cs.GpuUtilPercent = (int)Math.Round(ParseLeadingNumber(parts[3]));
                    }
                }
            }

            Match mRam = Regex.Match(json, "\"ram_avail_gib\"\\s*:\\s*([0-9]+(?:\\.[0-9]+)?)");
            double ramAvail;
            if (mRam.Success && double.TryParse(mRam.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out ramAvail))
            {
                cs.RamAvailGib = ramAvail;
                updated = true;
            }

            return updated;
        }

        private static double ParseLeadingNumber(string text)
        {
            if (string.IsNullOrWhiteSpace(text)) return 0.0;
            Match m = Regex.Match(text, @"([0-9]+(?:\.[0-9]+)?)");
            double val;
            if (m.Success && double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out val))
            {
                return val;
            }
            return 0.0;
        }

        private static void ParseSessionDetails(string rawLine, CloudStatusSnapshot cs)
        {
            if (string.IsNullOrEmpty(rawLine) || cs == null) return;
            Match mName = Regex.Match(rawLine, @"^\[([^\]]+)\]");
            if (mName.Success) cs.SessionName = mName.Groups[1].Value.Trim();

            Match mHw = Regex.Match(rawLine, @"Hardware:\s*([^|\r\n]+)");
            if (mHw.Success) cs.HardwareName = mHw.Groups[1].Value.Trim();

            Match mInst = Regex.Match(rawLine, @"(gpu-[a-z0-9]+-[a-z0-9]+-([a-z0-9]+)-[a-z0-9]+)", RegexOptions.IgnoreCase);
            if (mInst.Success)
            {
                cs.InstanceId = mInst.Groups[1].Value;
                cs.RegionLabel = ResolveZoneLabel(mInst.Groups[2].Value);
            }
        }

        private static string ResolveZoneLabel(string zoneToken)
        {
            if (string.IsNullOrEmpty(zoneToken)) return "云端在线";
            string z = zoneToken.ToLowerInvariant();
            if (z.StartsWith("use5")) return "美东 · 俄亥俄";
            if (z.StartsWith("use4")) return "美东 · 弗吉尼亚";
            if (z.StartsWith("use1")) return "美东 · 南卡";
            if (z.StartsWith("usc1")) return "美中 · 爱荷华";
            if (z.StartsWith("usw")) return "美西节点";
            if (z.StartsWith("euw4")) return "欧洲 · 荷兰";
            if (z.StartsWith("euw")) return "欧洲节点";
            if (z.StartsWith("ass") || z.StartsWith("ane") || z.StartsWith("ase")) return "亚洲节点";
            return zoneToken;
        }

        private static void QueryCloudHardwareSync(string sessionName, CloudStatusSnapshot cs)
        {
            string tmpPy = Path.Combine(Path.GetTempPath(), "colab_hw_" + Guid.NewGuid().ToString("N") + ".py");
            try
            {
                const string pyCode =
                    "import os, subprocess\n" +
                    "g = subprocess.run(['nvidia-smi','--query-gpu=name,memory.used,memory.total,utilization.gpu,temperature.gpu','--format=csv,noheader,nounits'], text=True, capture_output=True).stdout.strip().splitlines()\n" +
                    "if g: print('HW_GPU|' + g[0])\n" +
                    "mi = {}\n" +
                    "with open('/proc/meminfo') as f:\n" +
                    "    for ln in f:\n" +
                    "        p = ln.split()\n" +
                    "        if len(p) >= 2: mi[p[0].rstrip(':')] = int(p[1])\n" +
                    "if 'MemTotal' in mi and 'MemAvailable' in mi:\n" +
                    "    print('HW_RAM|%d %d' % (mi['MemTotal'] // 1024, mi['MemAvailable'] // 1024))\n" +
                    "st = os.statvfs('/content')\n" +
                    "print('HW_DISK|%d' % ((st.f_bavail * st.f_frsize) // (1024 * 1024 * 1024)))\n";
                File.WriteAllText(tmpPy, pyCode, new UTF8Encoding(false));

                string args = string.Format("exec -s \"{0}\" -f \"{1}\"", sessionName, tmpPy);
                string output = RunColabQuick(args);
                if (string.IsNullOrEmpty(output)) return;

                string[] lines = output.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < lines.Length; i++)
                {
                    string ln = lines[i].Trim();
                    if (ln.StartsWith("HW_GPU|", StringComparison.Ordinal))
                    {
                        string[] parts = ln.Substring(7).Split(',');
                        if (parts.Length >= 5)
                        {
                            cs.GpuName = parts[0].Trim();
                            double vUsed, vTot;
                            int util, temp;
                            if (double.TryParse(parts[1].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out vUsed)) cs.VramUsedMib = vUsed;
                            if (double.TryParse(parts[2].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out vTot)) cs.VramTotalMib = vTot;
                            if (int.TryParse(parts[3].Trim(), out util)) cs.GpuUtilPercent = util;
                            if (int.TryParse(parts[4].Trim(), out temp)) cs.GpuTempC = temp;
                            if (cs.VramTotalMib > 0) cs.HasHardware = true;
                        }
                    }
                    else if (ln.StartsWith("HW_RAM|", StringComparison.Ordinal))
                    {
                        string[] parts = ln.Substring(7).Split(new char[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
                        double totM, avM;
                        if (parts.Length >= 2 &&
                            double.TryParse(parts[0], NumberStyles.Float, CultureInfo.InvariantCulture, out totM) &&
                            double.TryParse(parts[1], NumberStyles.Float, CultureInfo.InvariantCulture, out avM))
                        {
                            cs.RamTotalGib = totM / 1024.0;
                            cs.RamAvailGib = avM / 1024.0;
                        }
                    }
                    else if (ln.StartsWith("HW_DISK|", StringComparison.Ordinal))
                    {
                        int dGb;
                        if (int.TryParse(ln.Substring(8).Trim(), out dGb)) cs.DiskAvailGb = dGb;
                    }
                }
            }
            catch
            {
            }
            finally
            {
                try { if (File.Exists(tmpPy)) File.Delete(tmpPy); } catch { }
            }
        }

        private static string BuildCompactSessionLabel(string rawLine)
        {
            if (string.IsNullOrEmpty(rawLine)) return "";
            Match mName = Regex.Match(rawLine, @"^\[([^\]]+)\]");
            Match mHw = Regex.Match(rawLine, @"Hardware:\s*([^|\r\n]+)");
            Match mVar = Regex.Match(rawLine, @"Variant:\s*([^|\r\n]+)");
            if (mName.Success && mHw.Success)
            {
                string hw = mHw.Groups[1].Value.Trim();
                string v = mVar.Success ? (" " + mVar.Groups[1].Value.Trim()) : "";
                return string.Format("{0} · {1}{2}", mName.Groups[1].Value.Trim(), hw, v);
            }
            return rawLine;
        }

        private static string RunColabQuick(string args)
        {
            for (int attempt = 0; attempt < 2; attempt++)
            {
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo();
                    psi.FileName = AppPaths.ColabExe;
                    psi.Arguments = args;
                    psi.UseShellExecute = false;
                    psi.CreateNoWindow = true;
                    psi.RedirectStandardOutput = true;
                    psi.RedirectStandardError = true;
                    psi.StandardOutputEncoding = Encoding.UTF8;
                    psi.StandardErrorEncoding = Encoding.UTF8;
                    TaskRunner.ScrubProxyEnvironment(psi);

                    using (Process p = Process.Start(psi))
                    {
                        Task<string> outTask = p.StandardOutput.ReadToEndAsync();
                        Task<string> errTask = p.StandardError.ReadToEndAsync();
                        if (!p.WaitForExit(15000))
                        {
                            try { p.Kill(); } catch { }
                            continue;
                        }
                        string stdout = outTask.Result;
                        if (p.ExitCode == 0 && !string.IsNullOrEmpty(stdout))
                        {
                            return stdout;
                        }
                    }
                }
                catch
                {
                }
            }
            return null;
        }
    }
}
