# Docker-Maintenance

Windows maintenance scripts for Docker Desktop, network monitoring, service checks and backups.

[Docker-Network-Watchdog](Docker-Network-Watchdog) monitors connectivity. [Kuma-Collectors](Kuma-Collectors) gathers health data, and [PhotoPrismBackup](PhotoPrismBackup) contains backup tasks.

For disk maintenance, read [Maintain-Docker.ps1](VHDX/Maintain-Docker.ps1) and its `-DryRun` option first. A live run can pause watchdogs and stop services. Review the configured paths and schedule before running it.
