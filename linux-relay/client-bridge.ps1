param(
    [Parameter(Mandatory = $true)]
    [string]$Server,
    [int]$SshPort = 22,
    [string]$IdentityFile = "",
    [int]$LocalPort = 8080,
    [int]$RemotePort = 8080,
    [int]$WebPort = 8787,
    [int]$RemoteWebPort = 8787,
    [switch]$SkipWebPort,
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

Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ("  Google-g4 电脑端安全桥接隧道 -> {0}:{1}" -f $Server, $SshPort) -ForegroundColor Cyan
Write-Host ("  推理接口映射: 127.0.0.1:{0} -> 远端 127.0.0.1:{1}" -f $LocalPort, $RemotePort) -ForegroundColor Green
if (-not $SkipWebPort) {
    Write-Host ("  网页控制台:   http://127.0.0.1:{0} -> 远端 127.0.0.1:{1}" -f $WebPort, $RemoteWebPort) -ForegroundColor Green
}
Write-Host "  OpenCode 保持 baseURL=http://127.0.0.1:$LocalPort/v1 无需任何修改，按 Ctrl+C 停止。" -ForegroundColor Yellow
Write-Host "================================================================" -ForegroundColor Cyan

$sshArgs = @(
    "-N",
    "-p", "$SshPort",
    "-o", "ServerAliveInterval=15",
    "-o", "ServerAliveCountMax=3",
    "-o", "TCPKeepAlive=yes",
    "-o", "ExitOnForwardFailure=yes",
    "-o", "ConnectTimeout=15",
    "-L", ("127.0.0.1:{0}:127.0.0.1:{1}" -f $LocalPort, $RemotePort)
)
if (-not $SkipWebPort) {
    $sshArgs += @("-L", ("127.0.0.1:{0}:127.0.0.1:{1}" -f $WebPort, $RemoteWebPort))
}
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
    $sshArgs += @("-i", $IdentityFile.Trim())
}
$sshArgs += $Server

$backoff = @(3, 5, 10, 15)
$bIdx = 0
$attempt = 0
$openedBrowser = $false

while ($true) {
    $attempt++
    Write-Host ("[{0}] 正在建立桥接隧道 (第 #{1} 次)..." -f (Get-Date -Format 'HH:mm:ss'), $attempt) -ForegroundColor Cyan
    $t0 = [DateTime]::UtcNow

    $proc = Start-Process -FilePath $sshExe -ArgumentList $sshArgs -NoNewWindow -PassThru
    if ($OpenWeb -and -not $SkipWebPort -and -not $openedBrowser) {
        Start-Sleep -Seconds 2
        if (-not $proc.HasExited) {
            $openedBrowser = $true
            Start-Process ("http://127.0.0.1:{0}" -f $WebPort) | Out-Null
        }
    }

    $proc.WaitForExit()
    $ec = $proc.ExitCode
    $uptime = ([DateTime]::UtcNow - $t0).TotalSeconds
    if ($Once) { exit $ec }

    if ($uptime -gt 60) {
        $bIdx = 0
    }
    $waitSec = $backoff[$bIdx]
    if ($bIdx -lt ($backoff.Count - 1)) { $bIdx++ }
    Write-Host ("[{0}] 桥接隧道断开 (exit={1}, 在线 {2:N1}s)，{3}s 后自动重连..." -f (Get-Date -Format 'HH:mm:ss'), $ec, $uptime, $waitSec) -ForegroundColor Yellow
    Start-Sleep -Seconds $waitSec
}
