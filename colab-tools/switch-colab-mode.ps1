param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("llama", "infernix", "both", "cyberfrost-infernix")]
    [string]$Mode,
    [string]$Session = "colab-llm",
    [string]$Proxy = "",
    [ValidateSet("auto", "ram", "volume")]
    [string]$NgramResidency = "ram",
    [switch]$ForceRestartLlama,
    [ValidateSet("off", "low", "high", "xhigh")]
    [string]$ReasoningEffort = "high",
    [switch]$EnableVision
)

$ErrorActionPreference = "Stop"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
if (-not (Test-Path -LiteralPath $colab)) { throw "colab.exe not found at $colab" }

Initialize-ColabProxyEnv -Proxy $Proxy

function Get-RemoteCloudState {
    $py = @'
import json, subprocess, urllib.request

def check_http(port):
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/models", timeout=3) as r:
            return r.status == 200
    except Exception:
        return False

def tmux_alive(name):
    return subprocess.run(f"tmux has-session -t ={name} 2>/dev/null", shell=True).returncode == 0

mem_avail_gib = None
try:
    with open("/proc/meminfo", "r", encoding="utf-8") as f:
        for line in f:
            if line.startswith("MemAvailable:"):
                kb = int(line.split()[1])
                mem_avail_gib = round(kb / 1048576.0, 2)
                break
except Exception:
    pass

vram_used = None
vram_total = None
try:
    out = subprocess.check_output(
        "nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits",
        shell=True,
        text=True,
    ).strip().splitlines()[0]
    parts = [p.strip() for p in out.split(",")]
    vram_used = int(parts[0])
    vram_total = int(parts[1])
except Exception:
    pass

def proc_alive(name):
    return subprocess.run(f"pgrep -x {name} >/dev/null 2>&1", shell=True).returncode == 0

state = {
    "tmux_llama": tmux_alive("llama"),
    "llama_http_ok": check_http(18081) and proc_alive("llama-server"),
    "tmux_cyberfrost_infernix": tmux_alive("cyberfrost-infernix"),
    "tmux_sglang": tmux_alive("cyberfrost"),
    "tmux_infernix": tmux_alive("infernix"),
    "infernix_http_ok": check_http(18080),
    "mem_avail_gib": mem_avail_gib,
    "vram_used_mib": vram_used,
    "vram_total_mib": vram_total,
}
print("CLOUD_STATE_JSON=" + json.dumps(state))
'@
    $res = Invoke-ColabExecPy -Session $Session -PythonCode $py -TimeoutSec 30 -MaxAttempts 3 -ColabExe $colab
    if ($res.ExitCode -ne 0 -or $res.Output -notmatch 'CLOUD_STATE_JSON=(\{.*\})') {
        throw ("获取云端服务状态失败:`n{0}" -f $res.Output)
    }
    return ($Matches[1] | ConvertFrom-Json)
}

function Stop-RemoteCloudService {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("llama", "infernix")]
        [string]$ServiceName
    )

    if ($ServiceName -eq "llama") {
        $tmuxNames = "'deploy', 'llama', 'deploy-cyberfrost', 'cyberfrost'"
        $procName = "llama-server"
        $extraKillCmd = "pkill -f '[s]glang.launch_server' 2>/dev/null || true"
    } else {
        $tmuxNames = "'deploy-modeb', 'infernix-deploy', 'infernix', 'deploy-cyberfrost-infernix', 'cyberfrost-infernix'"
        $procName = "infernix-serve"
        $extraKillCmd = ""
    }

    Write-Host ("正在平滑停止云端 {0} 服务..." -f $ServiceName) -ForegroundColor Yellow
    $py = @"
import subprocess, time
for t in ($tmuxNames):
    subprocess.run(f"tmux kill-session -t ={t} 2>/dev/null || true", shell=True, check=False)
if "$extraKillCmd":
    subprocess.run("$extraKillCmd", shell=True, check=False)
print("sending SIGTERM to $procName...", flush=True)
subprocess.run("pkill -TERM -x $procName 2>/dev/null || true", shell=True, check=False)
for i in range(60):
    chk = subprocess.run("pgrep -x $procName >/dev/null 2>&1", shell=True)
    if chk.returncode != 0:
        break
    if i % 5 == 0:
        print(f"waiting $procName teardown ({i}s)...", flush=True)
    time.sleep(1.0)
chk = subprocess.run("pgrep -x $procName >/dev/null 2>&1", shell=True)
if chk.returncode == 0:
    print("sending SIGKILL to $procName...", flush=True)
    subprocess.run("pkill -KILL -x $procName 2>/dev/null || true", shell=True, check=False)
    for i in range(30):
        chk2 = subprocess.run("pgrep -x $procName >/dev/null 2>&1", shell=True)
        if chk2.returncode != 0:
            break
        if i % 5 == 0:
            print(f"waiting $procName kernel reclaim ({i}s)...", flush=True)
        time.sleep(1.0)
time.sleep(1.5)
print("STOPPED_$ServiceName", flush=True)
"@
    $res = Invoke-ColabExecPy -Session $Session -PythonCode $py -TimeoutSec 90 -MaxAttempts 2 -ColabExe $colab
    if ($res.ExitCode -ne 0 -or $res.Output -notmatch ("STOPPED_{0}" -f $ServiceName)) {
        throw ("停止云端 {0} 失败:`n{1}" -f $ServiceName, $res.Output)
    }
    Write-Host ("已停止云端 {0}。" -f $ServiceName) -ForegroundColor Green
}

function Start-RemoteLlama {
    Write-Host "上传最新 remote_deploy_llama.py (base64 分块 via colab exec)..." -ForegroundColor Cyan
    $up = Copy-FileToColabViaExec -Session $Session -LocalPath $paths.LlamaPy -RemotePath "/content/remote_deploy_llama.py" -ColabExe $colab
    Write-Host ("上传完成: {0} bytes, sha256={1}" -f $up.Bytes, $up.Sha256.Substring(0, 12)) -ForegroundColor Green

    $visVal = if ($EnableVision) { "1" } else { "0" }
    $envMap = [ordered]@{
        "REASONING_EFFORT"        = $ReasoningEffort
        "ENABLE_VISION"           = $visVal
        "REMOTE_PORT"             = "18081"
        "LLAMA_TIMEOUT"           = "3600"
        "LLAMA_SSE_PING_INTERVAL" = "15"
        "LLAMA_CACHE_RAM_MIB"     = "8192"
        "LLAMA_CTX_TOTAL"         = ""
        "LLAMA_N_PARALLEL"        = ""
        "LLAMA_ALLOW_FALLBACK"    = "0"
    }
    $envB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(($envMap | ConvertTo-Json -Compress)))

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
print("SWITCH_LLAMA_STARTED")
"@
    $kickRes = Invoke-ColabExecPy -Session $Session -PythonCode $kickPy -TimeoutSec 60 -MaxAttempts 3 -ColabExe $colab
    if ($kickRes.ExitCode -ne 0 -or $kickRes.Output -notmatch "SWITCH_LLAMA_STARTED") {
        throw ("启动云端 llama 部署失败:`n{0}" -f $kickRes.Output)
    }

    $pollPy = @'
import subprocess
alive = subprocess.run("tmux has-session -t =deploy 2>/dev/null", shell=True).returncode == 0
print("DEPLOY_TMUX_ALIVE=" + ("1" if alive else "0"))
print(subprocess.run("tmux ls 2>&1; echo ===LOG===; tail -n 25 /content/deploy.log 2>&1", shell=True, text=True, capture_output=True).stdout)
'@
    Write-Host "等待云端 llama-server (18081) 启动就绪..." -ForegroundColor Cyan
    $ok = $false
    for ($p = 1; $p -le 45; $p++) {
        Start-Sleep -Seconds 10
        $pollRes = Invoke-ColabExecPy -Session $Session -PythonCode $pollPy -TimeoutSec 30 -MaxAttempts 2 -ColabExe $colab
        $out = $pollRes.Output
        if ($out -match "DEPLOY_OK") {
            Write-Host $out
            $ok = $true
            break
        }
        if ($out -match "DEPLOY_TMUX_ALIVE=0") {
            Write-Host $out -ForegroundColor Red
            throw "云端 llama 启动失败（deploy tmux 已提前退出且未输出 DEPLOY_OK）。"
        }
        $brief = ($out -split "`n" | Where-Object { $_.Trim() -and $_ -notmatch '^DEPLOY_TMUX_ALIVE=' } | Select-Object -Last 2) -join " | "
        Write-Host ("[{0}] llama poll #{1}: {2}" -f (Get-Date -Format 'HH:mm:ss'), $p, $brief)
    }
    if (-not $ok) { throw "等待 llama DEPLOY_OK 超时。" }
}

function Start-RemoteInfernix {
    param(
        [Parameter(Mandatory = $true)]
        [int]$HostContextMib,
        [Parameter(Mandatory = $true)]
        [int]$RamFreeMib,
        [Parameter(Mandatory = $true)]
        [int]$VramHeadroomMib
    )

    Write-Host ("上传最新 remote_deploy_infernix.py (host_ctx={0} MiB, ram_free={1} MiB, headroom={2} MiB, ngram={3})..." -f `
        $HostContextMib, $RamFreeMib, $VramHeadroomMib, $NgramResidency) -ForegroundColor Cyan
    $up = Copy-FileToColabViaExec -Session $Session -LocalPath $paths.InfernixPy -RemotePath "/content/remote_deploy_infernix.py" -ColabExe $colab
    Write-Host ("上传完成: {0} bytes, sha256={1}" -f $up.Bytes, $up.Sha256.Substring(0, 12)) -ForegroundColor Green

    $envMap = [ordered]@{
        "REMOTE_PORT"                 = "18080"
        "MAX_CONCURRENCY"             = "2"
        "VRAM_HEADROOM_MIB"           = "$VramHeadroomMib"
        "INFERNIX_HOST_CONTEXT_MIB"   = "$HostContextMib"
        "INFERNIX_RAM_FREE_MIB"       = "$RamFreeMib"
        "INFERNIX_NGRAM_RESIDENCY"    = $NgramResidency
        "INFERNIX_MAX_CONTEXT"        = "auto"
        "INFERNIX_PENDING_TIMEOUT_MS" = "120000"
        "INFERNIX_CACHE_TAR"          = "/content/infernix-work/infernix-serve-sm120a.tar.gz"
    }
    $envB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(($envMap | ConvertTo-Json -Compress)))

    $kickPy = @"
import base64, json, os, shlex, subprocess
subprocess.run("command -v tmux >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq tmux)", shell=True, check=False)
env_cfg = json.loads(base64.b64decode('$envB64').decode('utf-8'))
env_parts = [
    "env",
    "-u", "INFERNIX_PORT",
    "-u", "INFERNIX_CONCURRENCY",
    "-u", "INFERNIX_HEADROOM_MIB",
    "-u", "INFERNIX_VRAM_HEADROOM_MIB",
]
env_parts.extend(f"{k}={shlex.quote(str(v))}" for k, v in env_cfg.items())
cmd_str = " ".join(env_parts) + " python3 -u /content/remote_deploy_infernix.py > /content/infernix-deploy.log 2>&1"
subprocess.run("tmux kill-session -t =deploy-modeb 2>/dev/null || true", shell=True, check=False)
try:
    os.remove("/content/infernix-deploy.log")
except FileNotFoundError:
    pass
subprocess.run(["tmux", "new-session", "-d", "-s", "deploy-modeb", cmd_str], check=True)
print("SWITCH_INFERNIX_STARTED")
"@
    $kickRes = Invoke-ColabExecPy -Session $Session -PythonCode $kickPy -TimeoutSec 60 -MaxAttempts 3 -ColabExe $colab
    if ($kickRes.ExitCode -ne 0 -or $kickRes.Output -notmatch "SWITCH_INFERNIX_STARTED") {
        throw ("启动云端 infernix 部署失败:`n{0}" -f $kickRes.Output)
    }

    $pollPy = @'
import subprocess
alive = subprocess.run("tmux has-session -t =deploy-modeb 2>/dev/null", shell=True).returncode == 0
print("MODEB_TMUX_ALIVE=" + ("1" if alive else "0"))
print(subprocess.run("tmux ls 2>&1; echo ===LOG===; tail -n 25 /content/infernix-deploy.log 2>&1", shell=True, text=True, capture_output=True).stdout)
'@
    Write-Host "等待云端 infernix-serve (18080) 启动就绪..." -ForegroundColor Cyan
    $ok = $false
    for ($p = 1; $p -le 45; $p++) {
        Start-Sleep -Seconds 10
        $pollRes = Invoke-ColabExecPy -Session $Session -PythonCode $pollPy -TimeoutSec 30 -MaxAttempts 2 -ColabExe $colab
        $out = $pollRes.Output
        if ($out -match "INFERNIX_DEPLOY_OK") {
            Write-Host $out
            $ok = $true
            break
        }
        if ($out -match "MODEB_TMUX_ALIVE=0") {
            Write-Host $out -ForegroundColor Red
            throw "云端 infernix 启动失败（deploy-modeb tmux 已提前退出且未输出 INFERNIX_DEPLOY_OK）。"
        }
        $brief = ($out -split "`n" | Where-Object { $_.Trim() -and $_ -notmatch '^MODEB_TMUX_ALIVE=' } | Select-Object -Last 2) -join " | "
        Write-Host ("[{0}] infernix poll #{1}: {2}" -f (Get-Date -Format 'HH:mm:ss'), $p, $brief)
    }
    if (-not $ok) { throw "等待 INFERNIX_DEPLOY_OK 超时。" }
}

Write-Host "=== 1. 核验云端实例 [$Session] 在线（绝不销毁/重开 VM） ===" -ForegroundColor Cyan
$sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
if ($sessRes.ExitCode -ne 0) {
    throw ("colab sessions 失败 (exit={0}):`n{1}" -f $sessRes.ExitCode, $sessRes.Output)
}
if ($sessRes.Output -notmatch ("\[{0}\]" -f [regex]::Escape($Session))) {
    throw "云端实例 [$Session] 未运行。请先执行 start-colab-llm.ps1 创建实例。"
}

$before = Get-RemoteCloudState
Write-Host ("切换前状态: llama_ok={0} (tmux={1}) | cf_infernix={2} | sglang={3} | infernix_18080_ok={4} (tmux={5}) | VRAM={6}/{7} MiB | RAM可用={8} GiB" -f `
    $before.llama_http_ok, $before.tmux_llama, $before.tmux_cyberfrost_infernix, $before.tmux_sglang, $before.infernix_http_ok, $before.tmux_infernix, `
    $before.vram_used_mib, $before.vram_total_mib, $before.mem_avail_gib) -ForegroundColor Cyan

Write-Host "`n=== 2. 执行无损模式切换: Mode=$Mode ===" -ForegroundColor Cyan
switch ($Mode) {
    "both" {
        if ($before.llama_http_ok -and -not $ForceRestartLlama) {
            Write-Host "[保护现网] 检测到 llama-server 已在 127.0.0.1:18081 健康运行且未传 -ForceRestartLlama，保持 llama 不中断！" -ForegroundColor Green
            Write-Host "同步最新 remote_deploy_llama.py 到云端（不重启运行中的 llama）..." -ForegroundColor Cyan
            Copy-FileToColabViaExec -Session $Session -LocalPath $paths.LlamaPy -RemotePath "/content/remote_deploy_llama.py" -ColabExe $colab | Out-Null
            Stop-RemoteCloudService -ServiceName "infernix"
            Start-RemoteInfernix -HostContextMib 32768 -RamFreeMib 65536 -VramHeadroomMib 4096
        } else {
            Stop-RemoteCloudService -ServiceName "infernix"
            if ($before.tmux_llama -or $before.llama_http_ok -or $before.tmux_sglang) {
                Stop-RemoteCloudService -ServiceName "llama"
            }
            Start-RemoteLlama
            Start-RemoteInfernix -HostContextMib 32768 -RamFreeMib 65536 -VramHeadroomMib 4096
        }
    }
    "llama" {
        Stop-RemoteCloudService -ServiceName "infernix"
        if ($before.llama_http_ok -and -not $ForceRestartLlama) {
            Write-Host "[保留运行] llama-server 已在 127.0.0.1:18081 健康运行且未传 -ForceRestartLlama，保持不中断。" -ForegroundColor Green
            Copy-FileToColabViaExec -Session $Session -LocalPath $paths.LlamaPy -RemotePath "/content/remote_deploy_llama.py" -ColabExe $colab | Out-Null
        } else {
            if ($before.tmux_llama -or $before.llama_http_ok -or $before.tmux_sglang) {
                Stop-RemoteCloudService -ServiceName "llama"
            }
            Start-RemoteLlama
        }
    }
    "infernix" {
        Stop-RemoteCloudService -ServiceName "llama"
        if ($before.tmux_infernix -or $before.infernix_http_ok -or $before.tmux_cyberfrost_infernix) {
            Stop-RemoteCloudService -ServiceName "infernix"
        }
        Start-RemoteInfernix -HostContextMib 65536 -RamFreeMib 65536 -VramHeadroomMib 2048
    }
    "cyberfrost-infernix" {
        $cfInfPs1 = Join-Path $toolDir "start-colab-cyberfrost-infernix.ps1"
        if (-not (Test-Path -LiteralPath $cfInfPs1)) {
            throw "未找到 start-colab-cyberfrost-infernix.ps1: $cfInfPs1"
        }
        & $cfInfPs1 -Session $Session -SkipAllocate -ForceStopBusy -SkipTunnel -SkipTest -NgramResidency $NgramResidency -Proxy $Proxy
    }
}

Write-Host "`n=== 3. 切换后云端资源与服务复核 ===" -ForegroundColor Cyan
$after = Get-RemoteCloudState
Write-Host ("切换后状态: llama_ok={0} (tmux={1}) | cf_infernix={2} | sglang={3} | infernix_18080_ok={4} (tmux={5}) | VRAM={6}/{7} MiB | RAM可用={8} GiB" -f `
    $after.llama_http_ok, $after.tmux_llama, $after.tmux_cyberfrost_infernix, $after.tmux_sglang, $after.infernix_http_ok, $after.tmux_infernix, `
    $after.vram_used_mib, $after.vram_total_mib, $after.mem_avail_gib) -ForegroundColor Green

$summaryPy = @'
import subprocess
print("--- free -h ---")
print(subprocess.run("free -h", shell=True, text=True, capture_output=True).stdout.strip())
print("--- tmux ls ---")
print(subprocess.run("tmux ls 2>&1", shell=True, text=True, capture_output=True).stdout.strip())
'@
$sumRes = Invoke-ColabExecPy -Session $Session -PythonCode $summaryPy -TimeoutSec 30 -MaxAttempts 2 -ColabExe $colab
Write-Host $sumRes.Output
Write-Host ("`n=== SWITCH_MODE_OK mode={0} session={1} ===" -f $Mode, $Session) -ForegroundColor Green
