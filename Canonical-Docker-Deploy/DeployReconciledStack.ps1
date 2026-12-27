<#
.SYNOPSIS
Validate or start a project using the deployment map.
.DESCRIPTION
Uses deployment-map.json to produce Validation or deployment result.
.EXAMPLE
Get-Help .\DeployReconciledStack.ps1 -Full
.NOTES
Name: DeployReconciledStack.ps1
Component: Canonical-Docker-Deploy
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Operator
Parameters: -Project, -Action, -Service, -AllowRecreate . Defaults and requirements — Project = required, Action = 'Validate', Service = unset, AllowRecreate = off
Dependencies: Docker Compose and the reviewed stack definitions
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: deployment-map.json
Outputs: Validation or deployment result
Logging: PowerShell output
ExitCodes: See worker output and scheduler result
SideEffects: Up may recreate services when allowed
Recovery: Validate the saved configuration before redeploying
#>
#requires -Version 7.0
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Project,
  [ValidateSet('Validate','Up')][string]$Action='Validate',
  [string]$Service,
  [switch]$AllowRecreate
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$mapPath=Join-Path $PSScriptRoot 'deployment-map.json'
if (-not (Test-Path -LiteralPath $mapPath -PathType Leaf)) { throw "Deployment map missing: $mapPath" }
$map=@(Get-Content -LiteralPath $mapPath -Raw | ConvertFrom-Json -Depth 100)
$match=@($map | Where-Object { $_.Project -ceq $Project })
if ($match.Count -ne 1) { throw "Unknown or ambiguous project: $Project" }
$entry=$match[0]
$services=@($entry.Services)
if ($Service -and $Service -cnotin $services) { throw "Service $Service is not in $Project. Allowed: $($services -join ', ')" }
$files=@($entry.Files)
$a=@('compose','-p',[string]$Project,'--project-directory',[string]$entry.Directory)
foreach ($f in $files) {
  if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "Compose file missing: $f" }
  $a+=@('-f',[string]$f)
}
$out=@(& docker.exe @a 'config' '--format' 'json' 2>&1)
if ($LASTEXITCODE -ne 0) { throw "Compose config failed: $($out -join ' ')" }
$doc=ConvertFrom-Json -InputObject ($out -join "`n") -AsHashtable -Depth 100
foreach ($name in $services) {
  if (-not $doc['services'].ContainsKey($name)) { throw "Mapped service missing from Compose config: $name" }
}
$targetServices=if ($Service) {@($Service)} else {@($services)}
foreach ($name in $targetServices) {
  $svc=$doc['services'][$name]
  if (-not $svc.Contains('container_name')) { throw "No stable container name: $Project/$name" }
  $cn=[string]$svc['container_name']
  $out2=@(& docker.exe inspect $cn 2>$null)
  if ($LASTEXITCODE -ne 0) { throw "Current container not found: $cn" }
  $live=@(ConvertFrom-Json -InputObject ($out2 -join "`n") -Depth 100)[0]
  $owner=[string]$live.Config.Labels.'com.docker.compose.project'
  $serviceLabel=[string]$live.Config.Labels.'com.docker.compose.service'
  if ($owner -cne $Project -or $serviceLabel -cne $name) {
    throw "Live Compose owner mismatch for $cn ($owner/$serviceLabel)"
  }
  Write-Host "VALIDATED: $Project/$name -> $cn" -ForegroundColor Green
}
if ($Action -eq 'Validate') { Write-Host 'VALIDATE PASS: no container changes.'; exit 0 }
if (-not $AllowRecreate) { throw 'Deployment blocked. To recreate explicitly, add -AllowRecreate and specify -Service.' }
if (-not $Service) { throw 'Deployment blocked. -Service is mandatory for Up to prevent bulk recreation.' }
Write-Host "Deploying ONLY $Project/$Service, without pull, build, or dependencies" -ForegroundColor Yellow
& docker.exe @a 'up' '-d' '--no-deps' '--no-build' '--pull' 'never' $Service
if ($LASTEXITCODE -ne 0) { throw 'Compose up failed. No automatic rollback was performed.' }
$cn=[string]$doc['services'][$Service]['container_name']
for ($i=0; $i -lt 36; $i++) {
  $health=@(& docker.exe inspect $cn '--format' '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2>$null)
  if ($LASTEXITCODE -ne 0) { throw "Container not inspectable after Up: $cn" }
  if ($health -contains 'healthy') { Write-Host "DEPLOYMENT HEALTH PASS: $cn" -ForegroundColor Green; exit 0 }
  if ($health -contains 'unhealthy') { throw "Deployment unhealthy: $cn" }
  Start-Sleep -Seconds 5
}
throw "Health check timed out: $cn. Inspect before further changes."
