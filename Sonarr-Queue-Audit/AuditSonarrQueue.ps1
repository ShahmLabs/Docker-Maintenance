<#
.SYNOPSIS
Audit Sonarr queue entries every six hours.
.DESCRIPTION
Uses Queue entries to produce Audit results.
.EXAMPLE
Get-Help .\AuditSonarrQueue.ps1 -Full
.NOTES
Name: AuditSonarrQueue.ps1
Component: Sonarr-Queue-Audit
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: AuditQueue
Parameters: -Mode Preview, Install, Run or Remove . Defaults and requirements — Mode = 'Preview'
Dependencies: Sonarr API
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Queue entries
Outputs: Audit results
Logging: Task output and local reports
ExitCodes: See worker output and scheduler result
SideEffects: Can manage the audit schedule in install or remove mode
Recovery: Use preview to check the queue before retrying
#>
[CmdletBinding()]
param(
    [ValidateSet('Preview','Install','Run','Remove')]
    [string]$Mode = 'Preview'
)
$ErrorActionPreference = 'Stop'
$TaskName = 'AuditQueue'
$Root = 'D:\Docker\Maintenance\Sonarr-Queue-Audit'
$LogRoot = 'D:\Docker\Reports\Sonarr-Queue-Audit'
$InstalledScript = Join-Path $Root 'AuditSonarrQueue.ps1'
$SonarrBase='http://127.0.0.1:8989/api/v3'
$SonarrConfig='D:\Docker\Volumes\sonarr\config.xml'

function Invoke-Monitor {
    if (-not (Test-Path -LiteralPath $SonarrConfig -PathType Leaf)) { throw 'Sonarr config missing' }
    [xml]$config=Get-Content -LiteralPath $SonarrConfig -Raw
    $key=[string]$config.Config.ApiKey
    if ([string]::IsNullOrWhiteSpace($key)) { throw 'Sonarr API key missing' }
    $headers=@{ 'X-Api-Key'=$key }
    $status=Invoke-RestMethod "$SonarrBase/system/status" -Headers $headers -TimeoutSec 30
    $page=1
    $results=[System.Collections.Generic.List[object]]::new()
    do {
        $response=Invoke-RestMethod "$SonarrBase/queue?page=$page&pageSize=100&includeEpisode=true&includeSeries=true" -Headers $headers -TimeoutSec 30
        foreach($record in @($response.records)) {
            if ($null -ne $record) { $results.Add($record) }
        }
        $page++
    } while($results.Count -lt [int]$response.totalRecords -and $page -le 30)
    $items=[System.Collections.Generic.List[object]]::new()
    foreach($q in $results) {
        $msgs=@()
        foreach($m in @($q.statusMessages)) {
            if ($null -ne $m -and $null -ne $m.messages) { $msgs += @($m.messages) }
        }
        $items.Add([pscustomobject]@{
            QueueId=[string]$q.id; DownloadId=[string]$q.downloadId
            Series=[string]$q.series.title; Episode=[string]$q.episode.title
            Title=[string]$q.title; Status=[string]$q.status
            TrackedState=[string]$q.trackedDownloadState
            TrackedStatus=[string]$q.trackedDownloadStatus
            Messages=($msgs -join ' | ')
        })
    }
    $now=Get-Date
    New-Item -ItemType Directory -Path $LogRoot -Force | Out-Null
    $out=[ordered]@{
        Timestamp=$now.ToString('o')
        SonarrVersion=[string]$status.version
        QueueCount=$items.Count
        WarningCount=@($items | Where-Object {$_.TrackedStatus -eq 'warning'}).Count
        Mode='READ ONLY'
        Queue=@($items.ToArray())
    }
    $json=$out|ConvertTo-Json -Depth 12
    $target=Join-Path $LogRoot ('Queue-'+$now.ToString('yyyyMMdd-HHmmss')+'.json')
    $json|Set-Content -LiteralPath $target -Encoding utf8
    $json|Set-Content -LiteralPath (Join-Path $LogRoot 'Latest.json') -Encoding utf8
    Write-Host "PASS: Sonarr $($status.version). Queue=$($items.Count); warnings=$($out.WarningCount)"
    if ($items.Count -gt 0) { $items.ToArray() | Format-Table QueueId,Status,TrackedStatus,TrackedState,Title -Wrap }
    Write-Host "Report: $target"
}

switch ($Mode) {
    'Run' { Invoke-Monitor }
    'Preview' {
        Write-Host "Task: $TaskName"
        Write-Host 'Local times: 00:00, 06:00, 12:00, 18:00 daily'
        Write-Host "Installed script target: $InstalledScript"
        Write-Host "Reports: $LogRoot"
        Write-Host 'The task checks Sonarr queue only. It does not change Sonarr or qBittorrent.'
        Write-Host 'Install requires -Mode Install. No scheduled task created.'
    }
    'Install' {
        $launcherPath = Join-Path $env:LOCALAPPDATA 'HomeLab\Workers\Sonarr.QueueAudit.Host.exe'
        if (!(Test-Path -LiteralPath $launcherPath -PathType Leaf) -or !(Test-Path -LiteralPath ($launcherPath.Replace('.Host.exe','.exe')) -PathType Leaf)) { throw 'Build Sonarr.QueueAudit with System-Scripts TaskLaunchers/Workers before installation.' }
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        New-Item -ItemType Directory -Path $LogRoot -Force | Out-Null
        $copyingFrom=$PSCommandPath
        if ([string]::Equals([IO.Path]::GetFullPath($copyingFrom),[IO.Path]::GetFullPath($InstalledScript),[StringComparison]::OrdinalIgnoreCase)) {
            throw 'Run Install from the Downloads script, not the installed location'
        }
        Copy-Item -LiteralPath $copyingFrom -Destination $InstalledScript -Force
        $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Mode Run' -f $InstalledScript
        $action = New-ScheduledTaskAction -Execute $launcherPath -Argument $arguments
        $triggers=@(0,6,12,18 | ForEach-Object {
            New-ScheduledTaskTrigger -Daily -At ((Get-Date).Date.AddHours($_))
        })
        $principal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
        $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew -StartWhenAvailable
        Register-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $TaskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
        $installed=Get-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $TaskName -ErrorAction Stop
        Write-Host "INSTALLED: $($installed.TaskName) State=$($installed.State)"
        Write-Host 'Daily schedule: 00:00, 06:00, 12:00, 18:00 (Windows local time)'
        Write-Host "Read-only reports: $LogRoot"
        Write-Host 'This uses the interactive user logon and runs while that user is logged in.'
    }
    'Remove' {
        Unregister-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        Write-Host "Removed task: $TaskName. Installed script and reports were not deleted."
    }
}
