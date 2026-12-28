<#
.SYNOPSIS
Check inference and deliver the result to Kuma.
.DESCRIPTION
Uses Inference probe to produce Monitor heartbeat.
.EXAMPLE
Get-Help .\ReportOllamaInference.ps1 -Full
.NOTES
Name: ReportOllamaInference.ps1
Component: Kuma-Collectors
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Scheduled inference check
Parameters: None
Dependencies: PowerShell 7.5, Ollama and Kuma
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Inference probe
Outputs: Monitor heartbeat
Logging: ollama-inference.log
ExitCodes: See worker output and scheduler result
SideEffects: Runs inference and posts monitor status
Recovery: Inspect the worker log and monitor status before retrying
#>
#Requires -Version 7.5
# Independent inference and Kuma delivery recovery. No model preloading or restarts.
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\Kuma-Collectors'
$log=Join-Path $root 'ollama-inference.log'
$tokenFile=Join-Path $root 'ollama-inference-token.dpapi'
$model='qwen3.5:4b-q4_K_M'
$base='http://127.0.0.1:11434'
$clock=[Diagnostics.Stopwatch]::StartNew()
function Write-Log([string]$Message) {
    $line="$(Get-Date -Format o) $Message"
    Write-Host $line
    Add-Content -LiteralPath $log -Value $line -Encoding utf8
}
function Remaining([double]$deadline,[int]$maximum) {
    return [int][math]::Max(0,[math]::Min($maximum,[math]::Floor($deadline-$clock.Elapsed.TotalSeconds)))
}
function Test-Inference([double]$deadline) {
    $up=$false; $routeRestarting=$false; $missingModel=$false; $message='Inference not verified'
    try {
        $seconds=Remaining $deadline 10
        if ($seconds -lt 2) { throw 'Local readiness budget expired' }
        $running=Invoke-RestMethod -Uri "$base/api/ps" -ConnectionTimeoutSeconds $seconds -OperationTimeoutSeconds $seconds -ErrorAction Stop
        $loaded=@($running.models | Where-Object { $_.name -eq $model })
        $missingModel=$loaded.Count -eq 0
        if ($loaded.Count -ne 1) { throw "Model is not loaded: $model" }
        $inferenceLimit=if ($loaded[0].device -cmatch '^Vulkan[0-9]+$') { 120 } else { 90 }
        Write-Log "MODEL: $model is loaded"
        $body=@{model=$model;prompt='Reply OK';stream=$false;think=$false;keep_alive=-1;options=@{num_predict=1}} | ConvertTo-Json -Depth 8
        $seconds=Remaining $deadline $inferenceLimit
        if ($seconds -lt 2) { throw 'Local inference budget expired' }
        $timer=[Diagnostics.Stopwatch]::StartNew()
        $response=Invoke-RestMethod -Uri "$base/api/generate" -Method Post -ContentType 'application/json' -Body $body -ConnectionTimeoutSeconds $seconds -OperationTimeoutSeconds $seconds -ErrorAction Stop
        $timer.Stop()
        $elapsed=[math]::Round($timer.Elapsed.TotalSeconds,2)
        $tokens=[int]$response.eval_count
        Write-Log "RESULT: done=$($response.done), reason=$($response.done_reason), tokens=$tokens, duration=${elapsed}s"
        $up=($response.done -eq $true -and ($tokens -gt 0 -or -not [string]::IsNullOrWhiteSpace([string]$response.response)))
        $message=if ($up) { "Inference OK: model=$model, tokens=$tokens, duration=${elapsed}s" } else { "Inference failed: done=$($response.done), reason=$($response.done_reason), tokens=$tokens" }
    } catch {
        $message="Inference failed: $($_.Exception.Message)"
        $up=$false
        # A 4B context switch can briefly remove the gateway route.
        $routeRestarting = $_.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException] -and [int]$_.Exception.Response.StatusCode -in 502,503
    }
    return [pscustomobject]@{Up=$up;Message=$message;MissingModel=$missingModel;RouteRestarting=$routeRestarting}
}
function Send-Push([bool]$up,[string]$message,[double]$deadline) {
    $secure=$null; $token=$null; $url=$null
    $status=if ($up) {'up'} else {'down'}
    try {
        $seconds=Remaining $deadline 15
        if ($seconds -lt 2) { throw 'Delivery budget expired' }
        if (-not (Test-Path -LiteralPath $tokenFile)) { throw 'Encrypted token file missing' }
        $secure=(Get-Content -LiteralPath $tokenFile -Raw).Trim() | ConvertTo-SecureString -ErrorAction Stop
        $token=[Net.NetworkCredential]::new('', $secure).Password
        if ([string]::IsNullOrWhiteSpace($token)) { throw 'Empty token' }
        $url='http://127.0.0.1:4301/api/push/{0}?status={1}&msg={2}' -f $token,$status,[Uri]::EscapeDataString($message)
        $reply=Invoke-RestMethod -Uri $url -ConnectionTimeoutSeconds $seconds -OperationTimeoutSeconds $seconds -ErrorAction Stop
        if ($reply.ok -ne $true) { throw 'Kuma rejected push' }
        Write-Log "KUMA PUSH SUCCESS: $status"
        return $true
    } catch {
        # Exception text may include the request URL, which contains the encrypted-at-rest token.
        Write-Log "KUMA PUSH FAILED: $status delivery unavailable or rejected; local checks continue"
        return $false
    } finally { if ($secure) {$secure.Dispose()}; $token=$null; $url=$null }
}
function Get-RecoveryDeadline { return [math]::Min(275.0,($clock.Elapsed.TotalSeconds+240.0)) }
function Wait-RecoveryTick([double]$deadline) {
    $seconds=Remaining $deadline 10
    if ($seconds -lt 2) {return $false}
    Start-Sleep -Seconds $seconds
    return ((Remaining $deadline 10) -ge 2)
}
function Get-AwacProbeState {
    $python='C:\Program Files\HomeLab\AWAC\Runtime\Scripts\python.exe'
    $query=@"
import json, sys
sys.path.insert(0, r'C:\Program Files\HomeLab\AWAC\Controller')
from win_pipe import client
def read(pipe, action):
    try:
        reply = client(pipe, {'action': action}, timeout=2)
    except (OSError, TimeoutError):
        return {}
    return reply['result'] if reply.get('ok') is True else {}
controller = read('AWAC-Production', 'status')
gateway = read('AWAC-Production', 'native-storage-status').get('gateway', {})
telemetry = read('AWAC-Telemetry', 'telemetry') if not controller or not gateway else {}
print(json.dumps({'controller': controller, 'gateway': gateway, 'Transition': telemetry.get('Transition')}))
"@
    try {
        $raw=& $python -I -B -c $query 2>$null
        if ($LASTEXITCODE -ne 0) { return }
        return $raw | ConvertFrom-Json -ErrorAction Stop
    } catch { return }
}
function Get-AwacProbeDeferral {
    $status=Get-AwacProbeState
    $controller=$status.controller
    if ($controller.mode -cin @('maintenance','training') -or
        $controller.target -cin @('normal','maintenance','training') -or
        $status.Transition -cmatch '^(?:Committed (?:maintenance|training)|(?:normal|maintenance|training) -> (?:normal|maintenance|training))$') {
        return 'AWAC maintenance or mode transition is active'
    }
    $gateway=$status.gateway
    if ($gateway.admitting -isnot [bool] -or $null -eq $gateway.active) { return }
    if (-not $gateway.admitting) { return 'AWAC ingress is fenced' }
    if ($gateway.active -gt 0) { return 'AWAC is already serving inference' }
}
function Send-BusyHeartbeat {
    # Only a real successful probe can clear a recorded inference failure.
    $lastProbe = Select-String -LiteralPath $log -Pattern 'STATUS: (up|down) \||PASS: Inference recovered' |
        Select-Object -Last 1
    if (-not $lastProbe -or $lastProbe.Line -match 'STATUS: down') {
        Write-Log 'DEFER: AWAC busy; waiting for a successful inference probe'
        return 0
    }
    try {
        $running = Invoke-RestMethod -Uri "$base/api/ps" -ConnectionTimeoutSeconds 5 -OperationTimeoutSeconds 5 -ErrorAction Stop
        if (-not $running.models) { throw 'No active model reported' }
    } catch {
        Write-Log "BUSY HEARTBEAT SKIPPED: Ollama status could not be verified: $($_.Exception.Message)"
        return 1
    }
    $message = 'AWAC busy: serving inference; synthetic probe deferred'
    Write-Log "HEARTBEAT: $message"
    if (Send-Push $true $message ($clock.Elapsed.TotalSeconds + 15)) { return 0 }
    return 1
}
function Invoke-InferenceCycle {
    Write-Log 'START: Ollama inference readiness check'
    $defer=Get-AwacProbeDeferral
    $busyDeadline=55.0
    while ($defer -ceq 'AWAC is already serving inference' -and (Wait-RecoveryTick $busyDeadline)) {
        $defer=Get-AwacProbeDeferral
    }
    if ($defer -ceq 'AWAC is already serving inference') { return (Send-BusyHeartbeat) }
    if ($defer) { Write-Log "DEFER: $defer"; return 0 }
    # The controller can leave Maintenance before native 4B publishes its route.
    $first=Test-Inference 165
    if ($first.MissingModel -or $first.RouteRestarting) {
        $startupDeadline=[math]::Min(150.0,($clock.Elapsed.TotalSeconds+120.0))
        Write-Log 'WARMUP: waiting for the native 4B route before reporting missing residency'
        while ($first.MissingModel -or $first.RouteRestarting) {
            $defer=Get-AwacProbeDeferral
            if ($defer -and $defer -cne 'AWAC is already serving inference') { Write-Log "DEFER: $defer"; return 0 }
            if (-not (Wait-RecoveryTick $startupDeadline)) { break }
            if ($defer -ceq 'AWAC is already serving inference') { continue }
            $first=Test-Inference 165
        }
    }
    if (-not $first.Up) {
        $defer=Get-AwacProbeDeferral
        if ($first.MissingModel -and $defer -ceq 'AWAC is already serving inference') { return (Send-BusyHeartbeat) }
        if ($defer -cin @('AWAC ingress is fenced','AWAC maintenance or mode transition is active')) {
            Write-Log "DEFER: $defer"
            return 0
        }
    }
    $status=if ($first.Up) {'up'} else {'down'}
    Write-Log "STATUS: $status | $($first.Message)"
    $pushDeadline=[math]::Max(50,[math]::Min(180,($clock.Elapsed.TotalSeconds+15)))
    $ack=Send-Push $first.Up $first.Message $pushDeadline
    if ($first.Up -and $ack) { Write-Log 'PASS: Inference and Kuma push verified'; return 0 }
    $deadline=Get-RecoveryDeadline
    Write-Log 'RECOVERY: local checks every 10s for up to four minutes, independent of DOWN delivery'
    $last=$first
    while (Wait-RecoveryTick $deadline) {
        $defer=Get-AwacProbeDeferral
        if ($defer -ceq 'AWAC is already serving inference') { Write-Log "RECOVERY WAIT: $defer"; continue }
        if ($defer) { Write-Log "RECOVERY DEFER: $defer"; break }
        $last=Test-Inference $deadline
        if (-not $last.Up) { Write-Log "RECOVERY WAIT: $($last.Message)"; continue }
        # No intermediate DOWN pushes. Only a fresh, successful inference authorizes an UP push.
        if (Send-Push $true $last.Message $deadline) { Write-Log 'PASS: Inference recovered and Kuma UP acknowledged'; return 0 }
    }
    Write-Log 'RECOVERY WINDOW EXPIRED: no acknowledged UP; next scheduled check will retry'
    if ($last.Up) {return 1}
    return 2
}
exit (Invoke-InferenceCycle)
