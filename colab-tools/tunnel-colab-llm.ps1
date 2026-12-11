param(
    [string]$Session = "colab-llm",
    [int]$LocalLlamaPort = 8080,
    [int]$RemoteLlamaPort = 18081,
    [int]$LocalInfernixPort = 18080,
    [int]$RemoteInfernixPort = 18080,
    [string]$Proxy = "",
    [switch]$Once
)

$ErrorActionPreference = "Continue"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
$sshExe = $paths.SshExe
$keyPath = $paths.KeyPath
$sshCfg = $paths.SshCfg
$pidFile = $paths.PidFile
$logFile = $paths.LogFile

if (-not (Test-Path -LiteralPath $colab)) { throw "colab.exe not found at $colab" }
if (-not (Test-Path -LiteralPath $sshExe)) { throw "ssh.exe not found at $sshExe" }
if (-not (Test-Path -LiteralPath $keyPath)) { throw "SSH key not found at $keyPath" }

Initialize-ColabProxyEnv -Proxy $Proxy

# 单实例互斥：启动前清理旧隧道封装、旧 ssh/colab --proxy-mode 及 uv python 子进程（排除自身 $PID）
$cleanRes = Stop-ColabTunnelProcesses -ToolDir $toolDir -ExcludePids @($PID)

# 若现存 tunnel.log 含 NUL 字节（历史 2>> UTF-16LE 混写残留），启动时先轮转为 .1 避免继续污染新日志
if (Test-Path -LiteralPath $logFile) {
    $hasNulByte = $false
    $fsChk = $null
    try {
        $fsChk = New-Object System.IO.FileStream(
            $logFile,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
        $chkBuf = New-Object byte[] 65536
        while (($bytesRead = $fsChk.Read($chkBuf, 0, $chkBuf.Length)) -gt 0) {
            if ([Array]::IndexOf($chkBuf, [byte]0, 0, $bytesRead) -ge 0) {
                $hasNulByte = $true
                break
            }
        }
    } catch {
        $hasNulByte = $false
    } finally {
        if ($null -ne $fsChk) { $fsChk.Dispose() }
    }
    if ($hasNulByte) {
        $rotatedLog = "$logFile.1"
        if (Test-Path -LiteralPath $rotatedLog) {
            Remove-Item -LiteralPath $rotatedLog -Force -ErrorAction SilentlyContinue
        }
        Move-Item -LiteralPath $logFile -Destination $rotatedLog -Force -ErrorAction SilentlyContinue
        Write-Host "[tunnel] 检测到旧版 tunnel.log 含 NUL 混写污染，已自动轮转为 tunnel.log.1" -ForegroundColor Yellow
    }
}

if ($cleanRes.StoppedCount -gt 0) {
    $cleanMsg = "[{0}] 单实例清理完成：已停止 {1} 个历史隧道相关进程" -f (Get-Date -Format 'HH:mm:ss'), $cleanRes.StoppedCount
    Write-Host $cleanMsg -ForegroundColor Yellow
    Write-Utf8NoBomLog -Path $logFile -Line $cleanMsg
}

$keyFwd = $keyPath -replace '\\', '/'
$colabFwd = $colab -replace '\\', '/'

function Write-TunnelSshConfig {
    param([string]$TargetSession)
    $cfgContent = (@"
Host colab-tunnel
  HostName colab-runtime
  User root
  IdentityFile "$keyFwd"
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile nul
  LogLevel ERROR
  TCPKeepAlive yes
  ServerAliveInterval 15
  ServerAliveCountMax 3
  ConnectTimeout 15
  ExitOnForwardFailure yes
  ProxyCommand "$colabFwd" ssh --proxy-mode --force -s "$TargetSession"
"@) -replace "`r`n", "`n"
    Write-Utf8NoBomFile -Path $sshCfg -Content $cfgContent
}

Write-TunnelSshConfig -TargetSession $Session
Write-Utf8NoBomFile -Path $pidFile -Content "$PID"

$fwd1 = "127.0.0.1:${LocalLlamaPort}:127.0.0.1:${RemoteLlamaPort}"
$fwd2 = "127.0.0.1:${LocalInfernixPort}:127.0.0.1:${RemoteInfernixPort}"
$portTag = "${LocalLlamaPort}/${LocalInfernixPort}"

Write-Host "[tunnel] PID=$PID | Session=$Session | $fwd1 | $fwd2" -ForegroundColor Cyan
Write-Host "[tunnel] 使用 OpenCode 期间请保持此窗口运行，按 Ctrl+C 可停止。" -ForegroundColor Yellow

$backoffSteps = @(3, 5, 10, 15)
$backoffIdx = 0
$consecutiveFailures = 0
$reconnectCount = 0
$attempt = 0
$activeProc = $null

function Test-ColabGpuSessionReady {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SessionName,
        [Parameter(Mandatory = $true)]
        [string]$ColabExe,
        [int]$MaxAttempts = 2
    )

    $sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts $MaxAttempts -ColabExe $ColabExe
    if ($sessRes.ExitCode -ne 0) {
        return [PSCustomObject]@{
            State           = "Error"
            Summary         = ("colab sessions 查询失败 (exit={0})" -f $sessRes.ExitCode)
            ResolvedSession = $SessionName
        }
    }

    $items = @(ConvertFrom-ColabSessionsOutput -Output $sessRes.Output)
    if ($items.Count -eq 0) {
        return [PSCustomObject]@{
            State           = "Missing"
            Summary         = ("未发现活跃实例 [{0}]" -f $SessionName)
            ResolvedSession = $SessionName
        }
    }

    $exact = @($items | Where-Object { $_.Name -eq $SessionName } | Select-Object -First 1)
    if ($exact.Count -gt 0) {
        if ($exact[0].IsGpu) {
            return [PSCustomObject]@{
                State           = "GpuReady"
                Summary         = $exact[0].RawLine
                ResolvedSession = $SessionName
            }
        }
        if ($exact[0].IsCpu) {
            return [PSCustomObject]@{
                State           = "CpuOnly"
                Summary         = $exact[0].RawLine
                ResolvedSession = $SessionName
            }
        }
    }

    # 同名未命中时，优先自动接管任意型号（G4/H100/A100）的 [?] 孤儿 GPU 实例（网页端/服务器抢到的卡）
    $orphanGpus = @($items | Where-Object { $_.IsOrphan -and $_.IsGpu })
    if ($orphanGpus.Count -gt 0) {
        $picked = $orphanGpus[0]
        $adoptMsg = "[{0}] [ADOPT] 检测到云端孤儿 GPU 实例 ({1} / {2})，自动接管绑定为 [{3}]..." -f (Get-Date -Format 'HH:mm:ss'), $picked.Hardware, $picked.Endpoint, $SessionName
        Write-Host $adoptMsg -ForegroundColor Cyan
        Write-Utf8NoBomLog -Path $logFile -Line $adoptMsg
        $ad = Import-ColabOrphanSession -Session $SessionName -Endpoint $picked.Endpoint -ColabExe $ColabExe
        if ($ad.Ok) {
            $okMsg = "[{0}] [ADOPT_OK] 已接管 {1} 实例 ({2}) 为 [{3}]，继续建立隧道。" -f (Get-Date -Format 'HH:mm:ss'), $picked.Hardware, $picked.Endpoint, $SessionName
            Write-Host $okMsg -ForegroundColor Green
            Write-Utf8NoBomLog -Path $logFile -Line $okMsg
            return [PSCustomObject]@{
                State           = "GpuReady"
                Summary         = ("[{0}] {1} | Hardware: {2} | Variant: GPU" -f $SessionName, $picked.Endpoint, $picked.Hardware)
                ResolvedSession = $SessionName
            }
        }
        $failMsg = "[{0}] [WARN] 自动接管孤儿 GPU 实例失败: {1}" -f (Get-Date -Format 'HH:mm:ss'), $ad.Output
        Write-Host $failMsg -ForegroundColor Yellow
        Write-Utf8NoBomLog -Path $logFile -Line $failMsg
    }

    # 若存在其他已命名活跃 GPU 会话，自动切换连接该会话名（避免反复报错）
    $namedGpus = @($items | Where-Object { (-not $_.IsOrphan) -and $_.IsGpu })
    if ($namedGpus.Count -gt 0) {
        $other = $namedGpus[0]
        $swMsg = "[{0}] [AUTO_SESSION] 未找到 [{1}]，自动切换至活跃 GPU 会话 [{2}] ({3})。" -f (Get-Date -Format 'HH:mm:ss'), $SessionName, $other.Name, $other.Hardware
        Write-Host $swMsg -ForegroundColor Cyan
        Write-Utf8NoBomLog -Path $logFile -Line $swMsg
        return [PSCustomObject]@{
            State           = "GpuReady"
            Summary         = $other.RawLine
            ResolvedSession = $other.Name
        }
    }

    $cpuOnly = @($items | Where-Object { $_.IsCpu } | Select-Object -First 1)
    if ($cpuOnly.Count -gt 0) {
        return [PSCustomObject]@{
            State           = "CpuOnly"
            Summary         = $cpuOnly[0].RawLine
            ResolvedSession = $SessionName
        }
    }

    return [PSCustomObject]@{
        State           = "Missing"
        Summary         = ("未发现活跃 GPU 实例 [{0}]" -f $SessionName)
        ResolvedSession = $SessionName
    }
}

Set-ColabConsoleTitle -Title ("[Colab Tunnel] {0} | 初始化 | 重连 0 次" -f $portTag)

try {
    # 启动前置防呆：先确认云端 GPU 实例已在线，严禁在无实例时调用 colab ssh 偷偷创建纯 CPU 机器
    $preCheck = Test-ColabGpuSessionReady -SessionName $Session -ColabExe $colab -MaxAttempts 3
    if ($preCheck.State -eq "Missing") {
        $msg = "[{0}] [WARN] 云端未发现运行中的实例 [{1}]。为防 colab ssh 误建纯 CPU 机器，隧道拒绝启动；请先点击「开机部署 + 启动 OpenCode」。" -f (Get-Date -Format 'HH:mm:ss'), $Session
        Write-Host $msg -ForegroundColor Yellow
        Write-Utf8NoBomLog -Path $logFile -Line $msg
        exit 2
    }
    if ($preCheck.State -eq "CpuOnly") {
        $msg = "[{0}] [WARN] 检测到云端实例 [{1}] 是纯 CPU 机器（{2}），拒绝连接；请点击「开机部署 + 启动 OpenCode」自动销毁并申请 G4 显卡。" -f (Get-Date -Format 'HH:mm:ss'), $Session, $preCheck.Summary
        Write-Host $msg -ForegroundColor Yellow
        Write-Utf8NoBomLog -Path $logFile -Line $msg
        exit 2
    }
    if ($preCheck.State -eq "Error") {
        $msg = "[{0}] [WARN] 启动隧道前无法核验云端实例状态（{1}），为防误建纯 CPU 实例已取消启动，请稍后重试。" -f (Get-Date -Format 'HH:mm:ss'), $preCheck.Summary
        Write-Host $msg -ForegroundColor Yellow
        Write-Utf8NoBomLog -Path $logFile -Line $msg
        exit 2
    }
    if ($preCheck.ResolvedSession -and $preCheck.ResolvedSession -ne $Session) {
        $Session = $preCheck.ResolvedSession
        Write-TunnelSshConfig -TargetSession $Session
    }

    while ($true) {
        $attempt++
        if ($attempt -gt 1) {
            # 重连前核验：防止云端 G4 隔夜回收或已停卡后，colab ssh 自动重连偷偷拉起纯 CPU 实例
            $reCheck = Test-ColabGpuSessionReady -SessionName $Session -ColabExe $colab -MaxAttempts 2
            if ($reCheck.State -eq "Missing" -or $reCheck.State -eq "CpuOnly") {
                $goneMsg = "[{0}] [WARN] 云端 GPU 实例 [{1}] 已停止或变为非 GPU 状态（{2}），为防误建纯 CPU 实例，隧道已安全退出。" -f (Get-Date -Format 'HH:mm:ss'), $Session, $reCheck.Summary
                Write-Host $goneMsg -ForegroundColor Yellow
                Write-Utf8NoBomLog -Path $logFile -Line $goneMsg
                Set-ColabConsoleTitle -Title ("[Colab Tunnel] {0} | 实例已回收 | 重连 {1} 次" -f $portTag, $reconnectCount)
                exit 2
            }
            if ($reCheck.State -eq "Error") {
                $delayNet = $backoffSteps[$backoffIdx]
                if ($backoffIdx -lt ($backoffSteps.Count - 1)) { $backoffIdx++ }
                $netMsg = "[{0}] [WARN] 重连前核验云端状态失败（{1}），暂不发起 ssh 避免误建 CPU 机，{2}s 后重试..." -f (Get-Date -Format 'HH:mm:ss'), $reCheck.Summary, $delayNet
                Write-Host $netMsg -ForegroundColor Yellow
                Write-Utf8NoBomLog -Path $logFile -Line $netMsg
                Start-Sleep -Seconds $delayNet
                continue
            }
            if ($reCheck.ResolvedSession -and $reCheck.ResolvedSession -ne $Session) {
                $Session = $reCheck.ResolvedSession
                Write-TunnelSshConfig -TargetSession $Session
            }
        }
        $ts = Get-Date -Format 'HH:mm:ss'
        $connMsg = "[$ts] Connecting SSH tunnel (attempt #$attempt, session=$Session, reconnects=$reconnectCount)..."
        Write-Host $connMsg -ForegroundColor Green
        Write-Utf8NoBomLog -Path $logFile -Line $connMsg
        Set-ColabConsoleTitle -Title ("[Colab Tunnel] {0} | 连接中 | 重连 {1} 次" -f $portTag, $reconnectCount)

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $sshExe
        $psi.Arguments = "-F `"$sshCfg`" -N -L $fwd1 -L $fwd2 colab-tunnel"
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $startedAt = [DateTime]::UtcNow
        $exitSeenAt = $null
        $markedOnline = $false
        $markedStable = $false
        $ec = -1

        try {
            [void]$proc.Start()
            $activeProc = $proc
            $stdoutTask = $proc.StandardOutput.ReadLineAsync()
            $stderrTask = $proc.StandardError.ReadLineAsync()

            while ($true) {
                $hadOutput = $false

                if ($null -ne $stdoutTask -and $stdoutTask.IsCompleted) {
                    $hadOutput = $true
                    $line = $null
                    try { $line = $stdoutTask.GetAwaiter().GetResult() } catch { $line = $null }
                    if ($null -ne $line) {
                        if ($line.Trim()) {
                            $logLine = "[{0}] [ssh:out] {1}" -f (Get-Date -Format 'HH:mm:ss'), $line
                            Write-Utf8NoBomLog -Path $logFile -Line $logLine
                        }
                        $stdoutTask = $proc.StandardOutput.ReadLineAsync()
                    } else {
                        $stdoutTask = $null
                    }
                }

                if ($null -ne $stderrTask -and $stderrTask.IsCompleted) {
                    $hadOutput = $true
                    $errLine = $null
                    try { $errLine = $stderrTask.GetAwaiter().GetResult() } catch { $errLine = $null }
                    if ($null -ne $errLine) {
                        if ($errLine.Trim()) {
                            $logLine = "[{0}] [ssh:err] {1}" -f (Get-Date -Format 'HH:mm:ss'), $errLine
                            Write-Host $logLine -ForegroundColor DarkYellow
                            Write-Utf8NoBomLog -Path $logFile -Line $logLine
                        }
                        $stderrTask = $proc.StandardError.ReadLineAsync()
                    } else {
                        $stderrTask = $null
                    }
                }

                if ($proc.HasExited) {
                    if ($null -eq $exitSeenAt) {
                        $exitSeenAt = [DateTime]::UtcNow
                    }
                    $exitGraceSec = ([DateTime]::UtcNow - $exitSeenAt).TotalSeconds
                    if (($null -eq $stdoutTask -and $null -eq $stderrTask) -or $exitGraceSec -ge 3.0) {
                        break
                    }
                }

                $elapsedSec = ([DateTime]::UtcNow - $startedAt).TotalSeconds
                if (-not $proc.HasExited) {
                    if (-not $markedOnline -and $elapsedSec -ge 5) {
                        $markedOnline = $true
                        Set-ColabConsoleTitle -Title ("[Colab Tunnel] {0} | 在线 | 重连 {1} 次" -f $portTag, $reconnectCount)
                    }
                    if (-not $markedStable -and $elapsedSec -gt 60) {
                        $markedStable = $true
                        $backoffIdx = 0
                        $consecutiveFailures = 0
                        Set-ColabConsoleTitle -Title ("[Colab Tunnel] {0} | 稳定在线 | 重连 {1} 次" -f $portTag, $reconnectCount)
                    }
                }

                if (-not $hadOutput) {
                    Start-Sleep -Milliseconds 150
                }
            }

            $ec = $proc.ExitCode
        } finally {
            $activeProc = $null
            if ($null -ne $proc) {
                try {
                    if (-not $proc.HasExited) {
                        $proc.Kill()
                    }
                } catch {
                    # 进程可能已在退出中
                }
                $proc.Dispose()
            }
            # 及时清理仍可能持有重定向管道写端或 SSH 槽位的 colab.exe --proxy-mode / uv python 孤儿进程
            Stop-ColabTunnelProcesses -ToolDir $toolDir -ExcludePids @($PID) -Quiet | Out-Null
        }

        $durationSec = ([DateTime]::UtcNow - $startedAt).TotalSeconds
        if ($Once) { exit $ec }

        if ($durationSec -gt 60) {
            # 持续在线超过 60s，退避重置为 3s
            $consecutiveFailures = 0
            $backoffIdx = 0
        } else {
            $consecutiveFailures++
        }

        $reconnectCount++

        # 连续失败先通过 colab sessions 核验实例是否已被回收，避免死循环重连
        if ($consecutiveFailures -ge 2) {
            Set-ColabConsoleTitle -Title ("[Colab Tunnel] {0} | 核验云端实例 | 重连 {1} 次" -f $portTag, $reconnectCount)
            $chkMsg = "[{0}] 连续快速断开 {1} 次，正在通过 colab sessions 核验实例 [{2}] 状态..." -f (Get-Date -Format 'HH:mm:ss'), $consecutiveFailures, $Session
            Write-Host $chkMsg -ForegroundColor Yellow
            Write-Utf8NoBomLog -Path $logFile -Line $chkMsg

            $sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
            if ($sessRes.ExitCode -eq 0) {
                $hasSession = $sessRes.Output -match ("\[{0}\]" -f [regex]::Escape($Session))
                if (-not $hasSession) {
                    $goneMsg = "[{0}] 云端 Colab 实例 [{1}] 已停止或被回收，隧道停止重试并优雅退出。" -f (Get-Date -Format 'HH:mm:ss'), $Session
                    Write-Utf8NoBomLog -Path $logFile -Line $goneMsg
                    Write-Host ""
                    Write-Host "================================================================" -ForegroundColor Red
                    Write-Host $goneMsg -ForegroundColor Red
                    Write-Host "请运行以下命令重新拉起 Colab 实例与服务：" -ForegroundColor Yellow
                    Write-Host ("  powershell -ExecutionPolicy Bypass -File `"{0}`"" -f (Join-Path $toolDir "start-colab-llm.ps1")) -ForegroundColor Cyan
                    Write-Host "================================================================" -ForegroundColor Red
                    Set-ColabConsoleTitle -Title ("[Colab Tunnel] {0} | 实例已回收 | 重连 {1} 次" -f $portTag, $reconnectCount)
                    exit 2
                }
                $aliveMsg = "[{0}] 实例 [{1}] 仍在运行，按退避策略继续重连。" -f (Get-Date -Format 'HH:mm:ss'), $Session
                Write-Host $aliveMsg -ForegroundColor Cyan
                Write-Utf8NoBomLog -Path $logFile -Line $aliveMsg
            } else {
                $warnMsg = "[{0}] colab sessions 核验失败 (exit={1})，视为瞬时网络波动并继续退避重连。" -f (Get-Date -Format 'HH:mm:ss'), $sessRes.ExitCode
                Write-Host $warnMsg -ForegroundColor Yellow
                Write-Utf8NoBomLog -Path $logFile -Line $warnMsg
            }
        }

        $delaySec = $backoffSteps[$backoffIdx]
        if ($backoffIdx -lt ($backoffSteps.Count - 1)) {
            $backoffIdx++
        }

        $discMsg = "[{0}] Tunnel disconnected (exit={1}, uptime={2:N1}s). Reconnecting in {3}s..." -f (Get-Date -Format 'HH:mm:ss'), $ec, $durationSec, $delaySec
        Write-Host $discMsg -ForegroundColor Yellow
        Write-Utf8NoBomLog -Path $logFile -Line $discMsg
        Set-ColabConsoleTitle -Title ("[Colab Tunnel] {0} | 重连等待({1}s) | 重连 {2} 次" -f $portTag, $delaySec, $reconnectCount)
        Start-Sleep -Seconds $delaySec
    }
} finally {
    if ($null -ne $activeProc) {
        try {
            if (-not $activeProc.HasExited) { $activeProc.Kill() }
        } catch {
            # 忽略退出竞态
        }
    }
    Stop-ColabTunnelProcesses -ToolDir $toolDir -ExcludePids @($PID) -Quiet | Out-Null
    if (Test-Path -LiteralPath $pidFile) {
        $stored = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue)
        if ($stored -and $stored.Trim() -eq "$PID") {
            Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        }
    }
}
