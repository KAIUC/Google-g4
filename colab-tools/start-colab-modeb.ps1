param(
    [string]$Session = "colab-llm",
    [switch]$SkipAllocate,
    [switch]$SkipTunnel,
    [int]$RemotePort = 18080,
    [int]$MaxConcurrency = 2,
    [int]$VramHeadroomMib = 4096,
    [string]$HostContextMib = "32768",
    [int]$RamFreeMib = 65536,
    [ValidateSet("auto", "ram", "volume")]
    [string]$NgramResidency = "ram",
    [string]$MaxContext = "auto",
    [int]$PendingTimeoutMs = 120000,
    [string]$Proxy = ""
)

$ErrorActionPreference = "Stop"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
$sshExe = $paths.SshExe
$localCache = $paths.CacheFile
$localCacheShaFile = $paths.CacheSha
$deployPy = $paths.InfernixPy
$remoteCachePath = "/content/infernix-work/infernix-serve-sm120a.tar.gz"

if (-not (Test-Path -LiteralPath $colab)) { throw "colab.exe not found at $colab" }

Initialize-ColabProxyEnv -Proxy $Proxy
$env:COLAB_CLI_ASSIGN_RETRIES = "2"
$env:COLAB_CLI_RETRY_BACKOFF = "10"

Write-Host "=== 1. 检查 Colab G4 实例 ($Session) ===" -ForegroundColor Cyan
$sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
if ($sessRes.ExitCode -ne 0) {
    throw ("colab sessions 执行失败 (exit={0}):`n{1}" -f $sessRes.ExitCode, $sessRes.Output)
}
Write-Host $sessRes.Output

if (-not ($sessRes.Output -match ("\[{0}\]" -f [regex]::Escape($Session)))) {
    if ($SkipAllocate) { throw "未找到实例 $Session 且指定了 -SkipAllocate。" }
    $allocRes = Invoke-ColabCliWithRetry -Arguments @("new", "-s", $Session, "--gpu", "G4") -MaxAttempts 1 -ColabExe $colab
    if ($allocRes.Output) { Write-Host $allocRes.Output }
    if ($allocRes.ExitCode -ne 0) { throw "分配 G4 实例失败 (exit=$($allocRes.ExitCode))." }
}
$statusRes = Invoke-ColabCliWithRetry -Arguments @("status", "-s", $Session) -MaxAttempts 3 -ColabExe $colab
Write-Host $statusRes.Output
$usageRes = Invoke-ColabCliWithRetry -Arguments @("usage") -MaxAttempts 3 -ColabExe $colab
Write-Host $usageRes.Output

Write-Host "`n=== 2. 通过 colab exec 上传 remote_deploy_infernix.py ===" -ForegroundColor Cyan
$upInfo = Copy-FileToColabViaExec -Session $Session -LocalPath $deployPy -RemotePath "/content/remote_deploy_infernix.py" -ColabExe $colab
Write-Host ("上传完成: {0} bytes, sha256={1}" -f $upInfo.Bytes, $upInfo.Sha256.Substring(0, 12)) -ForegroundColor Green

if (Test-Path -LiteralPath $localCache) {
    $expectedSha = ""
    if (Test-Path -LiteralPath $localCacheShaFile) {
        $rawSha = (Get-Content -LiteralPath $localCacheShaFile -Raw -ErrorAction SilentlyContinue)
        if ($rawSha -and $rawSha -match '([0-9a-fA-F]{64})') {
            $expectedSha = $Matches[1].ToLowerInvariant()
        }
    }
    if (-not $expectedSha) {
        $expectedSha = (Get-FileHash -LiteralPath $localCache -Algorithm SHA256).Hash.ToLowerInvariant()
    }

    Write-Host "`n=== 2b. 检查云端预编译缓存 ($remoteCachePath) ===" -ForegroundColor Cyan
    $checkCachePy = @"
import hashlib, os
p = '$remoteCachePath'
if not os.path.exists(p):
    print('CACHE_MISSING')
else:
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for blk in iter(lambda: f.read(1048576), b''):
            h.update(blk)
    got = h.hexdigest().lower()
    if got == '$expectedSha':
        print(f'CACHE_MATCH sha256={got} bytes={os.path.getsize(p)}')
    else:
        print(f'CACHE_MISMATCH sha256={got} bytes={os.path.getsize(p)}')
"@
    $cacheChkRes = Invoke-ColabExecPy -Session $Session -PythonCode $checkCachePy -TimeoutSec 60 -MaxAttempts 3 -ColabExe $colab
    if ($cacheChkRes.ExitCode -eq 0 -and $cacheChkRes.Output -match 'CACHE_MATCH') {
        Write-Host ("[跳过上传] 云端缓存已存在且 SHA256 完全匹配 ({0})，保持现有隧道不中断。" -f $expectedSha.Substring(0, 12)) -ForegroundColor Green
    } else {
        Write-Host ("云端缓存缺失或不匹配 ({0})，准备先停本机隧道并通过 SSH --force 上传 354MB 缓存..." -f $cacheChkRes.Output.Trim()) -ForegroundColor Yellow
        $hadTunnel = (@(Get-ColabTunnelProcesses -ToolDir $toolDir)).Count -gt 0
        if ($hadTunnel) {
            Stop-ColabTunnelProcesses -ToolDir $toolDir -ExcludePids @($PID) | Out-Null
            Start-Sleep -Seconds 1
        }

        $keyFwd = $paths.KeyPath -replace '\\', '/'
        $colabFwd = $colab -replace '\\', '/'
        $tmpCfg = Join-Path $env:TEMP ("colab_cache_push_" + [guid]::NewGuid().ToString("N") + ".cfg")
        $cfgText = (@"
Host colab-push
  HostName colab-runtime
  User root
  IdentityFile "$keyFwd"
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile nul
  LogLevel ERROR
  ConnectTimeout 15
  ProxyCommand "$colabFwd" ssh --proxy-mode --force -s "$Session"
"@) -replace "`r`n", "`n"

        $pushOk = $false
        try {
            Write-Utf8NoBomFile -Path $tmpCfg -Content $cfgText
            $pushPsi = New-Object System.Diagnostics.ProcessStartInfo
            $pushPsi.FileName = $env:ComSpec
            $pushPsi.Arguments = "/s /c `"`"$sshExe`" -F `"$tmpCfg`" colab-push `"mkdir -p /content/infernix-work && cat > $remoteCachePath.part && mv -f $remoteCachePath.part $remoteCachePath`" < `"$localCache`"`""
            $pushPsi.UseShellExecute = $false
            $pushProc = [System.Diagnostics.Process]::Start($pushPsi)
            $pushProc.WaitForExit()
            $pushEc = $pushProc.ExitCode
            $pushProc.Dispose()
            if ($pushEc -eq 0) {
                $verifyRes = Invoke-ColabExecPy -Session $Session -PythonCode $checkCachePy -TimeoutSec 60 -MaxAttempts 3 -ColabExe $colab
                if ($verifyRes.ExitCode -eq 0 -and $verifyRes.Output -match 'CACHE_MATCH') {
                    Write-Host ("[校验通过] 缓存上传完成且云端 SHA256 匹配 ({0})。" -f $expectedSha.Substring(0, 12)) -ForegroundColor Green
                    $pushOk = $true
                } else {
                    Write-Host ("[warn] 上传后 SHA256 校验失败 ({0})，清理云端损坏包并回退云端逻辑。" -f $verifyRes.Output.Trim()) -ForegroundColor Yellow
                    $rmBadPy = "import os`nfor p in ('$remoteCachePath', '$remoteCachePath.part'):`n    if os.path.exists(p): os.remove(p)"
                    Invoke-ColabExecPy -Session $Session -PythonCode $rmBadPy -TimeoutSec 30 -MaxAttempts 2 -ColabExe $colab | Out-Null
                }
            } else {
                Write-Host "[warn] SSH 缓存流式上传返回 exit=$pushEc，部署脚本将在缓存缺失时回退源码编译。" -ForegroundColor Yellow
            }
        } finally {
            Remove-Item -LiteralPath $tmpCfg -Force -ErrorAction SilentlyContinue
            if ($hadTunnel -and -not $SkipTunnel) {
                Write-Host "恢复本机双端口 SSH 隧道..." -ForegroundColor Cyan
                $launchCmd = Join-Path $toolDir "启动隧道.cmd"
                if (Test-Path -LiteralPath $launchCmd) {
                    $cmdArgs = @("-Session", $Session, "-RemoteInfernixPort", "$RemotePort")
                    if ($Proxy) { $cmdArgs += @("-Proxy", $Proxy) }
                    Start-Process -FilePath $launchCmd -ArgumentList $cmdArgs
                } else {
                    $tunnelArgs = @("-NoExit", "-ExecutionPolicy", "Bypass", "-File", $paths.TunnelPs1, "-Session", $Session, "-RemoteInfernixPort", "$RemotePort")
                    if ($Proxy) { $tunnelArgs += @("-Proxy", $Proxy) }
                    Start-Process -FilePath "powershell.exe" -ArgumentList $tunnelArgs
                }
            }
        }
        if ($pushOk) {
            Write-Host "预编译缓存就绪，可跳过 8 分钟编译。" -ForegroundColor Green
        }
    }
}

Write-Host "`n=== 3. 通过 colab exec 在云端 tmux 启动限内存版 Infernix (Mode B) ===" -ForegroundColor Cyan
$envMap = [ordered]@{
    "REMOTE_PORT"                 = "$RemotePort"
    "MAX_CONCURRENCY"             = "$MaxConcurrency"
    "VRAM_HEADROOM_MIB"           = "$VramHeadroomMib"
    "INFERNIX_HOST_CONTEXT_MIB"   = "$HostContextMib"
    "INFERNIX_RAM_FREE_MIB"       = "$RamFreeMib"
    "INFERNIX_NGRAM_RESIDENCY"    = "$NgramResidency"
    "INFERNIX_MAX_CONTEXT"        = "$MaxContext"
    "INFERNIX_PENDING_TIMEOUT_MS" = "$PendingTimeoutMs"
    "INFERNIX_CACHE_TAR"          = $remoteCachePath
}
$envJson = $envMap | ConvertTo-Json -Compress
$envB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($envJson))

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
print("MODE_B_TMUX_STARTED")
"@

$kickRes = Invoke-ColabExecPy -Session $Session -PythonCode $kickPy -TimeoutSec 60 -MaxAttempts 3 -ColabExe $colab
if ($kickRes.ExitCode -ne 0 -or $kickRes.Output -notmatch "MODE_B_TMUX_STARTED") {
    throw ("启动云端 deploy-modeb tmux 失败:`n{0}" -f $kickRes.Output)
}

$pollPy = @'
import subprocess
alive = subprocess.run("tmux has-session -t =deploy-modeb 2>/dev/null", shell=True).returncode == 0
print("MODEB_TMUX_ALIVE=" + ("1" if alive else "0"))
print(subprocess.run("tmux ls 2>&1; echo ===LOG===; tail -n 25 /content/infernix-deploy.log 2>&1", shell=True, text=True, capture_output=True).stdout)
'@

$ok = $false
for ($i = 1; $i -le 45; $i++) {
    Start-Sleep -Seconds 15
    $pollRes = Invoke-ColabExecPy -Session $Session -PythonCode $pollPy -TimeoutSec 30 -MaxAttempts 2 -ColabExe $colab
    $out = $pollRes.Output
    if ($out -match "INFERNIX_DEPLOY_OK") {
        Write-Host $out
        $ok = $true
        break
    }
    if ($out -match "MODEB_TMUX_ALIVE=0") {
        Write-Host $out -ForegroundColor Red
        throw "Mode B 云端部署失败（deploy-modeb tmux 已提前退出且未输出 INFERNIX_DEPLOY_OK）。"
    }
    $brief = ($out -split "`n" | Where-Object { $_.Trim() -and $_ -notmatch '^MODEB_TMUX_ALIVE=' } | Select-Object -Last 2) -join " | "
    Write-Host ("[{0}] poll #{1}: {2}" -f (Get-Date -Format 'HH:mm:ss'), $i, $brief)
}
if (-not $ok) { throw "等待 INFERNIX_DEPLOY_OK 超时。" }

if (-not $SkipTunnel) {
    Write-Host "`n=== 4. 检查/复用本机双端口隧道 ===" -ForegroundColor Cyan
    $infProbe = Test-ColabHttpEndpoint -Port 18080 -Path "/v1/models" -TimeoutSec 3
    $tunnelReady = ($infProbe.Ok -and $infProbe.Body -match "Heretic|Qwen4|model")
    if ($tunnelReady) {
        Write-Host "[复用] 现有隧道 18080 已健康在线，不重复开窗。" -ForegroundColor Green
    } else {
        $existingProcs = @(Get-ColabTunnelProcesses -ToolDir $toolDir)
        if ($existingProcs.Count -gt 0) {
            Write-Host "[info] 检测到已有隧道进程，等待 10s 观察 18080 就绪..." -ForegroundColor Yellow
            for ($w = 1; $w -le 10; $w++) {
                Start-Sleep -Seconds 1
                $infProbe = Test-ColabHttpEndpoint -Port 18080 -Path "/v1/models" -TimeoutSec 2
                if ($infProbe.Ok -and $infProbe.Body -match "Heretic|Qwen4|model") {
                    Write-Host "[复用] 现有隧道已打通 18080，无需双开窗口。" -ForegroundColor Green
                    $tunnelReady = $true
                    break
                }
            }
        }
        if (-not $tunnelReady) {
            $launchCmd = Join-Path $toolDir "启动隧道.cmd"
            if (Test-Path -LiteralPath $launchCmd) {
                $cmdArgs = @("-Session", $Session, "-RemoteInfernixPort", "$RemotePort")
                if ($Proxy) { $cmdArgs += @("-Proxy", $Proxy) }
                Start-Process -FilePath $launchCmd -ArgumentList $cmdArgs
            } else {
                $tunnelArgs = @("-NoExit", "-ExecutionPolicy", "Bypass", "-File", $paths.TunnelPs1, "-Session", $Session, "-RemoteInfernixPort", "$RemotePort")
                if ($Proxy) { $tunnelArgs += @("-Proxy", $Proxy) }
                Start-Process -FilePath "powershell.exe" -ArgumentList $tunnelArgs
            }
            for ($t = 1; $t -le 30; $t++) {
                Start-Sleep -Seconds 1
                $infProbe = Test-ColabHttpEndpoint -Port 18080 -Path "/v1/models" -TimeoutSec 3
                if ($infProbe.Ok -and $infProbe.Body -match "Heretic|Qwen4|model") {
                    $tunnelReady = $true
                    break
                }
            }
        }
    }
    if (-not $tunnelReady) {
        throw "本机 http://127.0.0.1:18080/v1/models 在等待后仍未就绪，请检查隧道窗口与 tunnel.log。"
    }
}

Write-Host "`n=== MODE B READY ON http://127.0.0.1:18080/v1 ===" -ForegroundColor Green
$finalModels = Test-ColabHttpEndpoint -Port 18080 -Path "/v1/models" -TimeoutSec 5
Write-Host $finalModels.Body
