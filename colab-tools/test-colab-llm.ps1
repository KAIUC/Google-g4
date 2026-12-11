param(
    [int]$Port = 8080,
    [string]$Model = "",
    [int]$MaxTokens = 768,
    [switch]$SkipChat,
    [switch]$SkipToolCall
)

$ErrorActionPreference = "Stop"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

Initialize-ColabProxyEnv

$base = "http://127.0.0.1:$Port/v1"
$effectiveMaxTokens = [Math]::Max($MaxTokens, 512)

function Invoke-LocalChatJson {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url,
        [Parameter(Mandatory = $true)]
        [string]$PayloadJson,
        [int]$TimeoutSec = 120,
        [string]$Tag = "req"
    )

    $tmpFile = Join-Path $env:TEMP ("colab_test_{0}_{1}.json" -f $Tag, [guid]::NewGuid().ToString("N"))
    try {
        Write-Utf8NoBomFile -Path $tmpFile -Content $PayloadJson
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $prevEap = $ErrorActionPreference
        $rawLines = @()
        $ec = 1
        try {
            $ErrorActionPreference = "Continue"
            $rawOut = & curl.exe --noproxy '*' -sS --max-time $TimeoutSec `
                -H "Content-Type: application/json" `
                -H "Authorization: Bearer sk-local" `
                --data-binary "@$tmpFile" `
                -w '\n__HTTP_STATUS__:%{http_code}' `
                $Url 2>&1
            $ec = $LASTEXITCODE
            $rawLines = @($rawOut | ForEach-Object { $_.ToString() })
        } finally {
            $ErrorActionPreference = $prevEap
        }
        $sw.Stop()

        $fullText = $rawLines -join "`n"
        $statusCode = 0
        $body = $fullText
        if ($fullText -match '(?s)^(.*?)\r?\n?__HTTP_STATUS__:(\d{3})\s*$') {
            $body = $Matches[1].Trim()
            $statusCode = [int]$Matches[2]
        }

        if ($ec -ne 0) {
            throw ("curl 请求失败 (exit={0}, url={1}): {2}" -f $ec, $Url, $fullText.Trim())
        }
        if ($statusCode -lt 200 -or $statusCode -ge 300) {
            throw ("HTTP 状态码异常 ({0}, url={1}): {2}" -f $statusCode, $Url, $body)
        }
        if (-not $body) {
            throw ("接口返回空响应 (HTTP {0}, url={1})" -f $statusCode, $Url)
        }

        try {
            $parsed = $body | ConvertFrom-Json
        } catch {
            throw ("响应不是合法 JSON (HTTP {0}): {1}" -f $statusCode, $body)
        }

        if ($null -ne $parsed.PSObject.Properties['error'] -and $null -ne $parsed.error) {
            $errJson = $parsed.error | ConvertTo-Json -Depth 6 -Compress
            throw ("接口返回 JSON error (HTTP {0}): {1}" -f $statusCode, $errJson)
        }

        return [PSCustomObject]@{
            StatusCode  = $statusCode
            Body        = $body
            Json        = $parsed
            ElapsedSec  = $sw.Elapsed.TotalSeconds
            ElapsedMs   = $sw.Elapsed.TotalMilliseconds
        }
    } finally {
        Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "=== 1. 检查 $base/models ===" -ForegroundColor Cyan
$modelsProbe = Test-ColabHttpEndpoint -Port $Port -Path "/v1/models" -TimeoutSec 8
if (-not $modelsProbe.Ok) {
    throw ("检查 $base/models 失败: status={0}, err={1}, body={2}" -f $modelsProbe.StatusCode, $modelsProbe.Error, $modelsProbe.Body)
}
Write-Host $modelsProbe.Body

$modelsObj = $modelsProbe.Body | ConvertFrom-Json
if ($null -ne $modelsObj.PSObject.Properties['error'] -and $null -ne $modelsObj.error) {
    throw ("/v1/models 返回 JSON error: {0}" -f ($modelsObj.error | ConvertTo-Json -Depth 6 -Compress))
}

$modelList = @()
if ($modelsObj.data) { $modelList = @($modelsObj.data) }
if ($modelList.Count -eq 0) {
    throw "$base/models 返回的模型列表为空。"
}

if ([string]::IsNullOrWhiteSpace($Model) -or -not ($modelList | Where-Object { $_.id -eq $Model })) {
    $Model = $modelList[0].id
    Write-Host "[info] 自动选择当前活跃模型: $Model (port=$Port)" -ForegroundColor Yellow
}

if ($SkipChat) {
    Write-Host "MODELS_CHECK_OK port=$Port model=$Model" -ForegroundColor Green
    exit 0
}

if (-not $SkipChat) {
    Write-Host "`n=== 2. 实测 TTFT 与 Decode tok/s ($Model, max_tokens=$effectiveMaxTokens) ===" -ForegroundColor Cyan
    $promptText = "Write a concise Python function xor_decrypt(data: bytes, key: bytes) -> bytes and print one example hex output."
    $chatPayload = @{
        model       = $Model
        max_tokens  = $effectiveMaxTokens
        temperature = 0.2
        messages    = @(
            @{ role = "user"; content = $promptText }
        )
    } | ConvertTo-Json -Depth 6

    $chatRes = Invoke-LocalChatJson -Url "$base/chat/completions" -PayloadJson $chatPayload -TimeoutSec 120 -Tag "chat"
    $chatObj = $chatRes.Json
    $timings = if ($chatObj.PSObject.Properties['timings']) { $chatObj.timings } else { $null }
    $usage = if ($chatObj.PSObject.Properties['usage']) { $chatObj.usage } else { $null }

    if ($null -ne $timings -and $null -ne $timings.predicted_per_second) {
        Write-Host ("TTFT: {0:N1} ms (Prompt: {1:N1} tok/s) | Decode: {2:N1} tok/s | Wall: {3:N2}s" -f `
            $timings.prompt_ms, $timings.prompt_per_second, $timings.predicted_per_second, $chatRes.ElapsedSec) -ForegroundColor Green
    } else {
        # 无 timings 字段时（如 Infernix），补充一次 1-token 探测精确测量 TTFT
        $ttftPayload = @{
            model       = $Model
            max_tokens  = 1
            temperature = 0.0
            messages    = @(
                @{ role = "user"; content = $promptText }
            )
        } | ConvertTo-Json -Depth 6
        $ttftRes = Invoke-LocalChatJson -Url "$base/chat/completions" -PayloadJson $ttftPayload -TimeoutSec 60 -Tag "ttft"
        $ttftMs = $ttftRes.ElapsedMs
        $compTok = if ($usage -and $usage.completion_tokens) { [double]$usage.completion_tokens } else { 0.0 }
        $decodeSec = $chatRes.ElapsedSec - $ttftRes.ElapsedSec
        $decodeTps = if ($compTok -gt 1 -and $decodeSec -gt 0.01) {
            ($compTok - 1.0) / $decodeSec
        } elseif ($chatRes.ElapsedSec -gt 0) {
            $compTok / $chatRes.ElapsedSec
        } else {
            0.0
        }
        Write-Host ("TTFT: {0:N1} ms | Completion: {1:N0} tok | Decode: {2:N1} tok/s | Wall: {3:N2}s" -f `
            $ttftMs, $compTok, $decodeTps, $chatRes.ElapsedSec) -ForegroundColor Green
    }
}

if (-not $SkipToolCall) {
    Write-Host "`n=== 3. 校验 OpenAI Tool Calling (max_tokens=$effectiveMaxTokens) ===" -ForegroundColor Cyan
    $toolPayload = @{
        model       = $Model
        max_tokens  = $effectiveMaxTokens
        temperature = 0.0
        messages    = @(
            @{ role = "user"; content = "Read the file main.c using the read_file tool." }
        )
        tools       = @(
            @{
                type     = "function"
                function = @{
                    name        = "read_file"
                    description = "Read a local source file"
                    parameters  = @{
                        type       = "object"
                        properties = @{
                            path = @{ type = "string"; description = "File path" }
                        }
                        required   = @("path")
                    }
                }
            }
        )
        tool_choice = "auto"
    } | ConvertTo-Json -Depth 10

    $toolRes = Invoke-LocalChatJson -Url "$base/chat/completions" -PayloadJson $toolPayload -TimeoutSec 120 -Tag "tool"
    $toolObj = $toolRes.Json
    $choice = if ($toolObj.choices -and $toolObj.choices.Count -gt 0) { $toolObj.choices[0] } else { $null }
    $msg = if ($choice) { $choice.message } else { $null }
    $tc = if ($msg -and $msg.PSObject.Properties['tool_calls'] -and $msg.tool_calls) { @($msg.tool_calls) } else { @() }

    $matchedCall = $null
    $argsHasMainC = $false
    foreach ($call in $tc) {
        if ($call.function -and $call.function.name -eq "read_file") {
            $matchedCall = $call
            $rawArgs = [string]$call.function.arguments
            try {
                $argObj = $rawArgs | ConvertFrom-Json
                if ($argObj -and $argObj.PSObject.Properties['path'] -and ([string]$argObj.path -match 'main\.c')) {
                    $argsHasMainC = $true
                }
            } catch {
                if ($rawArgs -match 'main\.c') {
                    $argsHasMainC = $true
                }
            }
            break
        }
    }

    if ($null -ne $matchedCall -and $argsHasMainC) {
        Write-Host ("TOOL_CALL_OK port={0} name={1} args={2}" -f $Port, $matchedCall.function.name, $matchedCall.function.arguments) -ForegroundColor Green
    } else {
        Write-Host "TOOL_CALL_FAIL: 未收到包含 main.c 参数的 read_file 结构化 tool_calls。" -ForegroundColor Red
        if ($choice) {
            Write-Host ("finish_reason={0}" -f $choice.finish_reason) -ForegroundColor Yellow
            Write-Host ($msg | ConvertTo-Json -Depth 6)
        }
        throw "OpenAI Tool Calling 校验失败 (port=$Port, model=$Model)"
    }
}
