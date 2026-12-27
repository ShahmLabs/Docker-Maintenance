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
$settings = Join-Path $root 'bridge-settings.json'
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
        Copy-Item -LiteralPath $canonical -Destination $bridge -Force
        Log "RESTORED: source drift (backup drift-$stamp.py)"
    }
    $procs = @(Get-CimInstance Win32_Process | Where-Object { $_.Name -match '^pythonw?\.exe$' -and $_.CommandLine -like "*$bridge*" })
    $ports = @(Get-NetTCPConnection -LocalPort 8719 -State Listen -ErrorAction SilentlyContinue)
    $healthy = $procs.Count -eq 1 -and $ports.Count -eq 1 -and $ports[0].OwningProcess -eq $procs[0].ProcessId
    if ($drift -or -not $healthy) {
        # Never kill a different service that owns 8719.
        if ($ports.Count -gt 0 -and -not ($procs | Where-Object ProcessId -eq $ports[0].OwningProcess)) {
            Log 'ERROR: 8719 owned by a different process. No restart.'
            exit 3
        }
        $exe = 'C:\Program Files\Python313\pythonw.exe'
        if ($procs.Count -gt 0 -and $procs[0].ExecutablePath) { $exe = $procs[0].ExecutablePath }
        if (-not (Test-Path -LiteralPath $exe)) { throw "Python launcher missing: $exe" }
        foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop }
        Start-Sleep -Seconds 2
        $child = Start-Process -FilePath $exe -ArgumentList @('"' + $bridge + '"', '"' + $settings + '"') -WorkingDirectory $root -WindowStyle Hidden -PassThru
        Start-Sleep -Seconds 3
        $newPort = @(Get-NetTCPConnection -LocalPort 8719 -State Listen -ErrorAction SilentlyContinue)
        if ($newPort.Count -ne 1 -or $newPort[0].OwningProcess -ne $child.Id) { throw 'Bridge failed to bind 8719.' }
        Log "PASS: bridge redeployed PID $($child.Id), drift=$drift"
    }
}
catch {
    Log "ERROR: $($_.Exception.Message)"
    exit 1
}
finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
