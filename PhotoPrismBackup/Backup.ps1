<#
.SYNOPSIS
Verify an external PhotoPrism snapshot before rotating older automatic snapshots.
.NOTES
Name: Backup.ps1
Component: PhotoPrism
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Services\PhotoPrism\BackupSnapshot
Parameters: No command-line arguments
Dependencies: PowerShell, Docker, the configured external disk and the notification service
Permissions: Scheduled account with access to the source and backup disk
Inputs: PhotoPrism data, SQL export and config.json disk identities
Outputs: Verified snapshot and backup status notification
Logging: Logs/backup.log
ExitCodes: Zero on success. Errors produce a nonzero exit status.
SideEffects: Writes an external snapshot and can retire expired automatic snapshots.
Recovery: Preserve the last verified snapshot. Check disk identity and the failed stage before retrying.
#>
# UnifiedNotificationCallerV1
$ErrorActionPreference = 'Stop'

$config = Get-Content -LiteralPath (
    Join-Path $PSScriptRoot 'config.json'
) -Raw | ConvertFrom-Json

$logDir = Join-Path $PSScriptRoot 'Logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null

$logFile = Join-Path $logDir 'backup.log'
$mutex = $null
$locked = $false

function Write-Log {
    param([string]$Message)

    $line = '{0} | {1}' -f (
        Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    ), $Message

    Add-Content -LiteralPath $logFile -Value $line
    Write-Host $line
}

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

function Send-Discord {
    param(
        [string]$Title,
        [string]$Message,
        [int]$Color
    )

    $file = [string]$config.DiscordWebhookFile

    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        return
    }

    $url = (Get-Content -LiteralPath $file -Raw).Trim()

    if ($url -notmatch '^https://(discord\.com|discordapp\.com)/api/webhooks/') {
        Write-Log 'Discord webhook file is not a valid webhook URL.'
        return
    }

    $payload = @{
        username = 'PhotoPrism Backup | PC'
        allowed_mentions = @{ parse = @() }
        content = ''
        embeds = @(
            @{
                title = $Title
                description = (Format-NotificationDescription $Title $Message)
                color = $Color
                timestamp = (Get-Date).ToUniversalTime().ToString('o')
            }
        )
    } | ConvertTo-Json -Depth 8 -Compress

    try {
        & 'D:\Docker\Maintenance\Notification-ServiceAPI\Submit-UnifiedEvent.ps1' -Source 'PhotoPrism' -PayloadJson $payload -DestinationUrl $url | Out-Null
    }
    catch {
        Write-Log 'Discord notification delivery failed.'
    }
}

function Assert-ExternalDrive {
    $letter = [string]$config.ExternalDrive
    if ($letter -ne 'F' -or $config.ExternalRoot -ne 'F:\Backups\PhotoPrism') {
        throw 'Unexpected backup root.'
    }
    foreach ($path in 'F:\Backups','F:\Backups\PhotoPrism') {
        if ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Redirected backup root.'
        }
    }

    $partition = Get-Partition -DriveLetter $letter
    $disk = Get-Disk -Number $partition.DiskNumber
    $volume = Get-Volume -DriveLetter $letter

    $sourceDisk = (
        Get-Partition -DriveLetter D
    ).DiskNumber

    if ($partition.DiskNumber -eq $sourceDisk) {
        throw 'External backup destination is on the source disk.'
    }

    if ($disk.BusType -ne ([string]($config.ExpectedDiskBusType ?? 'USB')) -or
        $disk.FriendlyName -ne [string]$config.ExpectedDiskName -or
        $disk.UniqueId -ne [string]$config.ExpectedDiskUniqueId -or
        $volume.UniqueId -ne [string]$config.ExpectedVolumeUniqueId) {
        throw 'External disk identity verification failed.'
    }

    if ($volume.SizeRemaining -lt 1GB) {
        throw 'External backup volume has less than 1 GB free.'
    }
}

function Copy-Checked {
    param(
        [string]$Source,
        [string]$Destination,
        [string[]]$ExcludeDirs = @()
    )

    New-Item -ItemType Directory -Path $Destination -Force |
        Out-Null

    $arguments = @(
        $Source
        $Destination
        '/E'
        '/XJ'
        '/COPY:DAT'
        '/DCOPY:DAT'
        '/R:2'
        '/W:1'
        '/NP'
        '/NFL'
        '/NDL'
        '/NJH'
        '/NJS'
    )

    if ($ExcludeDirs.Count -gt 0) {
        $arguments += '/XD'
        $arguments += $ExcludeDirs
    }

    & robocopy.exe @arguments | Out-Null

    if ($LASTEXITCODE -ge 8) {
        throw "Robocopy failed with exit code $LASTEXITCODE"
    }
}

function Test-Snapshot {
    param(
        [string]$Source,
        [string]$Destination
    )

    $files = @(
        Get-ChildItem -LiteralPath $Destination -Recurse -File -Force
    )

    if ($files.Count -eq 0) {
        throw 'Backup contains no files.'
    }

    $count = 0

    foreach ($file in $files) {
        $relative = [IO.Path]::GetRelativePath(
            $Destination,
            $file.FullName
        )

        $target = Join-Path $Source $relative

        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
            throw "Missing source file: $relative"
        }

        $a = (
            Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256
        ).Hash

        $b = (
            Get-FileHash -LiteralPath $target -Algorithm SHA256
        ).Hash

        if ($a -ne $b) {
            throw "SHA256 mismatch: $relative"
        }

        $count++
    }

    return $count
}

function Invoke-Retention {
    param(
        [string]$Root,
        [int]$Keep
    )

    $folders = @(
        Get-ChildItem -LiteralPath $Root -Directory |
        Where-Object {
            $_.Name -match '^auto-\d{8}-\d{6}$'
        } |
        Sort-Object Name -Descending
    )

    foreach ($folder in @($folders | Select-Object -Skip $Keep)) {
        Remove-Item -LiteralPath $folder.FullName `
            -Recurse -Force
        Write-Log "Removed expired automatic snapshot: $($folder.Name)"
    }
}

try {
    $mutex = [Threading.Mutex]::new(
        $false,
        'Local\CustomPhotoPrismExternalBackup'
    )

    $locked = $mutex.WaitOne(0)

    if (-not $locked) {
        throw 'Another PhotoPrism backup is already running.'
    }

    Write-Log '=== BACKUP STARTED ==='

    Assert-ExternalDrive
    Write-Log 'External disk identity verified.'

    $source = [string]$config.SourceRoot

    if (-not (Test-Path -LiteralPath $source -PathType Container)) {
        throw 'PhotoPrism storage is missing.'
    }

    docker info --format '{{.ServerVersion}}' 2>&1 | Out-Null

    if ($LASTEXITCODE -ne 0) {
        throw 'Docker Engine is unavailable.'
    }

    foreach ($container in @(
        'photoprism',
        'photoprism-mariadb'
    )) {
        $running = docker inspect $container `
            --format '{{.State.Running}}' 2>&1

        if ($LASTEXITCODE -ne 0 -or $running -ne 'true') {
            throw "$container is not running."
        }
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $name = "auto-$stamp"

    $external = Join-Path ([string]$config.ExternalRoot) $name
    $stage = "$external.partial"
    $sql = Join-Path $stage 'database\photoprism.sql'
    New-Item -ItemType Directory -Path $stage | Out-Null
    New-Item -ItemType Directory -Path (Split-Path $sql) | Out-Null

    Write-Log 'Creating consistent SQL database dump.'

    $containerSql = "/photoprism/storage/backup/mysql/$name.sql"

    docker exec photoprism `
        photoprism backup -i $containerSql 2>&1 |
        Out-Null

    if ($LASTEXITCODE -ne 0) {
        throw 'PhotoPrism database export failed.'
    }

    $hostSql = Join-Path $source "backup\mysql\$name.sql"

    if (-not (Test-Path -LiteralPath $hostSql -PathType Leaf)) {
        throw 'Exported SQL dump is missing.'
    }

    if ((Get-Item -LiteralPath $hostSql).Length -lt 1024) {
        throw 'Exported SQL dump is unexpectedly small.'
    }

    $hash = (Get-FileHash -LiteralPath $hostSql -Algorithm SHA256).Hash
    Copy-Item -LiteralPath $hostSql -Destination $sql
    if ((Get-FileHash -LiteralPath $sql -Algorithm SHA256).Hash -ne $hash) {
        throw 'External SQL checksum mismatch.'
    }
    Set-Content -LiteralPath "$sql.sha256" -Value $hash -Encoding ascii
    Remove-Item -LiteralPath $hostSql

    Write-Log 'Copying persistent PhotoPrism storage.'

    Copy-Checked `
        -Source $source `
        -Destination (Join-Path $stage 'storage') `
        -ExcludeDirs @(
            (Join-Path $source 'cache'),
            (Join-Path $source 'backup\mysql')
        )

    $compose = [string]$config.ComposeRoot

    if (-not (Test-Path -LiteralPath $compose -PathType Container)) {
        throw 'PhotoPrism deployment configuration is missing.'
    }

    Write-Log 'Copying deployment configuration.'

    Copy-Checked `
        -Source $compose `
        -Destination (Join-Path $stage 'deployment')

    $vision = Join-Path $stage 'storage\config\vision.yml'

    if (-not (Test-Path -LiteralPath $vision -PathType Leaf)) {
        throw 'vision.yml was not included in the snapshot.'
    }

    Assert-ExternalDrive

    Write-Log 'Verifying external SHA256 checksums.'

    $verified = 1 + (Test-Snapshot -Source $source -Destination (Join-Path $stage 'storage')) +
        (Test-Snapshot -Source $compose -Destination (Join-Path $stage 'deployment'))

    Write-Log "Verified $verified files."
    [IO.Directory]::Move($stage,$external)

    Write-Log 'Applying automatic-snapshot retention.'

    Invoke-Retention `
        -Root ([string]$config.ExternalRoot) `
        -Keep ([int]$config.ExternalRetention)

    Write-Log "SUCCESS: $external"

    Send-Discord `
        -Title 'PhotoPrism Backup | Success' `
        -Message "External snapshot verified.`nFiles: $verified`nSnapshot: $name" `
        -Color 3066993

    Write-Log '=== BACKUP FINISHED ==='
    exit 0
}
catch {
    $message = $_.Exception.Message

    Write-Log "FAILED: $message"

    Send-Discord `
        -Title 'PhotoPrism Backup | Failure' `
        -Message "Backup failed.`n$message" `
        -Color 15158332

    exit 1
}
finally {
    if ($locked -and $null -ne $mutex) {
        $mutex.ReleaseMutex()
    }

    if ($null -ne $mutex) {
        $mutex.Dispose()
    }
}

