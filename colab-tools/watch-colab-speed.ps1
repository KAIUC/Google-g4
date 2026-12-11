param(
    [int[]]$Ports = @(8080, 18080),
    [int]$IntervalSec = 5,
    [double]$SpeedThreshold = 150,
    [int]$ContextThreshold = 100000,
    [int]$SlowStreak = 2,
    [int]$TimeoutSec = 4,
    [switch]$Once
)

$ErrorActionPreference = "Continue"
$toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $toolDir "colab-env.ps1")

Initialize-ColabProxyEnv
Set-ColabConsoleTitle -Title "Colab LLM 实时速度与上下文监控"

function Parse-PrometheusMetrics {
    param(
        [AllowEmptyString()]
        [string]$RawText
    )

    $byName = @{}
    if ([string]::IsNullOrWhiteSpace($RawText)) {
        return $byName
    }

    $lines = $RawText -split "`r?`n"
    foreach ($line in $lines) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith("#")) { continue }
        if ($trimmed -match '^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?:\s+\d+)?$') {
            $name = $Matches[1]
            $labels = if ($Matches[2]) { $Matches[2] } else { "" }
            $val = 0.0
            if ([double]::TryParse($Matches[3], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$val)) {
                if (-not [double]::IsNaN($val) -and -not [double]::IsInfinity($val)) {
                    if (-not $byName.ContainsKey($name)) {
                        $byName[$name] = New-Object System.Collections.ArrayList
                    }
                    [void]$byName[$name].Add([PSCustomObject]@{
                        Labels = $labels
                        Value  = $val
                    })
                }
            }
        }
    }
    return $byName
}

function Get-PromMetricSum {
    param(
        [hashtable]$Metrics,
        [string[]]$CandidateNames,
        [string]$LabelRegex = ""
    )

    foreach ($name in $CandidateNames) {
        if (-not $Metrics.ContainsKey($name)) { continue }
        $samples = @($Metrics[$name])
        if (-not [string]::IsNullOrEmpty($LabelRegex)) {
            $samples = @($samples | Where-Object { $_.Labels -match $LabelRegex })
        }
        if ($samples.Count -gt 0) {
            $sum = 0.0
            foreach ($s in $samples) { $sum += [double]$s.Value }
            return $sum
        }
    }
    return $null
}

function Get-ModelInfoFromEndpoint {
    param(
        [int]$Port,
        [int]$TimeoutSec = 4
    )

    $res = Test-ColabHttpEndpoint -Port $Port -Path "/v1/models" -TimeoutSec $TimeoutSec
    if (-not $res.Ok) {
        return [PSCustomObject]@{
            Reachable   = $false
            ModelId     = ""
            OwnedBy     = ""
            MaxModelLen = $null
            RawError    = $res.Error
        }
    }

    $modelId = ""
    $ownedBy = ""
    $maxLen = $null
    try {
        $obj = $res.Body | ConvertFrom-Json
        if ($obj.data) {
            $arr = @($obj.data)
            if ($arr.Count -gt 0) {
                $first = $arr[0]
                if ($first.PSObject.Properties['id']) { $modelId = [string]$first.id }
                if ($first.PSObject.Properties['owned_by']) { $ownedBy = [string]$first.owned_by }
                if ($first.PSObject.Properties['max_model_len'] -and $null -ne $first.max_model_len) {
                    $maxLen = [int]$first.max_model_len
                } elseif ($first.PSObject.Properties['meta'] -and $first.meta -and $first.meta.PSObject.Properties['n_ctx']) {
                    $maxLen = [int]$first.meta.n_ctx
                }
            }
        }
    } catch {
        # 模型列表解析失败时降级为空，由 /metrics 识别引擎类型
    }

    return [PSCustomObject]@{
        Reachable   = $true
        ModelId     = $modelId
        OwnedBy     = $ownedBy
        MaxModelLen = $maxLen
        RawError    = ""
    }
}

function Get-PortSpeedSnapshot {
    param(
        [int]$Port,
        [int]$TimeoutSec,
        [hashtable]$PrevState
    )

    $now = Get-Date
    $modelInfo = Get-ModelInfoFromEndpoint -Port $Port -TimeoutSec $TimeoutSec
    $metricsRes = Test-ColabHttpEndpoint -Port $Port -Path "/metrics" -TimeoutSec $TimeoutSec

    if (-not $modelInfo.Reachable -and -not $metricsRes.Ok) {
        return [PSCustomObject]@{
            Port          = $Port
            Online        = $false
            Engine        = "offline"
            Model         = "-"
            ActiveReqs    = 0
            WaitingReqs   = 0
            DecodeTokSec  = $null
            PrefillTokSec = $null
            ContextTokens = $null
            ContextMax    = $null
            ExtraInfo     = $modelInfo.RawError
        }
    }

    $metrics = @{}
    if ($metricsRes.Ok) {
        $metrics = Parse-PrometheusMetrics -RawText $metricsRes.Body
    }

    $engine = "unknown"
    $ownedLower = $modelInfo.OwnedBy.ToLowerInvariant()
    if ($ownedLower -match 'sglang') {
        $engine = "sglang"
    } elseif ($ownedLower -match 'llama') {
        $engine = "llamacpp"
    } elseif ($ownedLower -match 'infernix') {
        $engine = "infernix"
    }

    if ($engine -eq "unknown" -and $metrics.Count -gt 0) {
        $keys = @($metrics.Keys)
        if (@($keys | Where-Object { $_ -like 'sglang:*' }).Count -gt 0) {
            $engine = "sglang"
        } elseif (@($keys | Where-Object { $_ -like 'llamacpp:*' }).Count -gt 0) {
            $engine = "llamacpp"
        } elseif (@($keys | Where-Object { $_ -like 'infernix_*' }).Count -gt 0) {
            $engine = "infernix"
        }
    }

    $activeReqs = 0
    $waitingReqs = 0
    $decodeSpeed = $null
    $prefillSpeed = $null
    $contextTokens = $null
    $contextMax = $modelInfo.MaxModelLen
    $extraParts = New-Object System.Collections.Generic.List[string]

    if ($engine -eq "sglang") {
        $r = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:num_running_reqs', 'sglang:num_used_reqs', 'sglang:num_running_requests')
        if ($null -ne $r) { $activeReqs = [int][Math]::Round($r) }
        $w = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:num_queue_reqs', 'sglang:num_waiting_reqs')
        if ($null -ne $w) { $waitingReqs = [int][Math]::Round($w) }

        $gTps = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:gen_throughput', 'sglang:decode_throughput')
        if ($null -ne $gTps -and $gTps -gt 0) {
            $decodeSpeed = [double]$gTps
        }

        $genTotal = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:realtime_tokens_total') -LabelRegex 'mode="decode"'
        if ($null -eq $genTotal) {
            $genTotal = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:generation_tokens_total', 'sglang:num_generation_tokens_total')
        }
        $prefillTotal = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:realtime_tokens_total') -LabelRegex 'mode="prefill_compute"'
        if ($null -ne $genTotal) {
            if ($PrevState.ContainsKey($Port)) {
                $prev = $PrevState[$Port]
                $dt = ($now - $prev.Timestamp).TotalSeconds
                if ($dt -gt 0.2) {
                    if ($null -ne $prev.GenTokensTotal) {
                        $dTok = $genTotal - $prev.GenTokensTotal
                        if ($dTok -gt 0 -and ($null -eq $decodeSpeed -or $decodeSpeed -le 0)) {
                            $decodeSpeed = $dTok / $dt
                        }
                    }
                    if ($null -ne $prefillTotal -and $null -ne $prev.PSObject.Properties['PrefillTokensTotal'] -and $null -ne $prev.PrefillTokensTotal) {
                        $dPref = $prefillTotal - $prev.PrefillTokensTotal
                        if ($dPref -gt 0) {
                            $prefillSpeed = $dPref / $dt
                        }
                    }
                }
            }
            $PrevState[$Port] = [PSCustomObject]@{
                Timestamp          = $now
                GenTokensTotal     = $genTotal
                PrefillTokensTotal = $prefillTotal
                DecodeSecTotal     = $null
            }
        }

        $decodeSeqLens = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:decode_sum_seq_lens')
        $usedTok = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:num_used_tokens', 'sglang:kv_used_tokens', 'sglang:kv_cache_used_tokens')
        $evictTok = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:kv_evictable_tokens')
        $nonEvictTok = $null
        if ($null -ne $usedTok) {
            $ev = if ($null -ne $evictTok) { $evictTok } else { 0.0 }
            $nonEvictTok = [Math]::Max(0.0, $usedTok - $ev)
        }
        if ($activeReqs -gt 0) {
            $v1 = if ($null -ne $decodeSeqLens) { $decodeSeqLens } else { 0.0 }
            $v2 = if ($null -ne $nonEvictTok) { $nonEvictTok } else { 0.0 }
            $contextTokens = [int][Math]::Round([Math]::Max($v1, $v2))
        } elseif ($null -ne $nonEvictTok) {
            $contextTokens = [int][Math]::Round($nonEvictTok)
            if ($null -ne $decodeSeqLens -and $decodeSeqLens -gt 0) {
                $extraParts.Add(("last_seq={0}" -f [int][Math]::Round($decodeSeqLens)))
            }
        }

        if ($null -eq $contextMax) {
            $ctxLen = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:context_len')
            if ($null -ne $ctxLen -and $ctxLen -gt 0) { $contextMax = [int][Math]::Round($ctxLen) }
        }

        $tokUsage = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:token_usage', 'sglang:kv_cache_usage')
        if ($null -ne $tokUsage) {
            $pct = if ($tokUsage -le 1.0) { $tokUsage * 100.0 } else { $tokUsage }
            $extraParts.Add(("kv={0:N1}%" -f $pct))
        }
        if ($null -ne $evictTok -and $evictTok -gt 0) {
            $extraParts.Add(("radix={0}" -f [int][Math]::Round($evictTok)))
        }
        $cacheHit = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:cache_hit_rate')
        if ($null -ne $cacheHit) {
            $hpct = if ($cacheHit -le 1.0) { $cacheHit * 100.0 } else { $cacheHit }
            $extraParts.Add(("hit={0:N1}%" -f $hpct))
        }
        $specLen = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:spec_accept_length')
        if ($null -ne $specLen -and $specLen -gt 0) {
            $extraParts.Add(("dflash_len={0:N2}" -f $specLen))
        }
        $specRate = Get-PromMetricSum -Metrics $metrics -CandidateNames @('sglang:spec_accept_rate', 'sglang:spec_decode_accept_rate')
        if ($null -ne $specRate) {
            $spct = if ($specRate -le 1.0) { $specRate * 100.0 } else { $specRate }
            $extraParts.Add(("dflash_acc={0:N1}%" -f $spct))
        }
    } elseif ($engine -eq "llamacpp") {
        $r = Get-PromMetricSum -Metrics $metrics -CandidateNames @('llamacpp:requests_processing')
        if ($null -ne $r) { $activeReqs = [int][Math]::Round($r) }
        $w = Get-PromMetricSum -Metrics $metrics -CandidateNames @('llamacpp:requests_deferred')
        if ($null -ne $w) { $waitingReqs = [int][Math]::Round($w) }

        $predTps = Get-PromMetricSum -Metrics $metrics -CandidateNames @('llamacpp:predicted_tokens_seconds')
        if ($null -ne $predTps -and $predTps -gt 0) {
            $decodeSpeed = [double]$predTps
        }
        $promTps = Get-PromMetricSum -Metrics $metrics -CandidateNames @('llamacpp:prompt_tokens_seconds')
        if ($null -ne $promTps -and $promTps -gt 0) {
            $prefillSpeed = [double]$promTps
        }

        $predTotal = Get-PromMetricSum -Metrics $metrics -CandidateNames @('llamacpp:tokens_predicted_total')
        if ($null -ne $predTotal) {
            if ($PrevState.ContainsKey($Port)) {
                $prev = $PrevState[$Port]
                $dt = ($now - $prev.Timestamp).TotalSeconds
                if ($dt -gt 0.2 -and $null -ne $prev.GenTokensTotal) {
                    $dTok = $predTotal - $prev.GenTokensTotal
                    if ($dTok -gt 0 -and ($null -eq $decodeSpeed -or $decodeSpeed -le 0)) {
                        $decodeSpeed = $dTok / $dt
                    }
                }
            }
            $PrevState[$Port] = [PSCustomObject]@{
                Timestamp      = $now
                GenTokensTotal = $predTotal
                DecodeSecTotal = $null
            }
        }

        $slotsRes = Test-ColabHttpEndpoint -Port $Port -Path "/slots" -TimeoutSec $TimeoutSec
        if ($slotsRes.Ok) {
            try {
                $slots = @($slotsRes.Body | ConvertFrom-Json)
                $busySlots = @($slots | Where-Object { $_.is_processing -eq $true })
                if ($busySlots.Count -gt $activeReqs) { $activeReqs = $busySlots.Count }

                $maxSlotCtx = 0
                $scanSlots = if ($busySlots.Count -gt 0) { $busySlots } else { $slots }
                foreach ($s in $scanSlots) {
                    if ($null -eq $contextMax -and $s.PSObject.Properties['n_ctx'] -and $s.n_ctx) {
                        $contextMax = [int]$s.n_ctx
                    }
                    $nPrompt = if ($s.PSObject.Properties['n_prompt_tokens']) { [int]$s.n_prompt_tokens } else { 0 }
                    $nDecoded = 0
                    if ($s.PSObject.Properties['next_token'] -and $s.next_token) {
                        $nt = @($s.next_token)
                        if ($nt.Count -gt 0 -and $nt[0].PSObject.Properties['n_decoded']) {
                            $nDecoded = [int]$nt[0].n_decoded
                        }
                    }
                    $slotTotal = $nPrompt + $nDecoded
                    if ($slotTotal -gt $maxSlotCtx) { $maxSlotCtx = $slotTotal }
                }
                if ($busySlots.Count -gt 0 -and $maxSlotCtx -gt 0) {
                    $contextTokens = $maxSlotCtx
                } elseif ($maxSlotCtx -gt 0) {
                    $extraParts.Add(("last_slot={0}" -f $maxSlotCtx))
                }
                if ($busySlots.Count -ge 2) {
                    $extraParts.Add(("busy_slots={0}" -f $busySlots.Count))
                }
            } catch {
                $extraParts.Add("slots_parse_err")
            }
        }
    } elseif ($engine -eq "infernix") {
        $r = Get-PromMetricSum -Metrics $metrics -CandidateNames @('infernix_requests_running')
        if ($null -ne $r) { $activeReqs = [int][Math]::Round($r) }
        $w = Get-PromMetricSum -Metrics $metrics -CandidateNames @('infernix_requests_waiting')
        if ($null -ne $w) { $waitingReqs = [int][Math]::Round($w) }

        $decTok = Get-PromMetricSum -Metrics $metrics -CandidateNames @('infernix_decode_tokens_total', 'infernix_generation_tokens_total')
        $decSec = Get-PromMetricSum -Metrics $metrics -CandidateNames @('infernix_execution_seconds_total') -LabelRegex 'kind="decode"'
        if ($null -ne $decTok) {
            if ($PrevState.ContainsKey($Port)) {
                $prev = $PrevState[$Port]
                $dt = ($now - $prev.Timestamp).TotalSeconds
                if ($dt -gt 0.2 -and $null -ne $prev.GenTokensTotal) {
                    $dTok = $decTok - $prev.GenTokensTotal
                    $dExec = if ($null -ne $decSec -and $null -ne $prev.DecodeSecTotal) { $decSec - $prev.DecodeSecTotal } else { 0.0 }
                    if ($dTok -gt 0) {
                        $decodeSpeed = if ($dExec -gt 0.05) { $dTok / $dExec } else { $dTok / $dt }
                    }
                }
            }
            if ($null -eq $decodeSpeed -and $activeReqs -gt 0 -and $null -ne $decSec -and $decSec -gt 0.05) {
                $decodeSpeed = $decTok / $decSec
            }
            $PrevState[$Port] = [PSCustomObject]@{
                Timestamp      = $now
                GenTokensTotal = $decTok
                DecodeSecTotal = $decSec
            }
        }

        $usedPages = Get-PromMetricSum -Metrics $metrics -CandidateNames @('infernix_device_kv_used_pages')
        $capPages = Get-PromMetricSum -Metrics $metrics -CandidateNames @('infernix_device_kv_capacity_pages')
        if ($null -ne $usedPages -and $null -ne $capPages -and $capPages -gt 0) {
            $extraParts.Add(("kv_pages={0}/{1}" -f [int]$usedPages, [int]$capPages))
        }
        $maxCtx = Get-PromMetricSum -Metrics $metrics -CandidateNames @('infernix_max_context_tokens')
        if ($null -ne $maxCtx -and $null -eq $contextMax) { $contextMax = [int]$maxCtx }

        if ($activeReqs -gt 0) {
            $slotsRes = Test-ColabHttpEndpoint -Port $Port -Path "/slots" -TimeoutSec $TimeoutSec
            if ($slotsRes.Ok -and $slotsRes.Body) {
                try {
                    $slotsRaw = $slotsRes.Body | ConvertFrom-Json
                    $slots = @($slotsRaw)
                    $busySlots = @($slots | Where-Object { $_.is_processing -eq $true })
                    $maxSlotCtx = 0
                    $maxSlotTps = $null
                    foreach ($s in $busySlots) {
                        $inf = if ($s.PSObject.Properties['infernix'] -and $s.infernix) { $s.infernix } else { $null }
                        $nCache = if ($inf -and $inf.PSObject.Properties['cached_tokens'] -and $null -ne $inf.cached_tokens) { [int]$inf.cached_tokens } else { 0 }
                        $nProc = if ($inf -and $inf.PSObject.Properties['computed_prompt_tokens'] -and $null -ne $inf.computed_prompt_tokens) { [int]$inf.computed_prompt_tokens } else { 0 }
                        $nPrompt = if ($inf -and $inf.PSObject.Properties['prompt_tokens'] -and $null -ne $inf.prompt_tokens) {
                            [int]$inf.prompt_tokens
                        } elseif ($inf -and ($nCache -gt 0 -or $nProc -gt 0)) {
                            $nCache + $nProc
                        } elseif ($s.PSObject.Properties['n_prompt_tokens'] -and $null -ne $s.n_prompt_tokens) {
                            [int]$s.n_prompt_tokens
                        } else { 0 }
                        $nDecoded = if ($inf -and $inf.PSObject.Properties['output_tokens'] -and $null -ne $inf.output_tokens) {
                            [int]$inf.output_tokens
                        } elseif ($s.PSObject.Properties['next_token'] -and $s.next_token) {
                            $nt = @($s.next_token)
                            if ($nt.Count -gt 0 -and $nt[0].PSObject.Properties['n_decoded']) { [int]$nt[0].n_decoded } else { 0 }
                        } else { 0 }
                        $slotTotal = $nPrompt + $nDecoded
                        if ($slotTotal -gt $maxSlotCtx) { $maxSlotCtx = $slotTotal }
                        if ($inf -and $inf.PSObject.Properties['decode_tps'] -and $null -ne $inf.decode_tps -and [double]$inf.decode_tps -gt 0) {
                            $tVal = [double]$inf.decode_tps
                            if ($null -eq $maxSlotTps -or $tVal -gt $maxSlotTps) { $maxSlotTps = $tVal }
                        }
                    }
                    if ($maxSlotCtx -gt 0) { $contextTokens = $maxSlotCtx }
                    if ($null -eq $decodeSpeed -and $null -ne $maxSlotTps) { $decodeSpeed = $maxSlotTps }
                    if ($busySlots.Count -ge 2) { $extraParts.Add(("busy_slots={0}" -f $busySlots.Count)) }
                } catch {
                    $extraParts.Add("slots_parse_err")
                }
            }
        }
    }

    return [PSCustomObject]@{
        Port          = $Port
        Online        = $true
        Engine        = $engine
        Model         = if ($modelInfo.ModelId) { $modelInfo.ModelId } else { "-" }
        ActiveReqs    = $activeReqs
        WaitingReqs   = $waitingReqs
        DecodeTokSec  = $decodeSpeed
        PrefillTokSec = $prefillSpeed
        ContextTokens = $contextTokens
        ContextMax    = $contextMax
        ExtraInfo     = ($extraParts -join ", ")
    }
}

$effectiveStreak = if ($Once) { 1 } else { [Math]::Max($SlowStreak, 1) }
$prevState = @{}
$slowStreaks = @{}

Write-Host ("=== Colab LLM 实时速度/上下文监控 (SpeedThreshold={0} tok/s, ContextThreshold={1} tok, Streak={2}) ===" -f $SpeedThreshold, $ContextThreshold, $effectiveStreak) -ForegroundColor Cyan

while ($true) {
    $ts = Get-Date -Format "HH:mm:ss"
    $slowAlerts = New-Object System.Collections.Generic.List[string]

    foreach ($port in $Ports) {
        $snap = Get-PortSpeedSnapshot -Port $port -TimeoutSec $TimeoutSec -PrevState $prevState
        if (-not $snap.Online) {
            $slowStreaks[$port] = 0
            Write-Host ("[{0}] :{1,-5} OFFLINE  | {2}" -f $ts, $port, $snap.ExtraInfo) -ForegroundColor DarkGray
            continue
        }

        $isActive = ($snap.ActiveReqs -gt 0)
        $speedStr = if ($null -ne $snap.DecodeTokSec) { "{0:N1} tok/s" -f $snap.DecodeTokSec } else { "-" }
        $ctxStr = if ($null -ne $snap.ContextTokens) {
            if ($null -ne $snap.ContextMax) { "{0}/{1} tok" -f $snap.ContextTokens, $snap.ContextMax }
            else { "{0} tok" -f $snap.ContextTokens }
        } elseif ($null -ne $snap.ContextMax) {
            "-/{0} tok" -f $snap.ContextMax
        } else {
            "-"
        }

        $speedLow = ($isActive -and $null -ne $snap.DecodeTokSec -and $snap.DecodeTokSec -gt 0 -and $snap.DecodeTokSec -lt $SpeedThreshold)
        if ($speedLow) {
            $currStreak = if ($slowStreaks.ContainsKey($port)) { [int]$slowStreaks[$port] } else { 0 }
            $slowStreaks[$port] = $currStreak + 1
        } else {
            $slowStreaks[$port] = 0
        }

        $ctxHigh = ($null -ne $snap.ContextTokens -and $snap.ContextTokens -ge $ContextThreshold)
        $speedTriggered = ($slowStreaks[$port] -ge $effectiveStreak)

        $stateLabel = if ($isActive) { "ACTIVE(run=$($snap.ActiveReqs),wait=$($snap.WaitingReqs))" } else { "IDLE(wait=$($snap.WaitingReqs))" }
        $lineColor = "Green"
        if ($speedTriggered -or $ctxHigh) {
            $lineColor = "Yellow"
        } elseif ($isActive) {
            $lineColor = "White"
        }

        $extraSuffix = if ($snap.ExtraInfo) { " | $($snap.ExtraInfo)" } else { "" }
        $prefillSuffix = if ($null -ne $snap.PrefillTokSec) { " | prefill={0:N0} tok/s" -f $snap.PrefillTokSec } else { "" }
        Write-Host ("[{0}] :{1,-5} {2,-8} | {3} | {4} | decode={5} | ctx={6}{7}{8}" -f `
            $ts, $port, $snap.Engine, $snap.Model, $stateLabel, $speedStr, $ctxStr, $prefillSuffix, $extraSuffix) -ForegroundColor $lineColor

        if ($speedTriggered -or $ctxHigh) {
            $reasons = New-Object System.Collections.Generic.List[string]
            if ($speedTriggered) {
                $reasons.Add(("decode={0:N1} tok/s < {1} (连续 {2} 次)" -f $snap.DecodeTokSec, $SpeedThreshold, $slowStreaks[$port]))
            }
            if ($ctxHigh) {
                $reasons.Add(("context={0} tok >= {1}" -f $snap.ContextTokens, $ContextThreshold))
            }
            $slowAlerts.Add(("port={0} ({1}): {2}" -f $port, $snap.Engine, ($reasons -join "; ")))
        }
    }

    if ($slowAlerts.Count -gt 0) {
        Write-Host "[SLOWDOWN] 当前速度/上下文已触发掉速阈值，建议在 OpenCode 中发送 /compact 压缩上下文" -ForegroundColor Red
        foreach ($a in $slowAlerts) {
            Write-Host ("           -> {0}" -f $a) -ForegroundColor Yellow
        }
    }

    if ($Once) { break }
    Start-Sleep -Seconds ([Math]::Max($IntervalSec, 1))
}