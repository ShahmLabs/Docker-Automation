# Docker-Automation

Windows automation for containerized media processing, Nextcloud, PhotoPrism, Sonarr and subtitle checks.

Start in the folder for the service you operate. [Media-HEVC-Worker](Media-HEVC-Worker) coordinates encoding jobs, [Nextcloud-Media](Nextcloud-Media) handles uploads and [Sonarr-Stall-Recovery](Sonarr-Stall-Recovery) monitors stalled work.

Review the selected script’s input paths, scheduled task and service credentials before use. The [release](https://github.com/ShahmLabs/Docker-Automation/releases/latest) includes the prebuilt HEVC supervisor and its checksum manifest. Its source is not included.
