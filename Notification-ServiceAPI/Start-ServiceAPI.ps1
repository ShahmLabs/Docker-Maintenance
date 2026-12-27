<#
.SYNOPSIS
Load local settings and start the notification gateway.
.DESCRIPTION
Uses service-settings.json and destinations.json to produce Local HTTP listener.
.EXAMPLE
Get-Help .\Start-ServiceAPI.ps1 -Full
.NOTES
Name: Start-ServiceAPI.ps1
Component: Notification-ServiceAPI
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: ServiceAPI scheduled task
Parameters: None
Dependencies: Python 3.13 and service_api.py
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: service-settings.json and destinations.json
Outputs: Local HTTP listener
Logging: Process output and events.sqlite3
ExitCodes: See worker output and scheduler result
SideEffects: Sets child process configuration and starts the gateway
Recovery: Check the gateway health and delivery record before retrying to avoid duplicate alerts
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$s = Get-Content -LiteralPath (Join-Path $root 'service-settings.json') -Raw | ConvertFrom-Json
$env:SERVICEAPI_TOKEN = $s.TOKEN
$env:SERVICEAPI_HOST = $s.HOST
$env:SERVICEAPI_PORT = $s.PORT
$env:SERVICEAPI_CONFIG = Join-Path $root 'destinations.json'
$env:SERVICEAPI_DB = Join-Path $root 'events.sqlite3'
& 'C:\Program Files\Python313\python.exe' (Join-Path $root 'service_api.py')
