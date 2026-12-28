# Docker-Automation

Windows automation for containerized media processing, Nextcloud, PhotoPrism, Sonarr and subtitle checks.

Start in the folder for the service you operate. [Media-HEVC-Worker](Media-HEVC-Worker) coordinates encoding jobs, [Nextcloud-Media](Nextcloud-Media) handles uploads and [Sonarr-Stall-Recovery](Sonarr-Stall-Recovery) monitors stalled work.

Review the selected script’s input paths, scheduled task and service credentials before use. The [release](https://github.com/ShahmLabs/Docker-Automation/releases/latest) includes the prebuilt HEVC supervisor and its checksum manifest. Its source is not included.

## Subtitle quality

For a report without edits, run [CheckSpellingV6.py](WhisperSubs-Quality/CheckSpellingV6.py) against a test library.

~~~powershell
python WhisperSubs-Quality/CheckSpellingV6.py --library .\sample-library --state .\reports
~~~

[RunQuality.ps1](WhisperSubs-Quality/RunQuality.ps1) enables spelling changes and glossary updates. Review the report before scheduling that worker. Timestamp overlap measures alignment only.

The optional [Rust matcher](WhisperSubs-Quality/alignment) indexes reference intervals. Install it into the same environment as the checker with the commands below. The standard-library path uses sorted endpoints when the extension is absent.

~~~powershell
python -m pip install maturin
python -m maturin develop --release --locked -m WhisperSubs-Quality/alignment/Cargo.toml
cd WhisperSubs-Quality
python -m unittest test_alignment
~~~

Run ./Media-HEVC-Worker/Stage.ps1 in PowerShell to assemble the Windows task payload in a new directory. The Windows workers use their installed paths when scheduled. These are the Docker automation deployment scripts. The separate [HEVC project](https://github.com/ShahmLabs/HEVC) owns the media queue and current processing tools. The upload workers resolve FFmpeg and FFprobe via the current user’s WinGet links.
