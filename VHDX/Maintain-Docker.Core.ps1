param([switch]$DryRun)

$ErrorActionPreference = 'Stop'

$root = 'D:\Docker\Maintenance\VHDX'
$log = Join-Path $root 'maintenance.log'
$diskpartFile = Join-Path $root 'compact.txt'
$dockerStopped = $false
$mutex = $null
$locked = $false

function Log([string]$Message) {
    $line = '{0} | {1}' -f (
        Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    ), $Message

    Add-Content -LiteralPath $log -Value $line
    Write-Host $line
}

function Get-RunningDistros {
    @(
        wsl.exe --list --running --quiet 2>$null |
            ForEach-Object { ($_ -replace "`0", '').Trim() } |
            Where-Object { $_ }
    )
}

function Start-DockerDesktop {
    Log 'Starting Docker Desktop.'

    & docker.exe desktop start 2>&1 | Out-Null

    if ($LASTEXITCODE -ne 0) {
        $exe = 'C:\Program Files\Docker\Docker\Docker Desktop.exe'

        if (-not (Test-Path $exe)) {
            throw 'Docker Desktop could not be started.'
        }

        Start-Process -FilePath $exe
    }
}

function Find-DockerVHDX {
    $settings = Join-Path $env:APPDATA `
        'Docker\settings-store.json'

    $locations = @(
        'D:\Docker\Engine\DockerDesktopWSL\disk',
        (Join-Path $env:LOCALAPPDATA 'Docker\wsl\disk'),
        (Join-Path $env:LOCALAPPDATA 'Docker\wsl\data')
    )

    if (Test-Path $settings) {
        try {
            $json = Get-Content $settings -Raw | ConvertFrom-Json

            if ($json.diskImageLocation) {
                $locations += [string]$json.diskImageLocation
                $locations += Join-Path (
                    [string]$json.diskImageLocation
                ) 'disk'
            }
        }
        catch {
            Log 'Could not parse Docker Desktop settings.'
        }
    }

    $matches = @(
        foreach ($location in ($locations | Select-Object -Unique)) {
            if (-not (Test-Path $location)) { continue }

            Get-ChildItem -LiteralPath $location `
                -Filter 'docker_data.vhdx' `
                -File -ErrorAction SilentlyContinue
        }
    ) | Sort-Object FullName -Unique

    if (@($matches).Count -ne 1) {
        throw 'Expected exactly one Docker data VHDX. None or multiple found.'
    }

    return $matches[0]
}

try {
    $mutex = [Threading.Mutex]::new(
        $false,
        'Local\CustomDockerVHDXMaintenance'
    )

    $locked = $mutex.WaitOne(0)

    if (-not $locked) {
        Log 'SKIPPED: Another maintenance instance is running.'
        exit 0
    }

    Log '=== DOCKER MAINTENANCE START ==='

    $vhdx = Find-DockerVHDX
    $before = $vhdx.Length

    Log "VHDX: $($vhdx.FullName)"
    Log ("Before: {0:N2} GB" -f ($before / 1GB))

    $otherDistros = @(
        Get-RunningDistros |
            Where-Object { $_ -ne 'docker-desktop' }
    )

    if ($otherDistros.Count -gt 0) {
        Log "SKIPPED: Other WSL distributions active: $($otherDistros -join ', ')"
        exit 0
    }

    $busy = @(
        Get-ScheduledTask -ErrorAction SilentlyContinue |
            Where-Object {
                $_.State -eq 'Running' -and
                $_.TaskName -match 'PhotoPrism Backup|Nextcloud.*Backup'
            }
    )

    if ($busy.Count -gt 0) {
        Log 'SKIPPED: An application backup is running.'
        exit 0
    }

    & docker.exe info --format '{{.ServerVersion}}' 2>&1 |
        Out-Null

    if ($LASTEXITCODE -ne 0) {
        Log 'SKIPPED: Docker engine unavailable.'
        exit 0
    }

    Log 'Pruning unused build cache older than 14 days.'

    if (-not $DryRun) {
        & docker.exe builder prune -f --filter 'until=336h' 2>&1 |
            ForEach-Object { Log "$_" }

        if ($LASTEXITCODE -ne 0) {
            throw 'Docker builder prune failed.'
        }
    }

    Log 'Pruning dangling images older than 14 days.'

    if (-not $DryRun) {
        & docker.exe image prune -f --filter 'until=336h' 2>&1 |
            ForEach-Object { Log "$_" }

        if ($LASTEXITCODE -ne 0) {
            throw 'Docker image prune failed.'
        }
    }

    if ($DryRun) {
        Log 'DRY RUN: No containers stopped or disk modified.'
        exit 0
    }

    Log 'Stopping Docker Desktop for VHDX compaction.'

    & docker.exe desktop stop 2>&1 |
        ForEach-Object { Log "$_" }

    if ($LASTEXITCODE -ne 0) {
        throw 'Docker Desktop stop command failed.'
    }

    $dockerStopped = $true

    $deadline = (Get-Date).AddMinutes(3)

    do {
        Start-Sleep -Seconds 3

        $running = @(Get-RunningDistros)

    } while (
        $running -contains 'docker-desktop' -and
        (Get-Date) -lt $deadline
    )

    if ($running -contains 'docker-desktop') {
        throw 'Docker WSL distribution did not stop.'
    }

    if (@(Get-RunningDistros).Count -gt 0) {
        throw 'Another WSL distribution started. Compaction cancelled.'
    }

    Log 'Compacting Docker virtual disk.'

    $diskpartCommands = @(
        "select vdisk file=`"$($vhdx.FullName)`""
        'attach vdisk readonly'
        'compact vdisk'
        'detach vdisk'
        'exit'
    )

    Set-Content -LiteralPath $diskpartFile `
        -Value $diskpartCommands -Encoding ascii

    $output = @(
        & diskpart.exe /s $diskpartFile 2>&1
    )

    $output | ForEach-Object { Log "$_" }

    if (
        $LASTEXITCODE -ne 0 -or
        -not (
            ($output -join "`n") -match
            'successfully compacted'
        )
    ) {
        throw 'VHDX compaction was not confirmed successful.'
    }

    $after = (Get-Item -LiteralPath $vhdx.FullName).Length

    Log ("After: {0:N2} GB" -f ($after / 1GB))
    Log ("Reclaimed: {0:N2} GB" -f (($before - $after) / 1GB))
    Log '=== MAINTENANCE SUCCESS ==='
}
catch {
    Log "FAILED: $($_.Exception.Message)"
    exit 1
}
finally {
    Remove-Item -LiteralPath $diskpartFile `
        -Force -ErrorAction SilentlyContinue

    if ($dockerStopped) {
        try {
            Start-DockerDesktop
        }
        catch {
            Log "RESTART FAILED: $($_.Exception.Message)"
        }
    }

    if ($locked) {
        $mutex.ReleaseMutex()
    }

    if ($mutex) {
        $mutex.Dispose()
    }
}

