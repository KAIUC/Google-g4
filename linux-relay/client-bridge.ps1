param(
    [Parameter(Mandatory = $true)]
    [string]$Server,
    [int]$SshPort = 0,
    [string]$IdentityFile = "",
    [int]$LocalPort = 8080,
    [int]$RemotePort = 8080,
    [int]$SecondaryLocalPort = 18080,
    [int]$SecondaryRemotePort = 18080,
    [switch]$SkipSecondaryPort,
    [int]$WebPort = 8787,
    [int]$RemoteWebPort = 8787,
    [switch]$SkipWebPort,
    [string]$PidFile = "",
    [string]$LogFile = "",
    [switch]$OpenWeb,
    [switch]$Once
)

$ErrorActionPreference = "Continue"
$sshExe = "C:\WINDOWS\System32\OpenSSH\ssh.exe"
if (-not (Test-Path -LiteralPath $sshExe)) {
    $cmd = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $sshExe = $cmd.Source }
}
if (-not (Test-Path -LiteralPath $sshExe)) {
    throw "未找到 OpenSSH 客户端 (ssh.exe)，请在 Windows 可选功能中启用 OpenSSH Client。"
}

function Write-BridgeUtf8NoBomFile {
    param([string]$Path, [string]$Content)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Write-BridgeLog {
    param([string]$Path, [string]$Line, [int]$MaxBytes = 2097152)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    if (Test-Path -LiteralPath $Path) {
        try {
            $fi = Get-Item -LiteralPath $Path -ErrorAction Stop
            if ($fi.Length -ge $MaxBytes) {
                $rot = "$Path.1"
                if (Test-Path -LiteralPath $rot) { Remove-Item -LiteralPath $rot -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $Path -Destination $rot -Force -ErrorAction SilentlyContinue
            }
        } catch {
            # 忽略轮转瞬时占用
        }
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    $fs = $null
    $sw = $null
    try {
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        $sw = New-Object System.IO.StreamWriter($fs, $enc)
        $sw.WriteLine($Line)
        $sw.Flush()
    } catch {
        # 写日志失败不中断隧道主循环
    } finally {
        if ($null -ne $sw) { $sw.Dispose() }
        elseif ($null -ne $fs) { $fs.Dispose() }
    }
}

$useSecondary = (-not $SkipSecondaryPort -and $SecondaryLocalPort -gt 0 -and $SecondaryRemotePort -gt 0)
$isHeadless = (-not [string]::IsNullOrWhiteSpace($LogFile))
$serverDisplay = if ($SshPort -gt 0) { "{0}:{1}" -f $Server, $SshPort } else { $Server }

Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ("  Google-g4 电脑端安全桥接隧道 -> {0}" -f $serverDisplay) -ForegroundColor Cyan
Write-Host ("  主推理接口:   127.0.0.1:{0} -> 远端 127.0.0.1:{1}" -f $LocalPort, $RemotePort) -ForegroundColor Green
if ($useSecondary) {
    Write-Host ("  副推理接口:   127.0.0.1:{0} -> 远端 127.0.0.1:{1}" -f $SecondaryLocalPort, $SecondaryRemotePort) -ForegroundColor Green
}
if (-not $SkipWebPort) {
    Write-Host ("  网页控制台:   http://127.0.0.1:{0} -> 远端 127.0.0.1:{1}" -f $WebPort, $RemoteWebPort) -ForegroundColor Green
}
Write-Host "  OpenCode 保持 baseURL=http://127.0.0.1:$LocalPort/v1 无需任何修改，按 Ctrl+C 停止。" -ForegroundColor Yellow
Write-Host "================================================================" -ForegroundColor Cyan

if (-not [string]::IsNullOrWhiteSpace($PidFile)) {
    Write-BridgeUtf8NoBomFile -Path $PidFile -Content "$PID"
}
if ($isHeadless) {
    $secText = if ($useSecondary) { " | 127.0.0.1:${SecondaryLocalPort}->${SecondaryRemotePort}" } else { "" }
    $webText = if (-not $SkipWebPort) { " | 127.0.0.1:${WebPort}->${RemoteWebPort}" } else { "" }
    Write-BridgeLog -Path $LogFile -Line ("[{0}] [bridge] PID={1} Server={2} | 127.0.0.1:{3}->{4}{5}{6}" -f (Get-Date -Format 'HH:mm:ss'), $PID, $serverDisplay, $LocalPort, $RemotePort, $secText, $webText)
}

$sshArgList = New-Object System.Collections.Generic.List[string]
$sshArgList.Add("-N")
if ($SshPort -gt 0) {
    $sshArgList.Add("-p")
    $sshArgList.Add("$SshPort")
}
$sshArgList.Add("-o")
$sshArgList.Add("ServerAliveInterval=15")
$sshArgList.Add("-o")
$sshArgList.Add("ServerAliveCountMax=3")
$sshArgList.Add("-o")
$sshArgList.Add("TCPKeepAlive=yes")
$sshArgList.Add("-o")
$sshArgList.Add("ExitOnForwardFailure=yes")
$sshArgList.Add("-o")
$sshArgList.Add("ConnectTimeout=15")
if ($isHeadless) {
    $sshArgList.Add("-o")
    $sshArgList.Add("BatchMode=yes")
}
$sshArgList.Add("-L")
$sshArgList.Add(("127.0.0.1:{0}:127.0.0.1:{1}" -f $LocalPort, $RemotePort))
if ($useSecondary) {
    $sshArgList.Add("-L")
    $sshArgList.Add(("127.0.0.1:{0}:127.0.0.1:{1}" -f $SecondaryLocalPort, $SecondaryRemotePort))
}
if (-not $SkipWebPort) {
    $sshArgList.Add("-L")
    $sshArgList.Add(("127.0.0.1:{0}:127.0.0.1:{1}" -f $WebPort, $RemoteWebPort))
}
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
    $sshArgList.Add("-i")
    $sshArgList.Add($IdentityFile.Trim())
}
$sshArgList.Add($Server)

$argLine = ($sshArgList | ForEach-Object {
    if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
}) -join ' '

$backoff = @(3, 5, 10, 15)
$bIdx = 0
$attempt = 0
$openedBrowser = $false
$activeProc = $null

try {
    while ($true) {
        $attempt++
        $connMsg = "[{0}] 正在建立服务器桥接隧道 ({1}, 第 #{2} 次)..." -f (Get-Date -Format 'HH:mm:ss'), $serverDisplay, $attempt
        Write-Host $connMsg -ForegroundColor Cyan
        Write-BridgeLog -Path $LogFile -Line $connMsg
        $t0 = [DateTime]::UtcNow

        $ec = -1
        if ($isHeadless) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $sshExe
            $psi.Arguments = $argLine
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
            $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)

            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            try {
                [void]$proc.Start()
                $activeProc = $proc
                $outTask = $proc.StandardOutput.ReadLineAsync()
                $errTask = $proc.StandardError.ReadLineAsync()
                $exitSeenAt = $null
                while ($true) {
                    $hadOut = $false
                    if ($null -ne $outTask -and $outTask.IsCompleted) {
                        $hadOut = $true
                        $ln = $null
                        try { $ln = $outTask.GetAwaiter().GetResult() } catch { $ln = $null }
                        if ($null -ne $ln) {
                            if ($ln.Trim()) { Write-BridgeLog -Path $LogFile -Line ("[{0}] [ssh:out] {1}" -f (Get-Date -Format 'HH:mm:ss'), $ln) }
                            $outTask = $proc.StandardOutput.ReadLineAsync()
                        } else {
                            $outTask = $null
                        }
                    }
                    if ($null -ne $errTask -and $errTask.IsCompleted) {
                        $hadOut = $true
                        $eln = $null
                        try { $eln = $errTask.GetAwaiter().GetResult() } catch { $eln = $null }
                        if ($null -ne $eln) {
                            if ($eln.Trim()) { Write-BridgeLog -Path $LogFile -Line ("[{0}] [ssh:err] {1}" -f (Get-Date -Format 'HH:mm:ss'), $eln) }
                            $errTask = $proc.StandardError.ReadLineAsync()
                        } else {
                            $errTask = $null
                        }
                    }
                    if ($proc.HasExited) {
                        if ($null -eq $exitSeenAt) { $exitSeenAt = [DateTime]::UtcNow }
                        if (($null -eq $outTask -and $null -eq $errTask) -or (([DateTime]::UtcNow - $exitSeenAt).TotalSeconds -ge 2.0)) {
                            break
                        }
                    }
                    if (-not $hadOut) { Start-Sleep -Milliseconds 150 }
                }
                $ec = $proc.ExitCode
            } finally {
                $activeProc = $null
                if ($null -ne $proc) {
                    try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                    $proc.Dispose()
                }
            }
        } else {
            $proc = Start-Process -FilePath $sshExe -ArgumentList ($sshArgList.ToArray()) -NoNewWindow -PassThru
            $activeProc = $proc
            if ($OpenWeb -and -not $SkipWebPort -and -not $openedBrowser) {
                Start-Sleep -Seconds 2
                if (-not $proc.HasExited) {
                    $openedBrowser = $true
                    Start-Process ("http://127.0.0.1:{0}" -f $WebPort) | Out-Null
                }
            }
            $proc.WaitForExit()
            $ec = $proc.ExitCode
            $activeProc = $null
        }

        $uptime = ([DateTime]::UtcNow - $t0).TotalSeconds
        if ($Once) { exit $ec }

        if ($uptime -gt 60) {
            $bIdx = 0
        }
        $waitSec = $backoff[$bIdx]
        if ($bIdx -lt ($backoff.Count - 1)) { $bIdx++ }
        $discMsg = "[{0}] 桥接隧道断开 (exit={1}, 在线 {2:N1}s)，{3}s 后自动重连..." -f (Get-Date -Format 'HH:mm:ss'), $ec, $uptime, $waitSec
        Write-Host $discMsg -ForegroundColor Yellow
        Write-BridgeLog -Path $LogFile -Line $discMsg
        Start-Sleep -Seconds $waitSec
    }
} finally {
    if ($null -ne $activeProc) {
        try { if (-not $activeProc.HasExited) { $activeProc.Kill() } } catch {}
    }
    if (-not [string]::IsNullOrWhiteSpace($PidFile) -and (Test-Path -LiteralPath $PidFile)) {
        $stored = Get-Content -LiteralPath $PidFile -Raw -ErrorAction SilentlyContinue
        if ($stored -and $stored.Trim() -eq "$PID") {
            Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
        }
    }
}
