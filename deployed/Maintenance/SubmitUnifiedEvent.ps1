#Requires -Version 7.0
<#
.SYNOPSIS
Submit a Docker storage health event through the local notification gateway.
.NOTES
Name: SubmitUnifiedEvent.ps1
Component: HomeLab Maintenance
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: InvokeDockerMaintenance.ps1
Parameters: -Source, -PayloadJson, -DestinationUrl and optional -EventId
Dependencies: Local ServiceAPI on port 8718
Permissions: Read service settings under the scheduled account.
Inputs: Event data, destination and gateway settings
Outputs: Acceptance receipt
Logging: Caller output and ServiceAPI event records
ExitCodes: Throws on invalid configuration or rejected delivery.
SideEffects: Can send a formatted notification to the selected destination.
Recovery: Check gateway records for the event ID before retrying.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$PayloadJson,
    [Parameter(Mandatory)][string]$DestinationUrl,
    [string]$EventId
)
$ErrorActionPreference='Stop'
$root='D:\Docker\Maintenance\Notification-ServiceAPI'
$settings=Get-Content -LiteralPath (Join-Path $root 'service-settings.json') -Raw | ConvertFrom-Json
if (-not $settings.TOKEN) { throw 'ServiceAPI token missing' }
$payload=ConvertFrom-Json -InputObject $PayloadJson -AsHashtable
if (-not $payload.embeds -or @($payload.embeds).Count -lt 1) { throw 'Discord embed missing' }
$embed=@($payload.embeds)[0]
$title=[string]$embed.title
if ([string]::IsNullOrWhiteSpace($title)) { $title="$Source | Event" }
$description=[string]$embed.description
if ([string]::IsNullOrWhiteSpace($description)) { $description=$title }
$mentions=@()
if ($payload.allowed_mentions -and $payload.allowed_mentions.parse) {
    $mentions=@($payload.allowed_mentions.parse)
}
$ping=('everyone' -in $mentions -and ([string]$payload.content).Contains('@everyone'))
# Stable across retries of the same payload. The source-generated timestamp distinguishes separate events.
if (-not $EventId) {
    $sourceText="$Source`n$DestinationUrl`n$PayloadJson"
    $bytes=[Text.Encoding]::UTF8.GetBytes($sourceText)
    $EventId=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}
$request=@{
    name=$Source
    message=$description
    url=$DestinationUrl
    event_id=$EventId
    metadata=@{ mention_everyone=$ping; unified_layout=$true }
    discord_payload=$payload
}
$uri='http://127.0.0.1:8718/v1/events'
$result=Invoke-RestMethod -Uri $uri -Method Post -Headers @{ Authorization="Bearer $($settings.TOKEN)" } -ContentType 'application/json; charset=utf-8' -Body ($request|ConvertTo-Json -Depth 24 -Compress) -TimeoutSec 15
if ($result.accepted -ne $true) { throw 'ServiceAPI refused event' }
return $result
