param(
    [ValidateSet("auto", "G4", "H100", "A100")]
    [string]$Gpu = "G4",
    [string]$Session = "colab-llm",
    [string]$HfRepo = "",
    [string]$HfToken = "",
    [string]$Proxy = "",
    [switch]$AllowAllocate,
    [switch]$SkipAllocate,
    [switch]$ForceStopBusy,
    [switch]$CleanAllZombies,
    [switch]$NoWebFallback,
    [int]$WebFallbackWaitSec = 180,
    [int]$AllocMaxAttempts = 10,
    [int]$FallbackAfterAttempts = 4,
    [int]$AllocRetryIntervalSec = 20,
    [switch]$SkipDeploy,
    [switch]$SkipTunnel,
    [switch]$SkipTest,
    [int]$RemotePort = 18081,
    [int]$LocalPort = 8080,
    [string]$ModelId = "Cyber-Frost-35B",
    [int]$MaxConcurrency = 4,
    [int]$VramHeadroomMib = 512,
    [string]$HostContextMib = "auto",
    [int]$RamFreeMib = 16384,
    [ValidateSet("auto", "ram", "volume")]
    [string]$NgramResidency = "ram",
    [string]$MaxContext = "auto",
    [string]$KvCapacity = "6291456",
    [ValidateSet("int8", "bf16")]
    [string]$KvDtype = "int8",
    [int]$NgramDraftTokens = 15,
    [int]$NgramMinMatch = 10,
    [int]$NgramTreeNodes = 16,
    [int]$NgramArchiveMib = 0,
    [switch]$EnableNgramNativeSessions,
    [int]$PrefillSplitWorkspaceMib = 384,
    [switch]$DisableA8Activations,
    [ValidateSet("off", "stop", "conclude")]
    [string]$ReasoningLoop = "conclude",
    [int]$CacheToolHoldSecs = 0,
    [int]$PendingTimeoutMs = 120000,
    [int]$PollMaxRounds = 95,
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
$sshExe = $paths.SshExe
$localCache = $paths.CacheFile
$localCacheShaFile = $paths.CacheSha
$deployPy = Join-Path $toolDir "remote_deploy_cyberfrost_infernix.py"
$uiIniPath = Join-Path $toolDir "colab-control-ui.ini"
$remoteCachePath = "/content/infernix-work/infernix-serve-sm120a.tar.gz"
$remoteDeployPy = "/content/remote_deploy_cyberfrost_infernix.py"

if (-not (Test-Path -LiteralPath $colab)) { throw "colab.exe not found at $colab" }
if (-not (Test-Path -LiteralPath $deployPy)) { throw "remote_deploy_cyberfrost_infernix.py not found at $deployPy" }

function Get-ColabUiIniValue {
    param(
        [string]$IniPath,
        [string]$Key
    )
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
    if (-not [string]::IsNullOrWhiteSpace($iniRepo)) {
        $HfRepo = $iniRepo
    } elseif (-not [string]::IsNullOrWhiteSpace($env:CYBERFROST_INFERNIX_HF_REPO)) {
        $HfRepo = $env:CYBERFROST_INFERNIX_HF_REPO.Trim()
    }
}
if ([string]::IsNullOrWhiteSpace($HfToken)) {
    $iniTok = Get-ColabUiIniValue -IniPath $uiIniPath -Key "CyberFrostHfToken"
    if (-not [string]::IsNullOrWhiteSpace($iniTok)) {
        $HfToken = $iniTok
    } elseif (-not [string]::IsNullOrWhiteSpace($env:HF_TOKEN)) {
        $HfToken = $env:HF_TOKEN.Trim()
    }
}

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

Write-Host ("=== 1. 检查现有 Colab 实例与僵尸会话清理 ({0}, Infernix Cyber-Frost NVFP4) ===" -f $Session) -ForegroundColor Cyan
$sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
if ($sessRes.ExitCode -ne 0) {
    throw ("colab sessions 执行失败 (exit={0}):`n{1}" -f $sessRes.ExitCode, $sessRes.Output)
}
Write-Host $sessRes.Output

$parsedSessions = @(ConvertFrom-ColabSessionsOutput -Output $sessRes.Output)
$existingTargetGpu = @($parsedSessions | Where-Object { $_.Name -eq $Session -and $_.IsGpu } | Select-Object -First 1)
$hasSession = ($existingTargetGpu.Count -gt 0)
$allocatedGpu = $Gpu
$canAllocate = ($AllowAllocate -and -not $SkipAllocate)

if (-not $hasSession) {
    if (-not $canAllocate) {
        $cpuHit = @($parsedSessions | Where-Object { $_.Name -eq $Session -and $_.IsCpu })
        if ($cpuHit.Count -gt 0) {
            throw ("检测到云端实例 [{0}] 是纯 CPU 机器（无 GPU），无法部署模型；请加上 -AllowAllocate 自动清理僵尸并重新申请 {1} 显卡。" -f $Session, $Gpu)
        }
        $orphanGpuHit = @($parsedSessions | Where-Object { $_.IsOrphan -and $_.IsGpu })
        if ($orphanGpuHit.Count -gt 0) {
            throw ("未找到已绑定实例 [{0}]，但检测到网页端未绑定 GPU 实例 ({1}, {2})；请显式传入 -AllowAllocate 自动接管并部署。" -f $Session, $orphanGpuHit[0].Endpoint, $orphanGpuHit[0].Hardware)
        }
        throw ("未找到活跃 GPU 实例 [{0}]。为防止误开多实例扣点，默认不自动新建；如需分配新 {1} 实例请显式传入 -AllowAllocate（或点「开机部署」）。" -f $Session, $Gpu)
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
            @{ Name = "G4";   Rounds = [Math]::Max(1, $FallbackAfterAttempts); Desc = "Infernix Cyber-Frost NVFP4" },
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

# 非 G4 (Blackwell sm_120a) 显卡自动无缝委派兼容引擎（H100 -> SGLang FP8, A100 -> llama.cpp Q8_0）
if ($actualGpu -ne "G4") {
    $fallbackDesc = if ($actualGpu -eq "H100") { "SGLang FP8" } elseif ($actualGpu -eq "A100") { "llama.cpp Q8_0" } else { "兼容引擎" }
    Write-Host ("[FALLBACK_BACKEND] 检测到当前云端显卡为 {0}（非 Blackwell G4），自动切用 {1} 部署 Cyber-Frost-35B..." -f $actualGpu, $fallbackDesc) -ForegroundColor Yellow
    $fastScript = Join-Path $toolDir "start-colab-cyberfrost-fast.ps1"
    if (-not (Test-Path -LiteralPath $fastScript)) {
        throw "未找到兼容部署脚本: $fastScript"
    }
    $delegateParams = @{
        Gpu        = $actualGpu
        Session    = $Session
        Mode       = "single"
        RemotePort = $RemotePort
        LocalPort  = $LocalPort
        ModelAlias = $ModelId
        Proxy      = $Proxy
    }
    if ($ForceStopBusy) { $delegateParams["ForceStopBusy"] = $true }
    if ($SkipDeploy)    { $delegateParams["SkipDeploy"]    = $true }
    if ($SkipTunnel)    { $delegateParams["SkipTunnel"]    = $true }
    if ($SkipTest)      { $delegateParams["SkipTest"]      = $true }
    & $fastScript @delegateParams
    return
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
                        $desc = ($busySlots | ForEach-Object {
                            $inf = if ($_.PSObject.Properties['infernix'] -and $_.infernix) { $_.infernix } else { $null }
                            $pTok = if ($inf -and $inf.PSObject.Properties['prompt_tokens'] -and $null -ne $inf.prompt_tokens) {
                                $inf.prompt_tokens
                            } elseif ($inf -and ($inf.PSObject.Properties['cached_tokens'] -or $inf.PSObject.Properties['computed_prompt_tokens'])) {
                                ([int]$inf.cached_tokens) + ([int]$inf.computed_prompt_tokens)
                            } elseif ($_.PSObject.Properties['n_prompt_tokens'] -and $null -ne $_.n_prompt_tokens) {
                                $_.n_prompt_tokens
                            } else { 0 }
                            "slot=$($_.id) task=$($_.id_task) prompt=$pTok"
                        }) -join ", "
                        throw ("检测到 http://127.0.0.1:{0}/slots 存在活跃生成任务 ({1})。为保护用户任务拒绝强杀，请等待空闲后重试或显式加 -ForceStopBusy。" -f $LocalPort, $desc)
                    }
                }
            } catch {
                if ($_.Exception.Message -match '检测到 http://127\.0\.0\.1:') {
                    throw
                }
            }
        }
        $metricsProbe = Test-ColabHttpEndpoint -Port $LocalPort -Path "/metrics" -TimeoutSec 3
        if ($metricsProbe.Ok -and $metricsProbe.Body) {
            if ($metricsProbe.Body -match '(?m)^(?:infernix_requests_running|sglang:num_running_reqs)\s+([1-9]\d*(?:\.\d+)?)') {
                throw ("检测到 http://127.0.0.1:{0}/metrics 存在活跃推理请求 (running={1})。为保护用户任务拒绝强杀，请等待空闲后重试或显式加 -ForceStopBusy。" -f $LocalPort, $Matches[1])
            }
        }
    }

    Write-Host "`n=== 3. 上传 remote_deploy_cyberfrost_infernix.py ===" -ForegroundColor Cyan
    $upInfo = $null
    for ($upTry = 1; $upTry -le 4; $upTry++) {
        try {
            $upInfo = Copy-FileToColabViaExec -Session $Session -LocalPath $deployPy -RemotePath $remoteDeployPy -ColabExe $colab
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
    if (-not $DisableGDrive) {
        $effectiveRcloneConf = if (-not [string]::IsNullOrWhiteSpace($RcloneConfig)) {
            $RcloneConfig.Trim()
        } elseif (-not [string]::IsNullOrWhiteSpace($env:RCLONE_CONFIG)) {
            $env:RCLONE_CONFIG.Trim()
        } else {
            Join-Path $env:USERPROFILE ".config\rclone\rclone.conf"
        }
        if (Test-Path -LiteralPath $effectiveRcloneConf) {
            try {
                Write-Host ("=== 3a. 检测到本机 Google Drive rclone 凭据，安全透传至云端以启用云盘优先拉取 ({0}:{1}) ===" -f $GDriveRemote, $GDriveRoot) -ForegroundColor Cyan
                $rcUp = Copy-FileToColabViaExec -Session $Session -LocalPath $effectiveRcloneConf -RemotePath "/tmp/.rclone_deploy.conf" -ColabExe $colab
                $chmodPy = "import os; os.chmod('/tmp/.rclone_deploy.conf', 0o600); print('RCLONE_CONF_READY')"
                $cmRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $chmodPy -TimeoutSec 20 -MaxAttempts 2
                if ($cmRes.ExitCode -eq 0 -and $cmRes.Output -match 'RCLONE_CONF_READY') {
                    $remoteRcloneConf = "/tmp/.rclone_deploy.conf"
                    Write-Host ("[GDrive] 凭据就绪 ({0} bytes, 0600，部署结束自动清除)，将优先从 Google Drive 内网拉取引擎与模型。" -f $rcUp.Bytes) -ForegroundColor Green
                }
            } catch {
                Write-Host ("[warn] 透传 rclone.conf 失败，将自动回退本地缓存与 HuggingFace: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    }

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

        Write-Host "`n=== 3b. 检查云端 354MB 预编译 infernix-serve 缓存 ===" -ForegroundColor Cyan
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
        $cacheChkRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $checkCachePy -TimeoutSec 60 -MaxAttempts 3
        $cacheMatched = ($cacheChkRes.ExitCode -eq 0 -and $cacheChkRes.Output -match 'CACHE_MATCH')
        if ($cacheMatched) {
            Write-Host ("[INFERNIX_CACHE] 云端预编译 infernix-serve 缓存校验一致 ({0})，免上传直接复用。" -f $expectedSha.Substring(0, 12)) -ForegroundColor Green
        } elseif (-not [string]::IsNullOrWhiteSpace($remoteRcloneConf)) {
            Write-Host ("[INFERNIX_CACHE] 尝试从 Google Drive ({0}:{1}/02-binaries-and-caches) 内网直拉 354MB 预编译引擎包..." -f $GDriveRemote, $GDriveRoot) -ForegroundColor Cyan
            $gdBinPy = @"
import hashlib, os, shutil, subprocess, zipfile
if not shutil.which('rclone'):
    url = 'https://github.com/rclone/rclone/releases/download/v1.76.1/rclone-v1.76.1-linux-amd64.zip'
    subprocess.run(['curl', '-fsSL', '--retry', '3', url, '-o', '/tmp/rc_bin.zip'], check=True)
    with zipfile.ZipFile('/tmp/rc_bin.zip') as zf:
        for m in zf.namelist():
            if m.endswith('/rclone'):
                with zf.open(m) as s, open('/usr/local/bin/rclone', 'wb') as d:
                    shutil.copyfileobj(s, d)
                break
    os.chmod('/usr/local/bin/rclone', 0o755)
    os.remove('/tmp/rc_bin.zip')
os.makedirs('/content/infernix-work', exist_ok=True)
src = '$GDriveRemote`:$GDriveRoot/02-binaries-and-caches/infernix-serve-sm120a.tar.gz'
res = subprocess.run(['/usr/local/bin/rclone', 'copyto', src, '$remoteCachePath', '--config', '$remoteRcloneConf', '--drive-chunk-size', '128M'], check=False)
if res.returncode == 0 and os.path.isfile('$remoteCachePath'):
    h = hashlib.sha256()
    with open('$remoteCachePath', 'rb') as f:
        for blk in iter(lambda: f.read(1048576), b''):
            h.update(blk)
    got = h.hexdigest().lower()
    if got == '$expectedSha':
        print(f'GD_CACHE_MATCH sha256={got}')
    else:
        print(f'GD_CACHE_MISMATCH sha256={got}')
else:
    print(f'GD_CACHE_MISS rc={res.returncode}')
"@
            $gdBinRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $gdBinPy -TimeoutSec 120 -MaxAttempts 2
            if ($gdBinRes.ExitCode -eq 0 -and $gdBinRes.Output -match 'GD_CACHE_MATCH') {
                Write-Host ("[INFERNIX_CACHE] 已从 Google Drive 内网直拉 354MB 预编译包并通过 SHA256 校验 ({0})，免本地宽带上传。" -f $expectedSha.Substring(0, 12)) -ForegroundColor Green
                $cacheMatched = $true
            } else {
                Write-Host "[warn] Google Drive 预编译包未命中或校验不一致，自动回退本机 SSH --force 上传..." -ForegroundColor Yellow
            }
        }
        if (-not $cacheMatched) {
            Write-Host ("[INFERNIX_CACHE] 云端缓存缺失或不匹配，正在通过 SSH --force 预传 354MB sm_120a 预编译引擎包（免 8 分钟编译）..." ) -ForegroundColor Cyan
            $hadTunnel = (@(Get-ColabTunnelProcesses -ToolDir $toolDir)).Count -gt 0
            if ($hadTunnel) {
                Stop-ColabTunnelProcesses -ToolDir $toolDir -ExcludePids @($PID) | Out-Null
                Start-Sleep -Seconds 1
            }

            $keyFwd = $paths.KeyPath -replace '\\', '/'
            $colabFwd = $colab -replace '\\', '/'
            $tmpCfg = Join-Path $env:TEMP ("colab_cf_cache_push_" + [guid]::NewGuid().ToString("N") + ".cfg")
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
                    $verifyRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $checkCachePy -TimeoutSec 60 -MaxAttempts 3
                    if ($verifyRes.ExitCode -eq 0 -and $verifyRes.Output -match 'CACHE_MATCH') {
                        Write-Host ("[INFERNIX_CACHE] 354MB 预编译引擎包上传并校验通过 ({0})，跳过云端源码编译。" -f $expectedSha.Substring(0, 12)) -ForegroundColor Green
                        $pushOk = $true
                    } else {
                        Write-Host ("[warn] 上传后 SHA256 校验失败 ({0})，清理损坏包并回退云端逻辑。" -f $verifyRes.Output.Trim()) -ForegroundColor Yellow
                        $rmBadPy = "import os`nfor p in ('$remoteCachePath', '$remoteCachePath.part'):`n    if os.path.exists(p): os.remove(p)"
                        Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $rmBadPy -TimeoutSec 30 -MaxAttempts 2 | Out-Null
                    }
                } else {
                    Write-Host "[warn] SSH 缓存流式上传返回 exit=$pushEc，云端脚本将在缺失时回退源码编译。" -ForegroundColor Yellow
                }
            } finally {
                Remove-Item -LiteralPath $tmpCfg -Force -ErrorAction SilentlyContinue
            }
            if ($pushOk) {
                Write-Host "预编译缓存就绪，可跳过云端源码编译。" -ForegroundColor Green
            }
        }
    }

    $modeDesc = if (-not [string]::IsNullOrWhiteSpace($remoteRcloneConf)) {
        "Google Drive 优先拉取 ($GDriveRemote`:$GDriveRoot) -> 缺则自动回退"
    } elseif ([string]::IsNullOrWhiteSpace($HfRepo)) {
        "自动下载并转换 Blackfrost-AI/Cyber-Frost-35B-NVFP4"
    } else {
        "直拉预转换仓 $HfRepo"
    }
    Write-Host ("`n=== 4. 启动云端 deploy-cyberfrost-infernix tmux ({0}) ===" -f $modeDesc) -ForegroundColor Cyan

    $envMap = [ordered]@{
        "REMOTE_PORT"                 = "$RemotePort"
        "INFERNIX_MODEL_ID"           = $ModelId
        "MAX_CONCURRENCY"             = "$MaxConcurrency"
        "VRAM_HEADROOM_MIB"           = "$VramHeadroomMib"
        "INFERNIX_HOST_CONTEXT_MIB"   = "$HostContextMib"
        "INFERNIX_RAM_FREE_MIB"       = "$RamFreeMib"
        "INFERNIX_NGRAM_RESIDENCY"    = "$NgramResidency"
        "INFERNIX_MAX_CONTEXT"                = "$MaxContext"
        "INFERNIX_KV_CAPACITY"                = "$KvCapacity"
        "INFERNIX_KV_DTYPE"                   = "$KvDtype"
        "INFERNIX_NGRAM_DRAFT_TOKENS"         = "$NgramDraftTokens"
        "INFERNIX_NGRAM_MIN_MATCH"            = "$NgramMinMatch"
        "INFERNIX_NGRAM_TREE_NODES"           = "$NgramTreeNodes"
        "INFERNIX_NGRAM_ARCHIVE_MIB"          = "$NgramArchiveMib"
        "INFERNIX_NGRAM_NATIVE_SESSIONS"      = if ($EnableNgramNativeSessions) { "1" } else { "0" }
        "INFERNIX_PREFILL_SPLIT_WORKSPACE_MIB" = "$PrefillSplitWorkspaceMib"
        "INFERNIX_A8_ACTIVATIONS"             = if ($DisableA8Activations) { "0" } else { "1" }
        "INFERNIX_REASONING_LOOP"             = "$ReasoningLoop"
        "INFERNIX_CACHE_TOOL_HOLD_SECS"       = "$CacheToolHoldSecs"
        "INFERNIX_PENDING_TIMEOUT_MS"         = "$PendingTimeoutMs"
        "INFERNIX_CACHE_TAR"          = $remoteCachePath
        "CYBERFROST_INFERNIX_HF_REPO" = $HfRepo
        "HF_TOKEN"                    = $HfToken
        "GDRIVE_RCLONE_CONF"          = $remoteRcloneConf
        "GDRIVE_REMOTE"               = $GDriveRemote
        "GDRIVE_ROOT"                 = $GDriveRoot
    }
    $envJson = $envMap | ConvertTo-Json -Compress
    $envB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($envJson))

    $kickPy = @"
import base64, json, os, shlex, subprocess
os.makedirs("/content/infernix-work", exist_ok=True)
subprocess.run("command -v tmux >/dev/null 2>&1 || (DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux)", shell=True, check=False)
env_cfg = json.loads(base64.b64decode('$envB64').decode('utf-8'))
env_file = "/content/infernix-work/.deploy_env.sh"
with open(env_file, "w", encoding="utf-8", newline="\n") as fh:
    for k, v in env_cfg.items():
        if v is not None and str(v) != "":
            fh.write(f"export {k}={shlex.quote(str(v))}\n")
        else:
            fh.write(f"unset {k}\n")
os.chmod(env_file, 0o600)
deploy_log = "/content/infernix-work/deploy-cyberfrost.log"
try:
    os.remove(deploy_log)
except FileNotFoundError:
    pass
subprocess.run("tmux kill-session -t =deploy-cyberfrost-infernix 2>/dev/null || true", shell=True, check=False)
cmd_str = f"source {shlex.quote(env_file)} && rm -f {shlex.quote(env_file)} && exec python3 -u {shlex.quote('$remoteDeployPy')} > {shlex.quote(deploy_log)} 2>&1"
subprocess.run(["tmux", "new-session", "-d", "-s", "deploy-cyberfrost-infernix", "bash", "-lc", cmd_str], check=True)
print("CYBERFROST_INFERNIX_TMUX_STARTED")
"@

    $kickRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $kickPy -TimeoutSec 60 -MaxAttempts 4
    if ($kickRes.ExitCode -ne 0 -or $kickRes.Output -notmatch "CYBERFROST_INFERNIX_TMUX_STARTED") {
        throw ("启动云端 deploy-cyberfrost-infernix tmux 失败:`n{0}" -f $kickRes.Output)
    }
    Write-Host "云端 deploy-cyberfrost-infernix tmux 已启动，开始轮询 /content/infernix-work/deploy-cyberfrost.log ..." -ForegroundColor Cyan

    $pollPy = @'
import subprocess
alive = subprocess.run("tmux has-session -t =deploy-cyberfrost-infernix 2>/dev/null", shell=True).returncode == 0
print("DEPLOY_TMUX_ALIVE=" + ("1" if alive else "0"))
print(subprocess.run("tmux ls 2>&1; echo ===LOG===; tail -n 25 /content/infernix-work/deploy-cyberfrost.log 2>&1", shell=True, text=True, capture_output=True).stdout)
'@

    $ok = $false
    for ($i = 1; $i -le $PollMaxRounds; $i++) {
        Start-Sleep -Seconds 15
        $pollRes = Invoke-ColabExecPyResilient -SessionName $Session -PythonCode $pollPy -TimeoutSec 30 -MaxAttempts 3
        $out = $pollRes.Output
        if ($out -match "CYBERFROST_INFERNIX_DEPLOY_OK") {
            Write-Host $out
            $ok = $true
            break
        }
        if ($out -match "DEPLOY_TMUX_ALIVE=0") {
            Write-Host $out -ForegroundColor Red
            throw "云端 Cyber-Frost Infernix 部署失败（deploy-cyberfrost-infernix tmux 已退出且未输出 CYBERFROST_INFERNIX_DEPLOY_OK）。"
        }
        $brief = ($out -split "`r?`n" | Where-Object { $_.Trim() -and $_ -notmatch '^DEPLOY_TMUX_ALIVE=' } | Select-Object -Last 2) -join " | "
        Write-Host ("[{0}] poll #{1}: {2}" -f (Get-Date -Format 'HH:mm:ss'), $i, $brief)
    }
    if (-not $ok) {
        throw "等待 CYBERFROST_INFERNIX_DEPLOY_OK 超时。"
    }
}

if (-not $SkipTunnel) {
    Write-Host "`n=== 5. 检查/拉起本机独立隧道 ($LocalPort -> 云端 $RemotePort) ===" -ForegroundColor Cyan
    $probe = Test-ColabHttpEndpoint -Port $LocalPort -Path "/v1/models" -TimeoutSec 3
    $tunnelReady = ($probe.Ok -and $probe.Body -match [regex]::Escape($ModelId))
    if ($tunnelReady) {
        Write-Host ("[复用] 本机 http://127.0.0.1:{0}/v1/models ({1}) 已在线，无需重开隧道。" -f $LocalPort, $ModelId) -ForegroundColor Green
    } else {
        $existingProcs = @(Get-ColabTunnelProcesses -ToolDir $toolDir)
        if ($existingProcs.Count -gt 0) {
            Write-Host ("[info] 检测到已有隧道进程，等待 8s 观察 {0} 恢复..." -f $LocalPort) -ForegroundColor Yellow
            for ($w = 1; $w -le 8; $w++) {
                Start-Sleep -Seconds 1
                $probe = Test-ColabHttpEndpoint -Port $LocalPort -Path "/v1/models" -TimeoutSec 2
                if ($probe.Ok -and $probe.Body -match [regex]::Escape($ModelId)) {
                    Write-Host ("[复用] 现有隧道已打通 {0}。" -f $LocalPort) -ForegroundColor Green
                    $tunnelReady = $true
                    break
                }
            }
        }
        if (-not $tunnelReady) {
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
            for ($t = 1; $t -le 35; $t++) {
                Start-Sleep -Seconds 1
                $probe = Test-ColabHttpEndpoint -Port $LocalPort -Path "/v1/models" -TimeoutSec 3
                if ($probe.Ok -and $probe.Body -match [regex]::Escape($ModelId)) {
                    $tunnelReady = $true
                    break
                }
            }
        }
    }
    if (-not $tunnelReady) {
        throw ("本机 http://127.0.0.1:{0}/v1/models 在等待后仍未就绪，请检查隧道窗口与 tunnel.log。" -f $LocalPort)
    }

    if (-not $SkipTest) {
        Write-Host "`n=== 6. 运行端到端实测校验 ===" -ForegroundColor Cyan
        & (Join-Path $toolDir "test-colab-llm.ps1") -Port $LocalPort -Model $ModelId
    }

    Write-Host ("`n=== CYBER-FROST INFERNIX READY ON http://127.0.0.1:{0}/v1 ===" -f $LocalPort) -ForegroundColor Green
    $finalModels = Test-ColabHttpEndpoint -Port $LocalPort -Path "/v1/models" -TimeoutSec 5
    if ($finalModels.Body) { Write-Host $finalModels.Body }
} else {
    Write-Host ("CYBERFROST_INFERNIX_DEPLOY_OK port={0} model_id={1} (SkipTunnel)" -f $RemotePort, $ModelId) -ForegroundColor Green
}
