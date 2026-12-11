param(
    [string]$Session = "colab-llm",
    [int]$LocalLlamaPort = 8080,
    [int]$LocalInfernixPort = 18080,
    [int]$LogTailLines = 20,
    [string]$Proxy = "",
    [switch]$SkipCloud
)

$ErrorActionPreference = "Continue"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
Initialize-ColabProxyEnv -Proxy $Proxy

Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ("  Colab + OpenCode 一键只读健康巡检 ({0})" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

$sessionAlive = $false

if (-not $SkipCloud) {
    Write-Host "`n[1/6] 云端 Colab 实例与计费余额" -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $colab)) {
        Write-Host "[ERROR] 未找到 colab.exe: $colab" -ForegroundColor Red
    } else {
        $sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
        if ($sessRes.ExitCode -eq 0) {
            Write-Host $sessRes.Output
            if ($sessRes.Output -match ("\[{0}\]" -f [regex]::Escape($Session))) {
                $sessionAlive = $true
            } else {
                Write-Host ("[WARN] 未发现活跃实例 [{0}]。" -f $Session) -ForegroundColor Yellow
            }
        } else {
            Write-Host ("[WARN] colab sessions 查询失败 (exit={0}): {1}" -f $sessRes.ExitCode, $sessRes.Output) -ForegroundColor Yellow
        }

        $usageRes = Invoke-ColabCliWithRetry -Arguments @("usage") -MaxAttempts 3 -ColabExe $colab
        if ($usageRes.ExitCode -eq 0) {
            Write-Host $usageRes.Output
        } else {
            Write-Host ("[WARN] colab usage 查询失败 (exit={0}): {1}" -f $usageRes.ExitCode, $usageRes.Output) -ForegroundColor Yellow
        }
    }

    Write-Host "`n[2/6] 云端 GPU / RAM / tmux / 127.0.0.1 监听校验" -ForegroundColor Cyan
    if (-not $sessionAlive) {
        Write-Host "跳过云端 exec 巡检（实例 [$Session] 未运行）。" -ForegroundColor Yellow
    } else {
        $inspectPy = @'
import json, re, subprocess

def run_out(cmd):
    p = subprocess.run(cmd, shell=True, text=True, capture_output=True)
    return (p.stdout or "") + (("\n" + p.stderr) if p.stderr else "")

gpu_summary = run_out("nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu,power.draw --format=csv,noheader")
gpu_procs = run_out("nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv,noheader")
free_h = run_out("free -h")
tmux_ls = run_out("tmux ls 2>&1")
ss_out = run_out("(ss -tlnp 2>/dev/null || netstat -tlnp 2>/dev/null) | grep -E ':18080\\b|:18081\\b' || true")

mem_avail_gib = None
try:
    with open("/proc/meminfo", "r", encoding="utf-8") as f:
        for line in f:
            if line.startswith("MemAvailable:"):
                mem_avail_gib = round(int(line.split()[1]) / 1048576.0, 2)
                break
except Exception:
    pass

non_loopback = []
loopback_ok = []
for ln in ss_out.splitlines():
    s = ln.strip()
    if not s:
        continue
    m = re.search(r'(\S+):(18080|18081)\b', s)
    if m:
        addr, port = m.group(1), m.group(2)
        if addr in ("127.0.0.1", "[::1]"):
            loopback_ok.append(f"{addr}:{port}")
        else:
            non_loopback.append(f"{addr}:{port} ({s})")

payload = {
    "gpu_summary": gpu_summary.strip(),
    "gpu_procs": gpu_procs.strip(),
    "free_h": free_h.strip(),
    "mem_avail_gib": mem_avail_gib,
    "tmux_ls": tmux_ls.strip(),
    "ss_out": ss_out.strip(),
    "loopback_ok": loopback_ok,
    "non_loopback": non_loopback,
}
print("CLOUD_HEALTH_JSON=" + json.dumps(payload))
'@
        $execRes = Invoke-ColabExecPy -Session $Session -PythonCode $inspectPy -TimeoutSec 35 -MaxAttempts 2 -ColabExe $colab
        if ($execRes.ExitCode -eq 0 -and $execRes.Output -match 'CLOUD_HEALTH_JSON=(\{.*\})') {
            $ch = $Matches[1] | ConvertFrom-Json
            Write-Host ("GPU:      {0}" -f $ch.gpu_summary) -ForegroundColor White
            if ($ch.gpu_procs) {
                Write-Host "GPU 进程:" -ForegroundColor Gray
                Write-Host $ch.gpu_procs
            }
            Write-Host "主机内存 (free -h):" -ForegroundColor Gray
            Write-Host $ch.free_h
            if ($null -ne $ch.mem_avail_gib) {
                if ([double]$ch.mem_avail_gib -lt 12.0) {
                    Write-Host ("[告警] 云端可用内存仅 {0:N2} GiB (< 12 GiB 阈值)，存在高 OOM 风险！建议运行 switch-colab-mode.ps1 -Mode both 或 -Mode llama 释放内存。" -f [double]$ch.mem_avail_gib) -ForegroundColor Red
                } else {
                    Write-Host ("[OK] 云端可用内存 {0:N2} GiB (>= 12 GiB 安全阈值)" -f [double]$ch.mem_avail_gib) -ForegroundColor Green
                }
            }
            Write-Host "tmux 会话:" -ForegroundColor Gray
            Write-Host $ch.tmux_ls
            Write-Host "监听端口 (18080/18081):" -ForegroundColor Gray
            if ($ch.ss_out) { Write-Host $ch.ss_out } else { Write-Host "(未检测到 18080/18081 监听)" -ForegroundColor Yellow }
            $badBinds = @($ch.non_loopback)
            $goodBinds = @($ch.loopback_ok)
            if ($badBinds.Count -gt 0) {
                Write-Host ("[安全告警] 检测到非 127.0.0.1 监听暴露: {0}" -f ($badBinds -join '; ')) -ForegroundColor Red
            } elseif ($goodBinds.Count -gt 0) {
                Write-Host ("[OK] 127.0.0.1 仅本机监听校验通过: {0}" -f ($goodBinds -join ', ')) -ForegroundColor Green
            }
        } else {
            Write-Host ("[WARN] 云端 exec 巡检失败 (exit={0}): {1}" -f $execRes.ExitCode, $execRes.Output) -ForegroundColor Yellow
        }
    }
} else {
    Write-Host "`n[1-2/6] 已跳过云端巡检 (-SkipCloud)" -ForegroundColor Gray
}

Write-Host "`n[3/6] 本机隧道进程与端口监听" -ForegroundColor Cyan
$pidText = if (Test-Path -LiteralPath $paths.PidFile) { (Get-Content -LiteralPath $paths.PidFile -Raw -ErrorAction SilentlyContinue).Trim() } else { "(无 tunnel.pid)" }
$bridgePidText = if (Test-Path -LiteralPath $paths.BridgePidFile) { (Get-Content -LiteralPath $paths.BridgePidFile -Raw -ErrorAction SilentlyContinue).Trim() } else { "(无 bridge.pid)" }
$directPidAlive = $false
if ($pidText -match '^\d+$') {
    $directPidAlive = ($null -ne (Get-Process -Id ([int]$pidText) -ErrorAction SilentlyContinue))
}
$bridgePidAlive = $false
if ($bridgePidText -match '^\d+$') {
    $bridgePidAlive = ($null -ne (Get-Process -Id ([int]$bridgePidText) -ErrorAction SilentlyContinue))
}
Write-Host ("tunnel.pid 记录: {0} ({1}) | bridge.pid 记录: {2} ({3})" -f $pidText, $(if ($directPidAlive) { "存活" } else { "未运行" }), $bridgePidText, $(if ($bridgePidAlive) { "存活" } else { "未运行" })) -ForegroundColor Gray
if ($bridgePidAlive -and $directPidAlive) {
    Write-Host "[告警] 同时检测到本机直连 (tunnel-colab-llm.ps1) 与服务器桥接 (client-bridge.ps1) 进程存活，存在互抢端口风险！" -ForegroundColor Red
} elseif ($bridgePidAlive) {
    Write-Host ("当前通道类型: 服务器桥接 (client-bridge.ps1, PID={0})" -f $bridgePidText) -ForegroundColor Cyan
} elseif ($directPidAlive) {
    Write-Host ("当前通道类型: 本机直连 (tunnel-colab-llm.ps1, PID={0})" -f $pidText) -ForegroundColor Green
} else {
    Write-Host "当前通道类型: 未检测到存活隧道 PID" -ForegroundColor Gray
}

$selfExclude = Get-ColabAncestorPids -StartPid $PID
$tProcs = @(Get-ColabTunnelProcesses -ToolDir $toolDir -ExcludePids $selfExclude)
if ($tProcs.Count -eq 0) {
    Write-Host "[WARN] 本机未检测到运行中的 Colab 隧道进程。" -ForegroundColor Yellow
} else {
    $wrappers = @($tProcs | Where-Object { $_.Name -match '^(powershell|pwsh)\.exe$' })
    if ($wrappers.Count -gt 1) {
        Write-Host ("[告警] 检测到 {0} 个隧道守护脚本实例同时运行（直连/桥接重复拉起），存在互抢端口/429 风险！" -f $wrappers.Count) -ForegroundColor Red
    }
    foreach ($tp in $tProcs) {
        $cmdShort = if ($tp.CommandLine -and $tp.CommandLine.Length -gt 110) { $tp.CommandLine.Substring(0, 110) + "..." } else { $tp.CommandLine }
        Write-Host ("  PID={0,-6} PPID={1,-6} {2,-15} {3}" -f $tp.ProcessId, $tp.ParentProcessId, $tp.Name, $cmdShort)
    }
}

foreach ($lp in @($LocalLlamaPort, $LocalInfernixPort)) {
    $listeners = @()
    try {
        $listeners = @(Get-NetTCPConnection -LocalPort $lp -State Listen -ErrorAction SilentlyContinue)
    } catch {
        $listeners = @()
    }
    if ($listeners.Count -gt 0) {
        $desc = ($listeners | ForEach-Object { "{0}:{1} (PID={2})" -f $_.LocalAddress, $_.LocalPort, $_.OwningProcess }) -join ", "
        Write-Host ("  监听端口 {0}: {1}" -f $lp, $desc) -ForegroundColor Green
    } else {
        Write-Host ("  监听端口 {0}: 未监听" -f $lp) -ForegroundColor Yellow
    }
}

Write-Host "`n[4/6] 本机 HTTP 健康探测 ($LocalLlamaPort / $LocalInfernixPort)" -ForegroundColor Cyan
$primaryEngine = ""
foreach ($item in @(
    @{ BaseName = "主力通道"; Port = $LocalLlamaPort; DefaultEngine = "Primary" },
    @{ BaseName = "扩展通道"; Port = $LocalInfernixPort; DefaultEngine = "Infernix" }
)) {
    $res = Test-ColabHttpEndpoint -Port $item.Port -Path "/v1/models" -TimeoutSec 4
    if ($res.Ok) {
        $modelIds = "(无法解析模型名)"
        $engineTag = $item.DefaultEngine
        try {
            $obj = $res.Body | ConvertFrom-Json
            if ($obj.data) {
                $arr = @($obj.data)
                $modelIds = (@($arr | ForEach-Object { $_.id })) -join ", "
                if ($arr.Count -gt 0 -and $arr[0].PSObject.Properties['owned_by'] -and $arr[0].owned_by) {
                    $own = ([string]$arr[0].owned_by).ToLowerInvariant()
                    if ($own -match 'infernix') { $engineTag = "Infernix" }
                    elseif ($own -match 'sglang') { $engineTag = "SGLang" }
                    elseif ($own -match 'llama') { $engineTag = "llama.cpp" }
                    else { $engineTag = [string]$arr[0].owned_by }
                }
            }
        } catch {
            $modelIds = $res.Body
        }
        if ($item.Port -eq $LocalLlamaPort) { $primaryEngine = $engineTag }
        $displayName = "{0} ({1})" -f $item.BaseName, $engineTag
        Write-Host ("  [OK] {0,-21} 127.0.0.1:{1} -> HTTP {2} | models: {3}" -f $displayName, $item.Port, $res.StatusCode, $modelIds) -ForegroundColor Green
    } else {
        $displayName = "{0} ({1})" -f $item.BaseName, $item.DefaultEngine
        Write-Host ("  [DOWN] {0,-19} 127.0.0.1:{1} -> HTTP {2} | {3}" -f $displayName, $item.Port, $res.StatusCode, $res.Error) -ForegroundColor Yellow
    }
}

Write-Host "`n[5/6] ${LocalLlamaPort} 活跃任务明细与引擎指标检查" -ForegroundColor Cyan
if ($primaryEngine -eq "Infernix") {
    $mRes = Test-ColabHttpEndpoint -Port $LocalLlamaPort -Path "/metrics" -TimeoutSec 4
    if ($mRes.Ok -and $mRes.Body) {
        $kvUsed = if ($mRes.Body -match '(?m)^infernix_device_kv_used_pages\s+(\d+)') { [double]$Matches[1] } else { $null }
        $kvCap  = if ($mRes.Body -match '(?m)^infernix_device_kv_capacity_pages\s+(\d+)') { [double]$Matches[1] } else { $null }
        $specDr = if ($mRes.Body -match '(?m)^infernix_spec_decode_draft_tokens_total\s+(\d+)') { [double]$Matches[1] } else { $null }
        $specAc = if ($mRes.Body -match '(?m)^infernix_spec_decode_accepted_tokens_total\s+(\d+)') { [double]$Matches[1] } else { $null }
        $runReq = if ($mRes.Body -match '(?m)^infernix_requests_running\s+(\d+)') { [int]$Matches[1] } else { 0 }
        $kvTxt = if ($null -ne $kvUsed -and $null -ne $kvCap -and $kvCap -gt 0) { "{0:N0}/{1:N0} ({2:N1}%)" -f $kvUsed, $kvCap, ($kvUsed / $kvCap * 100.0) } else { "-" }
        $dfTxt = if ($null -ne $specDr -and $specDr -gt 0 -and $null -ne $specAc) { "{0:N1}%" -f ($specAc / $specDr * 100.0) } else { "-" }
        Write-Host ("  Infernix 主力引擎: running={0} | KV_pages={1} | DFlash2_accept={2}" -f $runReq, $kvTxt, $dfTxt) -ForegroundColor Cyan
    }
}
$slotsRes = Test-ColabHttpEndpoint -Port $LocalLlamaPort -Path "/slots" -TimeoutSec 4
if (-not $slotsRes.Ok) {
    Write-Host ("  无法获取 http://127.0.0.1:{0}/slots ({1})" -f $LocalLlamaPort, $slotsRes.Error) -ForegroundColor Yellow
} else {
    try {
        $slotsRaw = $slotsRes.Body | ConvertFrom-Json
        $slots = @($slotsRaw)
        $busySlots = @($slots | Where-Object { $_.is_processing -eq $true })
        Write-Host ("  总槽位数: {0} | 活跃处理中: {1}" -f $slots.Count, $busySlots.Count) -ForegroundColor White

        foreach ($s in $slots) {
            $inf = if ($s.PSObject.Properties['infernix'] -and $s.infernix) { $s.infernix } else { $null }
            $decoded = 0
            if ($inf -and $inf.PSObject.Properties['output_tokens'] -and $null -ne $inf.output_tokens) {
                $decoded = [int]$inf.output_tokens
            } elseif ($s.PSObject.Properties['next_token'] -and $s.next_token) {
                $nt = @($s.next_token)
                if ($nt.Count -gt 0 -and $nt[0].PSObject.Properties['n_decoded']) {
                    $decoded = [int]$nt[0].n_decoded
                }
            }
            $taskId = if ($s.PSObject.Properties['id_task']) { $s.id_task } else { "-" }
            $nCache = if ($inf -and $inf.PSObject.Properties['cached_tokens'] -and $null -ne $inf.cached_tokens) {
                [int]$inf.cached_tokens
            } elseif ($s.PSObject.Properties['n_prompt_tokens_cache'] -and $null -ne $s.n_prompt_tokens_cache) {
                [int]$s.n_prompt_tokens_cache
            } else { 0 }
            $nProc = if ($inf -and $inf.PSObject.Properties['computed_prompt_tokens'] -and $null -ne $inf.computed_prompt_tokens) {
                [int]$inf.computed_prompt_tokens
            } elseif ($s.PSObject.Properties['n_prompt_tokens_processed'] -and $null -ne $s.n_prompt_tokens_processed) {
                [int]$s.n_prompt_tokens_processed
            } else { 0 }
            $nPrompt = if ($inf -and $inf.PSObject.Properties['prompt_tokens'] -and $null -ne $inf.prompt_tokens) {
                [int]$inf.prompt_tokens
            } elseif ($inf -and ($nCache -gt 0 -or $nProc -gt 0)) {
                $nCache + $nProc
            } elseif ($s.PSObject.Properties['n_prompt_tokens'] -and $null -ne $s.n_prompt_tokens) {
                [int]$s.n_prompt_tokens
            } else { 0 }
            $tpsExtra = if ($inf -and $inf.PSObject.Properties['decode_tps'] -and $null -ne $inf.decode_tps -and [double]$inf.decode_tps -gt 0) {
                " | tps={0:N1}" -f ([double]$inf.decode_tps)
            } else { "" }
            $stateTag = if ($s.is_processing -eq $true) { "PROCESSING" } else { "IDLE" }
            $color = if ($s.is_processing -eq $true) { "Yellow" } else { "Gray" }
            Write-Host ("  slot {0}: [{1}] task={2} | n_ctx={3} | prompt={4} (processed={5}, cache={6}) | decoded={7}{8}" -f `
                $s.id, $stateTag, $taskId, $s.n_ctx, $nPrompt, $nProc, $nCache, $decoded, $tpsExtra) -ForegroundColor $color
        }

        if ($primaryEngine -eq "Infernix") {
            if ($busySlots.Count -ge 4) {
                Write-Host ""
                Write-Host ("  [并发满载提示] Infernix 当前已有 {0}/4 路请求并发处理，新请求将短暂排队等待空闲槽位。" -f $busySlots.Count) -ForegroundColor Yellow
            } elseif ($busySlots.Count -ge 2) {
                Write-Host ("  [OK] Infernix 满血 4 并发配置下当前并发 {0}/4，属于正常并发处理。" -f $busySlots.Count) -ForegroundColor Cyan
            }
        } elseif ($busySlots.Count -ge 2) {
            Write-Host ""
            Write-Host ("  [僵尸双槽抢速告警] 当前有 {0} 个 {1} 槽位同时处于 is_processing=true！" -f $busySlots.Count, $(if ($primaryEngine) { $primaryEngine } else { "llama" })) -ForegroundColor Red
            Write-Host "  双槽并发推理会明显分摊带宽与显存吞吐，如其中存在已断联的 OpenCode 挂起请求，请检查客户端会话。" -ForegroundColor Yellow
        }
    } catch {
        Write-Host ("  解析 /slots JSON 失败: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

$useBridgeLog = $bridgePidAlive -or ((-not (Test-Path -LiteralPath $paths.LogFile)) -and (Test-Path -LiteralPath $paths.BridgeLogFile))
$logFile = if ($useBridgeLog) { $paths.BridgeLogFile } else { $paths.LogFile }
$logName = if ($useBridgeLog) { "bridge.log" } else { "tunnel.log" }
$logChannelTag = if ($useBridgeLog) { "服务器桥接" } else { "本机直连" }
Write-Host ("`n[6/6] 最近 {0}（{1}）尾部与报错摘要" -f $logName, $logChannelTag) -ForegroundColor Cyan
if (-not (Test-Path -LiteralPath $logFile)) {
    Write-Host ("  未找到 {0}。" -f $logName) -ForegroundColor Gray
} else {
    $fi = Get-Item -LiteralPath $logFile
    $rotExists = Test-Path -LiteralPath ("{0}.1" -f $logFile)
    Write-Host ("  {0} 大小: {1:N1} KB | 轮转备份 {0}.1: {2}" -f $logName, ($fi.Length / 1KB), $(if ($rotExists) { "存在" } else { "无" })) -ForegroundColor Gray

    $tailLines = @()
    try {
        $tailLines = @(Get-Content -LiteralPath $logFile -Encoding UTF8 -Tail $LogTailLines -ErrorAction Stop)
    } catch {
        Write-Host ("  读取 {0} 失败: {1}" -f $logName, $_.Exception.Message) -ForegroundColor Yellow
    }

    $cleanLines = @($tailLines | ForEach-Object { ($_ -replace "`0", "").TrimEnd() } | Where-Object { $_ })
    $errPattern = 'error|refused|reset|429|timeout|denied|closed|disconnected|exit=[1-9]|回收|失败|告警'
    $errLines = @($cleanLines | Where-Object { $_ -match $errPattern })
    if ($errLines.Count -gt 0) {
        Write-Host ("  最近 {0} 条非空记录中发现 {1} 条断开/报错记录:" -f $cleanLines.Count, $errLines.Count) -ForegroundColor Yellow
    } else {
        Write-Host ("  最近 {0} 条非空记录未发现明显报错记录。" -f $cleanLines.Count) -ForegroundColor Green
    }

    foreach ($clean in $cleanLines) {
        $col = if ($clean -match $errPattern) { "Yellow" } else { "DarkGray" }
        Write-Host ("  {0}" -f $clean) -ForegroundColor $col
    }
}
