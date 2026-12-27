<#
.SYNOPSIS
Validate or start a service in a supported Docker stack.
.DESCRIPTION
Uses Stack and service selection to produce Validation or deployment result.
.EXAMPLE
Get-Help .\DeployCanonicalStack.ps1 -Full
.NOTES
Name: DeployCanonicalStack.ps1
Component: Canonical-Docker-Deploy
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Operator
Parameters: -Stack, -Service, -Action Validate or Up . Defaults and requirements — Stack = required, Service = required, Action = 'Validate'
Dependencies: Docker Compose and the reviewed stack definitions
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Stack and service selection
Outputs: Validation or deployment result
Logging: PowerShell output
ExitCodes: See worker output and scheduler result
SideEffects: Up may change live containers
Recovery: Validate the saved configuration before redeploying
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('standalone','ollama-cpu','nginx-proxy-manager','wud-watcher','coredns','rustdesk')]
    [string]$Stack,
    [Parameter(Mandatory)]
    [string]$Service,
    [ValidateSet('Validate','Up')]
    [string]$Action = 'Validate'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$defs = @{
    'standalone' = @{
        Project='standalone-migration'
        Directory='D:\Docker\Compose\standalone-migration'
        Files=@('compose.canonical.json')
        Services=@('qbittorrent','flaresolverr','photoprism','photoprism-mariadb')
    }
    'ollama-cpu' = @{
        Project='ollama-dynamic-router'
        Directory='D:\Docker\Compose\ollama-dynamic-router'
        Files=@('compose.yaml','compose.health.yaml')
        Services=@('ollama-cpu')
    }
    'nginx-proxy-manager' = @{
        Project='local-proxy'
        Directory='D:\Docker\Compose\nginx-proxy-manager'
        Files=@('compose.yaml','compose.security.yaml','compose.health.yaml')
        Services=@('nginx-proxy-manager')
    }
    'wud-watcher' = @{
        Project='wud-events'
        Directory='D:\Docker\Compose\wud\event-watcher'
        Files=@('compose.json','compose.custom-format.yaml','compose.rich.yaml','compose.heartbeat-bind.yaml','compose.health.yaml')
        Services=@('watcher')
    }
    'coredns' = @{
        Project='private-dns'
        Directory='D:\Docker\PrivateDNS'
        Files=@('compose.yaml','private-dns.health.json')
        Services=@('coredns')
    }
    'rustdesk' = @{
        Project='rustdesk'
        Directory='D:\Docker\RustDesk'
        Files=@('compose.yaml','compose.security.yaml','rustdesk.health.json')
        Services=@('hbbs','hbbr')
    }
}
$d = $defs[$Stack]
if ($Service -cnotin $d.Services) { throw "Service '$Service' is not permitted for stack '$Stack'. Allowed: $($d.Services -join ', ')" }
$argList = @('compose','-p',$d.Project,'--project-directory',$d.Directory)
foreach ($f in $d.Files) {
    $path = Join-Path $d.Directory $f
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing canonical Compose file: $path" }
    $argList += @('-f',$path)
}
$resolvedText = & docker.exe @argList config --format json
if ($LASTEXITCODE -ne 0) { throw "Compose configuration resolution failed for $Stack." }
$resolved = $resolvedText | ConvertFrom-Json -AsHashtable
if (-not $resolved['services'].Contains($Service)) { throw "Resolved Compose does not contain $Service." }
$svc = $resolved['services'][$Service]
if (-not $svc.Contains('healthcheck') -or -not $svc['healthcheck'].Contains('test')) {
    throw "Resolved $Service has no Docker healthcheck. Refusing deployment."
}
if (-not $svc.Contains('image') -or [string]::IsNullOrWhiteSpace([string]$svc['image'])) {
    throw "Resolved $Service has no explicit image. Refusing deployment."
}
$img = [string]$svc['image']
& docker.exe image inspect $img --format '{{.Id}}' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Required image is not available locally: $img" }
Write-Host "PASS: $Stack/$Service image=$img healthcheck configured" -ForegroundColor Green
if ($Action -eq 'Validate') { Write-Host 'VALIDATE only: no container changes.'; exit 0 }
Write-Host "Deploying only $Stack/$Service, no pull, no build, no dependencies." -ForegroundColor Yellow
& docker.exe @argList up -d --no-deps --no-build --pull never $Service
if ($LASTEXITCODE -ne 0) { throw "Compose deployment failed for $Service. Inspect Docker state before retrying." }
$name = if ($svc.Contains('container_name')) { [string]$svc['container_name'] } else { '' }
if (-not $name) { throw "Compose up returned success but no explicit container_name exists for $Service. Check health manually." }
$healthy = $false
for ($i=0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 5
    $state = & docker.exe inspect $name --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Cannot inspect deployed container $name" }
    if ($state -eq 'healthy') { $healthy = $true; break }
    if ($state -eq 'unhealthy') { break }
}
if (-not $healthy) { throw "$name did not become healthy. No automatic rollback attempted. Inspect state." }
Write-Host "DEPLOY PASS: $name healthy" -ForegroundColor Green
