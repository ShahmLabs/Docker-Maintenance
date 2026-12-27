<#
.SYNOPSIS
Submit a formatted event through the shared notification gateway.
.DESCRIPTION
Uses JSON payload and local settings to produce Acceptance receipt.
.EXAMPLE
Get-Help .\Submit-UnifiedEvent.ps1 -Full
.NOTES
Name: Submit-UnifiedEvent.ps1
Component: Notification-ServiceAPI
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Calling automation
Parameters: -Source, -PayloadJson, -DestinationUrl, -EventId . Defaults and requirements — Source = required, PayloadJson = required, DestinationUrl = required, EventId = unset
Dependencies: Local ServiceAPI and configured destinations
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: JSON payload and local settings
Outputs: Acceptance receipt
Logging: Caller output and gateway records
ExitCodes: See worker output and scheduler result
SideEffects: Can deliver an external notification including configured mentions
Recovery: Check the gateway health and delivery record before retrying to avoid duplicate alerts
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$PayloadJson,
    [Parameter(Mandatory)][string]$DestinationUrl,
    [string]$EventId
)
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSCommandPath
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
