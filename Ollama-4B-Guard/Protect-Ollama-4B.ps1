<#
.SYNOPSIS
Monitor the configured Ollama model residency.
.DESCRIPTION
Uses Loaded model list to produce Residency status.
.EXAMPLE
Get-Help .\Protect-Ollama-4B.ps1 -Full
.NOTES
Name: Protect-Ollama-4B.ps1
Component: Ollama-4B-Guard
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Monitor4BResidency when enabled
Parameters: -Mode Audit, Check, Install or Remove . Defaults and requirements — Mode = 'Audit', Root = 'D:\Docker\Maintenance\Ollama-4B-Guard', Endpoint = 'http://127.0.0.1:11434', RequiredModel = 'qwen3.5:4b-q4_K_M', TaskName = 'Monitor4BResidency', StrictPriority = off
Dependencies: Ollama API
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Loaded model list
Outputs: Residency status
Logging: guard.log
ExitCodes: See worker output and scheduler result
SideEffects: May affect model residency or the task registration
Recovery: Inspect guard.log and verify loaded models
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Audit','Check','Install','Remove')][string]$Mode = 'Audit',
    [string]$Root = 'D:\Docker\Maintenance\Ollama-4B-Guard',
    [string]$Endpoint = 'http://127.0.0.1:11434',
    [string]$RequiredModel = 'qwen3.5:4b-q4_K_M',
    [string]$TaskName = 'Monitor4BResidency',
    [switch]$StrictPriority
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function Get-Loaded {
    $response = Invoke-RestMethod -Method Get -Uri "$Endpoint/api/ps" -TimeoutSec 10
    if ($null -eq $response -or $null -eq $response.models) {
        return @()
    }
    return @($response.models | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['name'] })
}
function Test-Required($models) {
    $m = @($models | Where-Object {
        $null -ne $_ -and $null -ne $_.PSObject.Properties['name'] -and $_.name -eq $RequiredModel
    })
    if ($m.Count -ne 1) { return $false }
    $item = $m[0]
    if ($null -eq $item.PSObject.Properties['size_vram'] -or
        $null -eq $item.PSObject.Properties['size'] -or
        $null -eq $item.PSObject.Properties['context_length']) { return $false }
    return ([long]$item.size -gt 0 -and [long]$item.size_vram -ge [long]$item.size -and [int]$item.context_length -eq 32768)
}
function Keep-Required {
    $body = @{model=$RequiredModel;prompt='';stream=$false;keep_alive=-1;options=@{num_ctx=32768;num_gpu=999}} | ConvertTo-Json -Depth 6
    Invoke-RestMethod -Method Post -Uri "$Endpoint/api/generate" -ContentType 'application/json' -Body $body -TimeoutSec 150 | Out-Null
}
function Write-GuardLog([string]$message) {
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
    $line = '{0} {1}' -f (Get-Date -Format o), $message
    $logPath = Join-Path $Root 'guard.log'
    # Preserve the existing one-minute PASS heartbeat for any external readers.
    # Rotate only at 2 MiB, without copying or truncating historical records.
    if ((Test-Path -LiteralPath $logPath -PathType Leaf) -and (Get-Item -LiteralPath $logPath).Length -ge 2MB) {
        $archive = Join-Path $Root ('guard.{0}.{1}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N'))
        try { [IO.File]::Move($logPath, $archive) } catch { Write-Warning ('Guard log rotation deferred: ' + $_.Exception.Message) }
    }
    Add-Content -LiteralPath $logPath -Value $line -Encoding utf8
    Write-Host $line
}
function Get-MemoryEvidence {
    $os = Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 5
    $exe = 'C:\Program Files\Docker\Docker\resources\bin\docker.exe'
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $command = 'grep -E "^(MemAvailable|SwapTotal|SwapFree):" /proc/meminfo; cat /proc/pressure/memory; for p in /proc/[0-9]*/status; do if grep -q "^Name:[[:space:]]*llama-server" "$p"; then grep -E "^(Name|VmRSS|RssAnon|VmSwap):" "$p"; fi; done'
    foreach ($arg in @('exec','ollama','sh','-c',$command)) { $psi.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($psi)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(8000)) {
            $process.Kill()
            throw 'Docker memory probe timed out'
        }
        if ($process.ExitCode -ne 0) { throw 'Docker memory probe failed' }
        $raw = $stdout.GetAwaiter().GetResult()
    } finally { $process.Dispose() }
    $values = @{}
    foreach ($m in [regex]::Matches($raw,'(?m)^(MemAvailable|SwapTotal|SwapFree):\s+(\d+)')) { $values[$m.Groups[1].Value] = [long]$m.Groups[2].Value }
    if ($values.Count -ne 3 -or $values.SwapFree -gt $values.SwapTotal) { throw 'Incomplete memory evidence' }
    $psiMatch = [regex]::Match($raw,'(?m)^full avg10=([0-9.]+)')
    if (-not $psiMatch.Success) { throw 'Memory PSI unavailable' }
    $sum = @{}
    foreach ($key in @('VmRSS','RssAnon','VmSwap')) {
        $sum[$key] = [long]0
        foreach ($m in [regex]::Matches($raw,('(?m)^'+$key+':\s+(\d+)'))) { $sum[$key] += [long]$m.Groups[1].Value }
    }
    [pscustomobject]@{
        Utc = [datetime]::UtcNow.ToString('o')
        HostAvailableKiB = [long]$os.FreePhysicalMemory
        WslAvailableKiB = $values.MemAvailable
        SwapUsedKiB = $values.SwapTotal - $values.SwapFree
        SwapTotalKiB = $values.SwapTotal
        MemoryFullAvg10 = [double]::Parse($psiMatch.Groups[1].Value,[Globalization.CultureInfo]::InvariantCulture)
        RunnerRSSKiB = $sum.VmRSS
        RunnerAnonymousKiB = $sum.RssAnon
        RunnerSwapKiB = $sum.VmSwap
    }
}
function Test-LoadBudget($e) {
    # Residual allocated swap is not equivalent to active paging. Require extra headroom when swap is elevated.
    $normal = $e.SwapUsedKiB -le 512*1KB
    $residual = ($e.WslAvailableKiB -ge 8*1MB -and $e.HostAvailableKiB -ge 8*1MB -and ($e.SwapTotalKiB - $e.SwapUsedKiB) -ge 1*1MB -and $e.MemoryFullAvg10 -eq 0 -and $e.RunnerRSSKiB -eq 0)
    return ($e.HostAvailableKiB -ge 6*1MB -and $e.WslAvailableKiB -ge 5*1MB -and ($normal -or $residual) -and $e.MemoryFullAvg10 -lt 2)
}
function Guard {
    $models = @(Get-Loaded)
    $names = @($models | ForEach-Object { $_.name })
    if (Test-Required $models) {
        Write-GuardLog ('PASS: 4B fully GPU loaded; active=' + ($names -join ', '))
        return
    }
    if ($names.Count -gt 0) {
        Write-GuardLog 'DEFERRED: resident model exists; no reload or competing model eviction authorized'
        exit 2
    }
    try { $e = Get-MemoryEvidence } catch {
        Write-GuardLog ('DEFERRED: memory evidence unavailable: ' + $_.Exception.Message)
        exit 2
    }
    if (-not (Test-LoadBudget $e)) {
        Write-GuardLog ('DEFERRED: memory budget rejected: ' + ($e | ConvertTo-Json -Compress))
        exit 2
    }
    # Recheck residency immediately before requesting admission through the existing gateway.
    if (@(Get-Loaded).Count -ne 0) { Write-GuardLog 'DEFERRED: model inventory changed'; exit 2 }
    Keep-Required
    if (-not (Test-Required @(Get-Loaded))) { throw '4B warm request did not establish required residency' }
    Write-GuardLog 'RECOVERED: 4B fully GPU loaded'
}
function Audit {
    Write-Host '=== OLLAMA STATE ==='
    docker exec ollama ollama ps
    Write-Host '=== OLLAMA ENVIRONMENT ==='
    docker inspect ollama --format '{{range .Config.Env}}{{println .}}{{end}}' | Where-Object { $_ -match '^(OLLAMA_|NVIDIA_VISIBLE_DEVICES|CUDA_VISIBLE_DEVICES)' }
    Write-Host '=== COMPOSE SOURCE LABELS ==='
    docker inspect ollama --format '{{json .Config.Labels}}'
    Write-Host '=== RELEVANT SCHEDULED TASKS AND ACTIONS ==='
    $tasks = @(Get-ScheduledTask | Where-Object { $_.TaskName -match '(?i)ollama|open.webui|gpu|whisper|photo.?prism|ai.subtitle' })
    foreach ($t in $tasks) {
        Write-Host ('TASK: ' + $t.TaskName + ' State=' + $t.State)
        foreach ($a in @($t.Actions)) { Write-Host ('  ACTION: ' + $a.Execute + ' ' + $a.Arguments) }
    }
    Write-Host '=== MATCHING CONFIGURATION AND SCRIPTS ==='
    $roots = @('D:\Docker\Compose','D:\Docker\Maintenance','D:\Docker\Automation')
    $pattern = '(?i)huihui_ai/Qwen3\.8|qwen3\.5:4b-q4_K_M|OLLAMA_MAX_LOADED_MODELS|OLLAMA_KEEP_ALIVE|OLLAMA_CONTEXT_LENGTH|num_gpu|keep_alive|ollama (run|stop|serve)|/api/(chat|generate|ps)|model.*(27b|qwen)'
    $exts = @('.ps1','.vbs','.py','.yaml','.yml','.json','.toml','.env','.cmd','.bat','.sh')
    $total = 0
    foreach ($path in $roots) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        Get-ChildItem -LiteralPath $path -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
            $_.Extension -in $exts -and $_.Length -lt 2MB -and $_.FullName -notmatch '(?i)\\(backups?|node_modules|\.git|venv|\.venv|reports|logs)\\'
        } | ForEach-Object {
            $f = $_
            try {
                $hits = @(Select-String -LiteralPath $f.FullName -Pattern $pattern -AllMatches -ErrorAction Stop | Select-Object -First 8)
                if ($hits.Count -gt 0) {
                    $total++
                    Write-Host ('FILE: ' + $f.FullName)
                    foreach ($h in $hits) {
                        $s = $h.Line.Trim()
                        $s = $s -replace '(?i)(token|api.key|password|secret|authorization)(\s*[=:]\s*)[^\s,}]+', '$1$2[REDACTED]'
                        if ($s.Length -gt 220) { $s = $s.Substring(0,220) + '...' }
                        Write-Host ('  L' + $h.LineNumber + ': ' + $s)
                    }
                }
            } catch { }
        }
    }
    Write-Host ("Audit found matching content in $total files. Nothing changed.")
    Write-Host '=== OLLAMA RECENT REQUESTS ==='
    docker logs ollama --since 4h 2>&1 | Select-String -Pattern 'loading model|load request|runner|/api/generate|/api/chat|unload|evict|model.*huihui' | Select-Object -Last 45
}
switch ($Mode) {
    'Audit' { Audit }
    'Check' { Guard }
    'Install' {
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        $destination = Join-Path $Root 'Protect-Ollama-4B.ps1'
        if ($PSCommandPath -ne $destination) { Copy-Item -LiteralPath $PSCommandPath -Destination $destination -Force }
        $exe = (Get-Command pwsh.exe -ErrorAction Stop).Source
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode Check{1}' -f $destination, $(if ($StrictPriority) {' -StrictPriority'} else {''})
        $action = New-ScheduledTaskAction -Execute $exe -Argument $arg
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 4) -MultipleInstances IgnoreNew -StartWhenAvailable
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        if (Get-ScheduledTask -TaskPath '\HomeLab\AI\Ollama\' -TaskName $TaskName -ErrorAction SilentlyContinue) { throw "Task already exists: $TaskName. Existing task unchanged." }
        Register-ScheduledTask -TaskPath '\HomeLab\AI\Ollama\' -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal | Out-Null
        Write-Host "INSTALLED: $TaskName, once per minute. StrictPriority=$([bool]$StrictPriority)"
        Write-Host ('Script: ' + $destination)
        Write-Host 'Run verification: Get-ScheduledTaskInfo -TaskPath '\HomeLab\AI\Ollama\' -TaskName "Monitor4BResidency"'
    }
    'Remove' {
        if (Get-ScheduledTask -TaskPath '\HomeLab\AI\Ollama\' -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskPath '\HomeLab\AI\Ollama\' -TaskName $TaskName -Confirm:$false
            Write-Host "Task removed: $TaskName. Guard source and logs retained."
        }
    }
}
