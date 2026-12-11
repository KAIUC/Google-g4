$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$csc  = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$dist = Join-Path $root 'dist'
$out  = Join-Path $dist 'ColabControl.exe'

if (-not (Test-Path $csc)) { throw "csc.exe not found: $csc" }
New-Item -ItemType Directory -Force -Path $dist | Out-Null

$sources = @(
    (Join-Path $root 'src\Program.cs'),
    (Join-Path $root 'src\AppPaths.cs'),
    (Join-Path $root 'src\BackendMonitor.cs'),
    (Join-Path $root 'src\TaskRunner.cs'),
    (Join-Path $root 'src\LogFormatter.cs'),
    (Join-Path $root 'src\UiTheme.cs'),
    (Join-Path $root 'src\SparklinePanel.cs'),
    (Join-Path $root 'src\MainForm.cs')
)

$args = @(
    '/nologo',
    '/target:winexe',
    '/platform:x64',
    '/optimize+',
    '/utf8output',
    '/warn:4',
    ("/out:$out"),
    ("/win32icon:" + (Join-Path $root 'assets\app.ico')),
    ("/win32manifest:" + (Join-Path $root 'assets\app.manifest')),
    '/r:System.dll',
    '/r:System.Core.dll',
    '/r:System.Drawing.dll',
    '/r:System.Windows.Forms.dll'
) + $sources

& $csc @args
if ($LASTEXITCODE -ne 0) { throw "Build failed with exit code $LASTEXITCODE" }

$fi = Get-Item $out
Write-Host ("BUILD_OK | {0} | {1:N1} KB | {2}" -f $fi.FullName, ($fi.Length / 1KB), $fi.LastWriteTime) -ForegroundColor Green
