param(
    [ValidateSet("auto", "G4", "H100", "A100", "A100-HM", "L4", "T4")]
    [string]$Gpu = "auto",
    [string]$Session = "colab-llm",
    [ValidateSet("off", "low", "high", "xhigh")]
    [string]$ReasoningEffort = "high",
    [switch]$EnableVision,
    [int]$RemotePort = 18081,
    [int]$LlamaTimeout = 3600,
    [int]$SsePingInterval = 15,
    [int]$CacheRamMib = 8192,
    [string]$CtxTotal = "",
    [string]$NParallel = "",
    [switch]$AllowFallback,
    [switch]$CleanAllZombies,
    [switch]$NoWebFallback,
    [int]$WebFallbackWaitSec = 180,
    [switch]$SkipDeploy,
    [switch]$SkipTest,
    [string]$Proxy = ""
)

$ErrorActionPreference = "Stop"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
if (-not (Test-Path -LiteralPath $colab)) { throw "colab.exe not found at $colab" }

Initialize-ColabProxyEnv -Proxy $Proxy
$env:COLAB_CLI_ASSIGN_RETRIES = "2"
$env:COLAB_CLI_RETRY_BACKOFF = "10"

Write-Host "=== 1. 检查现有 Colab 实例与僵尸会话清理 ($Session) ===" -ForegroundColor Cyan
$sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
if ($sessRes.ExitCode -ne 0) {
    throw ("colab sessions 执行失败 (exit={0}):`n{1}" -f $sessRes.ExitCode, $sessRes.Output)
}
Write-Host $sessRes.Output

$preClean = Clear-ColabZombieSessions -Session $Session -TargetGpu $Gpu -ToolDir $toolDir -AllowStopOtherNamedGpu:$CleanAllZombies -ColabExe $colab
$hasSession = $preClean.Ready

if (-not $hasSession) {
    $candidates = if ($Gpu -eq "auto") { @("G4", "H100", "A100", "A100-HM") } else { @($Gpu) }
    $allocated = $false
    $sawGateway503 = $false
    $cleanedOn412 = $false

    foreach ($cand in $candidates) {
        Write-Host "`n=== 尝试分配 GPU: $cand (session=$Session) ===" -ForegroundColor Cyan
        $newArgs = @("new", "-s", $Session)
        if ($cand -eq "A100-HM") {
            $newArgs += @("--gpu", "A100", "--high-mem")
        } else {
            $newArgs += @("--gpu", $cand)
        }
        $allocRes = Invoke-ColabCliWithRetry -Arguments $newArgs -MaxAttempts 1 -ColabExe $colab
        if ($allocRes.Output) { Write-Host $allocRes.Output }
        if ($allocRes.ExitCode -eq 0) {
            $allocated = $true
            break
        }
        if ($allocRes.Output -match 'HTTP\s*50[234]|503|capacity|temporarily unavailable|timed out') {
            $sawGateway503 = $true
        }
        if ($allocRes.Output -match '412|precondition failed|too many active sessions' -and -not $cleanedOn412) {
            $cleanedOn412 = $true
            Write-Host "[WARN] 命中 412 冲突，自动复查清理僵尸会话后重试一次..." -ForegroundColor Yellow
            $rec = Clear-ColabZombieSessions -Session $Session -TargetGpu $cand -ToolDir $toolDir -AllowStopOtherNamedGpu:$CleanAllZombies -ColabExe $colab
            if ($rec.Ready) {
                $allocated = $true
                break
            }
            if ($rec.CleanedCount -gt 0) {
                $retryRes = Invoke-ColabCliWithRetry -Arguments $newArgs -MaxAttempts 1 -ColabExe $colab
                if ($retryRes.Output) { Write-Host $retryRes.Output }
                if ($retryRes.ExitCode -eq 0) {
                    $allocated = $true
                    break
                }
                if ($retryRes.Output -match 'HTTP\s*50[234]|503|capacity|temporarily unavailable|timed out') {
                    $sawGateway503 = $true
                }
            }
        }
        Write-Host "[warn] $cand 暂不可用 (exit=$($allocRes.ExitCode))." -ForegroundColor Yellow
    }

    if (-not $allocated -and $sawGateway503 -and -not $NoWebFallback) {
        $webTarget = if ($Gpu -eq "auto") { "G4" } else { $Gpu }
        $webRes = Invoke-ColabWebFallback -Session $Session -TargetGpu $webTarget -WaitSec $WebFallbackWaitSec -ColabExe $colab
        if ($webRes.Adopted) {
            $allocated = $true
        }
    }

    if (-not $allocated) {
        throw "未能从 [$($candidates -join ', ')] 分配到 GPU（网页端兜底亦未接入）。请切换软路由 Colab 代理组节点或稍后重试。"
    }
}

Write-Host "`n=== 2. 实例状态与计费余额 ===" -ForegroundColor Cyan
$statusRes = Invoke-ColabCliWithRetry -Arguments @("status", "-s", $Session) -MaxAttempts 3 -ColabExe $colab
Write-Host $statusRes.Output
if ($statusRes.Output -match "ass1|asia") {
    Write-Host "[WARN] 当前实例位于亚洲池，高端 GPU 供给可能较紧张。" -ForegroundColor Yellow
}
$usageRes = Invoke-ColabCliWithRetry -Arguments @("usage") -MaxAttempts 3 -ColabExe $colab
Write-Host $usageRes.Output

if (-not $SkipDeploy) {
    Write-Host "`n=== 3. 通过 colab exec 在云端 tmux 部署 llama.cpp + Cyber-Frost-35B ===" -ForegroundColor Cyan
    $deployPy = $paths.LlamaPy
    $visVal = if ($EnableVision) { "1" } else { "0" }
    $fallbackVal = if ($AllowFallback) { "1" } else { "0" }

    Write-Host "上传 remote_deploy_llama.py (base64 分块 + SHA256 校验)..." -ForegroundColor Cyan
    $upInfo = Copy-FileToColabViaExec -Session $Session -LocalPath $deployPy -RemotePath "/content/remote_deploy_llama.py" -ColabExe $colab
    Write-Host ("上传完成: {0} bytes, sha256={1}" -f $upInfo.Bytes, $upInfo.Sha256.Substring(0, 12)) -ForegroundColor Green

    $envMap = [ordered]@{
        "REASONING_EFFORT"        = $ReasoningEffort
        "ENABLE_VISION"           = $visVal
        "REMOTE_PORT"             = "$RemotePort"
        "LLAMA_TIMEOUT"           = "$LlamaTimeout"
        "LLAMA_SSE_PING_INTERVAL" = "$SsePingInterval"
        "LLAMA_CACHE_RAM_MIB"     = "$CacheRamMib"
        "LLAMA_CTX_TOTAL"         = $CtxTotal
        "LLAMA_N_PARALLEL"        = $NParallel
        "LLAMA_ALLOW_FALLBACK"    = $fallbackVal
    }
    $envJson = $envMap | ConvertTo-Json -Compress
    $envB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($envJson))

    $kickPy = @"
import base64, json, os, shlex, subprocess
subprocess.run("command -v tmux >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq tmux)", shell=True, check=False)
env_cfg = json.loads(base64.b64decode('$envB64').decode('utf-8'))
env_parts = [f"{k}={shlex.quote(str(v))}" for k, v in env_cfg.items()]
cmd_str = " ".join(env_parts) + " python3 -u /content/remote_deploy_llama.py > /content/deploy.log 2>&1"
subprocess.run("tmux kill-session -t =deploy 2>/dev/null || true", shell=True, check=False)
try:
    os.remove("/content/deploy.log")
except FileNotFoundError:
    pass
subprocess.run(["tmux", "new-session", "-d", "-s", "deploy", cmd_str], check=True)
print("LLAMA_DEPLOY_TMUX_STARTED")
"@

    $kickRes = Invoke-ColabExecPy -Session $Session -PythonCode $kickPy -TimeoutSec 60 -MaxAttempts 3 -ColabExe $colab
    if ($kickRes.ExitCode -ne 0 -or $kickRes.Output -notmatch "LLAMA_DEPLOY_TMUX_STARTED") {
        throw ("通过 colab exec 启动云端 deploy tmux 失败:`n{0}" -f $kickRes.Output)
    }
    Write-Host "云端 deploy tmux 已启动，开始轮询 /content/deploy.log ..." -ForegroundColor Cyan

    $pollPy = @'
import subprocess
alive = subprocess.run("tmux has-session -t =deploy 2>/dev/null", shell=True).returncode == 0
print("DEPLOY_TMUX_ALIVE=" + ("1" if alive else "0"))
print(subprocess.run("tmux ls 2>&1; echo ===LOG===; tail -n 25 /content/deploy.log 2>&1", shell=True, text=True, capture_output=True).stdout)
'@

    $deployed = $false
    for ($poll = 1; $poll -le 45; $poll++) {
        Start-Sleep -Seconds 15
        $pollRes = Invoke-ColabExecPy -Session $Session -PythonCode $pollPy -TimeoutSec 30 -MaxAttempts 2 -ColabExe $colab
        $logOut = $pollRes.Output
        if ($logOut -match "DEPLOY_OK") {
            Write-Host $logOut
            $deployed = $true
            break
        }
        if ($logOut -match "DEPLOY_TMUX_ALIVE=0") {
            Write-Host $logOut -ForegroundColor Red
            throw "云端 llama 部署失败（deploy tmux 已提前退出且未输出 DEPLOY_OK），请查看上方日志。"
        }
        $brief = ($logOut -split "`n" | Where-Object { $_.Trim() -and $_ -notmatch '^DEPLOY_TMUX_ALIVE=' } | Select-Object -Last 2) -join " | "
        Write-Host ("[{0}] poll #{1}: {2}" -f (Get-Date -Format 'HH:mm:ss'), $poll, $brief)
    }
    if (-not $deployed) {
        throw "等待 /content/deploy.log 出现 DEPLOY_OK 超时。"
    }
}

Write-Host "`n=== 4. 检查/启动本机双端口自愈 SSH 隧道 ===" -ForegroundColor Cyan
$ready = $false
$existingProbe = Test-ColabHttpEndpoint -Port 8080 -Path "/v1/models" -TimeoutSec 3
if ($existingProbe.Ok -and $existingProbe.Body -match "Cyber-Frost-35B|Qwen4|model") {
    Write-Host "[复用] 检测到现有隧道与 http://127.0.0.1:8080/v1/models 已健康在线，无需重复新开隧道窗口。" -ForegroundColor Green
    $ready = $true
} else {
    $existingTunnelProcs = @(Get-ColabTunnelProcesses -ToolDir $toolDir)
    if ($existingTunnelProcs.Count -gt 0) {
        Write-Host "[info] 检测到已有隧道进程，等待 8s 观察 8080 是否就绪..." -ForegroundColor Yellow
        for ($w = 1; $w -le 8; $w++) {
            Start-Sleep -Seconds 1
            $p = Test-ColabHttpEndpoint -Port 8080 -Path "/v1/models" -TimeoutSec 2
            if ($p.Ok -and $p.Body -match "Cyber-Frost-35B|Qwen4|model") {
                Write-Host "[复用] 现有隧道已恢复 8080 就绪，无需新开窗口。" -ForegroundColor Green
                $ready = $true
                break
            }
        }
    }
}

if (-not $ready) {
    $launchCmd = Join-Path $toolDir "启动隧道.cmd"
    if (Test-Path -LiteralPath $launchCmd) {
        $cmdArgs = @("-Session", $Session, "-RemoteLlamaPort", "$RemotePort")
        if ($Proxy) { $cmdArgs += @("-Proxy", $Proxy) }
        Start-Process -FilePath $launchCmd -ArgumentList $cmdArgs
    } else {
        $tunnelPs = $paths.TunnelPs1
        $tunnelArgs = @("-NoExit", "-ExecutionPolicy", "Bypass", "-File", $tunnelPs, "-Session", $Session, "-RemoteLlamaPort", "$RemotePort")
        if ($Proxy) { $tunnelArgs += @("-Proxy", $Proxy) }
        Start-Process -FilePath "powershell.exe" -ArgumentList $tunnelArgs
    }

    Write-Host "等待本机 http://127.0.0.1:8080/v1/models 就绪..." -ForegroundColor Cyan
    for ($i = 1; $i -le 35; $i++) {
        Start-Sleep -Seconds 1
        $probe = Test-ColabHttpEndpoint -Port 8080 -Path "/v1/models" -TimeoutSec 3
        if ($probe.Ok -and $probe.Body -match "Cyber-Frost-35B|Qwen4|model") {
            $ready = $true
            break
        }
    }
    if (-not $ready) {
        throw "本机隧道 http://127.0.0.1:8080/v1/models 在 35s 内未就绪，请检查新弹出的隧道窗口与 tunnel.log。"
    }
}

if (-not $SkipTest) {
    Write-Host "`n=== 5. 运行端到端实测校验 ===" -ForegroundColor Cyan
    & (Join-Path $toolDir "test-colab-llm.ps1") -Port 8080
}

Write-Host "`n=== ALL READY ===" -ForegroundColor Green
Write-Host "OpenCode CLI:     cd <your_project> ; opencode" -ForegroundColor White
Write-Host "OpenCode Desktop: 直接选择 Colab G4 llama.cpp / Cyber-Frost-35B" -ForegroundColor White
Write-Host "健康巡检:         & '$toolDir\check-colab-health.ps1'" -ForegroundColor Cyan
Write-Host "模式切换:         & '$toolDir\switch-colab-mode.ps1' -Mode both" -ForegroundColor Cyan
Write-Host "释放计费实例:     & '$toolDir\stop-colab-llm.ps1'" -ForegroundColor Yellow
