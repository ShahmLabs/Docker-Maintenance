# Docker-Maintenance

Windows maintenance scripts for Docker Desktop, network monitoring, service checks and backups.

[Docker-Network-Watchdog](Docker-Network-Watchdog) monitors connectivity. [Kuma-Collectors](Kuma-Collectors) gathers health data, and [PhotoPrismBackup](PhotoPrismBackup) contains backup tasks.

For disk maintenance, read [Maintain-Docker.ps1](VHDX/Maintain-Docker.ps1) and its `-DryRun` option first. A live run can pause watchdogs and stop services. Review the configured paths and schedule before running it.

## Follow a notification

Start with [Submit-UnifiedEvent.ps1](Notification-ServiceAPI/Submit-UnifiedEvent.ps1) for the producer contract. The [service](Notification-ServiceAPI/service_api.py) receives events and the [bridge](Notification-ServiceAPI/serviceapi_bridge.py) handles delivery. Keep destinations, runtime databases and credentials local.

The [queue audit](Sonarr-Queue-Audit/AuditSonarrQueue.ps1) and [automatic acquisition repair](Sonarr-AutoAcquire/Fix-Sonarr-AutoAcquire.ps1) are separate jobs. Check the audit output before changing acquisition settings.
