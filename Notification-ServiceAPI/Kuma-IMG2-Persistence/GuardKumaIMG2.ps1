<#
.SYNOPSIS
Verify the approved Kuma formatter and repair bridge drift.
.DESCRIPTION
Uses Bridge code, approved hash and listener state to produce Verified or restored bridge.
.EXAMPLE
Get-Help .\GuardKumaIMG2.ps1 -Full
.NOTES
Name: GuardKumaIMG2.ps1
Component: Notification-ServiceAPI
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Formatter guard task
Parameters: None
Dependencies: PowerShell, Python and the approved bridge copy
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Bridge code, approved hash and listener state
Outputs: Verified or restored bridge
Logging: guard.log
ExitCodes: See worker output and scheduler result
SideEffects: May save drifted code, replace the bridge and restart its process
Recovery: Compare the bridge and canonical hashes with approved-sha256.txt and inspect guard.log
#>
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Maintenance\Notification-ServiceAPI'
$bridge = Join-Path $root 'serviceapi_bridge.py'
$dir = Join-Path $root 'Kuma-IMG2-Persistence'
$canonical = Join-Path $dir 'serviceapi_bridge.IMG2.py'
$hashFile = Join-Path $dir 'approved-sha256.txt'
$log = Join-Path $dir 'guard.log'
function Log([string]$m) {
    Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) $m" -Encoding utf8
}
$mutex = [Threading.Mutex]::new($false, 'Local\KumaIMG2FormatterGuard')
if (-not $mutex.WaitOne(0)) { exit 0 }
try {
    $approved = (Get-Content -LiteralPath $hashFile -Raw).Trim()
    $canonicalHash = (Get-FileHash -LiteralPath $canonical -Algorithm SHA256).Hash
    if ($canonicalHash -ne $approved) { Log 'ERROR: approved baseline changed. No action.'; exit 2 }
    $currentHash = if (Test-Path -LiteralPath $bridge) { (Get-FileHash -LiteralPath $bridge -Algorithm SHA256).Hash } else { '' }
    $pending = Join-Path $dir 'bridge-reload.pending'
    $drift = $currentHash -ne $approved
    if ($drift) {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        if (Test-Path -LiteralPath $bridge) { Copy-Item -LiteralPath $bridge -Destination (Join-Path $dir "drift-$stamp.py") }
        $py = 'C:\Program Files\Python313\python.exe'
        if (-not (Test-Path -LiteralPath $py)) {
            $py = (Get-Command python.exe -ErrorAction Stop).Source
        }
        & $py -c 'import ast,sys;ast.parse(open(sys.argv[1],encoding="utf-8-sig").read())' $canonical
        if ($LASTEXITCODE -ne 0) { throw 'Baseline Python syntax invalid.' }
        [void](New-Item -ItemType File -Path $pending -Force)
        Copy-Item -LiteralPath $canonical -Destination $bridge -Force
        if ((Get-FileHash -LiteralPath $bridge -Algorithm SHA256).Hash -ne $approved) { throw 'Bridge repair failed verification.' }
        Log "RESTORED: source drift (backup drift-$stamp.py)"
    }
    # HLV owns availability and retries. Only a verified repair needs a process handoff.
    if (!(Test-Path -LiteralPath $pending -PathType Leaf)) { exit 0 }
    $native = Join-Path $root 'Alerts.Bridge.exe'
    $bridgeProcess = {
        Get-CimInstance Win32_Process -Filter "Name='Alerts.Bridge.exe' OR Name='pythonw.exe' OR Name='python.exe'" |
            Where-Object { $_.ExecutablePath -eq $native -or
                ($_.ExecutablePath -in @('C:\Program Files\Python313\pythonw.exe','C:\Program Files\Python313\python.exe') -and
                 $_.CommandLine -like "*`"$bridge`"*") }
    }
    $procs = @(& $bridgeProcess)
    $ports = @(Get-NetTCPConnection -LocalPort 8719 -State Listen -ErrorAction SilentlyContinue)
    if (!$ports.Count -and !$procs.Count) {
        Remove-Item -LiteralPath $pending
        exit 0
    }
    if ($ports.Count -ne 1 -or $procs.Count -ne 1 -or $ports[0].OwningProcess -ne $procs[0].ProcessId) {
        Log 'ERROR: bridge ownership uncertain. No restart.'
        exit 3
    }
    if ($procs[0].CreationDate -gt (Get-Item -LiteralPath $pending).LastWriteTime) {
        Remove-Item -LiteralPath $pending
        exit 0
    }
    $task = Get-ScheduledTask -TaskPath '\HomeLab\Monitoring\Notifications\' -TaskName RunServiceBridge
    if (!$task.Settings.Enabled -or $task.Principal.RunLevel -ne 'Limited' -or $task.State -ne 'Ready') {
        throw 'Limited bridge task unavailable. No restart.'
    }
    Stop-Process -Id $procs[0].ProcessId -Force -ErrorAction Stop
    Start-ScheduledTask -InputObject $task
    for ($attempt=0; $attempt -lt 12; $attempt++) {
        Start-Sleep -Seconds 1
        $procs = @(& $bridgeProcess)
        $ports = @(Get-NetTCPConnection -LocalPort 8719 -State Listen -ErrorAction SilentlyContinue)
        if ($ports.Count -eq 1 -and $procs.Count -eq 1 -and $ports[0].OwningProcess -eq $procs[0].ProcessId) {
            Remove-Item -LiteralPath $pending
            Log "PASS: repaired bridge running as PID $($procs[0].ProcessId)"
            exit 0
        }
    }
    throw 'Bridge failed to bind 8719 after repair.'
}
catch {
    Log "ERROR: $($_.Exception.Message)"
    exit 1
}
finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
