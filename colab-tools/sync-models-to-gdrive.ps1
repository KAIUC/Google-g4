param(
    [string]$Session = "colab-llm",
    [string]$GDriveRemote = "gdrive",
    [string]$GDriveRoot = "Colab-Models",
    [string]$RcloneConfig = "",
    [string]$RelayServer = "",
    [switch]$StatusOnly,
    [switch]$Reauth,
    [string]$Proxy = ""
)

$ErrorActionPreference = "Stop"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")
Initialize-ColabProxyEnv -Proxy $Proxy

$rcloneExe = Join-Path $env:USERPROFILE ".local\bin\rclone.exe"
if (-not (Test-Path -LiteralPath $rcloneExe)) {
    $cmd = Get-Command rclone -ErrorAction SilentlyContinue
    if ($cmd) { $rcloneExe = $cmd.Source }
}
if (-not (Test-Path -LiteralPath $rcloneExe)) {
    throw "未找到 rclone.exe，请先安装至 %USERPROFILE%\.local\bin\rclone.exe。"
}

$cfgPath = if (-not [string]::IsNullOrWhiteSpace($RcloneConfig)) {
    $RcloneConfig.Trim()
} elseif (-not [string]::IsNullOrWhiteSpace($env:RCLONE_CONFIG)) {
    $env:RCLONE_CONFIG.Trim()
} else {
    Join-Path $env:USERPROFILE ".config\rclone\rclone.conf"
}

if ($Reauth) {
    if (-not (Test-Path -LiteralPath $cfgPath)) {
        throw "未找到 $cfgPath，无法续期；请先执行首次 rclone config create。"
    }
    Write-Host ("=== 刷新 Google Drive OAuth 授权 ({0}) ===" -f $GDriveRemote) -ForegroundColor Cyan
    & $rcloneExe config reconnect ("{0}:" -f $GDriveRemote) --config $cfgPath
    if ($LASTEXITCODE -ne 0) { throw "rclone config reconnect 失败 (exit=$LASTEXITCODE)" }
    & $rcloneExe about ("{0}:" -f $GDriveRemote) --config $cfgPath
    if ($LASTEXITCODE -ne 0) { throw "rclone about 验证失败 (exit=$LASTEXITCODE)" }

    if (-not [string]::IsNullOrWhiteSpace($RelayServer)) {
        $srvTarget = $RelayServer.Trim()
        if ($srvTarget.StartsWith("-") -or ($srvTarget -match '[\s"''`;&|$]')) {
            Write-Host ("[WARN] 中转服务器名称包含非法字符，已跳过自动同步: {0}" -f $srvTarget) -ForegroundColor Yellow
            return
        }
        $sshExe = "C:\WINDOWS\System32\OpenSSH\ssh.exe"
        if (-not (Test-Path -LiteralPath $sshExe)) {
            $sshCmd = Get-Command ssh.exe -ErrorAction SilentlyContinue
            if ($sshCmd -and $sshCmd.Source) { $sshExe = $sshCmd.Source }
        }
        if (-not (Test-Path -LiteralPath $sshExe)) {
            Write-Host "[WARN] 未找到 ssh.exe，跳过同步 rclone.conf 至中转服务器。" -ForegroundColor Yellow
            return
        }
        Write-Host ("`n=== 同步最新 rclone.conf 至中转服务器 ({0}) ===" -f $srvTarget) -ForegroundColor Cyan
        $rawCfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8)
        $lfCfg = $rawCfg -replace "`r`n", "`n"
        $lfBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($lfCfg)

        $remoteSh = 'mkdir -p ~/.config/rclone && umask 077 && tmp=~/.config/rclone/.rclone.conf.tmp.$$ && cat > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" ~/.config/rclone/rclone.conf && stat -c ''SYNC_OK bytes=%s mode=%a'' ~/.config/rclone/rclone.conf'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $sshExe
        $psi.Arguments = ('-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new {0} "{1}"' -f $srvTarget, ($remoteSh -replace '"', '\"'))
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try {
            [void]$proc.Start()
            $proc.StandardInput.BaseStream.Write($lfBytes, 0, $lfBytes.Length)
            $proc.StandardInput.BaseStream.Flush()
            $proc.StandardInput.Close()
            $outTxt = $proc.StandardOutput.ReadToEnd()
            $errTxt = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()
            if ($proc.ExitCode -eq 0 -and $outTxt -match 'SYNC_OK\s+bytes=(\d+)\s+mode=(\d+)') {
                Write-Host ("[OK] 已将最新 rclone.conf (LF) 原子同步至 {0}:~/.config/rclone/rclone.conf（{1} 字节，权限 {2}）。" -f $srvTarget, $Matches[1], $Matches[2]) -ForegroundColor Green
            } else {
                Write-Host ("[WARN] 同步 rclone.conf 至 {0} 失败 (exit={1}): {2}" -f $srvTarget, $proc.ExitCode, ($errTxt.Trim())) -ForegroundColor Yellow
            }
        } finally {
            $proc.Dispose()
        }
    }
    return
}

if (-not (Test-Path -LiteralPath $cfgPath)) {
    throw "未找到 Google Drive rclone 凭据: $cfgPath"
}

Write-Host ("=== Google Drive 空间与 {0}:{1} 分类汇总 ===" -f $GDriveRemote, $GDriveRoot) -ForegroundColor Cyan
& $rcloneExe about ("{0}:" -f $GDriveRemote) --config $cfgPath
foreach ($sub in @("01-infernix-cyberfrost-nvfp4", "02-binaries-and-caches", "03-tokenizer-compat", "04-sglang-cyberfrost-nvfp4-source")) {
    Write-Host ("`n--- {0}:{1}/{2} ---" -f $GDriveRemote, $GDriveRoot, $sub) -ForegroundColor Yellow
    & $rcloneExe size ("{0}:{1}/{2}" -f $GDriveRemote, $GDriveRoot, $sub) --config $cfgPath
}

if ($StatusOnly) { return }

$paths = Get-ColabToolPaths -ToolDir $toolDir
$colab = $paths.ColabExe
Write-Host ("`n=== 触发云端 [{0}] 增量补传至 {1}:{2} ===" -f $Session, $GDriveRemote, $GDriveRoot) -ForegroundColor Cyan
Copy-FileToColabViaExec -Session $Session -LocalPath $cfgPath -RemotePath "/tmp/.rclone_sync.conf" -ColabExe $colab | Out-Null

$syncPy = @"
import os, shutil, subprocess, zipfile
cfg = '/tmp/.rclone_sync.conf'
os.chmod(cfg, 0o600)
try:
    if not shutil.which('rclone'):
        url = 'https://github.com/rclone/rclone/releases/download/v1.76.1/rclone-v1.76.1-linux-amd64.zip'
        subprocess.run(['curl', '-fsSL', '--retry', '3', url, '-o', '/tmp/rc_sync.zip'], check=True)
        with zipfile.ZipFile('/tmp/rc_sync.zip') as zf:
            for m in zf.namelist():
                if m.endswith('/rclone'):
                    with zf.open(m) as s, open('/usr/local/bin/rclone', 'wb') as d:
                        shutil.copyfileobj(s, d)
                    break
        os.chmod('/usr/local/bin/rclone', 0o755)
        os.remove('/tmp/rc_sync.zip')
    pairs = [
        ('/content/infernix-work/models/cyberfrost-nvfp4', '01-infernix-cyberfrost-nvfp4', []),
        ('/content/infernix-work/qwen4-tokenizer-compat/tokenizer-compat', '03-tokenizer-compat', []),
        ('/content/sglang-work/model', '04-sglang-cyberfrost-nvfp4-source', ['--exclude', '.cache/**', '--exclude', '*.lock']),
    ]
    for src, sub, extra in pairs:
        if os.path.isdir(src):
            dst = '$GDriveRemote`:$GDriveRoot/' + sub
            print(f'>>> Syncing {src} -> {dst}', flush=True)
            subprocess.run(['/usr/local/bin/rclone', 'copy', src, dst, '--config', cfg, '--drive-chunk-size', '128M', '--transfers', '4', '--checkers', '8', '--fast-list', '--stats', '15s', '--stats-one-line'] + extra, check=True)
    for fp, fn in [
        ('/content/infernix-work/infernix-serve-sm120a.tar.gz', 'infernix-serve-sm120a.tar.gz'),
        ('/content/sglang-work/flashinfer-sm120a-cache.tar.gz', 'flashinfer-sm120a-cache.tar.gz'),
    ]:
        if os.path.isfile(fp):
            dst = '$GDriveRemote`:$GDriveRoot/02-binaries-and-caches/' + fn
            print(f'>>> Syncing {fp} -> {dst}', flush=True)
            subprocess.run(['/usr/local/bin/rclone', 'copyto', fp, dst, '--config', cfg, '--drive-chunk-size', '128M'], check=True)
    print('GDRIVE_SYNC_OK')
finally:
    if os.path.exists(cfg):
        os.remove(cfg)
"@

$res = Invoke-ColabExecPy -Session $Session -PythonCode $syncPy -TimeoutSec 1800 -MaxAttempts 1 -ColabExe $colab
Write-Host $res.Output
if ($res.ExitCode -ne 0 -or $res.Output -notmatch 'GDRIVE_SYNC_OK') {
    throw "云端增量同步失败 (exit=$($res.ExitCode))"
}