param(
    [string]$Session = "colab-llm",
    [string]$GDriveRemote = "gdrive",
    [string]$GDriveRoot = "Colab-Models",
    [string]$RcloneConfig = "",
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