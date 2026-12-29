<#
.SYNOPSIS
Coordinate Docker disk maintenance and restore the previously running services.
.DESCRIPTION
Check competing schedules, pause watchdogs, verify Desktop identity and call the maintenance core.
.PARAMETER DryRun
Check the core without pausing watchdogs or compacting storage.
.EXAMPLE
.\Maintain-Docker.ps1 -DryRun
.NOTES
Name: Maintain-Docker.ps1
Component: Docker
Maintainer: HomeLab
Execution: Elevated PowerShell 7
Trigger: \HomeLab\Docker\Maintenance\CompactVirtualDisk
Dependencies: ScheduledTasks, Docker Desktop and Maintain-Docker.Core.ps1
Permissions: Administrator running as the Docker Desktop user
Inputs: Task state, maintenance windows, model residency and HEVC drain requests
Outputs: Maintenance result and recovery status
Logging: coordination.log
ExitCodes: 0 on success, nonzero on failed checks, maintenance or recovery
SideEffects: Live runs interrupt Docker and can compact its virtual disk
Recovery: Review the coordination log, watchdog state and service health before retrying.
#>
param([switch]$DryRun)

$ErrorActionPreference = 'Stop'

$root = 'D:\Docker\Maintenance\VHDX'
$core = Join-Path $root 'Maintain-Docker.Core.ps1'
$log = Join-Path $root 'coordination.log'
$pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'

$guardNames = @(
    '\HomeLab\Docker\Networking\RecoverNetwork',
    '\HomeLab\Docker\Networking\MaintainSharedNetwork',
    '\HomeLab\Docker\MonitorBoot',
    'Docker Desktop Autostart',
    'Docker Guard Task',
    'Shahm Docker Domain Health',
    'SHAHM Docker Step5 Maintenance'
)

$disabledByUs = [System.Collections.Generic.List[string]]::new()
$exitCode = 1

function Log([string]$Message) {
    $entry = '{0} | {1}' -f (
        Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    ), $Message

    Add-Content -LiteralPath $log -Value $entry
    Write-Host $entry
}

function Get-MaintenanceTaskFolder([string]$Name) {
    if (!$Name.Contains('\')) { return '\' }
    $Name.Substring(0,$Name.LastIndexOf('\')+1)
}

function Test-ExternalDrain {
    (Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json' -ErrorAction Stop) -or
        (Test-Path -LiteralPath 'D:\Docker\Automation\Media-HEVC-Worker\maintenance-drain.request.json' -ErrorAction Stop)
}

function Get-DockerDesktopInstance($Task) {
    $exe='C:\Program Files\Docker\Docker\Docker Desktop.exe'
    if($Task.TaskPath -ne '\' -or $Task.TaskName -ne 'Docker Desktop Autostart' -or
        $Task.State -ne 'Running' -or $Task.Actions.Count -ne 1 -or
        $Task.Actions[0].Execute -ne $exe -or $Task.Actions[0].Arguments -or $Task.Actions[0].WorkingDirectory -or
        $Task.Settings.MultipleInstances -ne 'IgnoreNew' -or $Task.Principal.UserId -ne $env:USERNAME -or
        $Task.Principal.RunLevel -ne 'Limited' -or $Task.Principal.LogonType -ne 'Interactive'){
        throw 'Unexpected Docker autostart definition or state.'
    }
    $scheduler=New-Object -ComObject Schedule.Service
    $scheduler.Connect()
    $instances=$scheduler.GetFolder('\').GetTask($Task.TaskName).GetInstances(0)
    if($instances.Count -ne 1){throw 'Expected one Docker autostart instance.'}
    $instance=$instances.Item(1)
    $hostProcess=Get-Process -Id $instance.EnginePID -ErrorAction Stop
    $signature=Get-AuthenticodeSignature -LiteralPath $exe
    if($instance.State -ne 4 -or $instance.CurrentAction -ne $exe -or $hostProcess.Path -ne $exe -or
        $signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notlike 'CN=Docker Inc, *'){
        throw 'Docker Desktop host could not be verified.'
    }
    "$($instance.InstanceGuid)/$($hostProcess.Id)/$($hostProcess.StartTime.Ticks)"
}

function Get-DockerMaintenanceConflicts {
    $now=Get-Date
    foreach($name in '\HomeLab\Media\HEVC\CoordinateEncoding','\HomeLab\Docker\WUD\CoordinateAutomaticUpdates','\HomeLab\Docker\WUD\CoordinateManagedUpdates',
        '\HomeLab\Media\HEVC\CleanTorrents','\HomeLab\Services\Nextcloud\BackupOriginals','\HomeLab\Services\PhotoPrism\BackupSnapshot'){
        $task=Get-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $name) -TaskName ($name.Split('\')[-1]) -ErrorAction Stop
        if($task.State -eq 'Disabled' -and !$task.Settings.Enabled -and $task.TaskName -in 'BackupOriginals','BackupSnapshot'){continue}
        $next=($task|Get-ScheduledTaskInfo -ErrorAction Stop).NextRunTime
        if($task.State -ne 'Ready' -or !$task.Settings.Enabled -or !$next -or $next -le $now.AddHours(2) -or
            !$task.Triggers.Count -or ($task.Triggers | Where-Object {
                $_.CimClass.CimClassName -ne 'MSFT_TaskDailyTrigger' -or $_.DaysInterval -ne 1 -or
                !$_.Enabled -or $_.EndBoundary -or $_.RandomDelay -or $_.Repetition.Interval
            })){ $name }
    }
}

function Assert-DockerMaintenanceWindow {
    $conflicts=@(Get-DockerMaintenanceConflicts)
    if($conflicts.Count){throw "Maintenance overlap: $($conflicts -join ', ')"}
}

function Get-ActiveWatchdogs {
    @(
        Get-CimInstance Win32_Process -ErrorAction Stop |
        Where-Object {
            $_.Name -match '^(pwsh|powershell|wscript|cscript)\.exe$' -and
            $_.CommandLine -match (
                'Watch-DockerStartup|' +
                'Watch-Docker-Network|' +
                'Ensure-DockerSharedNetwork|' +
                'Start-DockerWatchdogHidden'
            )
        }
    )
}

function Test-DockerReady {
    & docker.exe info --format '{{.ServerVersion}}' 2>$null |
        Out-Null

    return ($LASTEXITCODE -eq 0)
}

function Invoke-V42Recovery {
    param([bool]$RestoreController,[bool]$RestoreModel)

    if(Test-ExternalDrain){throw 'External maintenance drain present; recovery deferred'}
    function Run-VerifiedTask([string]$Name,[int]$Seconds=90){
        $t=Get-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $Name) -TaskName ($Name.Split('\')[-1]) -ErrorAction Stop
        if(-not $t.Settings.Enabled){Log "Recovery skipped (intentionally disabled): $Name";return}
        $before=($t|Get-ScheduledTaskInfo).LastRunTime
        $already=$t.State -in @('Running','Queued')
        if(-not $already){Start-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $Name) -TaskName ($Name.Split('\')[-1]) -ErrorAction Stop}
        $until=[datetime]::UtcNow.AddSeconds($Seconds)
        do{Start-Sleep -Seconds 2;$t=Get-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $Name) -TaskName ($Name.Split('\')[-1]);$i=$t|Get-ScheduledTaskInfo
            if($t.State -notin @('Running','Queued') -and ($already -or $i.LastRunTime -gt $before)){
                if($i.LastTaskResult -ne 0){throw "$Name returned $($i.LastTaskResult)"};Log "Recovery PASS: $Name";return
            }
        }while([datetime]::UtcNow -lt $until)
        throw "Recovery timeout: $Name"
    }
    $fail=[Collections.Generic.List[string]]::new()
    if($RestoreController){try{
        $n='\HomeLab\Applications\AWAC\StartController';$t=Get-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $n) -TaskName ($n.Split('\')[-1])
        if(-not $t.Settings.Enabled){throw 'Previously active AWAC now disabled; not overriding'}
        if($t.State -ne 'Running'){
            if($t.State -ne 'Ready'){throw "AWAC state $($t.State)"}
            if(@(Get-CimInstance Win32_Process|Where-Object {$_.Name -in @('pwsh.exe','python.exe','pythonw.exe') -and $_.CommandLine -match 'Start-AWACController\.ps1|production_host\.py'}).Count){throw 'AWAC processes remain; duplicate start refused'}
            Start-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $n) -TaskName ($n.Split('\')[-1])
        }
        $until=[datetime]::UtcNow.AddSeconds(45);$stable=0
        do{Start-Sleep -Seconds 3;if((Get-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $n) -TaskName ($n.Split('\')[-1])).State -eq 'Running'){$stable++}else{$stable=0};if($stable -ge 3){break}}while([datetime]::UtcNow -lt $until)
        if($stable -lt 3){throw 'AWAC runtime did not stabilize'};Log 'Recovery PASS: AWAC controller running'
    }catch{$fail.Add($_.Exception.Message);Log "Recovery FAIL: $_"}}
    if($RestoreModel -and $fail.Count -eq 0){try{
        if(Test-ExternalDrain){throw 'External drain appeared'}
        Run-VerifiedTask '\HomeLab\AI\Ollama\Monitor4BResidency' 120
        $models=& docker.exe exec ollama ollama ps
        if($LASTEXITCODE -ne 0 -or ($models -join "`n") -notmatch 'qwen3\.5:4b-q4_K_M'){throw 'Previously resident model not restored through guard'}
        Run-VerifiedTask '\HomeLab\AI\Ollama\VerifyInferenceReadiness' 120
    }catch{$fail.Add($_.Exception.Message);Log "Recovery FAIL: $_"}}
    try{Run-VerifiedTask '\HomeLab\Docker\Networking\RecoverNetwork' 90}catch{$fail.Add($_.Exception.Message);Log "Recovery FAIL: $_"}
    try{Run-VerifiedTask '\HomeLab\Monitoring\Kuma\CollectHealth' 90}catch{$fail.Add($_.Exception.Message);Log "Recovery FAIL: $_"}
    if($fail.Count){throw ($fail -join ' | ')}
}

$coreStarted=$false; $restoreController=$false; $restoreModel=$false
try {
    if (-not (Test-Path -LiteralPath $core)) {
        throw 'Core maintenance script is missing.'
    }

    if ($DryRun) {
        Log 'DRY RUN: Watchdog tasks will not be changed.'

        & $pwsh -NoProfile -ExecutionPolicy Bypass `
            -File $core -DryRun

        if ($LASTEXITCODE -ne 0) {
            throw 'Core dry run failed.'
        }

        Log 'DRY RUN PASSED.'
        $exitCode = 0
    }
    else {
        Log '=== COORDINATED MAINTENANCE START ==='

        Assert-DockerMaintenanceWindow
        $desktop=Get-ScheduledTask -TaskName 'Docker Desktop Autostart' -TaskPath '\' -ErrorAction Stop
        $desktopIdentity=Get-DockerDesktopInstance $desktop
        Log 'Waiting for existing watchdog executions after preventing new launches.'

        foreach ($name in $guardNames) {
            $task = Get-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $name) -TaskName ($name.Split('\')[-1]) `
                -ErrorAction SilentlyContinue

            if ($null -eq $task) {
                continue
            }


            if ($task.Settings.Enabled) {
                Disable-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $name) -TaskName ($name.Split('\')[-1]) `
                    -ErrorAction Stop | Out-Null

                $disabledByUs.Add($name)
                Log "Paused: $name"
            }
        }
        $deadline = (Get-Date).AddMinutes(3)
        $stable = 0
        do {
            $active = @(Get-ActiveWatchdogs)
            $busy = @(foreach ($name in $guardNames) {
                $t = Get-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $name) -TaskName ($name.Split('\')[-1]) -ErrorAction SilentlyContinue
                if ($name -eq 'Docker Desktop Autostart') {
                    if ($null -eq $t -or $t.Count -ne 1 -or $t.Settings.Enabled -ne $false -or
                        (Get-DockerDesktopInstance $t) -cne $desktopIdentity) {
                        throw 'Docker autostart was re-enabled or its instance changed.'
                    }
                } elseif ($t -and $t.State -in @('Running','Queued')) { $name }
            })
            if ($active.Count -eq 0 -and $busy.Count -eq 0) { $stable++ } else { $stable = 0 }
            if ($stable -ge 3) { break }
            Write-Progress -Activity 'Waiting for Docker recovery watchdogs' -Status "Processes=$($active.Count); tasks=$($busy -join ', '); stable=$stable/3" -PercentComplete -1
            Start-Sleep -Seconds 2
        } while ((Get-Date) -lt $deadline)
        Write-Progress -Activity 'Waiting for Docker recovery watchdogs' -Completed
        if ($stable -lt 3) {
            throw "Watchdogs did not drain: PIDs=$($active.ProcessId -join ','); tasks=$($busy -join ',')"
        }

        if(Test-ExternalDrain){throw 'External maintenance drain present'}
        $aw=Get-ScheduledTask -TaskPath '\HomeLab\Applications\AWAC\' -TaskName 'StartController' -ErrorAction Stop
        $restoreController=$aw.Settings.Enabled -and $aw.State -eq 'Running'
        if($aw.Settings.Enabled -and -not $restoreController){throw 'AWAC controller unhealthy before maintenance'}
        $resident=& docker.exe exec ollama ollama ps
        if($LASTEXITCODE -ne 0){throw 'Cannot capture pre-maintenance model residency'}
        $restoreModel=$restoreController -and (($resident -join "`n") -match 'qwen3\.5:4b-q4_K_M')
        Assert-DockerMaintenanceWindow
        $coreStarted=$true
        Log 'Recovery tasks paused. Starting core maintenance.'

        & $pwsh -NoProfile -ExecutionPolicy Bypass `
            -File $core

        if ($LASTEXITCODE -ne 0) {
            throw "Core maintenance returned exit code $LASTEXITCODE."
        }

        Log 'Core maintenance completed.'
        $exitCode = 0
    }
}
catch {
    Log "FAILED: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    if (-not $DryRun) {
        Log 'Checking Docker recovery.'

        $deadline = (Get-Date).AddMinutes(3)
        $ready = $false

        do {
            if (Test-DockerReady) {
                $ready = $true
                break
            }

            Start-Sleep -Seconds 5

        } while ((Get-Date) -lt $deadline)

        if ($ready) {
            Log 'Docker Engine is responding.'
        }
        else {
            Log 'Docker Engine not responding after recovery window.'
            $exitCode = 1
        }

        Log 'Restoring original recovery task states.'

        foreach ($name in $disabledByUs) {
            try {
                Enable-ScheduledTask -TaskPath (Get-MaintenanceTaskFolder $name) -TaskName ($name.Split('\')[-1]) `
                    -ErrorAction Stop | Out-Null

                Log "Restored: $name"
            }
            catch {
                Log "RESTORE FAILED: $name"
                $exitCode = 1
            }
        }

        if($coreStarted -and $ready){
            try {Invoke-V42Recovery -RestoreController $restoreController -RestoreModel $restoreModel}
            catch {Log "POST-MAINTENANCE RECOVERY FAILED: $_"; $exitCode=1}
        }
        Log '=== COORDINATED MAINTENANCE FINISHED ==='
    }
}

exit $exitCode

