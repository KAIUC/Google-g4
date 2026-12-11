param(
    [ValidateSet("single", "coexist")]
    [string]$Mode = "single",
    [ValidateSet("auto", "G4", "H100", "A100")]
    [string]$Gpu = "G4",
    [string]$Session = "colab-llm",
    [int]$RemotePort = 18081,
    [int]$LocalPort = 8080,
    [string]$ModelAlias = "Cyber-Frost-35B",
    [string]$MemFraction = "",
    [ValidateSet("fp8_e4m3", "bf16", "auto")]
    [string]$KvCacheDtype = "fp8_e4m3",
    [ValidateSet("bf16", "fp8_e4m3", "auto")]
    [string]$DraftKvCacheDtype = "bf16",
    [string]$ContextLength = "",
    [int]$DFlashBlockSize = 4,
    [int]$ReadyTimeoutSec = 900,
    [int]$AllocMaxAttempts = 10,
    [int]$FallbackAfterAttempts = 4,
    [int]$AllocRetryIntervalSec = 20,
    [switch]$DisableDFlash,
    [switch]$ForceStopBusy,
    [switch]$AllowInfernixFallback,
    [switch]$AllowAllocate,
    [switch]$CleanAllZombies,
    [switch]$NoWebFallback,
    [int]$WebFallbackWaitSec = 180,
    [switch]$SkipDeploy,
    [switch]$SkipTunnel,
    [switch]$SkipTest,
    [string]$Proxy = "",
    [string]$GDriveRemote = "gdrive",
    [string]$GDriveRoot = "Colab-Models",
    [string]$RcloneConfig = "",
    [switch]$DisableGDrive
)

$ErrorActionPreference = "Stop"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
$deployPy = Join-Path $toolDir "remote_deploy_cyberfrost_sglang.py"

if (-not (Test-Path -LiteralPath $colab)) { throw "colab.exe not found at $colab" }
if (-not (Test-Path -LiteralPath $deployPy)) { throw "remote_deploy_cyberfrost_sglang.py not found at $deployPy" }

Initialize-ColabProxyEnv -Proxy $Proxy
$env:COLAB_CLI_REQUEST_TIMEOUT = "120"
$env:COLAB_CLI_ASSIGN_RETRIES = "4"
$env:COLAB_CLI_RETRY_BACKOFF = "10"

function Invoke-ColabExecPyResilient {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SessionName,
        [Parameter(Mandatory = $true)]
        [string]$PythonCode,
        [int]$TimeoutSec = 30,
        [int]$MaxAttempts = 4
    )

    $wsPattern = 'WebSocketConnectionClosedException|Connection is already closed|SSLEOFError|SSLError|RemoteDisconnected|ReadTimeout|ConnectTimeout|timed out'
    $lastRes = $null
    for ($try = 1; $try -le $MaxAttempts; $try++) {
        $lastRes = Invoke-ColabExecPy -Session $SessionName -PythonCode $PythonCode -TimeoutSec $TimeoutSec -MaxAttempts 2 -ColabExe $colab
        if ($lastRes.ExitCode -eq 0) {
            return $lastRes
        }
        if ($try -lt $MaxAttempts -and $lastRes.Output -match $wsPattern) {
            $waitSec = 3 * $try
            Write-Host ("[warn] colab exec 遇到瞬时通道断开 (尝试 {0}/{1})，{2}s 后重试..." -f $try, $MaxAttempts, $waitSec) -ForegroundColor Yellow
            Start-Sleep -Seconds $waitSec
            continue
        }
        break
    }
    return $lastRes
}

function Show-ColabExitGeoCheck {
    param([string]$ProxyUrl = "")
    try {
        $curlArgs = @("-s", "--max-time", "4")
        if ([string]::IsNullOrWhiteSpace($ProxyUrl)) {
            $curlArgs += @("--noproxy", "*")
        } else {
            $curlArgs += @("-x", $ProxyUrl)
        }
        $curlArgs += "https://ipinfo.io/json"
        $raw = & curl.exe @curlArgs 2>$null
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) { return }
        $info = $raw | ConvertFrom-Json
        if (-not $info -or -not $info.ip) { return }
        $country = if ($info.country) { ([string]$info.country).ToUpperInvariant() } else { "" }
        $locText = (@($info.city, $info.region, $country) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ", "
        Write-Host ("[EXIT_GEO] {0} ({1})" -f $info.ip, $locText) -ForegroundColor Cyan
        $asianCodes = @("JP", "SG", "HK", "TW", "KR", "IN", "CN", "MY", "TH", "VN", "ID", "PH")
        if ($asianCodes -contains $country) {
            Write-Host ("[WARN] 当前出口位于亚洲节点 ({0})，G4/H100 库存较紧张，建议切换美国或欧洲（荷兰/德国/英国）节点后再抢。" -f $locText) -ForegroundColor Yellow
        }
    } catch {
        # 出口检测仅作提示，不阻塞抢卡流程
    }
}

function Resolve-ColabZoneLabel {
    param([string]$ZoneToken)
    if ([string]::IsNullOrWhiteSpace($ZoneToken)) { return "未知机房" }
    $z = $ZoneToken.ToLowerInvariant()
    if ($z.StartsWith("use5")) { return "美东 · 俄亥俄 (us-east5)" }
    if ($z.StartsWith("use4")) { return "美东 · 弗吉尼亚 (us-east4)" }
    if ($z.StartsWith("use1")) { return "美东 · 南卡罗来纳 (us-east1)" }
    if ($z.StartsWith("usc1")) { return "美中 · 爱荷华 (us-central1)" }
    if ($z.StartsWith("usw"))  { return "美西 (us-west)" }
    if ($z.StartsWith("euw4")) { return "欧洲 · 荷兰 (europe-west4)" }
    if ($z.StartsWith("euw"))  { return "欧洲 (europe-west)" }
    if ($z.StartsWith("ass") -or $z.StartsWith("ane") -or $z.StartsWith("ase")) { return "亚洲池 (asia)" }
    return ("GCP 区域 (" + $ZoneToken + ")")
}

Write-Host ("=== 1. 检查现有 Colab 实例与僵尸会话清理 ({0}, Mode={1}) ===" -f $Session, $Mode) -ForegroundColor Cyan
$sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
if ($sessRes.ExitCode -ne 0) {
    throw ("colab sessions 执行失败 (exit={0}):`n{1}" -f $sessRes.ExitCode, $sessRes.Output)
}
Write-Host $sessRes.Output

$parsedSessions = @(ConvertFrom-ColabSessionsOutput -Output $sessRes.Output)
$existingTargetGpu = @($parsedSessions | Where-Object { $_.Name -eq $Session -and $_.IsGpu } | Select-Object -First 1)
$hasSession = ($existingTargetGpu.Count -gt 0)
$allocatedGpu = $Gpu

if (-not $hasSession) {
    if (-not $AllowAllocate) {
        $cpuHit = @($parsedSessions | Where-Object { $_.Name -eq $Session -and $_.IsCpu })
        if ($cpuHit.Count -gt 0) {
            throw ("检测到云端实例 [{0}] 是纯 CPU 机器（无 GPU），无法部署模型；请加上 -AllowAllocate 自动清理僵尸并重新申请 {1} 显卡。" -f $Session, $Gpu)
        }
        $orphanGpuHit = @($parsedSessions | Where-Object { $_.IsOrphan -and $_.IsGpu })
        if ($orphanGpuHit.Count -gt 0) {
            throw ("未找到已绑定实例 [{0}]，但检测到网页端未绑定 GPU 实例 ({1}, {2})；请显式传入 -AllowAllocate 自动接管并部署。" -f $Session, $orphanGpuHit[0].Endpoint, $orphanGpuHit[0].Hardware)
        }
        throw ("未找到活跃实例 [{0}]。为防止误开多实例扣点，默认不自动新建；如需分配新 {1} 实例请显式传入 -AllowAllocate。" -f $Session, $Gpu)
    }

    # 抢前防假失败 1：先清理纯 CPU / [?] 孤儿僵尸会话并校验 Active assignments: 0（若网页端已有目标 GPU 则直接接管）
    $preClean = Clear-ColabZombieSessions -Session $Session -TargetGpu $Gpu -ToolDir $toolDir -AllowStopOtherNamedGpu:$CleanAllZombies -ColabExe $colab
    if ($preClean.Ready) {
        $hasSession = $true
        if ($preClean.SessionObj -and $preClean.SessionObj.Hardware) {
            $allocatedGpu = $preClean.SessionObj.Hardware
        }
    }
}

if (-not $hasSession) {
    Show-ColabExitGeoCheck -ProxyUrl $Proxy

    $retryPattern = '503|capacity|temporarily unavailable|429|rate limit|RESOURCE_EXHAUSTED|timed out|SSLEOFError|SSLError|RemoteDisconnected|ConnectionError|WebSocketConnectionClosedException'
    $gateway503Pattern = 'HTTP\s*50[234]|503|capacity|temporarily unavailable|timed out'
    $conflict412Pattern = '412|precondition failed|too many active sessions'
    $allocated = $false
    $sawGateway503 = $false
    $cleanedOn412 = $false

    $gpuPlan = if ($Gpu -eq "auto") {
        @(
            @{ Name = "G4";   Rounds = [Math]::Max(1, $FallbackAfterAttempts); Desc = "SGLang NVFP4" },
            @{ Name = "H100"; Rounds = 3;                                      Desc = "SGLang FP8" },
            @{ Name = "A100"; Rounds = 3;                                      Desc = "llama.cpp Q8_0" }
        )
    } else {
        @(
            @{ Name = $Gpu;   Rounds = [Math]::Max(1, $AllocMaxAttempts);      Desc = "" }
        )
    }

    $stageIndex = 0
    foreach ($stage in $gpuPlan) {
        $stageIndex++
        $targetGpu = [string]$stage.Name
        $stageRounds = [int]$stage.Rounds
        if ($stageIndex -gt 1) {
            Write-Host ("[FALLBACK_GPU] 前序显卡连续无库存，自动阶梯降级尝试 {0}（{1}）..." -f $targetGpu, $stage.Desc) -ForegroundColor Yellow
        }

        for ($allocTry = 1; $allocTry -le $stageRounds; $allocTry++) {
            if ($allocTry -eq 1) {
                Write-Host ("`n=== 尝试分配 {0} 实例 (session={1}) ===" -f $targetGpu, $Session) -ForegroundColor Cyan
                Write-Host "[WARN] 每轮将固定同一分配哈希(nbh)在内部持续等待最多约 4 分钟以接回冷启动显卡，期间无需重复点击..." -ForegroundColor Yellow
            } else {
                Write-Host ("[{0}] 正在进行第 {1}/{2} 轮 {3} 显卡申请（新 nbh，内部连续重试 4 次）..." -f (Get-Date -Format 'HH:mm:ss'), $allocTry, $stageRounds, $targetGpu) -ForegroundColor Cyan
            }

            $allocRes = Invoke-ColabCliWithRetry -Arguments @("new", "-s", $Session, "--gpu", $targetGpu) -MaxAttempts 1 -ColabExe $colab
            if ($allocRes.Output) { Write-Host $allocRes.Output }

            if ($allocRes.ExitCode -eq 0) {
                $allocated = $true
                $allocatedGpu = $targetGpu
                Write-Host ("{0} 显卡实例 [{1}] 已就绪（第 {2} 次尝试成功）。" -f $targetGpu, $Session, $allocTry) -ForegroundColor Green
                break
            }

            if ($allocRes.Output -match $gateway503Pattern) {
                $sawGateway503 = $true
            }

            # 防止极端网络超时时云端实际已创建成功，先查一次 sessions
            $chkAfter = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 2 -ColabExe $colab
            if ($chkAfter.ExitCode -eq 0) {
                $afterItems = @(ConvertFrom-ColabSessionsOutput -Output $chkAfter.Output)
                $createdGpu = @($afterItems | Where-Object { $_.Name -eq $Session -and $_.IsGpu } | Select-Object -First 1)
                if ($createdGpu.Count -gt 0) {
                    $allocated = $true
                    $allocatedGpu = $createdGpu[0].Hardware
                    Write-Host ("{0} 显卡实例 [{1}] 已就绪（超时复核确认分配成功）。" -f $allocatedGpu, $Session) -ForegroundColor Green
                    break
                }
                foreach ($cpuItem in @($afterItems | Where-Object { $_.IsCpu })) {
                    $cpuTarget = if ($cpuItem.IsOrphan) { $cpuItem.Endpoint } else { $cpuItem.Name }
                    Write-Host ("[WARN] 复核发现异常纯 CPU 僵尸实例 [{0}] ({1})，自动清理后继续抢 {2}..." -f $cpuItem.Name, $cpuItem.Endpoint, $targetGpu) -ForegroundColor Yellow
                    Stop-ColabSingleSessionTarget -Target $cpuTarget -IsOrphanEndpoint:($cpuItem.IsOrphan) -ColabExe $colab | Out-Null
                }
            }

            # 遇到 412 冲突时自动复查并清理僵尸会话一次（防假失败）
            if ($allocRes.Output -match $conflict412Pattern -and -not $cleanedOn412) {
                $cleanedOn412 = $true
                Write-Host "[WARN] 命中 412 配额/残留会话冲突，正在自动执行僵尸会话复核与清理..." -ForegroundColor Yellow
                $recRes = Clear-ColabZombieSessions -Session $Session -TargetGpu $targetGpu -ToolDir $toolDir -AllowStopOtherNamedGpu:$CleanAllZombies -ColabExe $colab
                if ($recRes.Ready) {
                    $allocated = $true
                    if ($recRes.SessionObj -and $recRes.SessionObj.Hardware) { $allocatedGpu = $recRes.SessionObj.Hardware }
                    break
                }
                if ($recRes.CleanedCount -gt 0) {
                    Write-Host ("[info] 已清理 {0} 个冲突僵尸会话，立即重试 {1} 分配..." -f $recRes.CleanedCount, $targetGpu) -ForegroundColor Cyan
                    $allocTry--
                    Start-Sleep -Seconds 3
                    continue
                }
            }

            if ($allocRes.Output -match $retryPattern) {
                if ($Gpu -eq "G4" -and $allocTry -eq 4 -and $allocTry -lt $stageRounds) {
                    Write-Host "[WARN] G4 已连续 4 轮暂缺库存，可切欧洲（荷兰/德国）出口或改用控制台「智能阶梯」自动兜底 H100/A100。" -ForegroundColor Yellow
                }
                if ($allocTry -lt $stageRounds) {
                    Write-Host ("[WARN] Colab {0} 暂缺库存或遇瞬时限流（第 {1}/{2} 次未抢到），{3} 秒后自动重试（可随时点中止任务取消）..." -f $targetGpu, $allocTry, $stageRounds, $AllocRetryIntervalSec) -ForegroundColor Yellow
                    Start-Sleep -Seconds $AllocRetryIntervalSec
                    continue
                }
                if ($stageIndex -lt $gpuPlan.Count) {
                    Start-Sleep -Seconds 5
                    break
                }
            } else {
                throw ("分配 {0} 实例失败 (exit={1}, 尝试 {2}/{3})" -f $targetGpu, $allocRes.ExitCode, $allocTry, $stageRounds)
            }
        }

        if ($allocated) { break }
    }

    # 抢前防假失败 2：CLI 全轮 503 失败时自动拉起 Chrome 网页端兜底并轮询接管
    if (-not $allocated -and $sawGateway503 -and -not $NoWebFallback) {
        $webTarget = if ($Gpu -eq "auto") { "G4" } else { $Gpu }
        $webRes = Invoke-ColabWebFallback -Session $Session -TargetGpu $webTarget -WaitSec $WebFallbackWaitSec -ColabExe $colab
        if ($webRes.Adopted) {
            $allocated = $true
            if ($webRes.Gpu) { $allocatedGpu = $webRes.Gpu }
        }
    }

    if (-not $allocated) {
        $triedText = ($gpuPlan | ForEach-Object { "{0}({1}轮)" -f $_.Name, $_.Rounds }) -join " -> "
        throw ("按策略 [{0}] 全部申请未成功（网页端兜底亦未接入），请切换软路由 Colab 代理组大区节点后重试。" -f $triedText)
    }
}

Write-Host "`n=== 2. 实例状态与计费余额 ===" -ForegroundColor Cyan
$statusRes = Invoke-ColabCliWithRetry -Arguments @("status", "-s", $Session) -MaxAttempts 3 -ColabExe $colab
Write-Host $statusRes.Output
if ($statusRes.Output -match '(gpu-[a-z0-9]+-[a-z0-9]+-([a-z0-9]+)-[a-z0-9]+)') {
    $instId = $Matches[1]
    $zoneTok = $Matches[2]
    $zoneLabel = Resolve-ColabZoneLabel -ZoneToken $zoneTok
    Write-Host ("[REGION_HIT] {0} | 实例 {1}" -f $zoneLabel, $instId) -ForegroundColor Green
}
$usageRes = Invoke-ColabCliWithRetry -Arguments @("usage") -MaxAttempts 3 -ColabExe $colab
Write-Host $usageRes.Output

$actualGpu = if ($Gpu -eq "auto") { $allocatedGpu } else { $Gpu }
if ($statusRes.Output -match 'Hardware:\s*(G4|H100|A100|L4|T4)\b') {
    $actualGpu = $Matches[1].ToUpperInvariant()
    if ($Gpu -ne "auto" -and $actualGpu -ne $Gpu) {
        Write-Host ("[WARN] 当前云端已存在 {0} 显卡实例（与所选 {1} 不同），将按实际 {0} 硬件自动适配部署；如需换卡请先点「收工停卡防扣点」。" -f $actualGpu, $Gpu) -ForegroundColor Yellow
    }
}

if (-not $SkipDeploy) {
    if (-not $ForceStopBusy) {
        $slotsProbe = Test-ColabHttpEndpoint -Port $LocalPort -Path "/slots" -TimeoutSec 3
        if ($slotsProbe.Ok -and $slotsProbe.Body) {
            try {
                $slotObjs = $slotsProbe.Body | ConvertFrom-Json
                if ($slotObjs -is [System.Array]) {
                    $busySlots = @($slotObjs | Where-Object { $_.is_processing -eq $true })
                    if ($busySlots.Count -gt 0) {
                        $desc = ($busySlots | ForEach-Object { "slot=$($_.id) task=$($_.id_task) prompt=$($_.n_prompt_tokens)" }) -join ", "
                        throw ("检测到 http://127.0.0.1:{0}/slots 存在活跃生成任务 ({1})。为保护用户任务拒绝强杀，请等待空闲后重试或显式加 -ForceStopBusy。" -f $LocalPort, $desc)
                    }
                }
            } catch {
                if ($_.Exception.Message -match '检测到 http://127\.0\.0\.1:') {
                    throw
                }
            }
        }
    }

    $useLlamaForAmpere = ($actualGpu -eq "A100")
    $localDeployScript = if ($useLlamaForAmpere) { $paths.LlamaPy } else { $deployPy }
    $remoteDeployScript = if ($useLlamaForAmpere) { "/content/remote_deploy_llama.py" } else { "/content/remote_deploy_cyberfrost_sglang.py" }

    if ($useLlamaForAmpere) {
        if (-not (Test-Path -LiteralPath $localDeployScript)) { throw "remote_deploy_llama.py not found at $localDeployScript" }
        Write-Host "`n=== 3. 检测到 A100 (Ampere)，自动切用 llama.cpp 兼容部署 Cyber-Frost-35B ===" -ForegroundColor Cyan
    } elseif ($actualGpu -eq "H100") {
        Write-Host "`n=== 3. 检测到 H100 (Hopper)，自动切用 SGLang + Cyber-Frost-35B-FP8 ===" -ForegroundColor Cyan
    } else {
        Write-Host "`n=== 3. 通过 colab exec 上传并启动 SGLang + Cyber-Frost-35B-NVFP4 ===" -ForegroundColor Cyan
    }

    $upInfo = $null
    for ($upTry = 1; $upTry -le 4; $upTry++) {
        try {
            $upInfo = Copy-FileToColabViaExec -Session $Session -LocalPath $localDeployScript -RemotePath $remoteDeployScript -ColabExe $colab
            break
        } catch {
            if ($upTry -lt 4 -and $_.Exception.Message -match 'WebSocketConnectionClosedException|Connection is already closed|SSLEOFError|SSLError|RemoteDisconnected|timed out') {
                $waitSec = 3 * $upTry
                Write-Host ("[warn] 上传脚本遇瞬时通道断开 (尝试 {0}/4)，{1}s 后重试..." -f $upTry, $waitSec) -ForegroundColor Yellow
                Start-Sleep -Seconds $waitSec
                continue
            }
            throw
        }
    }
    Write-Host ("上传完成: {0} bytes, sha256={1}" -f $upInfo.Bytes, $upInfo.Sha256.Substring(0, 12)) -ForegroundColor Green

    $remoteRcloneConf = ""
    if (-not $DisableGDrive -and -not $useLlamaForAmpere) {
        $effectiveRcloneConf = if (-not [string]::IsNullOrWhiteSpace($RcloneConfig)) {
            $RcloneConfig.Trim()
        } elseif (-not [string]::IsNullOrWhiteSpace($env:RCLONE_CONFIG)) {
            $env:RCLONE_CONFIG.Trim()
        } else {
            Join-Path $env:USERPROFILE ".config\rclone\rclone.conf"
        }
        if (Test-Path -LiteralPath $effectiveRcloneConf) {
            try {
                Write-Host ("[GDrive] 检测到本机 rclone 凭据，安全透传至云端以启用云盘优先拉取 ({0}:{1})..." -f $GDriveRemote, $GDriveRoot) -ForegroundColor Cyan
                $rcUp = Copy-FileToColabViaExec -Session $Session -LocalPath $effectiveRcloneConf -RemotePath "/tmp/.rclone_deploy.conf" -ColabExe $colab
                $cmRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode "import os; os.chmod('/tmp/.rclone_deploy.conf', 0o600); print('RCLONE_CONF_READY')" -TimeoutSec 20 -MaxAttempts 2
                if ($cmRes.ExitCode -eq 0 -and $cmRes.Output -match 'RCLONE_CONF_READY') {
                    $remoteRcloneConf = "/tmp/.rclone_deploy.conf"
                    Write-Host ("[GDrive] 凭据就绪 ({0} bytes, 0600)，将优先从 Google Drive 拉取 FlashInfer 缓存与 NVFP4 权重。" -f $rcUp.Bytes) -ForegroundColor Green
                }
            } catch {
                Write-Host ("[warn] 透传 rclone.conf 失败，将自动回退本地缓存与 HuggingFace: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    }

    if ($actualGpu -eq "G4") {
        $fiCacheLocal = Join-Path $toolDir "cache\flashinfer-sm120a-cache.tar.gz"
        if (Test-Path -LiteralPath $fiCacheLocal) {
            try {
                $fiLocalSha = (Get-FileHash -LiteralPath $fiCacheLocal -Algorithm SHA256).Hash.ToLowerInvariant()
                $fiCheckPy = @"
import glob, hashlib, os
so_hits = glob.glob('/root/.cache/sglang/.cache/flashinfer/*/120f/cached_ops/topk/topk.so')
if so_hits:
    print('FI_CACHE_STATE=SO_PRESENT')
else:
    p = '/content/sglang-work/flashinfer-sm120a-cache.tar.gz'
    if os.path.isfile(p):
        h = hashlib.sha256()
        with open(p, 'rb') as f:
            for b in iter(lambda: f.read(1048576), b''):
                h.update(b)
        print('FI_CACHE_STATE=' + ('TAR_MATCH' if h.hexdigest().lower() == '$fiLocalSha' else 'TAR_STALE'))
    else:
        print('FI_CACHE_STATE=MISSING')
"@
                $fiChk = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $fiCheckPy -TimeoutSec 30 -MaxAttempts 2
                if ($fiChk.Output -match 'FI_CACHE_STATE=SO_PRESENT') {
                    Write-Host "[FLASHINFER_CACHE] 云端已存在编译好的 sm_120a 内核缓存，免上传直接复用。" -ForegroundColor Green
                } elseif ($fiChk.Output -match 'FI_CACHE_STATE=TAR_MATCH') {
                    Write-Host "[FLASHINFER_CACHE] 云端缓存包校验一致，将自动解压复用（免 8 分钟 JIT 编译）。" -ForegroundColor Green
                } elseif (-not [string]::IsNullOrWhiteSpace($remoteRcloneConf)) {
                    Write-Host ("[FLASHINFER_CACHE] 已启用 Google Drive 优先拉取，跳过本机 28MB 上传，云端将从 {0}:{1}/02-binaries-and-caches 内网直拉。" -f $GDriveRemote, $GDriveRoot) -ForegroundColor Green
                } else {
                    $mb = (Get-Item -LiteralPath $fiCacheLocal).Length / 1MB
                    Write-Host ("[FLASHINFER_CACHE] 正在预传本地 sm_120a FlashInfer 编译缓存 ({0:N1} MB，免 8 分钟冷编译)..." -f $mb) -ForegroundColor Cyan
                    $fiUp = Copy-FileToColabViaExec -Session $Session -LocalPath $fiCacheLocal -RemotePath "/content/sglang-work/flashinfer-sm120a-cache.tar.gz" -ChunkChars 2000000 -TimeoutSec 90 -ColabExe $colab
                    Write-Host ("[FLASHINFER_CACHE] 预传完成 ({0:N1} MB, sha256={1})，启动时将直接复用编译结果。" -f ($fiUp.Bytes / 1MB), $fiUp.Sha256.Substring(0, 12)) -ForegroundColor Green
                }
            } catch {
                Write-Host ("[warn] FlashInfer 编译缓存预传跳过，将回退云端正常编译: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    }

    if ($useLlamaForAmpere) {
        $envMap = [ordered]@{
            "REASONING_EFFORT"        = "high"
            "ENABLE_VISION"           = "1"
            "REMOTE_PORT"             = "$RemotePort"
            "MODEL_ALIAS"             = $ModelAlias
            "LLAMA_TIMEOUT"           = "3600"
            "LLAMA_SSE_PING_INTERVAL" = "15"
            "LLAMA_CACHE_RAM_MIB"     = "8192"
            "LLAMA_ALLOW_FALLBACK"    = "1"
        }
    } else {
        $dflashVal = if ($DisableDFlash) { "0" } else { "1" }
        $forceBusyVal = if ($ForceStopBusy) { "1" } else { "0" }
        $fallbackVal = if ($AllowInfernixFallback) { "1" } else { "0" }
        $primaryRepo = if ($actualGpu -eq "H100") { "Blackfrost-AI/Cyber-Frost-35B-FP8" } else { "Blackfrost-AI/Cyber-Frost-35B-NVFP4" }
        $effCtxLen = if ($ContextLength) { $ContextLength } elseif ($actualGpu -eq "H100") { "262144" } else { "" }

        $envMap = [ordered]@{
            "DEPLOY_MODE"              = $Mode
            "REMOTE_PORT"              = "$RemotePort"
            "MODEL_ALIAS"              = $ModelAlias
            "PRIMARY_REPO"             = $primaryRepo
            "SGLANG_MEM_FRACTION"      = $MemFraction
            "SGLANG_KV_CACHE_DTYPE"    = $KvCacheDtype
            "SGLANG_DRAFT_KV_DTYPE"    = $DraftKvCacheDtype
            "SGLANG_CONTEXT_LENGTH"    = $effCtxLen
            "SGLANG_DFLASH_BLOCK_SIZE" = "$DFlashBlockSize"
            "SGLANG_ENABLE_DFLASH"     = $dflashVal
            "SGLANG_PLE_OFFLOAD"       = "1"
            "FORCE_STOP_BUSY"          = $forceBusyVal
            "ALLOW_INFERNIX_FALLBACK"  = $fallbackVal
            "READY_TIMEOUT_SEC"        = "$ReadyTimeoutSec"
            "GDRIVE_RCLONE_CONF"       = $remoteRcloneConf
            "GDRIVE_REMOTE"            = $GDriveRemote
            "GDRIVE_ROOT"              = $GDriveRoot
        }
    }
    $envJson = $envMap | ConvertTo-Json -Compress
    $envB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($envJson))

    $kickPy = @"
import base64, json, os, shlex, subprocess
os.makedirs("/content/sglang-work", exist_ok=True)
subprocess.run("command -v tmux >/dev/null 2>&1 || (apt-get update -qq && apt-get install -y -qq tmux)", shell=True, check=False)
env_cfg = json.loads(base64.b64decode('$envB64').decode('utf-8'))
env_parts = [f"{k}={shlex.quote(str(v))}" for k, v in env_cfg.items()]
deploy_log = "/content/sglang-work/deploy.log"
cmd_str = " ".join(env_parts) + f" python3 -u $remoteDeployScript > {shlex.quote(deploy_log)} 2>&1"
subprocess.run("tmux kill-session -t =deploy-cyberfrost 2>/dev/null || true", shell=True, check=False)
try:
    os.remove(deploy_log)
except FileNotFoundError:
    pass
subprocess.run(["tmux", "new-session", "-d", "-s", "deploy-cyberfrost", cmd_str], check=True)
print("CYBERFROST_DEPLOY_TMUX_STARTED")
"@

    $kickRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $kickPy -TimeoutSec 45 -MaxAttempts 4
    if ($kickRes.ExitCode -ne 0 -or $kickRes.Output -notmatch "CYBERFROST_DEPLOY_TMUX_STARTED") {
        throw ("通过 colab exec 启动云端 deploy-cyberfrost tmux 失败:`n{0}" -f $kickRes.Output)
    }
    Write-Host "云端 deploy-cyberfrost tmux 已启动，开始轮询 /content/sglang-work/deploy.log ..." -ForegroundColor Cyan

    $pollPy = @'
import subprocess
alive = subprocess.run("tmux has-session -t =deploy-cyberfrost 2>/dev/null", shell=True).returncode == 0
print("DEPLOY_TMUX_ALIVE=" + ("1" if alive else "0"))
out = subprocess.run(
    "tmux ls 2>&1; echo ===LOG===; tail -n 30 /content/sglang-work/deploy.log 2>&1",
    shell=True,
    text=True,
    capture_output=True,
).stdout
print(out)
'@

    $deployed = $false
    for ($poll = 1; $poll -le 95; $poll++) {
        Start-Sleep -Seconds 15
        $pollRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $pollPy -TimeoutSec 30 -MaxAttempts 3
        $logOut = $pollRes.Output
        if ($logOut -match "DEPLOY_OK") {
            Write-Host $logOut
            $deployed = $true
            break
        }
        if ($logOut -match "DEPLOY_TMUX_ALIVE=0") {
            Write-Host $logOut -ForegroundColor Red
            throw "云端 Cyber-Frost SGLang 部署失败（deploy-cyberfrost tmux 已提前退出且未输出 DEPLOY_OK），请查看上方日志。"
        }
        $brief = ($logOut -split "`n" | Where-Object { $_.Trim() -and $_ -notmatch '^DEPLOY_TMUX_ALIVE=' } | Select-Object -Last 2) -join " | "
        Write-Host ("[{0}] poll #{1}: {2}" -f (Get-Date -Format 'HH:mm:ss'), $poll, $brief)
    }
    if (-not $deployed) {
        throw "等待 /content/sglang-work/deploy.log 出现 DEPLOY_OK 超时。"
    }
}

if (-not $SkipTunnel) {
    Write-Host "`n=== 4. 检查/启动本机独立双端口自愈 SSH 隧道 ===" -ForegroundColor Cyan
    $ready = $false
    $existingProbe = Test-ColabHttpEndpoint -Port $LocalPort -Path "/v1/models" -TimeoutSec 3
    if ($existingProbe.Ok -and $existingProbe.Body -match [regex]::Escape($ModelAlias)) {
        Write-Host ("[复用] 现有隧道与 http://127.0.0.1:{0}/v1/models ({1}) 已在线，无需新开窗口。" -f $LocalPort, $ModelAlias) -ForegroundColor Green
        $ready = $true
    } else {
        $existingTunnelProcs = @(Get-ColabTunnelProcesses -ToolDir $toolDir)
        if ($existingTunnelProcs.Count -gt 0) {
            Write-Host ("[info] 检测到已有隧道进程，等待 8s 观察 {0} 是否恢复..." -f $LocalPort) -ForegroundColor Yellow
            for ($w = 1; $w -le 8; $w++) {
                Start-Sleep -Seconds 1
                $p = Test-ColabHttpEndpoint -Port $LocalPort -Path "/v1/models" -TimeoutSec 2
                if ($p.Ok -and $p.Body -match [regex]::Escape($ModelAlias)) {
                    Write-Host ("[复用] 现有隧道已恢复 {0} 就绪。" -f $LocalPort) -ForegroundColor Green
                    $ready = $true
                    break
                }
            }
        }
    }

    if (-not $ready) {
        $launchCmd = Join-Path $toolDir "启动隧道.cmd"
        if (Test-Path -LiteralPath $launchCmd) {
            $cmdArgs = @("-Session", $Session, "-LocalLlamaPort", "$LocalPort", "-RemoteLlamaPort", "$RemotePort")
            if ($Proxy) { $cmdArgs += @("-Proxy", $Proxy) }
            Start-Process -FilePath $launchCmd -ArgumentList $cmdArgs
        } else {
            $tunnelArgs = @("-NoExit", "-ExecutionPolicy", "Bypass", "-File", $paths.TunnelPs1, "-Session", $Session, "-LocalLlamaPort", "$LocalPort", "-RemoteLlamaPort", "$RemotePort")
            if ($Proxy) { $tunnelArgs += @("-Proxy", $Proxy) }
            Start-Process -FilePath "powershell.exe" -ArgumentList $tunnelArgs
        }

        Write-Host ("等待本机 http://127.0.0.1:{0}/v1/models 就绪..." -f $LocalPort) -ForegroundColor Cyan
        for ($i = 1; $i -le 35; $i++) {
            Start-Sleep -Seconds 1
            $probe = Test-ColabHttpEndpoint -Port $LocalPort -Path "/v1/models" -TimeoutSec 3
            if ($probe.Ok -and $probe.Body -match [regex]::Escape($ModelAlias)) {
                $ready = $true
                break
            }
        }
        if (-not $ready) {
            throw ("本机隧道 http://127.0.0.1:{0}/v1/models 在 35s 内未就绪，请检查隧道窗口与 tunnel.log。" -f $LocalPort)
        }
    }
}

if (-not $SkipTest) {
    Write-Host "`n=== 5. 运行端到端实测校验 ===" -ForegroundColor Cyan
    & (Join-Path $toolDir "test-colab-llm.ps1") -Port $LocalPort -Model $ModelAlias
}
