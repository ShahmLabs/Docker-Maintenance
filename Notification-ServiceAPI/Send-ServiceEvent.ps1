<#
.SYNOPSIS
Submit a named event to the local notification gateway.
.DESCRIPTION
Uses Event fields and authentication environment to produce Gateway response.
.EXAMPLE
Get-Help .\Send-ServiceEvent.ps1 -Full
.NOTES
Name: Send-ServiceEvent.ps1
Component: Notification-ServiceAPI
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Calling automation
Parameters: -Name, -Message, -Type, -Destination, -Metadata, -EventId . Defaults and requirements — Name = required, Message = required, Type = 'info', Destination = 'default', Metadata = @{}, EventId = ''
Dependencies: Local ServiceAPI and configured destinations
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Event fields and authentication environment
Outputs: Gateway response
Logging: Caller output
ExitCodes: See worker output and scheduler result
SideEffects: Can send an external notification
Recovery: Check the gateway health and delivery record before retrying to avoid duplicate alerts
#>
param(
    [Parameter(Mandatory)][string] $Name,
    [Parameter(Mandatory)][string] $Message,
    [ValidateSet('success','recovery','up','failure','error','down','warning','update','info')][string] $Type = 'info',
    [string] $Destination = 'default',
    [object] $Metadata = @{},
    [string] $EventId = ''
)
$ErrorActionPreference = 'Stop'
if (-not $env:SERVICEAPI_TOKEN) { throw 'Set SERVICEAPI_TOKEN before sending events.' }
$uri = if ($env:SERVICEAPI_ENDPOINT) { $env:SERVICEAPI_ENDPOINT } else { 'http://127.0.0.1:8718/v1/events' }
if ($Metadata -is [string]) {
    $Metadata = $Metadata | ConvertFrom-Json -AsHashtable
}
if ($null -eq $Metadata) {
    $Metadata = @{}
}
if ($Metadata -isnot [System.Collections.IDictionary]) {
    throw "Metadata must be a hashtable or valid JSON object."
}
$Metadata['type'] = $Type
$payload = @{ name = $Name; message = $Message; destination = $Destination; metadata = $Metadata }
if ($EventId) { $payload.event_id = $EventId }
Invoke-RestMethod -Method Post -Uri $uri -Headers @{Authorization = "Bearer $env:SERVICEAPI_TOKEN"} -ContentType 'application/json; charset=utf-8' -Body ($payload | ConvertTo-Json -Depth 10 -Compress)

