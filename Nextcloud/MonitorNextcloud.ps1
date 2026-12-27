<#
.SYNOPSIS
Monitor Nextcloud health and record changes.
.DESCRIPTION
Uses Nextcloud status to produce Monitor state.
.EXAMPLE
Get-Help .\MonitorNextcloud.ps1 -Full
.NOTES
Name: MonitorNextcloud.ps1
Component: Nextcloud
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Scheduled monitor
Parameters: -Test . Defaults and requirements — Test = off
Dependencies: Nextcloud and local monitor settings
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Nextcloud status
Outputs: Monitor state
Logging: monitor.log
ExitCodes: See worker output and scheduler result
SideEffects: May send configured alerts
Recovery: Check the status endpoint and monitor settings before retrying
#>
#Requires -Version 7.0
param([switch]$Test)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSCommandPath
$configPath = Join-Path $root 'discord-nextcloud.json'
$settingsPath = Join-Path $root 'monitor-settings.json'
$statePath = Join-Path $root 'monitor-state.json'
$logPath = Join-Path $root 'monitor.log'

# Persist the exact existing JSON representation, but never truncate the live
# state file in place. The caller already owns the monitor mutex.
function Save-MonitorState {
    $temporary = "$statePath.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $state | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $temporary -Encoding utf8
        [IO.File]::Move($temporary, $statePath, $true)
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
    }
}

function Write-Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format o), $Message
    Add-Content -LiteralPath $logPath -Value $line -Encoding utf8
    if ((Test-Path $logPath) -and (Get-Item $logPath).Length -gt 2MB) {
        $lines = @(Get-Content -LiteralPath $logPath -Tail 1000)
        Set-Content -LiteralPath $logPath -Value $lines -Encoding utf8
    }
}

# NextcloudServiceAPIRouteV1
function Format-NotificationDescription([string]$Title, [string]$Text) {
    $tick = [string][char]96
    if ($Title -eq 'Nextcloud | Docker Engine Unavailable') {
        return "Docker Desktop is unreachable.`n`n- Engine status: ${tick}Unavailable${tick}`n- Duration: ${tick}At least 5 minutes${tick}`n- Nextcloud status: ${tick}Unknown${tick}"
    }
    if ($Title -eq 'Nextcloud | Docker Engine Recovered') {
        return "Docker Desktop readiness restored.`n`n- Engine status: ${tick}Running${tick}`n- Consecutive readiness checks: ${tick}2${tick}"
    }
    if ($Title -eq 'PhotoPrism Backup | Failure') {
        $detail = ($Text -replace '^Backup failed\.\r?\n', '').Replace($tick, [string][char]39)
        if ($detail.Length -gt 3000) { $detail = $detail.Substring(0,3000) + '...' }
        $fence = $tick * 3
        return "Backup failed.`n`n${fence}`n${detail}`n${fence}"
    }
    $lines = foreach ($line in ($Text -split '\r?\n')) {
        if ($line -match '^\s*(Container|Status|Health|App|Version|Enabled|Exit code|Files|Snapshot|Database upgrade required|Nextcloud maintenance mode changed to):\s*(.+?)\s*$') {
            $label = $Matches[1]
            $value = $Matches[2].Trim().Trim([char]96).Replace($tick, [string][char]39)
            "- ${label}: ${tick}${value}${tick}"
        } elseif ($line -match '^Confirmed after (\d+) checks\.$') {
            "- Confirmed checks: ${tick}$($Matches[1])${tick}"
        } else { $line }
    }
    return ($lines -join "`n")
}

function Send-Discord([string]$Title, [string]$Description, [int]$Color = 5763719) {
    try {
        $apiRoot = 'D:\Docker\Maintenance\Notification-ServiceAPI'
        $apiSettings = Get-Content -LiteralPath (Join-Path $apiRoot 'service-settings.json') -Raw | ConvertFrom-Json
        $styled = Format-NotificationDescription $Title $Description
        $body = @{
            username = [string]$config.Username
            allowed_mentions = @{ parse = @() }
            content = ''
            embeds = @(@{
                title = $Title
                description = $styled.Substring(0, [Math]::Min(3500, $styled.Length))
                color = $Color
                timestamp = (Get-Date).ToUniversalTime().ToString('o')
                footer = @{ text = 'Nextcloud AIO | PC | Lifecycle & Maintenance' }
            })
        }
        $event = @{
            name = $Title
            message = $Description
            url = [string]$config.Webhook
            event_id = [guid]::NewGuid().ToString('N')
            discord_payload = $body
        }
        $result = Invoke-RestMethod -Uri 'http://127.0.0.1:8718/v1/events' -Method Post -Headers @{ Authorization = "Bearer $($apiSettings.TOKEN)" } -ContentType 'application/json; charset=utf-8' -Body ($event | ConvertTo-Json -Depth 10 -Compress) -TimeoutSec 8
        if ($result.accepted -ne $true) { throw 'ServiceAPI did not accept event' }
        Write-Log "QUEUED: $Title | $($result.event_id)"
        return $true
    } catch {
        Write-Log "QUEUE FAILED: $Title | $($_.Exception.GetType().Name)"
        return $false
    }
}

$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
$settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
$docker = [string]$settings.DockerExe
$green = 5763719
$amber = 16763904
$red = 15548997
$blue = 3447003

if ($Test) {
    if (-not (Send-Discord 'Nextcloud | Monitor Test' 'Dedicated Discord webhook accepted a test from the installed monitoring script.' $green)) {
        throw 'Discord rejected the test. See monitor.log.'
    }
    Write-Host 'PASS: Nextcloud Discord test delivered.'
    exit 0
}

# Scheduled Task Scheduler is set to ignore overlapping executions, but this
# named mutex also prevents accidental overlap with a manual run.
$mutex = [Threading.Mutex]::new($false, 'Local\NextcloudAioDiscordMonitorPC')
$locked = $false
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { exit 0 }

    $now = (Get-Date).ToUniversalTime()
    if (Test-Path -LiteralPath $statePath) {
        try { $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String }
        catch { Write-Log "State reset due to invalid JSON: $($_.Exception.Message)"; $state = @{} }
    } else { $state = @{} }
    if (-not $state.ContainsKey('Containers')) { $state.Containers = @{} }
    if (-not $state.ContainsKey('Apps')) { $state.Apps = @{} }

    # DockerRestartGraceV1: delay alerts through a transient Docker restart.
    # The first failure timestamp is persisted before waiting so a killed task
    # cannot reset the five-minute deadline on the next scheduled invocation.
    function Test-DockerEngineReady {
        try {
            $null = & $docker ps --format '{{.Names}}' 2>$null
            return ($LASTEXITCODE -eq 0)
        } catch { return $false }
    }

    $reachable = Test-DockerEngineReady
    $previouslyAlerted = $state.ContainsKey('DockerOnline') -and $state.DockerOnline -eq $false
    if (-not $reachable) {
        if (-not $state.DockerUnreachableSinceUtc) {
            $state.DockerUnreachableSinceUtc = $now.ToString('o')
            Write-Log 'Docker is unreachable. Starting five-minute notification grace.'
        }
        $state.LastPollUtc = $now.ToString('o')
        Save-MonitorState
    }

    if (-not $reachable) {
        $started = [datetime]::Parse([string]$state.DockerUnreachableSinceUtc).ToUniversalTime()
        $deadline = $started.AddMinutes(5)
        # Poll in this invocation at 15-second intervals, rather than relying
        # on the task scheduler interval to observe fast recovery.
        while ((Get-Date).ToUniversalTime() -lt $deadline) {
            Start-Sleep -Seconds 15
            if (Test-DockerEngineReady) {
                Start-Sleep -Seconds 15
                if (Test-DockerEngineReady) {
                    $reachable = $true
                    Write-Log 'Docker restarted within grace window; transient alerts suppressed.'
                    break
                }
            }
        }
        if (-not $reachable) {
            # One final check after the deadline, avoiding an alert just as
            # the engine finishes coming online.
            $reachable = Test-DockerEngineReady
        }
    } elseif ($previouslyAlerted) {
        # Two consecutive checks are required before announcing recovery.
        Start-Sleep -Seconds 15
        $reachable = Test-DockerEngineReady
    }

    if (-not $reachable) {
        if (-not $previouslyAlerted -and $state.ContainsKey('DockerOnline') -and $state.DockerOnline -eq $true) {
            if (Send-Discord 'Nextcloud | Docker Engine Unavailable' 'Docker Desktop has remained unreachable for at least five minutes. Nextcloud status cannot currently be checked.' $red) {
                $state.DockerOnline = $false
            }
        }
        $state.LastPollUtc = (Get-Date).ToUniversalTime().ToString('o')
        Save-MonitorState
        exit 0
    }

    if ($previouslyAlerted) {
        if (Send-Discord 'Nextcloud | Docker Engine Recovered' 'Docker Desktop has passed two consecutive readiness checks.' $green) {
            $state.DockerOnline = $true
        }
    } else {
        $state.DockerOnline = $true
    }
    $state.Remove('DockerUnreachableSinceUtc')

    # AIO can intentionally disable optional services. Monitor only the core services.
    $names = @(
        'nextcloud-aio-mastercontainer',
        'nextcloud-aio-nextcloud',
        'nextcloud-aio-apache',
        'nextcloud-aio-database',
        'nextcloud-aio-redis',
        'nextcloud-aio-imaginary',
        'nextcloud-aio-notify-push',
        'nextcloud-aio-collabora'
    )
    $inspected = @{}
    try {
        $raw = & $docker inspect @names 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'docker inspect returned an error' }
        foreach ($obj in @($raw | ConvertFrom-Json)) { $inspected[[string]$obj.Name.TrimStart('/')] = $obj }
    } catch {
        # Inspect each separately, so a removed container does not hide all remaining containers.
        foreach ($name in $names) {
            try {
                $raw = & $docker inspect $name 2>$null
                if ($LASTEXITCODE -eq 0) { $inspected[$name] = @($raw | ConvertFrom-Json)[0] }
            } catch { }
        }
    }

    # GroupedAioInspectionOutageV1
    # docker ps may succeed while container inspection is still unavailable.
    # Never turn an all-container inspection failure into eight separate alerts.
    $firstRun = -not $state.ContainsKey('Initialized')
    if (-not $state.ContainsKey('AioInspectionFailures')) { $state.AioInspectionFailures = 0 }
    if (-not $state.ContainsKey('AioInspectionAlerted')) { $state.AioInspectionAlerted = $false }

    if ($inspected.Count -eq 0) {
        $state.AioInspectionFailures = [int]$state.AioInspectionFailures + 1
        $probe = 'unknown'
        try {
            $null = & $docker ps --format '{{.Names}}' 2>$null
            $probe = if ($LASTEXITCODE -eq 0) { 'Docker listing responded' } else { 'Docker listing failed' }
        } catch { $probe = 'Docker listing failed' }

        Write-Log "Nextcloud group inspection unavailable ($($state.AioInspectionFailures) checks): $probe"
        if (-not $firstRun -and -not [bool]$state.AioInspectionAlerted -and
            [int]$state.AioInspectionFailures -ge 3) {
            $description = "All $($names.Count) Nextcloud AIO containers are uninspectable after $($state.AioInspectionFailures) checks. $probe. Container status is unknown, not confirmed missing."
            if (Send-Discord 'Nextcloud | AIO Inspection Unavailable' $description $red) {
                $state.AioInspectionAlerted = $true
            }
        }
        # Do not overwrite the last known-good individual states or counters.
        $state.Initialized = $true
        $state.LastPollUtc = $now.ToString('o')
        Save-MonitorState
        exit 0
    }

    if ([bool]$state.AioInspectionAlerted) {
        $description = "Nextcloud AIO container inspection resumed: $($inspected.Count) of $($names.Count) containers now inspectable. Individual monitoring resumed."
        if (Send-Discord 'Nextcloud | AIO Inspection Recovered' $description $green) {
            $state.AioInspectionAlerted = $false
            foreach ($name in $names) {
                # An earlier collective outage should not cause stale per-container
                # recovery messages for the same interruption.
                if ($state.Alerts -and $state.Alerts.ContainsKey($name)) {
                    $state.Alerts[$name].Failures = 0
                    $state.Alerts[$name].Alerted = $false
                }
            }
        }
    }
    $state.AioInspectionFailures = 0
    # ResilienceMonitorV2: persistent alert state, no transient startup alerts.
    if (-not $state.ContainsKey('Alerts')) { $state.Alerts = @{} }
    $firstRun = -not $state.ContainsKey('Initialized')
    $graceMinutes = 5
    $failureThreshold = 3
    $plannedAio = $false
    $recoveries = @()
    $imageChanges = @()
    $rootWud = 'D:\Docker\Maintenance\WUD-Custom-Updates'
    if (Test-Path "$rootWud\deployment-blocked.json") {
        try {
            $block = Get-Content "$rootWud\deployment-blocked.json" -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($block.Container -ceq 'nextcloud-aio-mastercontainer' -and
                $block.Receipt -cmatch ('^' + [regex]::Escape("$rootWud\managed-receipts\manual-") + '[a-f0-9]{32}$')) {
                $file = Get-Item -LiteralPath "$($block.Receipt)\receipt.json" -ErrorAction Stop
                $tx = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop | ConvertFrom-Json
                $plannedAio = $tx.Container -ceq $block.Container -and
                    $tx.Status -cin @('BackupInProgress','UpgradeInProgress') -and
                    $file.LastWriteTimeUtc -gt [datetime]::UtcNow.AddMinutes(-30) -and
                    (Get-ScheduledTask -TaskPath '\HomeLab\Docker\WUD\' -TaskName ProcessDashboardRequests -ErrorAction Stop).State -eq 'Running'
            }
        } catch { Write-Log 'Unable to verify WUD maintenance. Keeping alerts enabled.' }
    }
    foreach ($name in $names) {
        $obj = $inspected[$name]
        if ($null -eq $obj) {
            $current = @{ Status = 'missing'; StartedAt = ''; Image = ''; Restarts = 0; Health = 'missing' }
        } else {
            $health = 'none'
            if ($obj.State.Health) { $health = [string]$obj.State.Health.Status }
            $current = @{
                Status = [string]$obj.State.Status
                StartedAt = [string]$obj.State.StartedAt
                Image = [string]$obj.Image
                Restarts = [int]$obj.RestartCount
                Health = $health
            }
        }
        $previous = $state.Containers[$name]
        if (-not $state.Alerts.ContainsKey($name)) {
            $state.Alerts[$name] = @{ Failures = 0; Alerted = $false; LastStart = $current.StartedAt }
        }
        $alert = $state.Alerts[$name]
        $ageMinutes = 999999
        if ($current.StartedAt) {
            try { $ageMinutes = ($now - [datetime]::Parse($current.StartedAt).ToUniversalTime()).TotalMinutes }
            catch { $ageMinutes = 999999 }
        }
        $startup = $ageMinutes -ge 0 -and $ageMinutes -lt $graceMinutes
        $isFailure = $current.Status -ne 'running' -or $current.Health -eq 'unhealthy'
        # Starting is transitional, not an outage. A prolonged starting state is a failure.
        if ($current.Status -eq 'running' -and $current.Health -eq 'starting' -and -not $startup) { $isFailure = $true }
        # When Docker has just returned, do not classify the first few minutes as outages.
        if ($startup) { $isFailure = $false }
        if ($plannedAio -and $name -ne 'nextcloud-aio-mastercontainer' -and
            $current.Status -eq 'exited' -and $obj.State.ExitCode -eq 0 -and -not $obj.State.OOMKilled) {
            $isFailure = $false
        }
        if ($isFailure) {
            $alert.Failures = [int]$alert.Failures + 1
            if (-not $firstRun -and -not [bool]$alert.Alerted -and $alert.Failures -ge $failureThreshold) {
                $desc = "Container: ``$name`` `nStatus: $($current.Status)`nHealth: $($current.Health)`nConfirmed after $($alert.Failures) checks."
                if (Send-Discord 'Nextcloud | Container Failure Confirmed' $desc $red) { $alert.Alerted = $true }
            }
        } else {
            $alert.Failures = 0
            if ([bool]$alert.Alerted -and $current.Status -eq 'running' -and $current.Health -in @('healthy','none')) {
                $recoveries += $name
            }
        }
        if (-not $firstRun -and $null -ne $previous) {
            if ($previous.Image -and $current.Image -and $previous.Image -ne $current.Image) {
                $imageChanges += $name
            }
            # Restart timestamps are tracked for diagnostics, not alerted during startup.
            if ($previous.StartedAt -and $current.StartedAt -and $previous.StartedAt -ne $current.StartedAt) {
                Write-Log "Container start timestamp changed: $name (startup=$startup)"
            }
        }
        $alert.LastStart = $current.StartedAt
        $state.Containers[$name] = $current
    }
    if ($recoveries.Count -and (Send-Discord 'Nextcloud | Containers Recovered' ($recoveries -join ', ') $green)) {
        foreach ($recovered in $recoveries) { $state.Alerts[$recovered].Alerted = $false }
    }
    if ($imageChanges.Count) {
        $null = Send-Discord 'Nextcloud | Container Images Changed' ($imageChanges -join ', ') $blue
    }

    # Nextcloud application status (read-only). Cannot query while container is stopped.
    $appContainer = $inspected['nextcloud-aio-nextcloud']
    if ($appContainer -and $appContainer.State.Running) {
        try {
            $raw = & $docker exec --user www-data nextcloud-aio-nextcloud php occ status --output=json 2>$null
            if ($LASTEXITCODE -ne 0) { throw 'occ status returned a nonzero exit code' }
            $status = $raw | ConvertFrom-Json
            $ver = [string]$status.versionstring
            $maint = [bool]$status.maintenance
            $dbupgrade = [bool]$status.needsDbUpgrade
            if (-not $firstRun) {
                if ($state.ContainsKey('Version') -and $state.Version -ne $ver) {
                    $null = Send-Discord 'Nextcloud | Version Changed' "Version: $($state.Version) -> $ver. Verify the upgrade completed in the AIO dashboard." $blue
                }
                if ($state.ContainsKey('Maintenance') -and [bool]$state.Maintenance -ne $maint) {
                    $title = if ($maint) { 'Nextcloud | Maintenance Enabled' } else { 'Nextcloud | Maintenance Disabled' }
                    $color = if ($maint) { $amber } else { $green }
                    $null = Send-Discord $title "Nextcloud maintenance mode changed to: $maint" $color
                }
                if ($state.ContainsKey('NeedsDbUpgrade') -and [bool]$state.NeedsDbUpgrade -ne $dbupgrade) {
                    $color = if ($dbupgrade) { $red } else { $green }
                    $null = Send-Discord 'Nextcloud | Database Upgrade State Changed' "Database upgrade required: $dbupgrade" $color
                }
                if ($state.ContainsKey('OccReachable') -and $state.OccReachable -eq $false) {
                    $null = Send-Discord 'Nextcloud | Application Status Recovered' 'The Nextcloud occ status command is responding again.' $green
                }
            }
            $state.Version = $ver
            $state.Maintenance = $maint
            $state.NeedsDbUpgrade = $dbupgrade
            $state.OccReachable = $true
        } catch {
            if (-not $firstRun -and $state.ContainsKey('OccReachable') -and $state.OccReachable -eq $true) {
                $null = Send-Discord 'Nextcloud | Application Status Failed' 'The Nextcloud occ status check failed. This can occur during upgrades or service disruptions.' $red
            }
            $state.OccReachable = $false
            Write-Log "occ status failed: $($_.Exception.Message)"
        }

        # Snapshot installed app versions every 15 minutes. Detect updates and enable/disable events.
        $checkApps = $true
        if ($state.LastAppCheckUtc) {
            try { $checkApps = ($now - [datetime]::Parse($state.LastAppCheckUtc).ToUniversalTime()).TotalMinutes -ge 15 }
            catch { $checkApps = $true }
        }
        if ($checkApps -and -not $plannedAio -and $appContainer.State.Health.Status -eq 'healthy' -and
            $LASTEXITCODE -eq 0 -and $status.installed -and -not $status.maintenance -and -not $status.needsDbUpgrade) {
            try {
                $raw = & $docker exec --user www-data nextcloud-aio-nextcloud php occ app:list --output=json 2>$null
                if ($LASTEXITCODE -ne 0) { throw 'occ app:list failed' }
                $appData = $raw | ConvertFrom-Json
                $latestApps = @{}
                foreach ($group in @('enabled','disabled')) {
                    $section = $appData.$group
                    if ($section) {
                        foreach ($entry in $section.PSObject.Properties) {
                            $latestApps[$entry.Name] = @{ Version = [string]$entry.Value; Enabled = ($group -eq 'enabled') }
                        }
                    }
                }
                $changes = @()
                if ($state.Apps.Count -gt 0) {
                    foreach ($appName in $latestApps.Keys) {
                        $old = $state.Apps[$appName]
                        $new = $latestApps[$appName]
                        if ($old -and $old.Version -ne $new.Version) {
                            $changes += "$appName $($old.Version) -> $($new.Version)"
                        }
                        if ($old -and [bool]$old.Enabled -ne [bool]$new.Enabled) {
                            $changes += "$appName enabled=$($new.Enabled)"
                        }
                    }
                }
                if ($changes.Count) {
                    $summary = ($changes | Select-Object -First 18) -join [Environment]::NewLine
                    if ($changes.Count -gt 18) { $summary += [Environment]::NewLine + "And $($changes.Count - 18) more changes" }
                    $null = Send-Discord 'Nextcloud | App Changes' $summary $blue
                }
                $state.Apps = $latestApps
                $state.LastAppCheckUtc = $now.ToString('o')
            } catch { Write-Log "App inventory failed: $($_.Exception.Message)" }
        }
    }

    # Best-effort update lifecycle signals from the AIO mastercontainer logs.
    # Exact log wording is not a stable AIO API, so this is supplemental only.
    if (-not $firstRun -and $state.LastPollUtc -and $inspected.ContainsKey('nextcloud-aio-mastercontainer')) {
        try {
            $since = ([datetime]::Parse($state.LastPollUtc).ToUniversalTime()).ToString('o')
            $until = $now.ToString('o')
            $recentLogs = @(& $docker logs nextcloud-aio-mastercontainer --since $since --until $until 2>&1)
            $found = @{}
            foreach ($entry in $recentLogs) {
                $line = [string]$entry
                $eventType = $null
                if ($line -match '(?i)\b(update|upgrade)\b.{0,100}\b(failed|failure)\b|\b(failed|failure)\b.{0,100}\b(update|upgrade)\b') {
                    $eventType = 'Update Failure'
                } elseif ($line -match '(?i)\b(starting|beginning)\b.{0,50}\b(update|upgrade)\b|\b(update|upgrade)\b.{0,50}\b(started)\b') {
                    $eventType = 'Update Started'
                } elseif ($line -match '(?i)\b(update|upgrade)\b.{0,50}\b(completed|finished|successful)\b') {
                    $eventType = 'Update Completed'
                }
                if ($eventType -and -not $found.ContainsKey($eventType)) {
                    $found[$eventType] = $true
                    $color = if ($eventType -eq 'Update Failure') { $red } else { $blue }
                    $null = Send-Discord "Nextcloud | $eventType" 'AIO mastercontainer logged an update lifecycle message. Inspect AIO logs for details.' $color
                }
            }
        } catch { Write-Log "AIO update log scan failed: $($_.Exception.Message)" }
    }

    # Best-effort Docker event history since the last poll.
    # Docker does not guarantee indefinite event history retention.
    if (-not $firstRun -and $state.LastPollUtc) {
        try {
            $since = ([datetime]::Parse($state.LastPollUtc).ToUniversalTime()).ToString('o')
            $until = $now.ToString('o')
            $lines = @(& $docker events --since $since --until $until --filter type=container --format '{{json .}}' 2>$null)
            if ($LASTEXITCODE -eq 0) {
                foreach ($line in $lines) {
                    if (-not $line) { continue }
                    try { $ev = $line | ConvertFrom-Json } catch { continue }
                    $n = [string]$ev.Actor.Attributes.name
                    if ($n -notin $names) { continue }
                    $action = [string]$ev.Action
                    if ($action -notin @('die','oom','kill','restart','start','stop','destroy')) { continue }
                    # One alert per event, with repeated rapid stop/start suppressed by a summary.
                    $evKey = "$n/$action/$($ev.timeNano)"
                    if ($state.LastEventKey -eq $evKey) { continue }
                    # Polling already covers state changes. Event tracking adds crash and OOM details.
                    if ($action -eq 'oom') {
                        $exitCode = [string]$ev.Actor.Attributes.exitCode
                        $color = if ($action -eq 'die' -and $exitCode -eq '0') { $amber } else { $red }
                        $null = Send-Discord "Nextcloud | Container $action" "Container: ``$n`` `nExit code: $exitCode" $color
                    }
                    $state.LastEventKey = $evKey
                }
            }
        } catch { Write-Log "Docker events query failed: $($_.Exception.Message)" }
    }

    if ($firstRun) {
        $summary = 'Baseline recorded. Nextcloud ' + [string]$state.Version + '. Monitoring active for container lifecycle, health, maintenance, version changes, and app changes.'
        $null = Send-Discord 'Nextcloud | Monitor Initialized' $summary $green
    }
    $state.Initialized = $true
    $state.LastPollUtc = $now.ToString('o')
    Save-MonitorState
} catch {
    Write-Log "MONITOR ERROR: $($_.Exception.ToString())"
    exit 1
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

