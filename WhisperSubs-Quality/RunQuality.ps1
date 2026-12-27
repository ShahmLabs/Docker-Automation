<#
.SYNOPSIS
Run the three offline subtitle review stages in order.
.DESCRIPTION
Uses Jellyfin metadata library to produce Reports and subtitle backups.
.EXAMPLE
Get-Help .\RunQuality.ps1 -Full
.NOTES
Name: RunQuality.ps1
Component: WhisperSubs-Quality
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Run-Hidden.vbs
Parameters: None
Dependencies: Python 3.13 standard library
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Jellyfin metadata library
Outputs: Reports and subtitle backups
Logging: scheduler.log
ExitCodes: See worker output and scheduler result
SideEffects: Runs configured safe corrections
Recovery: Restore affected subtitles from the pre-edit backups
#>
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Automation\WhisperSubs-Quality'
$log = Join-Path $root 'scheduler.log'
$python = 'C:\Program Files\Python313\python.exe'
try {
    & $python (Join-Path $root 'ReviewSubtitles.py') --apply --no-model --limit 1 --min-age-seconds 180 2>&1 |
        Out-File -LiteralPath $log -Append -Encoding utf8
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# WhisperSubs Quality V6 stage: offline only, no Ollama calls
# V6 may change only pre-approved exact character-name spellings, with backups.
$qualityPython = 'C:\Program Files\Python313\python.exe'
$qualityScript = Join-Path $root 'CheckSpellingV6.py'
& $qualityPython $qualityScript --apply-safe 2>&1 | Out-File -LiteralPath $log -Append -Encoding utf8
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
# WHISPERSUBS_SHOW_MEMORY_STAGE_V1
# Conservatively normalize show-scoped honorifics/titles after generation.
# The installed memory script protects recent/in-progress files, creates backup ZIPs,
# and never changes names or pronouns other than exact approved phrases.
$memoryWorker = 'D:\Docker\Automation\WhisperSubs-Quality\show-memory\ApplyShowGlossaryV1.py'
$memoryReport = 'D:\Docker\Automation\WhisperSubs-Quality\show-memory\reports\latest'
& $qualityPython $memoryWorker --apply --confirm APPLY-SHOW-GLOSSARY --min-age-seconds 180 --report $memoryReport 2>&1 | Out-File -LiteralPath $log -Append -Encoding utf8
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    exit $LASTEXITCODE
} catch {
    ('ERROR: ' + $_.Exception.Message) | Out-File -LiteralPath $log -Append -Encoding utf8
    exit 1
}
