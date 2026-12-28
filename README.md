# Docker-Maintenance

Windows maintenance scripts for Docker Desktop, network monitoring, service checks and backups.

[Docker-Network-Watchdog](Docker-Network-Watchdog) monitors connectivity. [Kuma-Collectors](Kuma-Collectors) gathers health data, and [PhotoPrismBackup](PhotoPrismBackup) contains backup tasks.

For disk maintenance, read [Maintain-Docker.ps1](VHDX/Maintain-Docker.ps1) and its `-DryRun` option first. A live run can pause watchdogs and stop services. Review the configured paths and schedule before running it.

## Follow a notification

Start with [Submit-UnifiedEvent.ps1](Notification-ServiceAPI/producers/Submit-UnifiedEvent.ps1) for the producer contract. The [service](Notification-ServiceAPI/service/service_api.py) receives events and the [bridge](Notification-ServiceAPI/service/serviceapi_bridge.py) handles delivery. Keep destinations, runtime databases and credentials local.

The [queue audit](Sonarr-Queue-Audit/AuditSonarrQueue.ps1) and [automatic acquisition repair](Sonarr-AutoAcquire/Fix-Sonarr-AutoAcquire.ps1) are separate jobs. Check the audit output before changing acquisition settings.

Copy the [watchdog settings](Docker-Network-Watchdog/.env.example) to .env beside the installed watchdog and set the node IPv4 address. TAILSCALE_IP in the process environment takes priority. The watchdog stops before recovery if this address is missing or invalid.

Use ./Notification-ServiceAPI/Stage.ps1 or ./Kuma-Collectors/Stage.ps1 to prepare the corresponding flat deployment directory. Review task destinations before installation.
