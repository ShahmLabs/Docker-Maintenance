param([switch]$VerboseResults)
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Maintenance\Kuma-Collectors'
$configPath = Join-Path $root 'monitors.json'
if (-not (Test-Path -LiteralPath $configPath)) { throw 'Collector configuration not found' }
$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
function Get-NetworkCheckFailure([System.Management.Automation.ErrorRecord]$Failure) {
    # Only show short validation labels. Docker errors may contain raw command output.
    if ($Failure.Exception.GetType() -eq [System.Management.Automation.RuntimeException] -and
        $Failure.TargetObject -is [string] -and $Failure.TargetObject -cmatch '^[A-Za-z ]{1,64}$') {
        return $Failure.TargetObject
    }
    return "Inspection failed ($($Failure.Exception.GetType().Name))"
}

function Get-CollectorTask([string]$Path) {
    try {
        if (!$script:collectorScheduler) {
            $scheduler = New-Object -ComObject Schedule.Service
            $scheduler.Connect()
            $script:collectorScheduler = $scheduler
        }
        $registered = $script:collectorScheduler.GetFolder('\').GetTask($Path)
        $definition = $registered.Definition
        $next = $registered.NextRunTime
        [pscustomobject]@{
            State = @('Unknown','Disabled','Queued','Ready','Running')[[int]$registered.State]
            Settings = $definition.Settings
            Triggers = $definition.Triggers
            LastRunTime = $registered.LastRunTime
            NextRunTime = if ($next -and $next.Year -gt 1899) { $next }
            LastTaskResult = ([long]$registered.LastTaskResult -band 4294967295L)
        }
    } catch {
        # Retain the original provider for tasks unavailable through COM.
        $task = Get-ScheduledTask -TaskPath ($Path.Substring(0,$Path.LastIndexOf('\')+1)) -TaskName ($Path.Split('\')[-1]) -ErrorAction SilentlyContinue
        if (!$task) { return $null }
        $info = $task | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
        if (!$info) { return $null }
        [pscustomobject]@{
            State = $task.State
            Settings = $task.Settings
            Triggers = $task.Triggers
            LastRunTime = $info.LastRunTime
            NextRunTime = $info.NextRunTime
            LastTaskResult = $info.LastTaskResult
        }
    }
}

$now = Get-Date
$stateFile = Join-Path $root 'collector-state.json'
$logFile = Join-Path $root 'collector.log'
$state = @{}
if (Test-Path $stateFile) {
    try { $state = Get-Content $stateFile -Raw | ConvertFrom-Json -AsHashtable -DateKind String } catch { $state = @{} }
}
# A previous unfinished run makes cached acknowledgments untrustworthy.
if ($state -isnot [System.Collections.IDictionary]) { $state = @{} }
$runMarker = Join-Path $root 'collector-throttle.inprogress'
if (Test-Path -LiteralPath $runMarker) {
    $state.Remove('RoutinePushThrottleV1') | Out-Null
}
# Write the marker before any heartbeat can be sent. Scheduled task uses IgnoreNew.
[IO.File]::WriteAllText($runMarker, [datetime]::UtcNow.ToString('o'))
$dockerInfo = $null
$dockerError = ''
$containers = @{}
try {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $ids = @(docker ps -aq --no-trunc 2>&1)
        if ($LASTEXITCODE -ne 0 -or !$ids.Count) { throw 'Cannot list Docker containers' }
        $inspected = @(docker inspect --type container @ids 2>&1)
        if ($LASTEXITCODE -eq 0) { break }
        if ($attempt -eq 3 -or !($inspected -match 'No such (object|container)')) { throw 'Docker inspect failed' }
    }
    $dockerInfo = $true
    $details = ($inspected -join "`n") | ConvertFrom-Json
    foreach ($c in @($details)) { $containers[$c.Name.TrimStart('/')] = $c }
} catch { $dockerError = $_.Exception.Message }

function Send-KumaPush([object]$entry,[bool]$up,[string]$message,[switch]$RequireAck) {
    $encoded = [Uri]::EscapeDataString($message)
    $status = if ($up) { 'up' } else { 'down' }
    $url = "http://127.0.0.1:4301/api/push/$($entry.push_token)?status=$status&msg=$encoded"
    try {
        $reply = Invoke-RestMethod -Uri $url -TimeoutSec 8
        if ($RequireAck -and $reply.ok -ne $true) { throw 'Kuma push acknowledgment missing' }
        if ($reply.ok -eq $false) { throw 'Kuma push endpoint rejected heartbeat' }
        return $true
    } catch {
        Add-Content -LiteralPath $logFile -Value "$(Get-Date -Format o) PUSH FAILED: $($entry.name): $($_.Exception.GetType().Name)"
        return $false
    }
}


# RoutinePushThrottleV1: only acknowledged, stable UP submissions may be skipped.
function Get-RoutinePushDecision {
    param([bool]$Eligible,[bool]$Up,[bool]$Pending,[object]$Record,[string]$Identity,[datetime]$UtcNow)
    if (-not $Eligible -or -not $Up -or $Pending) { return $true }
    if ($Record -isnot [System.Collections.IDictionary] -or $Record.Up -ne $true -or $Record.Identity -cne $Identity) { return $true }
    $last = [datetime]::MinValue
    if ($Record.AckUtc -is [datetime]) {
        $last = $Record.AckUtc
    } elseif (-not [datetime]::TryParse([string]$Record.AckUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$last)) { return $true }
    if ($last.Kind -eq [DateTimeKind]::Unspecified) { return $true }
    $age = ($UtcNow.ToUniversalTime() - $last.ToUniversalTime()).TotalSeconds
    return ($age -lt 0 -or $age -ge 360)
}

# RestartAwareHealthV1. No configuration tokens or monitor IDs are persisted here.
function Resolve-RestartAwareStatus {
    param(
        [object]$Monitor,
        [bool]$ObservedUp,
        [string]$ObservedMessage,
        [hashtable]$CollectorState,
        [datetime]$CheckTime,
        [datetime]$SystemBoot,
        [hashtable]$ContainerSnapshots,
        [bool]$DockerAvailable
    )

    $kind = [string]$Monitor.kind
    $key = "$kind|$([string]$Monitor.target)|$([string]$Monitor.name)"
    if (-not $CollectorState.ContainsKey('RestartAwareV1') -or
        $CollectorState.RestartAwareV1 -isnot [System.Collections.IDictionary]) {
        $CollectorState.RestartAwareV1 = @{}
    }
    $records = $CollectorState.RestartAwareV1
    if (-not $records.ContainsKey($key) -or $records[$key] -isnot [System.Collections.IDictionary]) {
        $records[$key] = @{}
    }
    $record = $records[$key]
    $utcNow = $CheckTime.ToUniversalTime()
    $bootId = if ($SystemBoot.Year -gt 2020) { $SystemBoot.ToUniversalTime().ToString('o') } else { '' }
    if ($bootId -and $record.BootId -ne $bootId) {
        $record.BootId = $bootId
        $record.Remove('FirstBadUtc') | Out-Null
        $record.Remove('RestartFirstUtc') | Out-Null
        $record.Remove('RestartCount') | Out-Null
        $record.Remove('ContainerStartedUtc') | Out-Null
        $record.Remove('RestartEligibleStartedUtc') | Out-Null
    }

    # Preserve specialist policies: WUD task guard and inference have their own recovery logic.
    if ($kind -eq 'inference' -or
        ($kind -eq 'task' -and [string]$Monitor.target -eq '\HomeLab\Docker\WUD\MonitorScanAge')) {
        return @{ Up=$ObservedUp; Message=$ObservedMessage; Pending=$false }
    }

    $bootGraceMinutes = if ($kind -eq 'container' -and [string]$Monitor.target -like 'nextcloud-aio-*') { 5.0 } else { 3.0 }
    $inBootGrace = $bootId -and $utcNow -ge $SystemBoot.ToUniversalTime() -and
        ($utcNow - $SystemBoot.ToUniversalTime()).TotalMinutes -lt $bootGraceMinutes
    $restartGrace = $false

    if ($kind -eq 'container' -and $DockerAvailable) {
        $container = $ContainerSnapshots[[string]$Monitor.target]
        if ($null -ne $container -and $container.State.Running -eq $true) {
            $startedString = [string]$container.State.StartedAt
            $startedUtc = [datetime]::MinValue
            if ([datetime]::TryParse($startedString,[ref]$startedUtc)) {
                $startedUtc = $startedUtc.ToUniversalTime()
                $startedId = $startedUtc.ToString('o')
                if ($record.ContainerStartedUtc -ne $startedId) {
                    $record.ContainerStartedUtc = $startedId
                    # Grant at most two fresh restart windows per rolling hour.
                    $windowStart = [datetime]::MinValue
                    if ($record.RestartFirstUtc) {
                        $null = [datetime]::TryParse([string]$record.RestartFirstUtc,[ref]$windowStart)
                    }
                    if ($windowStart.Year -lt 2020 -or ($utcNow - $windowStart.ToUniversalTime()).TotalHours -ge 1) {
                        $record.RestartFirstUtc = $utcNow.ToString('o')
                        $record.RestartCount = 0
                    }
                    if ([int]$record.RestartCount -lt 2) {
                        $record.RestartCount = [int]$record.RestartCount + 1
                        $record.RestartEligibleStartedUtc = $startedId
                    } else {
                        $record.Remove('RestartEligibleStartedUtc') | Out-Null
                    }
                    $record.Remove('FirstBadUtc') | Out-Null
                }
                $age = ($utcNow - $startedUtc).TotalMinutes
                $restartGrace = $age -ge 0 -and $age -lt 2 -and $record.RestartEligibleStartedUtc -eq $startedId
            }
        }
    }

    if ($ObservedUp) {
        $record.Remove('FirstBadUtc') | Out-Null
        return @{ Up=$true; Message=$ObservedMessage; Pending=$false }
    }

    if (-not $record.FirstBadUtc) { $record.FirstBadUtc = $utcNow.ToString('o') }
    $badSince = [datetime]::MinValue
    $badSinceValid = [datetime]::TryParse([string]$record.FirstBadUtc,[ref]$badSince)
    $failedForMinutes = if ($badSinceValid) { ($utcNow - $badSince.ToUniversalTime()).TotalMinutes } else { 0 }
    $transient = ($inBootGrace -or $restartGrace -or $failedForMinutes -lt 2)
    if ($transient) {
        $reason = if ($inBootGrace) { "Windows boot grace (${bootGraceMinutes}m)" }
                  elseif ($restartGrace) { 'Container restart grace (2m)' }
                  else { 'Consecutive-failure confirmation (2m)' }
        return @{
            Up=$true
            Message="STARTUP/RECOVERY GRACE: $reason; observed failure: $ObservedMessage"
            Pending=$true
        }
    }
    return @{ Up=$false; Message=$ObservedMessage; Pending=$false }
}

$windowsBoot = [datetime]::MinValue
try {
    $osInfo = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    if ($osInfo.LastBootUpTime) { $windowsBoot = [datetime]$osInfo.LastBootUpTime }
} catch {
    Add-Content -LiteralPath $logFile -Value "$(Get-Date -Format o) BOOT TIME UNAVAILABLE: $($_.Exception.Message)"
}
$v43PendingMessage = ''
# Initial deployment scope: audited names only, with WUD dependency exclusions.
$routinePushNames = @(
    'Container | private-coredns'
    'Container | photoprism'
    'Container | photoprism-mariadb'
    'Container | wud'
    'Container | wud-test-discord-watcher'
    'Container | open-webui'
    'Container | nextcloud-aio-apache'
    'Container | nextcloud-aio-nextcloud'
    'Container | nextcloud-aio-imaginary'
    'Container | nextcloud-aio-redis'
    'Container | nextcloud-aio-database'
    'Container | nextcloud-aio-notify-push'
    'Container | nextcloud-aio-collabora'
    'Container | local-radarr'
    'Container | qbittorrent'
    'Container | nextcloud-aio-mastercontainer'
    'Container | local-sonarr'
    'Container | seerr'
    'Container | flaresolverr'
    'Container | local-prowlarr'
    'Container | local-uptime-kuma'
    'Container | ollama'
    'Container | nginx-proxy-manager'
    'Container | rustdesk-hbbs'
    'Container | rustdesk-hbbr'
    'Container | databases-postgres-1'
    'Container | databases-redis-1'
    'Docker | Engine Availability'
    'Windows Service | JellyfinServer'
    'Windows Service | sshd'
    'Windows Service | Tailscale'
    'Windows Host | D Drive Capacity'
    'Nextcloud | Verified Backup Task'
    'PhotoPrism | Verified Backup Task'
    'Docker | VHDX Maintenance Task'
    'Docker | Recovery Watchdog Task'
    'Docker | Recovery Schedule Coverage'
    'Docker | Domain Health Task'
    'Docker | Scheduled Maintenance Task'
    'Nextcloud | Lifecycle Maintenance Task'
)
if (-not $state.ContainsKey('RoutinePushThrottleV1') -or $state.RoutinePushThrottleV1 -isnot [System.Collections.IDictionary]) {
    $state.RoutinePushThrottleV1 = @{}
}
$routinePushRecords = $state.RoutinePushThrottleV1
$skippedUpCount = 0

$startupSuppressed = 0
$okCount = 0
$failedCount = 0
foreach ($item in $config.monitors) {
    $up = $false
    $msg = 'Uninitialized'
    try {
        switch ($item.kind) {
            'container' {
                $c = $containers[$item.target]
                if (-not $c) { $msg = "Container absent: $($item.target). $dockerError" }
                else {
                    $running = $c.State.Running -eq $true
                    $health = if ($c.State.Health) { [string]$c.State.Health.Status } else { 'not configured' }
                    $up = $running -and $health -in @('healthy','not configured')
                    $msg = "State=$($c.State.Status), health=$health, restarts=$($c.RestartCount)"
                }
            }
            'docker' {
                $up = [bool]$dockerInfo -and -not $dockerError
                $msg = if ($up) { 'Docker Engine responding' } else { "Docker unavailable: $dockerError" }
            }
            'service' {
                $svc = Get-Service -Name $item.target -ErrorAction SilentlyContinue
                $up = ($null -ne $svc -and $svc.Status -eq 'Running')
                $msg = if ($svc) { "Windows service status: $($svc.Status)" } else { 'Windows service not found' }
            }
            'task' {
                $task = Get-CollectorTask $item.target
                $info = $task
                if (-not $task -or -not $info) { $msg = 'Scheduled task missing or inaccessible' }
                else {
                    $last = $info.LastRunTime
                    $validDate = $last -and $last.Year -ge 2025
                    $maxAge = [double]$item.max_age_hours
                    $hours = if ($validDate) { ($now - $last).TotalHours } else { [double]::PositiveInfinity }
                    $up = $task.State -ne 'Disabled' -and $info.LastTaskResult -eq 0 -and $hours -ge -0.05 -and $hours -le $maxAge

                    if ($item.name -eq 'Docker | Recovery Watchdog Task') {
                        $running = (
                            $task.State -eq 'Running' -and
                            $info.LastTaskResult -eq 267009
                        )

                        $recentStart = (
                            $validDate -and
                            $hours -ge -0.05 -and
                            $hours -le (10.0 / 60.0)
                        )

                        if ($running -and $recentStart) {
                            $up = $true
                        }
                    }
                    # V43BoundedTaskPending: preserve specialist WUD and schedule coverage rules.
                    if ([string]$item.target -notmatch '(?i)WUD' -and [int]$item.monitor_id -ne 92 -and $task.Settings.Enabled -eq $true -and $task.State -ne 'Disabled') {
                        $pendingLimit = [math]::Min(30.0, $maxAge * 60.0)
                        if ([string]$item.target -eq '\HomeLab\Docker\Maintenance\CompactVirtualDisk') { $pendingLimit = 30.0 }
                        $pendingKey = [string]$item.target
                        if ($state.V43TaskPending -isnot [System.Collections.IDictionary]) { $state.V43TaskPending = @{} }
                        $pendingStore = $state.V43TaskPending
                        $pendingNow = $now.ToUniversalTime()
                        $pendingReason = ''
                        if ($task.State -eq 'Running' -and $info.LastTaskResult -eq 267009 -and $validDate -and $hours -ge 0 -and $hours * 60 -le $pendingLimit -and $pendingLimit -gt 0) {
                            $pendingReason = "Running normally ($([math]::Round($hours*60,1))m / ${pendingLimit}m)"
                        } elseif ($task.State -eq 'Queued' -and $info.LastTaskResult -in @(0,267009,267011,267045)) {
                            if (-not $pendingStore.Contains($pendingKey)) { $pendingStore[$pendingKey] = @{Kind='Queued';Deadline=$pendingNow.AddMinutes(5).ToString('o')} }
                            $pr = $pendingStore[$pendingKey]
                            if ($pr.Kind -eq 'Queued' -and $pendingNow -lt ([datetimeoffset]$pr.Deadline).UtcDateTime) { $pendingReason = 'Queued within five-minute grace' }
                        } elseif (-not $validDate -and $info.LastTaskResult -eq 267011 -and $info.NextRunTime -gt $now) {
                            if (-not $pendingStore.Contains($pendingKey)) { $pendingStore[$pendingKey] = @{Kind='FirstRun';Deadline=$info.NextRunTime.ToUniversalTime().AddMinutes(5).ToString('o')} }
                            $pr = $pendingStore[$pendingKey]
                            if ($pr.Kind -eq 'FirstRun' -and $pendingNow -lt ([datetimeoffset]$pr.Deadline).UtcDateTime) { $pendingReason = 'Awaiting first scheduled execution' }
                        } elseif ($task.State -eq 'Ready' -and $validDate -and $info.LastTaskResult -eq 0) { $pendingStore.Remove($pendingKey) | Out-Null }
                        if ($pendingReason) { $up = $true; $v43PendingMessage = "PENDING: $pendingReason" }
                    }

                    # TaskStatusExplanationV1: presentation only for existing task checks.
                    $detail = if ($validDate) { "Last run=$($last.ToString('s')), result=$($info.LastTaskResult), age=$([math]::Round($hours,2))h (max ${maxAge}h)" } else { 'No recorded task execution' }
                    $reason = if ($task.State -eq 'Disabled' -or $task.Settings.Enabled -eq $false) { 'Task disabled' }
                              elseif (-not $validDate) { 'Task has never completed a recorded run' }
                              elseif ($up -and $task.State -eq 'Running' -and $info.LastTaskResult -eq 267009) { 'Task running within allowed window' }
                              elseif ($info.LastTaskResult -ne 0) { "Task result nonzero ($($info.LastTaskResult))" }
                              elseif ($hours -lt -0.05) { 'Task last-run timestamp is in the future' }
                              elseif ($hours -gt $maxAge) { 'Task execution overdue' }
                              else { 'Task execution healthy' }
                    $msg = "$reason; state=$($task.State); $detail"

                    # Kuma92ScheduleCoverageV1: verify the live replacement schedule, not the retired boot task.
                    if ([int]$item.monitor_id -eq 92 -and $item.name -eq 'Docker | Recovery Schedule Coverage' -and $item.target -eq '\HomeLab\Docker\Networking\RecoverNetwork') {
                        $repeat = @($task.Triggers | Where-Object { $_.Enabled -eq $true -and $_.Repetition.Interval -eq 'PT1M' -and -not $_.EndBoundary -and -not $_.Repetition.Duration })
                        $fresh = $validDate -and $hours -ge -0.05 -and $hours -le $maxAge
                        $running = $task.State -eq 'Running' -and $info.LastTaskResult -eq 267009
                        $enabled = $task.State -ne 'Disabled' -and $task.Settings.Enabled -eq $true
                        $up = $enabled -and $repeat.Count -gt 0 -and $fresh -and ($info.LastTaskResult -eq 0 -or $running)
                        $why = if (-not $enabled) { 'Task disabled' }
                               elseif ($repeat.Count -eq 0) { 'Enabled indefinite one-minute trigger missing' }
                               elseif (-not $fresh) { 'Task execution missing, overdue or invalid timestamp' }
                               elseif ($running) { 'Watchdog running within allowed window' }
                               elseif ($info.LastTaskResult -ne 0) { 'Watchdog task result nonzero' }
                               else { 'Recovery schedule healthy' }
                        $minutes = if ($validDate) { [math]::Round($hours * 60,1) } else { 'unknown' }
                        $msg = "$why; state=$($task.State); 1m trigger=$($repeat.Count -gt 0); result=$($info.LastTaskResult); age=${minutes}m (max 5m)"
                    }

                    if ($item.name -eq 'Docker | VHDX Maintenance Task' -and -not $validDate -and $v43PendingMessage) {
                        $up = $task.State -ne 'Disabled' -and $info.NextRunTime -gt $now
                        $msg = if ($up) {
                            "Awaiting first scheduled execution: $($info.NextRunTime.ToString('s'))"
                        } else {
                            'First scheduled execution missing or overdue'
                        }
                    }

                    if ($item.name -eq 'Docker | Shared Network Guard Task') {
                        $up = $false
                        $network = 'homelab-network'
                        $missing = @()

                        if ($task.State -eq 'Disabled') {
                            $msg = 'Network Guard task disabled | Kuma checks skipped'
                        }
                        elseif (-not $dockerInfo -or $dockerError) {
                            $msg = "Docker Engine unavailable: $dockerError"
                        }
                        else {
                            $networkPresent = $false

                            try {
                                docker network inspect $network *> $null
                                $networkPresent = $LASTEXITCODE -eq 0
                            }
                            catch {
                                $networkPresent = $false
                            }

                            if (-not $networkPresent) {
                                $msg = "Required Docker network missing: $network"
                            }
                            else {
                                # Read the guard's literal list without running its Docker maintenance actions.
                                $guardPath = 'D:\Scripts\Docker\Ensure-DockerSharedNetwork.ps1'
                                $guardErrors = $null
                                $guardScript = [System.Management.Automation.Language.Parser]::ParseFile($guardPath, [ref]$null, [ref]$guardErrors)
                                $approval = $guardScript.Find({
                                    param($node)
                                    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                                        $node.Left.Extent.Text -eq '$approved' -and $node.Operator -eq 'Equals'
                                }, $false)
                                if ($guardErrors -or -not $approval) { throw 'Cannot read Docker Network Guard approved containers' }
                                $approvedContainers = $approval.Right.Expression.SafeGetValue()
                                if (-not $approvedContainers.Count) { throw 'Docker Network Guard approved list is empty' }

                                $verifiedContainerCount = 0
                                $hvInspected = @{}
                                $gsc = $containers['artex-gsc']
                                $standaloneGsc = $gsc.Name -ceq '/artex-gsc' -and
                                    -not $gsc.Config.Labels.'com.docker.compose.project' -and
                                    -not $gsc.Config.Labels.'com.docker.compose.service' -and
                                    $gsc.Image -ceq 'sha256:d56381e83e300dcbca06ad17475d877a648a0f59263f45330da9d7d4c4c3bf05'
                                foreach ($c in $containers.Values) {
                                    if ($c.State.Running -ne $true) {
                                        continue
                                    }

                                    # WUD-KUMA91-NETWORK-EXCLUSIONS-V1
                                    $wudKuma91ContainerName = $c.Name.TrimStart('/')
                                    if ($wudKuma91ContainerName -ceq 'nextcloud-aio-borgbackup') {
                                        $aioLinks = @($c.NetworkSettings.Networks.PSObject.Properties)
                                        $aioRepo = @($c.Mounts | Where-Object Destination -CEQ '/mnt/borgbackup')
                                        if ($c.Config.Image -cne 'ghcr.io/nextcloud-releases/aio-borgbackup:latest' -or
                                            $c.HostConfig.Privileged -ne $false -or $c.HostConfig.NetworkMode -cne 'nextcloud-aio' -or
                                            $aioLinks.Count -ne 1 -or $aioLinks[0].Name -cne 'nextcloud-aio' -or
                                            $aioLinks[0].Value.NetworkID -cnotmatch '^[a-f0-9]{64}$' -or
                                            $aioLinks[0].Value.NetworkID -cne $containers['nextcloud-aio-mastercontainer'].NetworkSettings.Networks.'nextcloud-aio'.NetworkID -or
                                            @($c.HostConfig.PortBindings.PSObject.Properties).Count -or
                                            $aioRepo.Count -ne 1 -or $aioRepo[0].Source -cne '/run/desktop/mnt/host/d/Nextcloud/Backups') {
                                            $missing += 'AIO Borg (backup network or identity drift)'
                                        } else { $verifiedContainerCount++ }
                                        continue
                                    }
                                    # A Visualizer network must be owned by the same Compose project as every member.
                                    $hvLabels = $c.Config.Labels
                                    $hvOwner = $hvLabels.'io.homelab.visualizer.owner'
                                    $hvProject = $hvLabels.'com.docker.compose.project'
                                    if ($null -ne $hvOwner -or $hvProject -clike 'hv-*') {
                                        $verifiedContainerCount++
                                        try {
                                            $hvService = $hvLabels.'com.docker.compose.service'
                                            $hvName = $hvProject + '_default'
                                            $hvNetworks = @($c.NetworkSettings.Networks.PSObject.Properties)
                                            if ([string]$hvOwner -cnotmatch '^[a-f0-9]{32}$' -or $hvProject -cnotmatch '^hv-[a-z][a-z0-9-]{0,31}$' -or
                                                [string]$hvService -cnotmatch '^[a-z][a-z0-9-]{0,31}$' -or $wudKuma91ContainerName -cne "$hvProject-$hvService-1" -or
                                                $hvNetworks.Count -ne 1 -or $hvNetworks[0].Name -cne $hvName -or
                                                $c.HostConfig.NetworkMode -cne $hvName -or $c.HostConfig.Privileged -ne $false -or
                                                $c.HostConfig.ReadonlyRootfs -ne $true -or 'ALL' -notin $c.HostConfig.CapDrop -or
                                                $c.Config.Image -cne $c.Image -or $c.Image -cnotmatch '^sha256:[0-9a-f]{64}$') { throw 'Container drift' }
                                            $hvId = $hvNetworks[0].Value.NetworkID
                                            if ([string]$hvId -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid network ID' }
                                            if (-not $hvInspected.ContainsKey($hvId)) {
                                                $hvJson = docker network inspect $hvId 2>$null
                                                if ($LASTEXITCODE -ne 0) { throw 'Network unavailable' }
                                                $hvInspected[$hvId] = @((($hvJson -join "`n") | ConvertFrom-Json))[0]
                                            }
                                            $hvNet = $hvInspected[$hvId]
                                            if ($hvNet.Id -cne $hvId -or $hvNet.Name -cne $hvName -or $hvNet.Driver -cne 'bridge' -or
                                                $hvNet.Labels.'io.homelab.visualizer.owner' -cne $hvOwner -or
                                                $hvNet.Labels.'com.docker.compose.project' -cne $hvProject -or
                                                $hvNet.Labels.'com.docker.compose.network' -cne 'default' -or
                                                $c.Id -cnotin $hvNet.Containers.PSObject.Properties.Name) { throw 'Network drift' }
                                            $hvPublished = $false
                                            foreach ($hvMember in $hvNet.Containers.PSObject.Properties) {
                                                $hvPeer = $containers[$hvMember.Value.Name]
                                                if ($hvPeer.Id -cne $hvMember.Name -or $hvPeer.Config.Labels.'io.homelab.visualizer.owner' -cne $hvOwner -or
                                                    $hvPeer.Config.Labels.'com.docker.compose.project' -cne $hvProject) { throw 'Unexpected member' }
                                            }
                                            foreach ($hvPeer in $containers.Values) {
                                                if ($hvPeer.Config.Labels.'com.docker.compose.project' -cne $hvProject) { continue }
                                                if ($hvPeer.Config.Labels.'io.homelab.visualizer.owner' -cne $hvOwner) { throw 'Foreign project member' }
                                                foreach ($hvPort in $hvPeer.HostConfig.PortBindings.PSObject.Properties) {
                                                    foreach ($hvBinding in $hvPort.Value) {
                                                        if ($hvBinding.HostIp -cne '127.0.0.1') { throw 'Unexpected binding' }
                                                        $hvPublished = $true
                                                    }
                                                }
                                            }
                                            if ($hvNet.Internal -ne (-not $hvPublished)) { throw 'Isolation changed' }
                                        } catch {
                                            $missing += "$wudKuma91ContainerName ($(Get-NetworkCheckFailure $_))"
                                        }
                                        continue
                                    }
                                    if ($hvProject -cmatch '^oc-round([0-9]+)$') {
                                        $round = $Matches[1]
                                        $verifiedContainerCount++
                                        try {
                                            $projectDir = "D:\AI\OpenCode-Acceptance\notes-round$round"
                                            $bridge = $hvProject + '_local'
                                            $links = @($c.NetworkSettings.Networks.PSObject.Properties)
                                            $ports = @($c.HostConfig.PortBindings.PSObject.Properties)
                                            if ($hvLabels.'com.docker.compose.service' -cne 'notes' -or
                                                $hvLabels.'com.docker.compose.project.working_dir' -ine $projectDir -or
                                                $hvLabels.'com.docker.compose.project.config_files' -ine "$projectDir\compose.yaml" -or
                                                $wudKuma91ContainerName -cne "$hvProject-notes-1" -or
                                                $c.Config.Image -cne 'python:3.12-slim' -or $c.HostConfig.Privileged -ne $false -or
                                                $ports.Count -ne 1 -or $ports[0].Name -cne '8080/tcp' -or $ports[0].Value.Count -ne 1 -or
                                                $ports[0].Value[0].HostIp -cne '127.0.0.1' -or $ports[0].Value[0].HostPort -cne '48761' -or
                                                $links.Count -ne 1 -or $links[0].Name -cne $bridge -or
                                                $links[0].Value.NetworkID -cnotmatch '^[a-f0-9]{64}$') { throw 'Unexpected notes service' }
                                            $net = @(docker network inspect $links[0].Value.NetworkID | ConvertFrom-Json)[0]
                                            if ($LASTEXITCODE -or $net.Name -cne $bridge -or $net.Driver -cne 'bridge' -or
                                                $net.Labels.'com.docker.compose.project' -cne $hvProject -or
                                                $net.Labels.'com.docker.compose.network' -cne 'local' -or
                                                @($net.Containers.PSObject.Properties).Count -ne 1 -or
                                                $c.Id -cnotin $net.Containers.PSObject.Properties.Name) { throw 'Unexpected notes network' }
                                        } catch {
                                            $missing += "$wudKuma91ContainerName ($(Get-NetworkCheckFailure $_))"
                                        }
                                        continue
                                    }
                                    # Only the application may also join the shared bridge.
                                    if ($hvProject -eq 'artex' -or $wudKuma91ContainerName -like 'artex-*') {
                                        $verifiedContainerCount++
                                        try {
                                            $service = $hvLabels.'com.docker.compose.service'
                                            $layout = @{
                                                'artex' = @('artex_default','artex_runner-net','capture-net')
                                                'artex-runner' = @('artex_runner-net')
                                                'postgres' = @('artex_default')
                                                'ghidra' = @('artex_ghidra-internal')
                                                'gsc-scanner' = @('artex_runner-net')
                                                'mcp-rea' = @('artex_default')
                                                'scopesentry' = @('artex_default','artex_runner-net')
                                                'scopesentry-mongo' = @('artex_default','artex_runner-net')
                                                'scopesentry-redis' = @('artex_default','artex_runner-net')
                                            }
                                            $webFiles = $containers['artex-web'].Config.Labels.'com.docker.compose.project.config_files'
                                            if ($webFiles -split ',' -match '(^|[\\/])docker-compose\.ghidra\.yml$') {
                                                $layout['artex'] += 'artex_ghidra-internal'
                                            }
                                            $serviceNames = @{
                                                'artex'='artex-web'; 'artex-runner'='artex-runner'; 'postgres'='artex-db'
                                                'ghidra'='artex-ghidra-1'; 'gsc-scanner'='artex-gsc'
                                                'mcp-rea'='artex-mcp-rea'
                                                'scopesentry'='artex-scopesentry'
                                                'scopesentry-mongo'='artex-scopesentry-mongo'
                                                'scopesentry-redis'='artex-scopesentry-redis'
                                            }
                                            if ($standaloneGsc -and $wudKuma91ContainerName -ceq 'artex-gsc') {
                                                $service = 'gsc-scanner'
                                            } elseif ($hvProject -cne 'artex') { throw 'Project drift' }
                                            if ($service -cnotin $layout.Keys -or
                                                $wudKuma91ContainerName -cne $serviceNames[$service] -or $c.HostConfig.Privileged -ne $false) { throw 'Service drift' }
                                            $links = @($c.NetworkSettings.Networks.PSObject.Properties)
                                            if ($service -ceq 'artex' -and $network -cin $links.Name) {
                                                $shared = $c.NetworkSettings.Networks.$network
                                                if ($shared.NetworkID -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid shared network ID' }
                                                $sharedBridge = @(docker network inspect $network | ConvertFrom-Json)[0]
                                                if ($LASTEXITCODE -or $sharedBridge.Id -cne $shared.NetworkID -or
                                                    $sharedBridge.Driver -cne 'bridge' -or $c.Id -cnotin $sharedBridge.Containers.PSObject.Properties.Name) {
                                                    throw 'Shared network drift'
                                                }
                                                $links = @($links | Where-Object Name -cne $network)
                                            }
                                            if ($links.Count -ne $layout[$service].Count) { throw 'Network count changed' }
                                            foreach ($link in $links) {
                                                $artexNetworkId = $link.Value.NetworkID
                                                if ($link.Name -cnotin $layout[$service] -or $artexNetworkId -cnotmatch '^[a-f0-9]{64}$') { throw 'Unexpected bridge' }
                                                if (-not $hvInspected.ContainsKey($artexNetworkId)) {
                                                    $artexJson = docker network inspect $artexNetworkId 2>$null
                                                    if ($LASTEXITCODE -ne 0) { throw 'Bridge unavailable' }
                                                    $hvInspected[$artexNetworkId] = @(($artexJson -join "`n") | ConvertFrom-Json)[0]
                                                }
                                                $bridge = $hvInspected[$artexNetworkId]
                                                # Docker removes the live endpoint between restart attempts.
                                                $endpointPending = $service -cin @('gsc-scanner','scopesentry','mcp-rea') -and $c.State.Restarting -eq $true -and $link.Value.EndpointID -ceq ''
                                                if ($bridge.Id -cne $artexNetworkId -or $bridge.Name -cne $link.Name -or $bridge.Driver -cne 'bridge' -or
                                                    $bridge.Internal -ne ($link.Name -ne 'artex_default') -or
                                                    $bridge.Labels.'com.docker.compose.project' -cne 'artex' -or
                                                    $bridge.Labels.'com.docker.compose.network' -cne ($link.Name -creplace '^artex_', '') -or
                                                    ($c.Id -cnotin $bridge.Containers.PSObject.Properties.Name -and -not $endpointPending)) { throw 'Bridge drift' }
                                                foreach ($member in $bridge.Containers.PSObject.Properties) {
                                                    $peer = $containers[$member.Value.Name]
                                                    $peerService = $peer.Config.Labels.'com.docker.compose.service'
                                                    if ($link.Name -ceq 'artex_default' -and $member.Value.Name -ceq 'local-nginx-proxy-manager') {
                                                        $proxyNetworks = $peer.NetworkSettings.Networks
                                                        if ($peer.Id -cne $member.Name -or $peer.Name -cne '/local-nginx-proxy-manager' -or
                                                            $peer.Config.Labels.'com.docker.compose.project' -cne 'local-proxy' -or
                                                            $peerService -cne 'nginx-proxy-manager' -or $peer.HostConfig.Privileged -ne $false -or
                                                            @($proxyNetworks.PSObject.Properties).Count -ne 2 -or
                                                            $proxyNetworks.artex_default.NetworkID -cne $artexNetworkId) { throw 'Unexpected proxy identity' }
                                                        $sharedBridge = @(docker network inspect $network | ConvertFrom-Json)[0]
                                                        if ($LASTEXITCODE -ne 0 -or $sharedBridge.Name -cne $network -or $sharedBridge.Driver -cne 'bridge' -or
                                                            $sharedBridge.Id -cne $proxyNetworks.$network.NetworkID -or
                                                            $peer.Id -cnotin $sharedBridge.Containers.PSObject.Properties.Name) { throw 'Proxy network drift' }
                                                        continue
                                                    }
                                                    if ($standaloneGsc -and $member.Value.Name -ceq 'artex-gsc') {
                                                        if ($peer.Id -cne $member.Name -or $link.Name -cne 'artex_runner-net') { throw 'Unexpected GSC peer' }
                                                        continue
                                                    }
                                                    if ($member.Value.Name -cne $serviceNames[$peerService]) { throw 'Unexpected ARTEX identity' }
                                                    if ($peer.Id -cne $member.Name -or $peer.Config.Labels.'com.docker.compose.project' -cne 'artex' -or
                                                        $link.Name -cnotin $layout[$peerService]) { throw 'Unexpected peer' }
                                                }
                                            }
                                            foreach ($port in $c.HostConfig.PortBindings.PSObject.Properties) {
                                                foreach ($binding in $port.Value) {
                                                    $allowedPort = ($service -ceq 'artex' -and $port.Name -cin @('8787/tcp','8788/tcp')) -or
                                                        ($standaloneGsc -and $service -ceq 'gsc-scanner' -and $port.Name -ceq '8001/tcp') -or
                                                        ($service -ceq 'scopesentry' -and $port.Name -ceq '8082/tcp')
                                                    if (-not $allowedPort -or
                                                        $binding.HostIp -cne '127.0.0.1' -or "$($binding.HostPort)/tcp" -cne $port.Name) { throw 'Port drift' }
                                                }
                                            }
                                        } catch {
                                            $missing += "$wudKuma91ContainerName ($(Get-NetworkCheckFailure $_))"
                                        }
                                        continue
                                    }
                                    # AWAC disposable context benchmark: verify exact isolation identity.
                                    if ($wudKuma91ContainerName -cmatch '^awac-context-test-[a-f0-9]{12}$') {
                                        $testNetworks = @($c.NetworkSettings.Networks.PSObject.Properties.Name)
                                        $production = $containers['ollama']
                                        $modelMount = @($c.Mounts | Where-Object { $_.Destination -eq '/test-models' -and $_.Type -eq 'bind' -and $_.RW -eq $false })
                                        $prodMount = @($production.Mounts | Where-Object { $_.Destination -eq '/root/.ollama' -and $_.Type -eq 'bind' })
                                        if ($production -and $c.Image -ceq $production.Image -and
                                            $c.Config.Labels.'org.local.awac.context-test' -ceq $wudKuma91ContainerName -and
                                            $c.HostConfig.NetworkMode -ceq 'none' -and $testNetworks.Count -eq 1 -and $testNetworks[0] -ceq 'none' -and
                                            ($null -eq $c.HostConfig.PortBindings -or @($c.HostConfig.PortBindings.PSObject.Properties).Count -eq 0) -and $c.HostConfig.RestartPolicy.Name -in @('','no') -and
                                            @($c.Mounts).Count -eq 1 -and $modelMount.Count -eq 1 -and $prodMount.Count -eq 1 -and
                                            $modelMount[0].Source.TrimEnd('/','\').Replace('\','/') -ieq ($prodMount[0].Source.TrimEnd('/','\').Replace('\','/') + '/models')) {
                                            continue
                                        }
                                        $missing += "$wudKuma91ContainerName (benchmark isolation drift)"
                                        continue
                                    }
                                    # AWAC: validate private backend rather than exempting it blindly.
                                    if ($wudKuma91ContainerName -in @('local-whispersubs-gpu-worker','local-whispersubs-chunk-proxy')) {
                                        $wn = @($c.NetworkSettings.Networks.PSObject.Properties.Name)
                                        if ($wudKuma91ContainerName -eq 'local-whispersubs-gpu-worker') {
                                            if ($wn.Count -ne 1 -or 'awac-whisper-private' -notin $wn) { $missing += 'Whisper worker (private network drift)' }
                                        } elseif ($wn.Count -ne 2 -or 'awac-whisper-private' -notin $wn -or $network -notin $wn) { $missing += 'Whisper proxy (network drift)' }
                                        $verifiedContainerCount++
                                        continue
                                    }
                                    if ($wudKuma91ContainerName -eq 'ollama') {
                                        $awacNetworks = @($c.NetworkSettings.Networks.PSObject.Properties.Name)
                                        if ($awacNetworks.Count -ne 1 -or $awacNetworks[0] -ne 'awac-ollama-private') { $missing += 'ollama (private network drift)' }
                                        $verifiedContainerCount++
                                        continue
                                    }
                                    if ($wudKuma91ContainerName -notin $approvedContainers) {
                                        $links = @($c.NetworkSettings.Networks.PSObject.Properties.Name)
                                        if ($network -in $links) {
                                            # The guard also permits these Compose-owned attachments by identity.
                                            $project = switch -CaseSensitive ($wudKuma91ContainerName) {
                                                'dashboarr-backend' { 'dashboarr' }
                                                'local-pocketrisu' { 'pocketrisu' }
                                                default { $null }
                                            }
                                            $service = if ($project -eq 'dashboarr') { 'dashboarr-backend' } else { $project }
                                            $composeFiles = $hvLabels.'com.docker.compose.project.config_files' -split ','
                                            $validFiles = $composeFiles.Count -eq 1
                                            if ($project -ceq 'pocketrisu' -and $composeFiles.Count -eq 2 -and
                                                $composeFiles[1] -imatch '\AD:\\Docker\\Maintenance\\WUD-Custom-Updates\\managed-receipts\\manual-[a-f0-9]{32}\\candidate\.json\z') {
                                                $receiptPath = Join-Path (Split-Path $composeFiles[1]) 'receipt.json'
                                                $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
                                                $validFiles = $receipt.Container -ceq 'local-pocketrisu' -and $receipt.Status -ceq 'Healthy'
                                            }
                                            if (!$project -or $hvProject -cne $project -or
                                                $hvLabels.'com.docker.compose.service' -cne $service -or
                                                !$validFiles -or $composeFiles[0] -ine "D:\Docker\Compose\$project\compose.yaml") {
                                                $missing += "$wudKuma91ContainerName (unexpected shared network member)"
                                            }
                                        }
                                        $violations = @(
                                            if ('awac-ollama-private' -in $links) { 'on private Ollama network' }
                                            if ('awac-whisper-private' -in $links) { 'on private Whisper network' }
                                            if ($c.HostConfig.NetworkMode -eq 'host') { 'host networking' }
                                            if ($c.HostConfig.Privileged) { 'privileged container' }
                                        )
                                        if ($violations.Count) {
                                            $missing += "$wudKuma91ContainerName ($($violations -join ', '))"
                                        }
                                        continue
                                    }
                                    $verifiedContainerCount++
                                    $attached = $false
                                    $networks = $c.NetworkSettings.Networks

                                    if ($null -ne $networks) {
                                        $attached = @(
                                            $networks.PSObject.Properties.Name
                                        ) -contains $network
                                    }

                                    if (-not $attached) {
                                        $missing += "$($c.Name.TrimStart('/')) (missing from $network)"
                                    }
                                }

                                $awacBackend = @($containers.Values | Where-Object { $_.Name -eq '/ollama' -and $_.State.Running -eq $true })
                                if ($awacBackend.Count -ne 1) { $missing += 'ollama (not running)' }
                                $awacGateway = @($containers.Values | Where-Object { $_.Name -eq '/awac-gateway' -and $_.State.Running -eq $true })
                                if ($awacGateway.Count -ne 1) { $missing += 'awac-gateway (not running)' }
                                else {
                                    $awacGatewayNetworks = @($awacGateway[0].NetworkSettings.Networks.PSObject.Properties.Name)
                                    if ($awacGatewayNetworks.Count -ne 2 -or 'awac-ollama-private' -notin $awacGatewayNetworks -or $network -notin $awacGatewayNetworks) { $missing += 'awac-gateway (network drift)' }
                                }
                                if (@($containers.Values | Where-Object { $_.Name -eq '/local-whispersubs-chunk-proxy' -and $_.State.Running -eq $true }).Count -ne 1) { $missing += 'Whisper proxy (not running)' }
                                $up = $missing.Count -eq 0

                                if ($up) {
                                    $msg = "Kuma network checks passed on $network ($verifiedContainerCount running containers)"
                                }
                                else {
                                    $msg = "Kuma network checks failed on $network | $($missing -join ', ')"
                                }
                            }
                        }
                        if ($task.State -ne 'Disabled') {
                            $msg = "Network Guard task=$($task.State), last result=$($info.LastTaskResult) | $msg"
                        }
                    }
                }
            }
            'disk' {
                $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($item.target)'"
                if ($disk -and $disk.Size -gt 0) {
                    $pct = [math]::Round(100 * $disk.FreeSpace / $disk.Size, 1)
                    $up = $pct -ge 10
                    $msg = "Free disk space: $pct% on $($item.target)"
                } else { $msg = "Disk $($item.target) unavailable" }
            }
            'inference' {
                # Perform a fresh inference test on every collector execution.
                # No cached status, message, or timestamp is consulted or stored.
                foreach ($key in @('inference_utc', 'inference_up', 'inference_message')) {
                    if ($state.ContainsKey($key)) { $null = $state.Remove($key) }
                }
                try {
                    $ps = Invoke-RestMethod `
                        -Uri 'http://127.0.0.1:11434/api/ps' `
                        -TimeoutSec 10

                    $loaded = @($ps.models | Where-Object { $_.name })
                    if ($loaded.Count -eq 0) {
                        $up = $false
                        $msg = 'No model currently loaded for inference probe'
                    } else {
                        $model = [string]$loaded[0].name
                        $payload = @{
                            model = $model
                            prompt = 'Reply OK'
                            stream = $false
                            options = @{
                                num_predict = 1
                            }
                        } | ConvertTo-Json -Depth 6 -Compress

                        $result = Invoke-RestMethod `
                            -Uri 'http://127.0.0.1:11434/api/generate' `
                            -Method Post `
                            -Body $payload `
                            -ContentType 'application/json' `
                            -TimeoutSec 90

                        $up = $result.done -eq $true -and
                              $null -ne $result.response
                        $msg = "Inference probe: model=$model, done=$($result.done)"
                    }
                } catch {
                    $up = $false
                    $msg = "Inference failed: $($_.Exception.Message)"
                }
            }
            default { throw "Unknown health check: $($item.kind)" }
        }
    } catch { $up = $false; $msg = $_.Exception.Message }
    if ($item.kind -eq 'task' -and $v43PendingMessage) { $msg = $v43PendingMessage + '; ' + $msg }
    # WUDGuardTaskRestartGraceV1
    # Keep this logic strictly scoped to the WUD Scan Staleness Guard task monitor.
    if ($item.kind -eq 'task' -and [string]$item.target -eq '\HomeLab\Docker\WUD\MonitorScanAge') {
        if (-not $state.ContainsKey('WUDGuardGraceV1') -or $state.WUDGuardGraceV1 -isnot [System.Collections.IDictionary]) {
            $state.WUDGuardGraceV1 = @{}
        }
        $guard = $state.WUDGuardGraceV1
        $checkNow = Get-Date
        $taskData = Get-CollectorTask $item.target
        $taskInfo = $taskData
        $taskEnabled = $null -ne $taskData -and $taskData.State -ne 'Disabled'
        $resultCode = if ($taskInfo) { [long]$taskInfo.LastTaskResult } else { -1L }
        $refused = $taskEnabled -and $resultCode -in @(2147946720L, -2147020576L)
        $nextRun = if ($taskInfo) { $taskInfo.NextRunTime } else { [datetime]::MinValue }
        $nextPending = $nextRun -gt $checkNow
        $maxHours = [double]$item.max_age_hours
        if ($maxHours -le 0) { $maxHours = 24 }

        $wudRealSuccess = $up
        $wudConfirmDown = $false
        if ($up) {
            # A successful task result must be confirmed twice, 15 seconds apart,
            # when recovering from a previously reported DOWN.
            if ($guard.ReportedDown -eq $true) {
                Start-Sleep -Seconds 15
                $secondTask = Get-CollectorTask $item.target
                $secondInfo = $secondTask
                $secondOk = $null -ne $secondTask -and $secondTask.State -ne 'Disabled' -and
                    $null -ne $secondInfo -and [long]$secondInfo.LastTaskResult -eq 0 -and
                    $secondInfo.LastRunTime.Year -ge 2025 -and
                    ((Get-Date) - $secondInfo.LastRunTime).TotalHours -ge -0.05 -and
                    ((Get-Date) - $secondInfo.LastRunTime).TotalHours -le $maxHours
                if (-not $secondOk) {
                    $up = $false
                    $msg = 'WUD guard recovery awaiting second successful readiness check'
                }
            }
            if ($up) {
                $guard.Remove('FirstBadUtc') | Out-Null
                $guard.Remove('FirstRefusedUtc') | Out-Null
                $guard.Remove('OriginalNextRunUtc') | Out-Null
                $guard.LastGoodUtc = (Get-Date).ToUniversalTime().ToString('o')
                # Clear ReportedDown only once Kuma accepts the UP heartbeat.
            }
        }
        if (-not $up) {
            if (-not $guard.ContainsKey('FirstBadUtc')) {
                $guard.FirstBadUtc = $checkNow.ToUniversalTime().ToString('o')
            }
            $badSince = [datetime]::Parse([string]$guard.FirstBadUtc).ToUniversalTime()
            $badAge = ((Get-Date).ToUniversalTime() - $badSince).TotalMinutes

            # 0x800710E0 means Task Scheduler refused the launch request.
            # Do not equate this with a failed WUD scan. Allow the already-scheduled
            # next attempt plus 5 minutes, but never extend the initial allowance
            # beyond 24 hours by repeatedly advancing the next-run time.
            $waitForNextAttempt = $false
            if ($refused) {
                if (-not $guard.ContainsKey('FirstRefusedUtc')) {
                    $guard.FirstRefusedUtc = $checkNow.ToUniversalTime().ToString('o')
                    if ($nextPending) { $guard.OriginalNextRunUtc = $nextRun.ToUniversalTime().ToString('o') }
                }
                if ($guard.ContainsKey('OriginalNextRunUtc')) {
                    $deadline = [datetime]::Parse([string]$guard.OriginalNextRunUtc).ToUniversalTime().AddMinutes(5)
                    $firstRefused = [datetime]::Parse([string]$guard.FirstRefusedUtc).ToUniversalTime()
                    $cap = $firstRefused.AddHours([math]::Min($maxHours,24))
                    if ($deadline -gt $cap) { $deadline = $cap }
                    $waitForNextAttempt = (Get-Date).ToUniversalTime() -lt $deadline
                }
            }
            if ($taskEnabled -and $guard.ReportedDown -ne $true -and ($badAge -lt 5 -or $waitForNextAttempt)) {
                # Kuma push heartbeats must continue during recovery. A short-lived
                # transitional state is treated as UP, rather than letting its
                # heartbeat expire and creating another false DOWN alert.
                $up = $true
                $until = if ($waitForNextAttempt) { 'next scheduled attempt' } else { '5-minute grace' }
                $msg = "WUD guard transient task result=$resultCode; awaiting $until (local checks only for actual failure)"
            } else {
                $wudConfirmDown = $true
            }
        }
    }
    $rawUp = $up
    $decision = Resolve-RestartAwareStatus -Monitor $item -ObservedUp $up -ObservedMessage $msg `
        -CollectorState $state -CheckTime (Get-Date) -SystemBoot $windowsBoot `
        -ContainerSnapshots $containers -DockerAvailable ([bool]$dockerInfo -and -not $dockerError)
    $up = [bool]$decision.Up
    $msg = [string]$decision.Message
    if ($decision.Pending) { $startupSuppressed++ }
    $eligible = $routinePushNames -ccontains [string]$item.name
    $routineKey = [string]$item.name
    $identity = ''
    if ($eligible) {
        $identityBytes = [Text.Encoding]::UTF8.GetBytes(($item | ConvertTo-Json -Depth 20 -Compress))
        $identity = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($identityBytes))
    }
    $pending = [bool]$decision.Pending -or ([bool]$up -and $item.kind -eq 'task' -and [bool]$v43PendingMessage)
    $v43PendingMessage = ''
    $shouldSend = Get-RoutinePushDecision -Eligible $eligible -Up $up -Pending $pending `
        -Record $routinePushRecords[$routineKey] -Identity $identity -UtcNow ([datetime]::UtcNow)
    if (-not $shouldSend) {
        $skippedUpCount++
        if ($VerboseResults) { Write-Host "UP (routine push skipped) $($item.name): $msg" }
        continue
    }
    $sent = Send-KumaPush $item $up $msg -RequireAck:$eligible
    if ($eligible) {
        if ($sent) {
            $routinePushRecords[$routineKey] = @{ Up=($up -and -not $pending); Identity=$identity; AckUtc=[datetime]::UtcNow.ToString('o') }
        } else {
            $routinePushRecords.Remove($routineKey) | Out-Null
        }
    }
    if ($item.kind -eq 'task' -and [string]$item.target -eq '\HomeLab\Docker\WUD\MonitorScanAge' -and $sent) {
        if ($wudConfirmDown) { $state.WUDGuardGraceV1.ReportedDown = $true }
        elseif ($wudRealSuccess -and $up) { $state.WUDGuardGraceV1.ReportedDown = $false }
    }
    if ($sent -and $up) { $okCount++ } else { $failedCount++ }
    if ($VerboseResults) { Write-Host "$(if($up){'UP  '}else{'DOWN'}) $($item.name): $msg" }
}
# Commit the state atomically before removing the interruption marker.
$stateTemp = "$stateFile.$PID.tmp"
[IO.File]::WriteAllText($stateTemp, ($state | ConvertTo-Json -Depth 5))
if ([IO.File]::Exists($stateFile)) {
    # Explicit nonempty backup path avoids PowerShell null-string binding on Windows.
    $stateBackup = "$stateFile.$PID.$([guid]::NewGuid().ToString('N')).replace-backup"
    [IO.File]::Replace($stateTemp, $stateFile, $stateBackup)
    [IO.File]::Delete($stateBackup)
} else {
    [IO.File]::Move($stateTemp, $stateFile)
}
Add-Content -LiteralPath $logFile -Value "$(Get-Date -Format o) checks=$($okCount+$failedCount+$skippedUpCount) up=$($okCount+$skippedUpCount) routine_skipped=$skippedUpCount failed_or_down=$failedCount transient_grace=$startupSuppressed"

Remove-Item -LiteralPath $runMarker -ErrorAction Stop

# UDPUtilizationV1: independent measurement after normal collector completion.
try {
    & (Join-Path $root 'Measure-UdpUtilization-V1.ps1')
} catch {
    Add-Content -LiteralPath $logFile -Value "$(Get-Date -Format o) UDP MONITOR FAILED: $($_.Exception.GetType().Name)"
}
