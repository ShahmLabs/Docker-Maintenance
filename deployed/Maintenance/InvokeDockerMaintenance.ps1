<#
.SYNOPSIS
Evaluate disk health and retention policy.
.DESCRIPTION
Check disk health and move expired Compose backups to D:\Stale\Docker\Compose, preserving their relative paths.
.EXAMPLE
Get-Help .\InvokeDockerMaintenance.ps1 -Full
.NOTES
Name: InvokeDockerMaintenance.ps1
Component: Docker
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Docker\Maintenance\MaintainStorage
Parameters: Mode
Dependencies: Docker and the notification service
Permissions: Configured task principal
Inputs: Docker and the notification service and caller environment
Outputs: Maintenance actions and maintenance.log
Logging: Task Scheduler history and worker output
ExitCodes: Check host status and worker diagnostics
SideEffects: Run can alert on low space and move expired backups. Preview makes no changes.
Recovery: Restore individual backups to the corresponding relative path under D:\Docker\Compose.
#>
# UnifiedNotificationCallerV1
param(
    [ValidateSet('Run','Preview','Status','TestAlert')]
    [string]$Mode = 'Run'
)

$ErrorActionPreference = 'Stop'

$root = 'D:\Docker\Maintenance'
$configPath = Join-Path $root 'discord-health.json'
$statePath = Join-Path $root 'disk-alert-state.json'
$logPath = Join-Path $root 'maintenance.log'

$config = Get-Content $configPath -Raw |
    ConvertFrom-Json -AsHashtable

function Write-Log {
    param([string]$Message)

    $time = Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'
    $line = "$time | $Message"

    Add-Content -LiteralPath $logPath -Value $line -Encoding utf8

    if ($Mode -ne 'Run') {
        Write-Host $line
    }
}

function Get-DiskInfo {
    param([string]$Drive)

    $disk = Get-CimInstance Win32_LogicalDisk `
        -Filter "DeviceID='$Drive'"

    if (-not $disk -or $disk.Size -le 0) {
        throw "Unable to read drive $Drive"
    }

    $percent = 100.0 * $disk.FreeSpace / $disk.Size

    $level = if ($percent -le $config.CriticalPercent) {
        'critical'
    }
    elseif ($percent -le $config.WarningPercent) {
        'warning'
    }
    else {
        'healthy'
    }

    return [pscustomobject]@{
        Drive = $Drive
        FreePercent = [math]::Round($percent, 2)
        FreeGiB = [math]::Round($disk.FreeSpace / 1GB, 2)
        TotalGiB = [math]::Round($disk.Size / 1GB, 2)
        UsedGiB = [math]::Round(
            ($disk.Size - $disk.FreeSpace) / 1GB, 2
        )
        Level = $level
    }
}

function Send-Discord {
    param(
        [string]$Title,
        [string]$Description,
        [int]$Color,
        [object]$Disk,
        [bool]$Test = $false
    )

    $fields = @()

    if ($null -ne $Disk) {
        $fields = @(
            @{
                name = 'Drive'
                value = $Disk.Drive
                inline = $true
            },
            @{
                name = 'Free Space'
                value = "$($Disk.FreePercent)% ($($Disk.FreeGiB) GiB)"
                inline = $true
            },
            @{
                name = 'Total Capacity'
                value = "$($Disk.TotalGiB) GiB"
                inline = $true
            },
            @{
                name = 'Used Space'
                value = "$($Disk.UsedGiB) GiB"
                inline = $true
            },
            @{
                name = 'Warning Threshold'
                value = "$($config.WarningPercent)% free"
                inline = $true
            },
            @{
                name = 'Critical Threshold'
                value = "$($config.CriticalPercent)% free"
                inline = $true
            }
        )
    }

    $payload = @{
        username = $config.Username
        allowed_mentions = @{
            parse = @()
        }
        embeds = @(
            @{
                title = $Title
                description = $Description
                color = $Color
                fields = $fields
                timestamp = [datetime]::UtcNow.ToString('o')
                footer = @{
                    text = 'SHAHM Server | Asia/Amman'
                }
            }
        )
    }

    # SHAHM_SYSTEM_ALERT_MENTION_V1
    if (-not $Test) {
        $payload.content = "@everyone [Shahm's PC Server System Alerts agent here to Report!]"
        $payload.allowed_mentions.parse = @("everyone")
    }
    $body = $payload | ConvertTo-Json -Depth 12

    $result = & 'C:\Program Files\HomeLab\Maintenance\SubmitUnifiedEvent.ps1' -Source 'System Health' -PayloadJson $body -DestinationUrl $config.Webhook

    Write-Log "Discord notification delivered: $Title"
}

function Read-State {
    if (-not (Test-Path $statePath)) {
        return @{
            'C:' = @{ warned = $false; critical = $false }
            'D:' = @{ warned = $false; critical = $false }
        }
    }

    $state = Get-Content $statePath -Raw |
        ConvertFrom-Json -AsHashtable

    foreach ($drive in @('C:', 'D:')) {
        if (-not $state.ContainsKey($drive)) {
            $state[$drive] = @{
                warned = $false
                critical = $false
            }
        }
    }

    return $state
}

function Save-State {
    param([hashtable]$State)

    $temporary = "$statePath.tmp"

    $State | ConvertTo-Json -Depth 8 |
        Set-Content $temporary -Encoding utf8

    [System.IO.File]::Move(
        $temporary,
        $statePath,
        $true
    )
}

function Check-Disks {
    $state = Read-State

    foreach ($drive in @('C:', 'D:')) {
        $disk = Get-DiskInfo -Drive $drive
        $previous = $state[$drive]

        Write-Log "$drive $($disk.Level), $($disk.FreePercent)% free, $($disk.FreeGiB) GiB available"

        if ($disk.Level -eq 'healthy') {
            if ($previous.warned -or $previous.critical) {
                Send-Discord `
                    -Title "Disk Space Recovered | $drive" `
                    -Description 'Disk space has returned above the warning threshold. Warning and critical alerts are now rearmed.' `
                    -Color 3066993 `
                    -Disk $disk

                $previous.warned = $false
                $previous.critical = $false
                Save-State $state
            }

            continue
        }

        if ($disk.Level -eq 'critical') {
            if (-not $previous.critical) {
                Send-Discord `
                    -Title "Disk Space Critical | $drive" `
                    -Description 'Free space has reached the critical threshold. Storage usage requires attention.' `
                    -Color 15158332 `
                    -Disk $disk

                $previous.critical = $true
                $previous.warned = $true
                Save-State $state
            }

            continue
        }

        if ($disk.Level -eq 'warning') {
            if (-not $previous.warned) {
                Send-Discord `
                    -Title "Disk Space Warning | $drive" `
                    -Description 'Free space has reached the warning threshold. Monitor storage usage before it becomes critical.' `
                    -Color 16753920 `
                    -Disk $disk

                $previous.warned = $true
                Save-State $state
            }
        }
    }
}

function Get-ExpiredBackups {
    $composeRoot = 'D:\Docker\Compose'
    $cutoff = (Get-Date).AddDays(-$config.RetentionDays)

    if (-not (Test-Path $composeRoot)) {
        return @()
    }

    $files = Get-ChildItem $composeRoot -Recurse -File |
        Where-Object {
            $_.Name -match '\.bak-\d{8}-\d{6}$'
        }

    $candidates = foreach ($file in $files) {
        if ($file.Name -match '^(?<base>.+)\.bak-(?<stamp>\d{8}-\d{6})$') {
            $date = [datetime]::MinValue

            $valid = [datetime]::TryParseExact(
                $Matches.stamp,
                'yyyyMMdd-HHmmss',
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::None,
                [ref]$date
            )

            if ($valid) {
                [pscustomobject]@{
                    File = $file
                    Source = Join-Path $file.DirectoryName $Matches.base
                    Date = $date
                }
            }
        }
    }

    $expired = foreach ($group in ($candidates | Group-Object Source)) {
        $ordered = @($group.Group | Sort-Object Date -Descending)

        if ($ordered.Count -le $config.MinimumCopies) {
            continue
        }

        $ordered |
            Select-Object -Skip $config.MinimumCopies |
            Where-Object { $_.Date -lt $cutoff }
    }

    return @($expired)
}

switch ($Mode) {
    'TestAlert' {
        Send-Discord `
            -Title 'System Health | Test Successful' `
            -Description 'The maintenance webhook is connected. Disk monitoring runs every 4 hours. This test does not change alert history.' `
            -Color 3066993 `
            -Disk $null `
            -Test $true

        break
    }

    'Status' {
        foreach ($drive in @('C:', 'D:')) {
            Get-DiskInfo -Drive $drive
        }

        Write-Host 'Notification history:'
        Read-State | ConvertTo-Json -Depth 6

        Get-ScheduledTaskInfo `
            -TaskPath '\HomeLab\Docker\Maintenance\' -TaskName 'MaintainStorage' |
            Select-Object LastRunTime, LastTaskResult, NextRunTime

        break
    }

    'Preview' {
        foreach ($drive in @('C:', 'D:')) {
            Get-DiskInfo -Drive $drive
        }

        $expired = @(Get-ExpiredBackups)

        Write-Host "Expired backups eligible for quarantine: $($expired.Count)"

        $expired | ForEach-Object {
            $_.File.FullName
        }

        break
    }

    'Run' {
        Check-Disks

        $expired = @(Get-ExpiredBackups)

        foreach ($item in $expired) {
            $file = $item.File
            $rootPath = 'D:\Docker\Compose'
            $relative = [IO.Path]::GetRelativePath($rootPath, $file.FullName)
            $archive = 'D:\Stale\Docker\Compose'
            $destination = [IO.Path]::GetFullPath($relative, $archive)
            if (!$destination.StartsWith($archive + '\', [StringComparison]::OrdinalIgnoreCase) -or
                $file.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                throw "Unexpected backup path $relative"
            }
            foreach ($path in $file.DirectoryName, [IO.Path]::GetDirectoryName($destination)) {
                $dir = [IO.DirectoryInfo]::new($path)
                while ($dir) {
                    if ($dir.Exists -and $dir.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                        throw "Linked backup directory $dir"
                    }
                    $dir = $dir.Parent
                }
            }
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
            $hash = (Get-FileHash -LiteralPath $file.FullName).Hash
            [IO.File]::Move($file.FullName, $destination)
            if ((Get-FileHash -LiteralPath $destination).Hash -ne $hash) {
                throw "Quarantined backup verification failed for $relative"
            }
            Write-Log "Quarantined $relative SHA256=$hash"
        }

        Write-Log "Maintenance complete. Quarantined $($expired.Count) expired backups."
        break
    }
}



