<#
.SYNOPSIS
Search for missing Sonarr episodes within retry limits.
.DESCRIPTION
Uses Missing episodes to produce Search activity.
.EXAMPLE
Get-Help .\Fix-Sonarr-AutoAcquire.ps1 -Full
.NOTES
Name: Fix-Sonarr-AutoAcquire.ps1
Component: Sonarr-AutoAcquire
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Scheduled backlog search
Parameters: -Mode Preview or Sweep, -MaxPerSweep, -RetryHours . Defaults and requirements — Mode = 'Preview', MaxPerSweep = 25, RetryHours = 24
Dependencies: Sonarr API
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Missing episodes
Outputs: Search activity
Logging: Worker output and local state
ExitCodes: See worker output and scheduler result
SideEffects: Sweep requests episode searches
Recovery: Review the queue and retry window before another sweep
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Preview','Sweep')][string]$Mode = 'Preview',
    [ValidateRange(1,100)][int]$MaxPerSweep = 25,
    [ValidateRange(1,168)][int]$RetryHours = 24
)
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Maintenance\Sonarr-AutoAcquire'
$base = 'http://127.0.0.1:8989/api/v3'
$statePath = Join-Path $root 'acquisition-v2.json'
$logPath = Join-Path $root 'run.log'
function Get-RetryDelay([int]$Failures, [int]$NormalHours) {
    if ($Failures -eq 0) { return $NormalHours }
    if ($Failures -lt 3) { return 6 }
    return [math]::Min(168, 24 * [math]::Pow(2, [math]::Min(3, $Failures - 3)))
}
function Find-PendingCommand($Receipt, $Commands) {
    if (-not $Receipt.request -or -not $Receipt.Contains('priorMaxId')) { return }
    $r = $Receipt.request
    foreach ($c in $Commands) {
        if (-not $c.body -or -not $c.queued -or [long]$c.id -le [long]$Receipt.priorMaxId -or $c.name -ne $r.name) { continue }
        if (([datetimeoffset]$c.queued).UtcDateTime -lt ([datetimeoffset]$Receipt.submitted).UtcDateTime.AddSeconds(-2)) { continue }
        if ($r.name -eq 'SeasonSearch' -and $c.body.seriesId -eq $r.seriesId -and $c.body.seasonNumber -eq $r.seasonNumber) { $c }
        elseif ($r.name -eq 'EpisodeSearch' -and $null -ne $c.body.episodeIds) {
            if ((@($c.body.episodeIds | Sort-Object) -join ',') -eq (@($r.episodeIds | Sort-Object) -join ',')) { $c }
        }
    }
}
function Log($message) {
    $line = "$(Get-Date -Format o) V4 $message"
    if ($Mode -eq 'Sweep') { Add-Content -LiteralPath $logPath -Value $line -Encoding utf8 }
    Write-Host $line
}
function Read-Api($path) {
    $r = Invoke-RestMethod "$base/$path" -Headers $headers -TimeoutSec 30
    if ($r -is [array]) { foreach ($entry in $r) { $entry } } else { $r }
}
function Read-Pages($path) {
    $page = 1
    $seen = 0
    do {
        $r = Read-Api "$path&page=$page&pageSize=250"
        if ($null -eq $r.totalRecords -or $null -eq $r.records) { throw 'Invalid paginated API response' }
        $records = @($r.records)
        foreach ($entry in $records) { $entry }
        $seen += $records.Count
        if ($records.Count -eq 0 -and $seen -lt $r.totalRecords) { throw 'Incomplete API pagination' }
        $page++
        if ($page -gt 1000) { throw 'Pagination safety limit reached' }
    } while ($seen -lt $r.totalRecords)
}
function Save-State {
    if ($Mode -ne 'Sweep') { return }
    $temp = "$statePath.tmp"
    ConvertTo-Json -InputObject $state -Depth 20 | Set-Content -LiteralPath $temp -Encoding utf8
    [IO.File]::Move($temp,$statePath,$true)
}
# AUTOACQUIRE-RELIABILITY-V1
$maintenanceFlag = 'D:\Services\HEVC\State\MaintenanceDrain.request.json'

if (Test-Path -LiteralPath $maintenanceFlag) {
    Log 'DEFER: authorized media maintenance hold active'
    return
}

$mutex = [Threading.Mutex]::new($false,'Global\SonarrAutoAcquireV2')
$held = $false
try {
    try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (-not $held) { Log 'DEFER: another worker holds the lock'; return }
    $key = [string]([xml](Get-Content 'D:\Docker\Volumes\sonarr\config.xml' -Raw)).Config.ApiKey
    if (-not $key) { throw 'Sonarr API key unavailable' }
    $headers = @{ 'X-Api-Key' = $key }
    $now = [datetime]::UtcNow
    $state = @{ episodes = @{}; pending = $null }
    if (Test-Path -LiteralPath $statePath) {
        $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
        if ($null -eq $state.episodes -or -not $state.Contains('pending')) { throw 'Invalid recovery ledger' }
    }
    $commands = @(Read-Api 'command')
    $active = @($commands | Where-Object { $_.status -in @('started','queued','running') -and $_.name -match 'Search|Import|RefreshSeries|Rescan' })
    if ($state.pending) {
        $p = $state.pending
        $cmd = $null
        if ($p.commandId) {
            try { $cmd = Read-Api "command/$($p.commandId)" } catch {
                if ([int]$_.Exception.Response.StatusCode -ne 404) { throw }
            }
        }
        if (-not $cmd -and -not $p.commandId) {
            $matchesFound = @(Find-PendingCommand $p $commands)
            if ($matchesFound.Count -eq 1) {
                $cmd = $matchesFound[0]
                $p.commandId = [int]$cmd.id
                Save-State
                Log "RECOVERED: matching command $($cmd.id)"
            } elseif ($matchesFound.Count -gt 1) {
                Log 'DEFER: multiple matching commands; manual reconciliation required'
                return
            }
        }
        if ($cmd -and $cmd.status -in @('started','queued','running')) { Log "DEFER: tracked command $($p.commandId) still $($cmd.status)"; return }
        if (-not $cmd -and ($now - [datetime]$p.submitted).TotalHours -lt 24) { Log 'DEFER: command outcome unknown, 24-hour reconciliation hold'; return }
        if (-not $cmd -and $p.request) { Log 'ATTENTION: unresolved submission; manual reconciliation required'; return }
        $outcome = if ($cmd) { [string]$cmd.status } else { 'unknown' }
        foreach ($id in $p.ids) {
            $k = [string]$id
            $old = $state.episodes[$k]
            $failures = if ($old) { [int]$old.failures } else { 0 }
            if ($outcome -eq 'completed') { $failures = 0 } else { $failures++ }
            $delay = Get-RetryDelay $failures $RetryHours
            $state.episodes[$k] = @{ outcome = $outcome; failures = $failures; next = $now.AddHours($delay).ToString('o'); last = $now.ToString('o') }
        }
        $state.pending = $null
        Save-State
        Log "RECONCILED: command $($p.commandId) outcome=$outcome"
    }
    if ($active.Count) { Log "DEFER: active Sonarr work $($active.id -join ',')"; return }
    $pk = [string]([xml](Get-Content 'D:\Docker\Volumes\prowlarr\config.xml' -Raw)).Config.ApiKey
    if (-not $pk) { throw 'Prowlarr API key unavailable' }
    $pc = Invoke-RestMethod 'http://127.0.0.1:9696/api/v1/command' -Headers @{ 'X-Api-Key' = $pk } -TimeoutSec 20
    if (@($pc | Where-Object { $_.name -eq 'ApplicationIndexerSync' -and $_.status -in @('started','queued','running') }).Count) { Log 'DEFER: Prowlarr synchronization active'; return }
    $idx = @(Read-Api 'indexer' | Where-Object enableAutomaticSearch)
    if (-not $idx.Count) { Log 'DEFER: no automatic indexers configured'; return }
    $health = @(Read-Api 'health')
    if (@($health | Where-Object { $_.type -eq 'error' -or $_.message -match 'all indexers|no indexers|no download client' }).Count) { Log 'DEFER: blocking application health issue'; return }
    $seriesIds = @(Read-Api 'series' | Where-Object monitored | ForEach-Object { [int]$_.id })
    $queued = @(Read-Pages 'queue?includeUnknownSeriesItems=true' | ForEach-Object { $_.episodeId })
    $missing = @(Read-Pages 'wanted/missing?includeSeries=true')
    $eligible = @($missing | Where-Object { $_.monitored -and -not $_.hasFile -and $_.airDateUtc -and ([datetime]$_.airDateUtc).ToUniversalTime() -le $now -and [int]$_.seriesId -in $seriesIds -and $_.id -notin $queued })
    $due = @($eligible | Where-Object {
        $entry = $state.episodes[[string]$_.id]
        -not $entry -or (([datetimeoffset]$entry.next).UtcDateTime -le $now -and ([int]$entry.failures -lt 3 -or ([datetimeoffset]$entry.last).UtcDateTime.AddHours((Get-RetryDelay ([int]$entry.failures) $RetryHours)) -le $now))
    } | Sort-Object @{Expression={ $entry = $state.episodes[[string]$_.id]; if ($entry) { [datetime]$entry.last } else { [datetime]::MinValue } }},airDateUtc,id | Select-Object -First $MaxPerSweep)
    $exhausted = @($eligible | Where-Object { [int]$state.episodes[[string]$_.id].failures -ge 3 })
    Log "Eligible=$($eligible.Count) DueBatch=$($due.Count) BackoffTier3Plus=$($exhausted.Count)"
    if ($exhausted.Count) { Log "ATTENTION: extended retry backoff for episode IDs $($exhausted.id -join ',')" }
    $due | Select-Object id,seriesId,seasonNumber,episodeNumber | Format-Table -AutoSize | Out-Host
    # AUTOACQUIRE-SEASON-AWARE-V3
    $request = $null
    $queueRecords = @(Read-Pages 'queue?includeUnknownSeriesItems=true')

    if ($due.Count) {
        $first = $due[0]
        $sid = [int]$first.seriesId
        $season = [int]$first.seasonNumber

        $inventory = @(Read-Api "episode?seriesId=$sid")
        $seasonEpisodes = @($inventory | Where-Object {
            $_.seasonNumber -eq $season
        })

        $dueIds = @($due.id)
        $excluded = @($seasonEpisodes | Where-Object {
            $_.hasFile -or
            -not $_.monitored -or
            $_.id -notin $dueIds
        })

        $seriesQueue = @($queueRecords | Where-Object {
            $_.seriesId -eq $sid -or -not $_.seriesId
        })

        if (
            $season -gt 0 -and
            $seasonEpisodes.Count -gt 1 -and
            $excluded.Count -eq 0 -and
            $seriesQueue.Count -eq 0
        ) {
            $due = @($seasonEpisodes)
            $request = @{
                name = 'SeasonSearch'
                seriesId = $sid
                seasonNumber = $season
            }

            Log "PLAN: SeasonSearch series=$sid season=$season episodes=$($due.Count)"
        }
        else {
            Log 'PLAN: Targeted EpisodeSearch'
        }
    }

    if ($Mode -eq 'Preview' -or -not $due.Count) { return }

    # Recheck immediately before submission. Native indexer backoff is never reset.
    $finalCommands = @(Read-Api 'command')
    if (@($finalCommands | Where-Object { $_.status -in @('started','queued','running') -and $_.name -match 'Search|Import|RefreshSeries|Rescan' }).Count) { Log 'DEFER: workload appeared during preflight'; return }
    $ids = [int[]]@($due.id)

    if (-not $request) {
        $request = @{
            name = 'EpisodeSearch'
            episodeIds = $ids
        }
    }

    if (Test-Path -LiteralPath $maintenanceFlag) {
        Log 'DEFER: maintenance requested before submission'
        return
    }
    $priorMaxId = [long](($finalCommands | Measure-Object -Property id -Maximum).Maximum)
    $state.pending = @{ ids = $ids; submitted = [datetime]::UtcNow.ToString('o'); commandId = $null; request = $request; priorMaxId = $priorMaxId }
    Save-State
    $cmd = Invoke-RestMethod "$base/command" -Method Post -Headers $headers -ContentType 'application/json' -Body ($request | ConvertTo-Json -Compress) -TimeoutSec 30
    if (-not $cmd.id) { throw 'Submission outcome unknown; reconciliation hold retained' }
    $state.pending.commandId = [int]$cmd.id
    Save-State
    Log "SUBMITTED: command $($cmd.id), $($ids.Count) episodes"
} catch {
    $detail = $_.Exception.Message
    $detail = $detail -replace '(?i)(apikey=)[^&\s]+', '$1[REDACTED]'
    Log "ERROR: $detail"
    throw
} finally {
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
