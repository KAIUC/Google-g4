param(
    [string]$Session = "colab-llm",
    [string]$HfRepo = "",
    [string]$HfToken = "",
    [switch]$Public,
    [int]$PollMaxRounds = 120,
    [string]$Proxy = ""
)

$ErrorActionPreference = "Stop"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
$uiIniPath = Join-Path $toolDir "colab-control-ui.ini"
if (-not (Test-Path -LiteralPath $colab)) { throw "colab.exe not found at $colab" }

function Get-ColabUiIniValue {
    param([string]$IniPath, [string]$Key)
    if (-not (Test-Path -LiteralPath $IniPath)) { return "" }
    try {
        $lines = Get-Content -LiteralPath $IniPath -Encoding UTF8 -ErrorAction SilentlyContinue
        $prefix = $Key + "="
        foreach ($ln in $lines) {
            if ($null -ne $ln -and $ln.StartsWith($prefix, [System.StringComparison]::Ordinal)) {
                return $ln.Substring($prefix.Length).Trim()
            }
        }
    } catch {
        # 忽略配置文件读取异常
    }
    return ""
}

if ([string]::IsNullOrWhiteSpace($HfRepo)) {
    $iniRepo = Get-ColabUiIniValue -IniPath $uiIniPath -Key "CyberFrostHfRepo"
    if (-not [string]::IsNullOrWhiteSpace($iniRepo)) { $HfRepo = $iniRepo }
    elseif (-not [string]::IsNullOrWhiteSpace($env:CYBERFROST_INFERNIX_HF_REPO)) { $HfRepo = $env:CYBERFROST_INFERNIX_HF_REPO.Trim() }
}
if ([string]::IsNullOrWhiteSpace($HfToken)) {
    $iniTok = Get-ColabUiIniValue -IniPath $uiIniPath -Key "CyberFrostHfToken"
    if (-not [string]::IsNullOrWhiteSpace($iniTok)) { $HfToken = $iniTok }
    elseif (-not [string]::IsNullOrWhiteSpace($env:HF_TOKEN)) { $HfToken = $env:HF_TOKEN.Trim() }
}

if ([string]::IsNullOrWhiteSpace($HfRepo)) {
    throw "未配置目标 HuggingFace 仓库 ID（如 username/cyber-frost-35b-nvfp4-infernix）。请先在控制台「更多工具 -> 配置 Cyber-Frost 加速仓」填写，或传入 -HfRepo。"
}
if ([string]::IsNullOrWhiteSpace($HfToken)) {
    throw "未配置具有写入权限的 HF_TOKEN。请先在控制台「更多工具 -> 配置 Cyber-Frost 加速仓」填写，或传入 -HfToken。"
}

Initialize-ColabProxyEnv -Proxy $Proxy
$env:COLAB_CLI_REQUEST_TIMEOUT = "120"

function Invoke-ColabExecPyResilient {
    param(
        [string]$SessionName,
        [string]$PythonCode,
        [int]$TimeoutSec = 30,
        [int]$MaxAttempts = 4
    )
    $wsPattern = 'WebSocketConnectionClosedException|Connection is already closed|SSLEOFError|SSLError|RemoteDisconnected|ReadTimeout|ConnectTimeout|timed out'
    $lastRes = $null
    for ($try = 1; $try -le $MaxAttempts; $try++) {
        $lastRes = Invoke-ColabExecPy -Session $SessionName -PythonCode $PythonCode -TimeoutSec $TimeoutSec -MaxAttempts 2 -ColabExe $colab
        if ($lastRes.ExitCode -eq 0) { return $lastRes }
        if ($try -lt $MaxAttempts -and $lastRes.Output -match $wsPattern) {
            Start-Sleep -Seconds (3 * $try)
            continue
        }
        break
    }
    return $lastRes
}

Write-Host ("=== 1. 校验云端实例 [{0}] 与已转换产物（绝不中断运行中推理服务） ===" -f $Session) -ForegroundColor Cyan
$sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
if ($sessRes.ExitCode -ne 0) {
    throw ("colab sessions 执行失败 (exit={0}):`n{1}" -f $sessRes.ExitCode, $sessRes.Output)
}
$parsed = @(ConvertFrom-ColabSessionsOutput -Output $sessRes.Output)
$gpuHit = @($parsed | Where-Object { $_.Name -eq $Session -and $_.IsGpu } | Select-Object -First 1)
if ($gpuHit.Count -eq 0) {
    throw ("未找到运行中的 GPU 实例 [{0}]，无法读取云端转换产物。" -f $Session)
}

$checkPy = @'
import glob, os
d = "/content/infernix-work/models/cyberfrost-nvfp4"
infs = sorted(p for p in glob.glob(os.path.join(d, "*.infernix")) if os.path.getsize(p) > 10_000_000_000)
ngs  = sorted(p for p in glob.glob(os.path.join(d, "*.ngram")) if os.path.getsize(p) > 10_000_000_000)
if not infs or not ngs:
    print(f"ARTIFACTS_MISSING dir={d} infs={len(infs)} ngs={len(ngs)}")
else:
    tot_gb = (os.path.getsize(infs[0]) + os.path.getsize(ngs[0])) / (1024**3)
    print(f"ARTIFACTS_READY total_gb={tot_gb:.2f} inf={os.path.basename(infs[0])} ng={os.path.basename(ngs[0])}")
'@
$chkRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $checkPy -TimeoutSec 30 -MaxAttempts 3
Write-Host $chkRes.Output
if ($chkRes.ExitCode -ne 0 -or $chkRes.Output -notmatch 'ARTIFACTS_READY') {
    throw "云端 /content/infernix-work/models/cyberfrost-nvfp4 未检测到完整的 *.infernix + *.ngram 转换产物（请先至少完成一次 Infernix Cyber-Frost 部署）。"
}

$visLabel = if ($Public) { "公开仓" } else { "私有仓" }
Write-Host ("[HF_PUSH] 启动云端后台上传任务至 {0} ({1})，推理服务与本地 8080 隧道保持不中断..." -f $HfRepo, $visLabel) -ForegroundColor Cyan

$envMap = [ordered]@{
    "TARGET_HF_REPO"          = $HfRepo
    "HF_TOKEN"                = $HfToken
    "TARGET_HF_PRIVATE"       = if ($Public) { "0" } else { "1" }
    "HF_XET_HIGH_PERFORMANCE" = "1"
}
$envB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(($envMap | ConvertTo-Json -Compress)))

$kickPy = @"
import base64, json, os, shlex, subprocess

os.makedirs("/content/infernix-work", exist_ok=True)
subprocess.run("command -v tmux >/dev/null 2>&1 || (DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux)", shell=True, check=False)

env_cfg = json.loads(base64.b64decode('$envB64').decode('utf-8'))
env_file = "/content/infernix-work/.push_hf_env.sh"
with open(env_file, "w", encoding="utf-8", newline="\n") as fh:
    for k, v in env_cfg.items():
        fh.write(f"export {k}={shlex.quote(str(v))}\n")
os.chmod(env_file, 0o600)

push_py = "/content/infernix-work/run_push_hf.py"
script_body = '''import os, time
from huggingface_hub import HfApi

repo_id = os.environ["TARGET_HF_REPO"].strip()
token = os.environ["HF_TOKEN"].strip()
private = os.environ.get("TARGET_HF_PRIVATE", "1") != "0"
model_dir = "/content/infernix-work/models/cyberfrost-nvfp4"

api = HfApi(token=token)
print(f"[HF_PUSH] Ensuring repo {repo_id} (private={private})...", flush=True)
api.create_repo(repo_id=repo_id, repo_type="model", private=private, exist_ok=True)

t0 = time.time()
print(f"[HF_PUSH] Uploading converted .infernix + .ngram artifacts from {model_dir} -> {repo_id}...", flush=True)
api.upload_folder(
    folder_path=model_dir,
    repo_id=repo_id,
    repo_type="model",
    allow_patterns=["*.infernix", "*.ngram", "*.conversion.json", "config.json"],
    commit_message="Upload pre-converted Cyber-Frost-35B-NVFP4 Infernix artifacts",
)
print(f"HF_PUSH_OK repo={repo_id} elapsed={time.time() - t0:.1f}s", flush=True)
'''
with open(push_py, "w", encoding="utf-8", newline="\n") as fh:
    fh.write(script_body)

log_path = "/content/infernix-work/push-hf.log"
try:
    os.remove(log_path)
except FileNotFoundError:
    pass
subprocess.run("tmux kill-session -t =push-cyberfrost-hf 2>/dev/null || true", shell=True, check=False)
cmd = f"source {shlex.quote(env_file)} && rm -f {shlex.quote(env_file)} && exec python3 -u {shlex.quote(push_py)} > {shlex.quote(log_path)} 2>&1"
subprocess.run(["tmux", "new-session", "-d", "-s", "push-cyberfrost-hf", "bash", "-lc", cmd], check=True)
print("HF_PUSH_TMUX_STARTED")
"@

$kickRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $kickPy -TimeoutSec 60 -MaxAttempts 3
if ($kickRes.ExitCode -ne 0 -or $kickRes.Output -notmatch 'HF_PUSH_TMUX_STARTED') {
    throw ("启动云端 HF 上传任务失败:`n{0}" -f $kickRes.Output)
}

$pollPy = @'
import subprocess
alive = subprocess.run("tmux has-session -t =push-cyberfrost-hf 2>/dev/null", shell=True).returncode == 0
print("PUSH_TMUX_ALIVE=" + ("1" if alive else "0"))
print(subprocess.run("tail -n 20 /content/infernix-work/push-hf.log 2>&1", shell=True, text=True, capture_output=True).stdout)
'@

$done = $false
for ($i = 1; $i -le $PollMaxRounds; $i++) {
    Start-Sleep -Seconds 15
    $pollRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $pollPy -TimeoutSec 30 -MaxAttempts 3
    $out = $pollRes.Output
    if ($out -match 'HF_PUSH_OK') {
        Write-Host $out -ForegroundColor Green
        $done = $true
        break
    }
    if ($out -match 'PUSH_TMUX_ALIVE=0') {
        Write-Host $out -ForegroundColor Red
        throw "云端推送至 HuggingFace 失败（push-cyberfrost-hf tmux 已提前退出且未输出 HF_PUSH_OK），请检查 HF_TOKEN 写入权限或网络。"
    }
    $brief = ($out -split "`r?`n" | Where-Object { $_.Trim() -and $_ -notmatch '^PUSH_TMUX_ALIVE=' } | Select-Object -Last 2) -join " | "
    Write-Host ("[{0}] poll #{1}: {2}" -f (Get-Date -Format 'HH:mm:ss'), $i, $brief)
}
if (-not $done) {
    throw "等待 HF_PUSH_OK 超时（云端 tmux push-cyberfrost-hf 可能仍在继续上传）。"
}
Write-Host ("[HF_PUSH] 推送完成！下次新开 G4 机器将直接从 {0} 约 2 分钟拉起，免去权重转换。" -f $HfRepo) -ForegroundColor Green
