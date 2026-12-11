# Colab OpenCode 统一共享辅助库（供所有 colab-tools PowerShell 脚本 dot-source）

$script:ColabDefaultExe = Join-Path $env:USERPROFILE ".local\bin\colab.exe"
if (-not (Test-Path -LiteralPath $script:ColabDefaultExe)) {
    $_colabCmd = Get-Command colab.exe -ErrorAction SilentlyContinue
    if (-not $_colabCmd) { $_colabCmd = Get-Command colab -ErrorAction SilentlyContinue }
    if ($_colabCmd -and $_colabCmd.Source) { $script:ColabDefaultExe = $_colabCmd.Source }
}
$script:ColabDefaultSshExe = "C:\WINDOWS\System32\OpenSSH\ssh.exe"
$script:ColabDefaultKeyPath = Join-Path $env:USERPROFILE ".ssh\id_ed25519"
$script:ColabToolRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

function Get-ColabToolPaths {
    param(
        [string]$ToolDir = $script:ColabToolRoot
    )
    [PSCustomObject]@{
        ToolDir    = $ToolDir
        ColabExe   = $script:ColabDefaultExe
        SshExe     = $script:ColabDefaultSshExe
        KeyPath    = $script:ColabDefaultKeyPath
        SshCfg     = Join-Path $ToolDir "colab_ssh.cfg"
        PidFile         = Join-Path $ToolDir "tunnel.pid"
        LogFile         = Join-Path $ToolDir "tunnel.log"
        BridgePidFile   = Join-Path $ToolDir "bridge.pid"
        BridgeLogFile   = Join-Path $ToolDir "bridge.log"
        CacheFile       = Join-Path $ToolDir "cache\infernix-serve-sm120a.tar.gz"
        CacheSha   = Join-Path $ToolDir "cache\infernix-serve-sm120a.tar.gz.sha256"
        TunnelPs1  = Join-Path $ToolDir "tunnel-colab-llm.ps1"
        LlamaPy    = Join-Path $ToolDir "remote_deploy_llama.py"
        InfernixPy = Join-Path $ToolDir "remote_deploy_infernix.py"
    }
}

function Initialize-ColabProxyEnv {
    param(
        [string]$Proxy = ""
    )

    $proxyVars = @(
        'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'WS_PROXY', 'WSS_PROXY', 'NO_PROXY',
        'http_proxy', 'https_proxy', 'all_proxy', 'ws_proxy', 'wss_proxy', 'no_proxy'
    )
    foreach ($name in $proxyVars) {
        Remove-Item -Path ("Env:{0}" -f $name) -ErrorAction SilentlyContinue
    }

    foreach ($item in (Get-ChildItem -Path Env: -ErrorAction SilentlyContinue)) {
        if ($item.Name -match '^BUNDLE_') {
            Remove-Item -Path ("Env:{0}" -f $item.Name) -ErrorAction SilentlyContinue
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($Proxy)) {
        $trimmed = $Proxy.Trim()
        $env:HTTP_PROXY = $trimmed
        $env:HTTPS_PROXY = $trimmed
        $env:http_proxy = $trimmed
        $env:https_proxy = $trimmed
        $env:NO_PROXY = '127.0.0.1,localhost,::1'
        $env:no_proxy = '127.0.0.1,localhost,::1'
    } else {
        $env:NO_PROXY = '*'
        $env:no_proxy = '*'
    }

    $env:COLAB_CLI_REQUEST_TIMEOUT = '180'
}

function Write-Utf8NoBomFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Content
    )

    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Write-Utf8NoBomLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Line,
        [int]$MaxBytes = 2097152
    )

    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    if (Test-Path -LiteralPath $Path) {
        try {
            $item = Get-Item -LiteralPath $Path -ErrorAction Stop
            if ($item.Length -ge $MaxBytes) {
                $rotated = "$Path.1"
                if (Test-Path -LiteralPath $rotated) {
                    Remove-Item -LiteralPath $rotated -Force -ErrorAction SilentlyContinue
                }
                Move-Item -LiteralPath $Path -Destination $rotated -Force -ErrorAction SilentlyContinue
            }
        } catch {
            # 若日志轮转瞬间被只读查看器占用，保留当前文件继续写入，不中断隧道
        }
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $fs = $null
    $sw = $null
    try {
        $fs = New-Object System.IO.FileStream(
            $Path,
            [System.IO.FileMode]::Append,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::ReadWrite
        )
        $sw = New-Object System.IO.StreamWriter($fs, $utf8NoBom)
        $sw.WriteLine($Line)
        $sw.Flush()
    } finally {
        if ($null -ne $sw) { $sw.Dispose() }
        elseif ($null -ne $fs) { $fs.Dispose() }
    }
}

function Set-ColabConsoleTitle {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title
    )

    try {
        if ($Host -and $Host.UI -and $Host.UI.RawUI) {
            $Host.UI.RawUI.WindowTitle = $Title
        }
    } catch {
        # 无头宿主机或重定向终端不支持设置标题时安全忽略
    }
}

function Get-ColabAncestorPids {
    param(
        [int]$StartPid = $PID,
        [object[]]$ProcessList = $null
    )

    if ($null -eq $ProcessList) {
        $ProcessList = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    }
    $byId = @{}
    foreach ($proc in $ProcessList) {
        $byId[[int]$proc.ProcessId] = $proc
    }

    $result = New-Object System.Collections.Generic.List[int]
    $seen = New-Object System.Collections.Generic.HashSet[int]
    $curr = $StartPid
    for ($hop = 0; $hop -lt 16; $hop++) {
        if ($curr -le 0 -or -not $seen.Add($curr)) { break }
        $result.Add($curr)
        if (-not $byId.ContainsKey($curr)) { break }
        $curr = [int]$byId[$curr].ParentProcessId
    }
    return @($result.ToArray())
}

function Get-ColabTunnelProcesses {
    param(
        [string]$ToolDir = $script:ColabToolRoot,
        [int[]]$ExcludePids = @(),
        [ValidateSet("all", "direct", "bridge")]
        [string]$Scope = "all"
    )

    $allProcs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $excludeSet = New-Object System.Collections.Generic.HashSet[int]
    foreach ($ep in $ExcludePids) {
        [void]$excludeSet.Add([int]$ep)
    }

    $byId = @{}
    $childrenByParent = @{}
    foreach ($p in $allProcs) {
        $id = [int]$p.ProcessId
        $ppid = [int]$p.ParentProcessId
        $byId[$id] = $p
        if (-not $childrenByParent.ContainsKey($ppid)) {
            $childrenByParent[$ppid] = New-Object System.Collections.Generic.List[object]
        }
        $childrenByParent[$ppid].Add($p)
    }

    $wantDirect = ($Scope -eq "all" -or $Scope -eq "direct")
    $wantBridge = ($Scope -eq "all" -or $Scope -eq "bridge")

    $pidFromFile = -1
    if ($wantDirect) {
        $pidFile = Join-Path $ToolDir "tunnel.pid"
        if (Test-Path -LiteralPath $pidFile) {
            $rawPid = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue)
            if ($rawPid -and $rawPid.Trim() -match '^\d+$') {
                $pidFromFile = [int]$rawPid.Trim()
            }
        }
    }

    $bridgePidFromFile = -1
    if ($wantBridge) {
        $bridgePidFile = Join-Path $ToolDir "bridge.pid"
        if (Test-Path -LiteralPath $bridgePidFile) {
            $rawBpid = (Get-Content -LiteralPath $bridgePidFile -Raw -ErrorAction SilentlyContinue)
            if ($rawBpid -and $rawBpid.Trim() -match '^\d+$') {
                $bridgePidFromFile = [int]$rawBpid.Trim()
            }
        }
    }

    $matchedIds = New-Object System.Collections.Generic.HashSet[int]
    $queue = New-Object System.Collections.Generic.Queue[int]

    foreach ($p in $allProcs) {
        $id = [int]$p.ProcessId
        if ($excludeSet.Contains($id)) { continue }

        $name = if ($p.Name) { $p.Name.ToLowerInvariant() } else { "" }
        $cmd = if ($p.CommandLine) { $p.CommandLine } else { "" }
        $isMatch = $false

        $isPsHost = ($name -eq "powershell.exe" -or $name -eq "pwsh.exe")
        $isInlineCmd = ($cmd -match '(?i)(?:^|\s)-(?:Command|c|EncodedCommand|enc|e)\b')

        if ($wantDirect) {
            if ($isPsHost -and -not $isInlineCmd -and $cmd -match '(?i)(?:^|\s)(?:-File\s+|&\s*)["'']?[^"'']*tunnel-colab-llm\.ps1(?:["'']|\s|$)') {
                $isMatch = $true
            } elseif ($isPsHost -and $id -eq $pidFromFile) {
                $isMatch = $true
            } elseif ($name -eq "ssh.exe" -and $cmd -match 'colab_ssh\.cfg|colab-tunnel') {
                $isMatch = $true
            } elseif ($name -eq "colab.exe" -and $cmd -match '--proxy-mode') {
                $isMatch = $true
            } elseif ($name -eq "python.exe" -and $cmd -match '(google-colab-cli|colab(\.exe)?)' -and $cmd -match '--proxy-mode') {
                $isMatch = $true
            }
        }

        if (-not $isMatch -and $wantBridge) {
            if ($isPsHost -and -not $isInlineCmd -and $cmd -match '(?i)(?:^|\s)(?:-File\s+|&\s*)["'']?[^"'']*client-bridge\.ps1(?:["'']|\s|$)') {
                $isMatch = $true
            } elseif ($isPsHost -and $id -eq $bridgePidFromFile) {
                $isMatch = $true
            }
        }

        if ($isMatch -and $matchedIds.Add($id)) {
            $queue.Enqueue($id)
        }
    }

    # 沿子进程树精准补齐由直连隧道或 client-bridge 派生的 ssh/colab/uv python 子进程（绝不误杀用户手动 ssh vps1）
    while ($queue.Count -gt 0) {
        $parentId = $queue.Dequeue()
        if (-not $childrenByParent.ContainsKey($parentId)) { continue }
        foreach ($child in $childrenByParent[$parentId]) {
            $cid = [int]$child.ProcessId
            if ($excludeSet.Contains($cid)) { continue }
            $cname = if ($child.Name) { $child.Name.ToLowerInvariant() } else { "" }
            if ($cname -in @("ssh.exe", "colab.exe", "python.exe")) {
                if ($matchedIds.Add($cid)) {
                    $queue.Enqueue($cid)
                }
            }
        }
    }

    $roleOrder = @{
        "powershell.exe" = 1
        "pwsh.exe"       = 1
        "ssh.exe"        = 2
        "colab.exe"      = 3
        "python.exe"     = 4
    }

    $results = @()
    foreach ($mid in $matchedIds) {
        $p = $byId[$mid]
        $lname = if ($p.Name) { $p.Name.ToLowerInvariant() } else { "" }
        $ord = if ($roleOrder.ContainsKey($lname)) { $roleOrder[$lname] } else { 9 }
        $results += [PSCustomObject]@{
            Order           = $ord
            ProcessId       = [int]$p.ProcessId
            ParentProcessId = [int]$p.ParentProcessId
            Name            = $p.Name
            CommandLine     = $p.CommandLine
        }
    }

    return @($results | Sort-Object Order, ProcessId)
}

function Stop-ColabTunnelProcesses {
    param(
        [string]$ToolDir = $script:ColabToolRoot,
        [int[]]$ExcludePids = @($PID),
        [ValidateSet("all", "direct", "bridge")]
        [string]$Scope = "all",
        [switch]$Quiet
    )

    $allProcs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $fullExclude = New-Object System.Collections.Generic.HashSet[int]
    foreach ($ep in $ExcludePids) {
        [void]$fullExclude.Add([int]$ep)
    }
    if ($fullExclude.Contains($PID)) {
        foreach ($anc in (Get-ColabAncestorPids -StartPid $PID -ProcessList $allProcs)) {
            [void]$fullExclude.Add([int]$anc)
        }
    }
    $excludeArr = @($fullExclude)

    $stoppedList = New-Object System.Collections.Generic.List[int]
    for ($pass = 1; $pass -le 2; $pass++) {
        $targets = @(Get-ColabTunnelProcesses -ToolDir $ToolDir -ExcludePids $excludeArr -Scope $Scope)
        if ($targets.Count -eq 0) { break }

        foreach ($t in $targets) {
            if (-not $Quiet) {
                Write-Host ("Stopping tunnel process PID {0} ({1})" -f $t.ProcessId, $t.Name) -ForegroundColor Yellow
            }
            Stop-Process -Id $t.ProcessId -Force -ErrorAction SilentlyContinue
            if (-not $stoppedList.Contains($t.ProcessId)) {
                $stoppedList.Add($t.ProcessId)
            }
        }
        Start-Sleep -Milliseconds 400
    }

    $pidFilesToClean = New-Object System.Collections.Generic.List[string]
    if ($Scope -eq "all" -or $Scope -eq "direct") { $pidFilesToClean.Add((Join-Path $ToolDir "tunnel.pid")) }
    if ($Scope -eq "all" -or $Scope -eq "bridge") { $pidFilesToClean.Add((Join-Path $ToolDir "bridge.pid")) }
    foreach ($pf in $pidFilesToClean) {
        if (Test-Path -LiteralPath $pf) {
            $rawPid = (Get-Content -LiteralPath $pf -Raw -ErrorAction SilentlyContinue)
            $keepPidFile = $false
            if ($rawPid -and $rawPid.Trim() -match '^\d+$') {
                $storedPid = [int]$rawPid.Trim()
                if ($fullExclude.Contains($storedPid)) {
                    $keepPidFile = $true
                }
            }
            if (-not $keepPidFile) {
                Remove-Item -LiteralPath $pf -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $remaining = @(Get-ColabTunnelProcesses -ToolDir $ToolDir -ExcludePids $excludeArr -Scope $Scope)
    return [PSCustomObject]@{
        StoppedCount   = $stoppedList.Count
        StoppedPids    = @($stoppedList.ToArray())
        RemainingCount = $remaining.Count
        Remaining      = $remaining
    }
}

function Test-ColabHttpEndpoint {
    param(
        [Parameter(Mandatory = $true)]
        [int]$Port,
        [string]$Path = "/v1/models",
        [int]$TimeoutSec = 3
    )

    $url = "http://127.0.0.1:${Port}${Path}"
    $prevEap = $ErrorActionPreference
    $rawLines = @()
    $ec = 1
    try {
        $ErrorActionPreference = "Continue"
        $rawOut = & curl.exe --noproxy '*' -sS --max-time $TimeoutSec -w '\n__HTTP_STATUS__:%{http_code}' $url 2>&1
        $ec = $LASTEXITCODE
        $rawLines = @($rawOut | ForEach-Object { $_.ToString() })
    } finally {
        $ErrorActionPreference = $prevEap
    }

    $fullText = $rawLines -join "`n"
    $statusCode = 0
    $body = $fullText
    $errText = ""

    if ($fullText -match '(?s)^(.*?)\r?\n?__HTTP_STATUS__:(\d{3})\s*$') {
        $body = $Matches[1].Trim()
        $statusCode = [int]$Matches[2]
    } elseif ($ec -ne 0) {
        $errText = $fullText.Trim()
        $body = ""
    }

    $ok = ($ec -eq 0 -and $statusCode -ge 200 -and $statusCode -lt 300)
    if (-not $ok -and -not $errText) {
        $errText = if ($statusCode -gt 0) { "HTTP $statusCode" } else { "curl exit $ec" }
    }

    return [PSCustomObject]@{
        Ok         = $ok
        StatusCode = $statusCode
        Body       = $body
        ExitCode   = $ec
        Error      = $errText
        Url        = $url
    }
}

function Test-ColabTunnelHealthy {
    param(
        [int]$LocalLlamaPort = 8080,
        [int]$LocalInfernixPort = 18080,
        [int]$TimeoutSec = 3,
        [ValidateSet("any", "llama", "infernix", "both")]
        [string]$CheckMode = "any"
    )

    switch ($CheckMode) {
        "llama" {
            return (Test-ColabHttpEndpoint -Port $LocalLlamaPort -Path "/v1/models" -TimeoutSec $TimeoutSec).Ok
        }
        "infernix" {
            return (Test-ColabHttpEndpoint -Port $LocalInfernixPort -Path "/v1/models" -TimeoutSec $TimeoutSec).Ok
        }
        "both" {
            $a = Test-ColabHttpEndpoint -Port $LocalLlamaPort -Path "/v1/models" -TimeoutSec $TimeoutSec
            $b = Test-ColabHttpEndpoint -Port $LocalInfernixPort -Path "/v1/models" -TimeoutSec $TimeoutSec
            return ($a.Ok -and $b.Ok)
        }
        default {
            $a = Test-ColabHttpEndpoint -Port $LocalLlamaPort -Path "/v1/models" -TimeoutSec $TimeoutSec
            if ($a.Ok) { return $true }
            $b = Test-ColabHttpEndpoint -Port $LocalInfernixPort -Path "/v1/models" -TimeoutSec $TimeoutSec
            return $b.Ok
        }
    }
}

function Invoke-ColabCliWithRetry {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,
        [int]$MaxAttempts = 3,
        [int]$BaseDelaySec = 3,
        [string]$ColabExe = $script:ColabDefaultExe
    )

    if (-not (Test-Path -LiteralPath $ColabExe)) {
        throw "colab.exe not found at $ColabExe"
    }

    $transientPattern = 'SSLEOFError|SSLError|EOF occurred|ConnectionResetError|RemoteDisconnected|ReadTimeout|ConnectTimeout|ConnectionError|Max retries exceeded|HTTP 50[234]|Too Many Requests|429|Temporary failure|timed out'
    $lastEc = 1
    $lastLines = @()
    $lastText = ""

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            $raw = & $ColabExe @Arguments 2>&1
            $lastEc = $LASTEXITCODE
            $lastLines = @($raw | ForEach-Object { $_.ToString() })
        } finally {
            $ErrorActionPreference = $prevEap
        }
        $lastText = $lastLines -join "`n"

        if ($lastEc -eq 0) {
            return [PSCustomObject]@{
                ExitCode = 0
                Output   = $lastText
                Lines    = $lastLines
                Attempts = $attempt
            }
        }

        if ($attempt -lt $MaxAttempts -and $lastText -match $transientPattern) {
            $waitSec = $BaseDelaySec * $attempt
            Write-Host ("[warn] colab {0} 遇到瞬时网络/SSL 异常 (尝试 {1}/{2}, exit={3})，{4}s 后重试..." -f ($Arguments[0]), $attempt, $MaxAttempts, $lastEc, $waitSec) -ForegroundColor Yellow
            Start-Sleep -Seconds $waitSec
            continue
        }

        break
    }

    return [PSCustomObject]@{
        ExitCode = $lastEc
        Output   = $lastText
        Lines    = $lastLines
        Attempts = $attempt
    }
}

function Invoke-ColabExecPy {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Session,
        [Parameter(Mandatory = $true)]
        [string]$PythonCode,
        [int]$TimeoutSec = 30,
        [int]$MaxAttempts = 1,
        [string]$ColabExe = $script:ColabDefaultExe
    )

    $tmpPy = Join-Path $env:TEMP ("colab_exec_" + [guid]::NewGuid().ToString("N") + ".py")
    $normalized = $PythonCode -replace "`r`n", "`n"
    try {
        Write-Utf8NoBomFile -Path $tmpPy -Content $normalized
        return Invoke-ColabCliWithRetry -Arguments @("exec", "-s", $Session, "-f", $tmpPy, "--timeout", "$TimeoutSec") -MaxAttempts $MaxAttempts -ColabExe $ColabExe
    } finally {
        Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue
    }
}

function Copy-FileToColabViaExec {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Session,
        [Parameter(Mandatory = $true)]
        [string]$LocalPath,
        [Parameter(Mandatory = $true)]
        [string]$RemotePath,
        [int]$ChunkChars = 24000,
        [int]$TimeoutSec = 60,
        [string]$ColabExe = $script:ColabDefaultExe
    )

    if (-not (Test-Path -LiteralPath $LocalPath)) {
        throw "Local file not found: $LocalPath"
    }
    if (($ChunkChars % 4) -ne 0 -or $ChunkChars -lt 4096) {
        throw "ChunkChars must be a multiple of 4 and >= 4096"
    }

    $bytes = [System.IO.File]::ReadAllBytes($LocalPath)
    $localSha = (Get-FileHash -LiteralPath $LocalPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $b64 = [Convert]::ToBase64String($bytes)
    $remoteTmp = "$RemotePath.tmp"
    $totalChunks = if ($b64.Length -eq 0) { 1 } else { [int][Math]::Ceiling($b64.Length / [double]$ChunkChars) }
    $rawChunkBytes = [int](($ChunkChars / 4) * 3)

    for ($idx = 0; $idx -lt $totalChunks; $idx++) {
        $start = $idx * $ChunkChars
        $len = [Math]::Min($ChunkChars, $b64.Length - $start)
        $part = if ($len -gt 0) { $b64.Substring($start, $len) } else { "" }
        $offset = $idx * $rawChunkBytes
        $isFirst = if ($idx -eq 0) { "True" } else { "False" }
        $isLast = if ($idx -eq ($totalChunks - 1)) { "True" } else { "False" }

        $py = @"
import base64, hashlib, os
target = '$RemotePath'
tmp_path = '$remoteTmp'
parent = os.path.dirname(target)
if parent:
    os.makedirs(parent, exist_ok=True)
data = base64.b64decode('$part')
if ${isFirst}:
    with open(tmp_path, 'wb') as f:
        f.write(data)
else:
    with open(tmp_path, 'r+b') as f:
        f.seek($offset)
        f.write(data)
        f.truncate($offset + len(data))
if ${isLast}:
    h = hashlib.sha256()
    with open(tmp_path, 'rb') as f:
        for blk in iter(lambda: f.read(65536), b''):
            h.update(blk)
    got = h.hexdigest().lower()
    if got != '$localSha':
        try:
            os.remove(tmp_path)
        except OSError:
            pass
        raise RuntimeError(f'SHA256 mismatch: expected $localSha got {got}')
    os.replace(tmp_path, target)
    print(f'UPLOAD_OK sha256={got} bytes={os.path.getsize(target)}')
else:
    print('CHUNK_OK $idx/$totalChunks')
"@
        $res = Invoke-ColabExecPy -Session $Session -PythonCode $py -TimeoutSec $TimeoutSec -MaxAttempts 3 -ColabExe $ColabExe
        if ($res.ExitCode -ne 0) {
            throw ("Copy-FileToColabViaExec failed on chunk {0}/{1} for {2}:`n{3}" -f ($idx + 1), $totalChunks, $RemotePath, $res.Output)
        }
        if ($idx -eq ($totalChunks - 1) -and $res.Output -notmatch 'UPLOAD_OK') {
            throw ("Copy-FileToColabViaExec did not receive UPLOAD_OK for {0}:`n{1}" -f $RemotePath, $res.Output)
        }
    }

    return [PSCustomObject]@{
        LocalPath  = $LocalPath
        RemotePath = $RemotePath
        Sha256     = $localSha
        Bytes      = $bytes.Length
        Chunks     = $totalChunks
    }
}

function ConvertFrom-ColabSessionsOutput {
    param(
        [AllowEmptyString()]
        [string]$Output = ""
    )

    $items = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Output)) {
        return @()
    }

    foreach ($rawLine in ($Output -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line -match '^\[([^\]]+)\]\s+(\S+)\s*\|\s*Hardware:\s*([^|]+)\|\s*Shape:\s*([^|]+)\|\s*Variant:\s*(\S+)') {
            $name = $Matches[1].Trim()
            $endpoint = $Matches[2].Trim()
            $hw = $Matches[3].Trim().ToUpperInvariant()
            $shape = $Matches[4].Trim()
            $variant = $Matches[5].Trim().ToUpperInvariant()
            $isGpu = ($variant -eq "GPU")
            $isCpu = (($hw -eq "CPU" -or $hw -eq "NONE") -and -not $isGpu)
            $items.Add([PSCustomObject]@{
                Name     = $name
                Endpoint = $endpoint
                Hardware = $hw
                Shape    = $shape
                Variant  = $variant
                IsOrphan = ($name -eq "?")
                IsGpu    = $isGpu
                IsCpu    = $isCpu
                RawLine  = $line
            })
        }
    }

    return @($items.ToArray())
}

function Get-ColabActiveUsageCount {
    param(
        [string]$ColabExe = $script:ColabDefaultExe
    )

    $uRes = Invoke-ColabCliWithRetry -Arguments @("usage") -MaxAttempts 2 -ColabExe $ColabExe
    $count = -1
    if ($uRes.ExitCode -eq 0 -and $uRes.Output -match 'Active assignments:\s*(\d+)\b') {
        $count = [int]$Matches[1]
    }
    return [PSCustomObject]@{
        Ok                = ($uRes.ExitCode -eq 0 -and $count -ge 0)
        ActiveAssignments = $count
        Output            = $uRes.Output
        ExitCode          = $uRes.ExitCode
    }
}

function Stop-ColabSingleSessionTarget {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Target,
        [switch]$IsOrphanEndpoint,
        [string]$ColabExe = $script:ColabDefaultExe
    )

    $res = Invoke-ColabCliWithRetry -Arguments @("stop", "-s", $Target) -MaxAttempts 2 -ColabExe $ColabExe
    if ($res.ExitCode -eq 0) {
        return [PSCustomObject]@{ Ok = $true; Output = $res.Output; Method = "cli" }
    }

    if ($IsOrphanEndpoint) {
        $cliPy = Join-Path $env:APPDATA "uv\tools\google-colab-cli\Scripts\python.exe"
        if (Test-Path -LiteralPath $cliPy) {
            $pyCode = @"
import sys
from colab_cli.common import State
ep = sys.argv[1]
st = State()
st.client.unassign(ep)
for local_name, local_s in list(st.store.list().items()):
    if local_s.endpoint == ep:
        st.store.remove(local_name)
print(f"UNASSIGN_OK:{ep}")
"@
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = "Continue"
                $pyOut = & $cliPy -c $pyCode $Target 2>&1
                $pyEc = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $prevEap
            }
            $pyText = (@($pyOut | ForEach-Object { $_.ToString() }) -join "`n")
            if ($pyEc -eq 0 -and $pyText -match 'UNASSIGN_OK:') {
                return [PSCustomObject]@{ Ok = $true; Output = $pyText; Method = "unassign" }
            }
            return [PSCustomObject]@{ Ok = $false; Output = ($res.Output + "`n" + $pyText); Method = "unassign" }
        }
    }

    return [PSCustomObject]@{ Ok = $false; Output = $res.Output; Method = "cli" }
}

function Import-ColabOrphanSession {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Session,
        [Parameter(Mandatory = $true)]
        [string]$Endpoint,
        [string]$ColabExe = $script:ColabDefaultExe
    )

    $cliPy = Join-Path $env:APPDATA "uv\tools\google-colab-cli\Scripts\python.exe"
    if (-not (Test-Path -LiteralPath $cliPy)) {
        return [PSCustomObject]@{ Ok = $false; Output = "google-colab-cli Python runtime not found at $cliPy" }
    }

    $pyCode = @"
import sys
from colab_cli.common import State
from colab_cli.state import SessionState

session_name = sys.argv[1]
target_ep = sys.argv[2]
st = State()
assignments = st.client.list_assignments()
match = next((a for a in assignments if a.endpoint == target_ep), None)
if match is None:
    raise SystemExit(f"ENDPOINT_NOT_FOUND:{target_ep}")

s = SessionState(
    name=session_name,
    token=match.runtime_proxy_info.token,
    url=match.runtime_proxy_info.url,
    endpoint=match.endpoint,
    token_expires_at=match.runtime_proxy_info.expires_at(),
    variant=match.variant.name,
    accelerator=match.accelerator.value,
    machine_shape=match.machine_shape.name,
)
st.store.add(s)
print(f"ADOPT_OK name={s.name} endpoint={s.endpoint} hw={s.accelerator} variant={s.variant}")
"@

    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $raw = & $cliPy -c $pyCode $Session $Endpoint 2>&1
        $ec = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    $text = (@($raw | ForEach-Object { $_.ToString() }) -join "`n")
    if ($ec -ne 0 -or $text -notmatch 'ADOPT_OK') {
        return [PSCustomObject]@{ Ok = $false; Output = $text }
    }

    $chk = Invoke-ColabCliWithRetry -Arguments @("status", "-s", $Session) -MaxAttempts 2 -ColabExe $ColabExe
    if ($chk.ExitCode -ne 0) {
        return [PSCustomObject]@{ Ok = $false; Output = ($text + "`nstatus verify failed: " + $chk.Output) }
    }

    return [PSCustomObject]@{ Ok = $true; Output = ($text + "`n" + $chk.Output) }
}

function Clear-ColabZombieSessions {
    param(
        [string]$Session = "colab-llm",
        [string]$TargetGpu = "G4",
        [string]$ToolDir = $script:ColabToolRoot,
        [switch]$AllowStopOtherNamedGpu,
        [string]$ColabExe = $script:ColabDefaultExe
    )

    $sessRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 3 -ColabExe $ColabExe
    if ($sessRes.ExitCode -ne 0) {
        throw ("colab sessions 执行失败 (exit={0}):`n{1}" -f $sessRes.ExitCode, $sessRes.Output)
    }

    $parsed = @(ConvertFrom-ColabSessionsOutput -Output $sessRes.Output)
    $targetSess = @($parsed | Where-Object { $_.Name -eq $Session } | Select-Object -First 1)
    if ($targetSess.Count -gt 0 -and $targetSess[0].IsGpu) {
        return [PSCustomObject]@{
            Ready             = $true
            Adopted           = $false
            Action            = "REUSE_EXISTING"
            CleanedCount      = 0
            ActiveAssignments = $parsed.Count
            SessionObj        = $targetSess[0]
            SessionsOutput    = $sessRes.Output
        }
    }

    $wantHw = if ($TargetGpu -eq "A100-HM") { "A100" } else { $TargetGpu.ToUpperInvariant() }
    $adoptedObj = $null
    $cleanedCount = 0

    # 若网页端刚刚成功拉起目标 GPU（显示为 [?]），优先直接接管为 [$Session]，避免误杀已抢到的卡
    $orphanGpus = @($parsed | Where-Object {
        $_.IsOrphan -and $_.IsGpu -and ($wantHw -eq "AUTO" -or $_.Hardware -eq $wantHw)
    })
    if ($orphanGpus.Count -gt 0) {
        $candOrphan = $orphanGpus[0]
        Write-Host ("[ADOPT] 检测到云端已有未绑定 {0} 显卡实例 ({1})，尝试直接接管为 [{2}]..." -f $candOrphan.Hardware, $candOrphan.Endpoint, $Session) -ForegroundColor Cyan
        $adoptRes = Import-ColabOrphanSession -Session $Session -Endpoint $candOrphan.Endpoint -ColabExe $ColabExe
        if ($adoptRes.Ok) {
            Write-Host ("[ADOPT_OK] 已接管 {0} 实例 ({1}) 为 [{2}]，免重新抢卡！" -f $candOrphan.Hardware, $candOrphan.Endpoint, $Session) -ForegroundColor Green
            $adoptedObj = $candOrphan
        } else {
            Write-Host ("[WARN] 接管 [?] 实例失败，将视作僵尸会话清理: {0}" -f $adoptRes.Output) -ForegroundColor Yellow
        }
    }

    $blockingNamedGpus = New-Object System.Collections.Generic.List[object]
    foreach ($item in $parsed) {
        if ($null -ne $adoptedObj -and $item.Endpoint -eq $adoptedObj.Endpoint) {
            continue
        }

        if ($item.Name -eq $Session -and $item.IsCpu) {
            Write-Host ("[ZOMBIE_CLEAN] 清理同名纯 CPU 僵尸实例 [{0}] ({1})..." -f $item.Name, $item.Endpoint) -ForegroundColor Yellow
            $ancestors = Get-ColabAncestorPids -StartPid $PID
            Stop-ColabTunnelProcesses -ToolDir $ToolDir -ExcludePids $ancestors -Quiet | Out-Null
            $stopOne = Stop-ColabSingleSessionTarget -Target $item.Name -ColabExe $ColabExe
            if ($stopOne.Ok) { $cleanedCount++ } else { Write-Host ("[WARN] 清理 [{0}] 失败: {1}" -f $item.Name, $stopOne.Output) -ForegroundColor Yellow }
            continue
        }

        if ($item.IsCpu) {
            $stopTarget = if ($item.IsOrphan) { $item.Endpoint } else { $item.Name }
            Write-Host ("[ZOMBIE_CLEAN] 清理残留纯 CPU 僵尸会话 [{0}] ({1})，防止触发 412..." -f $item.Name, $item.Endpoint) -ForegroundColor Yellow
            $stopOne = Stop-ColabSingleSessionTarget -Target $stopTarget -IsOrphanEndpoint:($item.IsOrphan) -ColabExe $ColabExe
            if ($stopOne.Ok) { $cleanedCount++ } else { Write-Host ("[WARN] 清理 {0} 失败: {1}" -f $stopTarget, $stopOne.Output) -ForegroundColor Yellow }
            continue
        }

        if ($item.IsOrphan -and $null -eq $adoptedObj) {
            Write-Host ("[ZOMBIE_CLEAN] 清理未绑定孤儿实例 [?] ({0}, Hardware={1})，防止触发 412..." -f $item.Endpoint, $item.Hardware) -ForegroundColor Yellow
            $stopOne = Stop-ColabSingleSessionTarget -Target $item.Endpoint -IsOrphanEndpoint -ColabExe $ColabExe
            if ($stopOne.Ok) { $cleanedCount++ } else { Write-Host ("[WARN] 清理 {0} 失败: {1}" -f $item.Endpoint, $stopOne.Output) -ForegroundColor Yellow }
            continue
        }

        if (-not $item.IsOrphan -and $item.IsGpu -and $item.Name -ne $Session) {
            if ($AllowStopOtherNamedGpu) {
                Write-Host ("[ZOMBIE_CLEAN] 按 -CleanAllZombies 清理其他命名显卡实例 [{0}] ({1}, Hardware={2})..." -f $item.Name, $item.Endpoint, $item.Hardware) -ForegroundColor Yellow
                $stopOne = Stop-ColabSingleSessionTarget -Target $item.Name -ColabExe $ColabExe
                if ($stopOne.Ok) { $cleanedCount++ } else { Write-Host ("[WARN] 清理 [{0}] 失败: {1}" -f $item.Name, $stopOne.Output) -ForegroundColor Yellow }
            } else {
                $blockingNamedGpus.Add($item)
            }
        }
    }

    if ($null -ne $adoptedObj) {
        return [PSCustomObject]@{
            Ready             = $true
            Adopted           = $true
            Action            = "ADOPTED_ORPHAN_GPU"
            CleanedCount      = $cleanedCount
            ActiveAssignments = 1
            SessionObj        = $adoptedObj
            SessionsOutput    = $sessRes.Output
        }
    }

    if ($blockingNamedGpus.Count -gt 0) {
        $desc = ($blockingNamedGpus | ForEach-Object { "[{0}] {1} ({2})" -f $_.Name, $_.Endpoint, $_.Hardware }) -join "; "
        throw ("检测到账号下存在其他活跃命名显卡实例：{0}。直接抢卡会触发 412 冲突或双倍扣点；请先运行 stop-colab-llm.ps1，或在确认可释放后传 -CleanAllZombies。" -f $desc)
    }

    if ($cleanedCount -gt 0) {
        Start-Sleep -Seconds 2
    }

    $postSess = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 2 -ColabExe $ColabExe
    $postUsage = Get-ColabActiveUsageCount -ColabExe $ColabExe
    if ($postUsage.Ok -and $postUsage.ActiveAssignments -gt 0) {
        Start-Sleep -Seconds 3
        $postUsage = Get-ColabActiveUsageCount -ColabExe $ColabExe
    }

    if ($postUsage.Ok -and $postUsage.ActiveAssignments -eq 0) {
        Write-Host ("[PRECHECK_OK] 抢前复核通过：Active assignments: 0（已清理 {0} 个僵尸会话），无 412 冲突风险。" -f $cleanedCount) -ForegroundColor Green
    } elseif ($postUsage.Ok -and $postUsage.ActiveAssignments -gt 0) {
        Write-Host ("[WARN] 清理后 Active assignments 仍为 {0}，可能是云端释放延迟，继续尝试申请并在遇 412 时复查。" -f $postUsage.ActiveAssignments) -ForegroundColor Yellow
    }

    return [PSCustomObject]@{
        Ready             = $false
        Adopted           = $false
        Action            = if ($cleanedCount -gt 0) { "CLEANED_READY" } else { "CLEAN_ALREADY" }
        CleanedCount      = $cleanedCount
        ActiveAssignments = $postUsage.ActiveAssignments
        SessionObj        = $null
        SessionsOutput    = $postSess.Output
    }
}

function Invoke-ColabWebFallback {
    param(
        [string]$Session = "colab-llm",
        [string]$TargetGpu = "G4",
        [int]$WaitSec = 180,
        [int]$PollIntervalSec = 5,
        [string]$ColabUrl = "https://colab.research.google.com/#create=true",
        [string]$ColabExe = $script:ColabDefaultExe
    )

    Write-Host "`n================================================================" -ForegroundColor Yellow
    Write-Host "[WEB_FALLBACK] CLI 连续遇到 503（上游 30s 网关限制），启动 Chrome 网页端兜底！" -ForegroundColor Yellow
    Write-Host ("1. 即将自动打开 {0}（同样走软路由 Colab 代理组）" -f $ColabUrl) -ForegroundColor Cyan
    Write-Host ("2. 请在浏览器点击：代码执行程序 -> 更改运行时类型 -> 选择 {0} -> 保存 -> 点击右上角「连接」" -f $TargetGpu) -ForegroundColor Cyan
    Write-Host ("3. 看到右上角出现「GPU RAM」即可，无需在网页贴任何代码！脚本每 {0}s 自动探测并接管为 [{1}]（最多等待 {2}s，可随时 Ctrl+C/中止任务取消）。" -f $PollIntervalSec, $Session, $WaitSec) -ForegroundColor Cyan
    Write-Host "================================================================" -ForegroundColor Yellow

    $chromeCandidates = @(
        (Join-Path $env:ProgramFiles "Google\Chrome\Application\chrome.exe"),
        (Join-Path ${env:ProgramFiles(x86)} "Google\Chrome\Application\chrome.exe"),
        (Join-Path $env:LOCALAPPDATA "Google\Chrome\Application\chrome.exe")
    )
    $chromeExe = $chromeCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    try {
        if ($chromeExe) {
            Start-Process -FilePath $chromeExe -ArgumentList @($ColabUrl) | Out-Null
            Write-Host ("[WEB_FALLBACK] 已拉起 Chrome 打开 {0}" -f $ColabUrl) -ForegroundColor Green
        } else {
            Start-Process -FilePath $ColabUrl | Out-Null
            Write-Host ("[WEB_FALLBACK] 已使用系统默认浏览器打开 {0}" -f $ColabUrl) -ForegroundColor Green
        }
    } catch {
        Write-Host ("[WARN] 自动打开浏览器失败 ({0})，请手动在 Chrome 打开：{1}" -f $_.Exception.Message, $ColabUrl) -ForegroundColor Yellow
    }

    if ($WaitSec -le 0) {
        return [PSCustomObject]@{ Adopted = $false; Gpu = ""; Endpoint = ""; Reason = "WAIT_DISABLED" }
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $warnedCpu = New-Object System.Collections.Generic.HashSet[string]
    $nextBeatSec = 30

    while ($sw.Elapsed.TotalSeconds -lt $WaitSec) {
        Start-Sleep -Seconds $PollIntervalSec
        $pollRes = Invoke-ColabCliWithRetry -Arguments @("sessions") -MaxAttempts 2 -ColabExe $ColabExe
        if ($pollRes.ExitCode -ne 0) {
            continue
        }

        $items = @(ConvertFrom-ColabSessionsOutput -Output $pollRes.Output)
        $namedGpu = @($items | Where-Object { $_.Name -eq $Session -and $_.IsGpu } | Select-Object -First 1)
        if ($namedGpu.Count -gt 0) {
            Write-Host ("[WEB_FALLBACK_OK] 检测到 [{0}] {1} 实例 ({2}) 已在线，继续自动部署！" -f $Session, $namedGpu[0].Hardware, $namedGpu[0].Endpoint) -ForegroundColor Green
            return [PSCustomObject]@{ Adopted = $true; Gpu = $namedGpu[0].Hardware; Endpoint = $namedGpu[0].Endpoint; Reason = "EXISTING_NAMED" }
        }

        $webGpus = @($items | Where-Object { $_.IsOrphan -and $_.IsGpu })
        if ($webGpus.Count -gt 0) {
            $picked = $webGpus[0]
            Write-Host ("[WEB_FALLBACK] 检测到网页端新连上的 {0} 显卡 ({1})，正在自动绑定为 [{2}]..." -f $picked.Hardware, $picked.Endpoint, $Session) -ForegroundColor Cyan
            $ad = Import-ColabOrphanSession -Session $Session -Endpoint $picked.Endpoint -ColabExe $ColabExe
            if ($ad.Ok) {
                Write-Host ("[WEB_FALLBACK_OK] 已成功接管网页端 {0} 显卡 ({1}) 为 [{2}]，自动接续部署与隧道！" -f $picked.Hardware, $picked.Endpoint, $Session) -ForegroundColor Green
                return [PSCustomObject]@{ Adopted = $true; Gpu = $picked.Hardware; Endpoint = $picked.Endpoint; Reason = "ADOPTED_WEB_GPU" }
            }
            Write-Host ("[WARN] 绑定网页端 GPU 暂未就绪，稍后重试: {0}" -f $ad.Output) -ForegroundColor Yellow
        }

        foreach ($cpuItem in @($items | Where-Object { $_.IsOrphan -and $_.IsCpu })) {
            if ($warnedCpu.Add($cpuItem.Endpoint)) {
                Write-Host ("[提示] 检测到网页端连上的是纯 CPU 运行时 ({0})，请在浏览器「更改运行时类型」切到 {1} -> 保存 -> 重新连接。" -f $cpuItem.Endpoint, $TargetGpu) -ForegroundColor Yellow
            }
        }

        if ($sw.Elapsed.TotalSeconds -ge $nextBeatSec) {
            $rem = [Math]::Max(0, [int]($WaitSec - $sw.Elapsed.TotalSeconds))
            Write-Host ("[{0}] 等待网页端连接 {1}（剩余约 {2}s）..." -f (Get-Date -Format 'HH:mm:ss'), $TargetGpu, $rem) -ForegroundColor Gray
            $nextBeatSec += 30
        }
    }

    return [PSCustomObject]@{ Adopted = $false; Gpu = ""; Endpoint = ""; Reason = "TIMEOUT" }
}
