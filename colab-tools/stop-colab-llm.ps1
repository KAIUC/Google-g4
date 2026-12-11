param(
    [string]$Session = "",
    [string]$Proxy = ""
)

$ErrorActionPreference = "Continue"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
if (-not (Test-Path -LiteralPath $colab)) { throw "colab.exe not found at $colab" }

Initialize-ColabProxyEnv -Proxy $Proxy

Write-Host "=== 1. 彻底清理本机 Colab SSH 隧道与 uv python 残留 ===" -ForegroundColor Cyan
$stopRes = Stop-ColabTunnelProcesses -ToolDir $toolDir -ExcludePids @($PID)
if ($stopRes.StoppedCount -eq 0) {
    Write-Host "本机未发现运行中的 Colab 隧道进程。" -ForegroundColor Gray
} else {
    Write-Host ("已清理 {0} 个本机隧道相关进程 (PIDs: {1})" -f $stopRes.StoppedCount, ($stopRes.StoppedPids -join ', ')) -ForegroundColor Green
}
if ($stopRes.RemainingCount -gt 0) {
    Write-Host ("[WARN] 仍有 {0} 个隧道相关进程未能立即退出，请人工检查任务管理器。" -f $stopRes.RemainingCount) -ForegroundColor Yellow
}

Write-Host "`n=== 2. 终止云端 Colab 实例 ===" -ForegroundColor Cyan
$stopArgs = if ($Session) { @("stop", "-s", $Session) } else { @("stop", "--all") }
$cloudStop = Invoke-ColabCliWithRetry -Arguments $stopArgs -MaxAttempts 3 -ColabExe $colab
if ($cloudStop.Output) { Write-Host $cloudStop.Output }
if ($cloudStop.ExitCode -ne 0) {
    Write-Host ("[WARN] colab {0} 返回 exit={1}，继续核验当前活跃分配状态..." -f ($stopArgs -join ' '), $cloudStop.ExitCode) -ForegroundColor Yellow
}

if (-not $Session) {
    $preSess = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 2 -ColabExe $colab
    if ($preSess.ExitCode -eq 0 -and $preSess.Output -match '\[\?\]') {
        Write-Host "[info] 检测到浏览器网页端创建的未命名云端实例 ([?])，正在调用 unassign 接口彻底释放..." -ForegroundColor Yellow
        $cliPy = Join-Path $env:APPDATA "uv\tools\google-colab-cli\Scripts\python.exe"
        if (Test-Path -LiteralPath $cliPy) {
            $unassignCode = "from colab_cli.common import State; c = State().client; xs = c.list_assignments(); [print(f'[unassign] {a.endpoint} ({a.accelerator.value})') or c.unassign(a.endpoint) for a in xs]"
            & $cliPy -c $unassignCode 2>&1 | ForEach-Object { Write-Host $_ -ForegroundColor Green }
            Start-Sleep -Seconds 2
        } else {
            Write-Host "[WARN] 未找到 google-colab-cli 内置 Python，请到 Colab 网页端手动断开 [?] 实例。" -ForegroundColor Yellow
        }
    }
}

Write-Host "`n=== 3. 强校验零计费状态 (Active assignments 必须为 0) ===" -ForegroundColor Cyan
$sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $colab
Write-Host $sessRes.Output

$usageRes = Invoke-ColabCliWithRetry -Arguments @("usage") -MaxAttempts 3 -ColabExe $colab
if ($usageRes.ExitCode -eq 0 -and $usageRes.Output -notmatch 'Active assignments:\s*0\b') {
    Write-Host "[info] 首次 usage 未显示 Active assignments: 0，等待 3s 后复核..." -ForegroundColor Yellow
    Start-Sleep -Seconds 3
    $usageRes = Invoke-ColabCliWithRetry -Arguments @("usage") -MaxAttempts 3 -ColabExe $colab
}
Write-Host $usageRes.Output

if ($usageRes.ExitCode -ne 0) {
    Write-Host "[ERROR] colab usage 核验失败，无法确认云端已停止计费！请立即手动核查。" -ForegroundColor Red
    exit 1
}

$balanceText = "未知"
if ($usageRes.Output -match 'Current balance:\s*([0-9.]+\s*compute units)') {
    $balanceText = $Matches[1]
}
$rateText = "未知"
if ($usageRes.Output -match 'Usage rate:\s*([0-9.]+/hr)') {
    $rateText = $Matches[1]
}

if ($usageRes.Output -match 'Active assignments:\s*0\b') {
    Write-Host ("`n[OK] 已确认 Active assignments: 0（零计费）| 计费率: {0} | 剩余点数: {1}" -f $rateText, $balanceText) -ForegroundColor Green
    exit 0
}

Write-Host "`n================================================================" -ForegroundColor Red
Write-Host ("[ERROR] Active assignments 仍不为 0！当前计费率: {0} | 剩余点数: {1}" -f $rateText, $balanceText) -ForegroundColor Red
Write-Host "请立即运行 colab sessions 与 colab stop --all 确认全部实例已释放！" -ForegroundColor Yellow
Write-Host "================================================================" -ForegroundColor Red
exit 1
