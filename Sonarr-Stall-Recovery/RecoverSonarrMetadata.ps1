<#
.SYNOPSIS
Manage the recovery schedule or process stalled Sonarr metadata requests.
.DESCRIPTION
Uses Sonarr queue and worker state to produce Recovery status and state.
.EXAMPLE
Get-Help .\RecoverSonarrMetadata.ps1 -Full
.NOTES
Name: RecoverSonarrMetadata.ps1
Component: Sonarr-Stall-Recovery
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: RecoverMetadata or operator
Parameters: -Install, -Run, -EnableAutoMetadataRecovery, -Uninstall . Defaults and requirements — Install = off, Run = off, EnableAutoMetadataRecovery = off, Uninstall = off
Dependencies: Sonarr, WUD interlock
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Sonarr queue and worker state
Outputs: Recovery status and state
Logging: recovery.log
ExitCodes: See worker output and scheduler result
SideEffects: Can retry metadata operations or change its schedule
Recovery: Inspect recovery.log and the Sonarr queue before retrying
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Run,
    [switch]$EnableAutoMetadataRecovery,
    [switch]$Uninstall
)
# WUD-MANAGED-INTERLOCK-V1
for ($attempt = 0; ; $attempt++) {
    try {
        $__wudGuardHandle = [IO.File]::Open('D:\Docker\Maintenance\WUD-Custom-Updates\managed-update.lock','OpenOrCreate','ReadWrite','None')
        break
    } catch [IO.IOException] {
        if (($_.Exception.HResult -band 0xffff) -ne 32) { throw }
        if ($attempt -ge 30) {
            Write-Output 'DEFERRED: managed Docker operation owns recovery lock'
            return
        }
        Start-Sleep -Seconds 2
    }
}
try {
$ErrorActionPreference = 'Stop'
$taskName = 'RecoverMetadata'
$homeDir = 'D:\Docker\Automation\Sonarr-Stall-Recovery'
$workerPath = Join-Path $homeDir 'RecoverSonarrMetadata.ps1'
$launcherPath = Join-Path $homeDir 'Run-Sonarr-Recovery-Hidden.vbs'
$statePath = Join-Path $homeDir 'state.json'
$logPath = Join-Path $homeDir 'recovery.log'
$apiBase = 'http://127.0.0.1:8989/api/v3'
$seriesId = 1
$metadataMinutes = 45
$partialMinutes = 120
$episodeCooldownHours = 6
$globalCooldownMinutes = 30
$dailyReplacementLimit = 2
$now = [DateTimeOffset]::UtcNow

function Write-Log([string]$message) {
    $line = '{0} {1}' -f ([DateTimeOffset]::UtcNow.ToString('u')), $message
    Write-Host $line
    if (Test-Path -LiteralPath $homeDir) { Add-Content -LiteralPath $logPath -Value $line -Encoding utf8 }
}
function Get-Api([string]$route) {
    Invoke-RestMethod -Uri "$apiBase/$route" -Headers $headers -TimeoutSec 30
}
function Save-State([hashtable]$data) {
    $temp = "$statePath.tmp"
    $data | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $temp -Encoding utf8
    Move-Item -LiteralPath $temp -Destination $statePath -Force
}
function Parse-Time($value) {
    # ConvertFrom-Json can return a DateTime, not the original ISO string.
    # Invalid dates must never become MinValue: that caused billion-minute idle values.
    if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) { return $now }
    try {
        if ($value -is [DateTimeOffset]) {
            $stamp = $value.ToUniversalTime()
        } elseif ($value -is [datetime]) {
            $stamp = [DateTimeOffset]::new($value.ToUniversalTime())
        } else {
            $stamp = [DateTimeOffset]::Parse(
                [string]$value,
                [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::RoundtripKind
            ).ToUniversalTime()
        }
        if ($stamp.Year -lt 2025 -or $stamp -gt $now.AddMinutes(5)) { return $now }
        return $stamp
    } catch { return $now }
}
function Get-ExistingState {
    if (-not (Test-Path -LiteralPath $statePath)) { return @{ version = 1; torrents = @{}; recoveries = @() } }
    $data = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
    if (-not $data.ContainsKey('torrents') -or $null -eq $data.torrents) { $data.torrents = @{} }
    if (-not $data.ContainsKey('recoveries') -or $null -eq $data.recoveries) { $data.recoveries = @() }
    return $data
}
if ($Uninstall) {
    $task = Get-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $taskName -ErrorAction SilentlyContinue
    if ($task) { Unregister-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $taskName -Confirm:$false; Write-Host "Removed scheduled task: $taskName" }
    else { Write-Host 'Scheduled task already absent.' }
    Write-Host "State and worker retained at $homeDir"
    return
}
if ($Install) {
    if ($env:OS -ne 'Windows_NT') { throw 'Task installation requires Windows.' }
    if (-not (Get-Command pwsh.exe -ErrorAction SilentlyContinue)) { throw 'pwsh.exe not found.' }
    if (-not (Get-Command docker.exe -ErrorAction SilentlyContinue)) { throw 'docker.exe not found.' }
    if (-not $PSCommandPath) { throw 'Save the script as a .ps1 file before installing.' }
    New-Item -ItemType Directory -Path $homeDir -Force | Out-Null
    $source = (Resolve-Path -LiteralPath $PSCommandPath).Path
    if ($source -ne $workerPath) { Copy-Item -LiteralPath $source -Destination $workerPath -Force }
    $mode = if ($EnableAutoMetadataRecovery) { '-Run -EnableAutoMetadataRecovery' } else { '-Run' }
    $commandLine = '"{0}" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{1}" {2}' -f (Get-Command pwsh.exe).Source, $workerPath, $mode
    $vbs = @"
Set shell = CreateObject("WScript.Shell")
WScript.Quit shell.Run("$($commandLine.Replace('"', '""'))", 0, True)
"@
    Set-Content -LiteralPath $launcherPath -Value $vbs -Encoding ascii
    $action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\wscript.exe" -Argument ('//B //Nologo "{0}"' -f $launcherPath)
    # The -Daily trigger has no writable Repetition property on some Windows builds.
    # Use the supported -Once parameter set with explicit repetition instead.
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes 15) `
        -RepetitionDuration (New-TimeSpan -Days 3650)
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -StartWhenAvailable
    $principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    $registered = Get-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $taskName -ErrorAction Stop
    if (@($registered.Actions).Count -ne 1 -or [string]$registered.Actions[0].Execute -notmatch '(?i)wscript\.exe$') { throw 'Registered task action is not the hidden wscript launcher.' }
    if (@($registered.Triggers).Count -ne 1 -or [string]$registered.Triggers[0].Repetition.Interval -ne 'PT15M') { throw 'Registered task does not have a 15-minute repetition interval.' }
    Write-Host "INSTALLED: $taskName"
    Write-Host 'Frequency: every 15 minutes; wscript.exe hidden launcher; pwsh -WindowStyle Hidden; current user must be logged in.'
    Write-Host "Mode: $(if ($EnableAutoMetadataRecovery) {'AUTO metadata-only recovery'} else {'READ-ONLY monitoring'})"
    Write-Host "Worker: $workerPath"
    Write-Host "State: $statePath"
    Write-Host "Log: $logPath"
    Write-Host 'Run once now with the command printed below:'
    Write-Host ('pwsh -NoProfile -ExecutionPolicy Bypass -File "{0}" -Run {1}' -f $workerPath, $(if ($EnableAutoMetadataRecovery) { '-EnableAutoMetadataRecovery' } else { '' }))
    return
}
# No arguments is intentionally a read-only run.
if (-not (Test-Path -LiteralPath $homeDir)) { New-Item -ItemType Directory -Path $homeDir -Force | Out-Null }
$lockPath = Join-Path $homeDir 'worker.lock'
try { $lock = [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
catch { Write-Host 'Another recovery run is active. Skipping.'; return }
try {
    $mode = if ($EnableAutoMetadataRecovery) { 'AUTO-METADATA' } else { 'MONITOR-ONLY' }
    Write-Log "Starting mode=$mode"
    [xml]$config = ((& docker.exe exec local-sonarr cat /config/config.xml 2>$null) -join "`n")
    if ($LASTEXITCODE -ne 0) { throw 'Cannot read local-sonarr configuration from Docker.' }
    $key = [string]$config.Config.ApiKey
    if ([string]::IsNullOrWhiteSpace($key)) { throw 'Missing Sonarr API key.' }
    $headers = @{ 'X-Api-Key' = $key }
    $series = Get-Api "series/$seriesId"
    if ([string]$series.title -ne 'That Time I Got Reincarnated as a Slime') { throw 'Series ID 1 no longer matches Slime. Failing closed.' }
    $episodes = @(Get-Api "episode?seriesId=$seriesId")
    $episodeMap = @{}
    foreach ($ep in $episodes) { $episodeMap[[string]$ep.id] = $ep }
    $queue = Get-Api 'queue?page=1&pageSize=500&includeUnknownSeriesItems=true'
    if ([int]$queue.totalRecords -gt 500) { throw 'Queue too large for complete inventory. No recovery attempted.' }
    $state = Get-ExistingState
    $records = @($queue.records | Where-Object { [int]$_.seriesId -eq $seriesId })
    $present = @{}
    $actions = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $records) {
        $hash = [string]$entry.downloadId
        if ([string]::IsNullOrWhiteSpace($hash)) { Write-Log "SKIP queueId=$($entry.id): missing hash"; continue }
        $hash = $hash.ToUpperInvariant()
        $present[$hash] = $true
        $epId = if ($null -ne $entry.episodeId -and [int]$entry.episodeId -gt 0) { [int]$entry.episodeId } elseif ($null -ne $entry.episode -and $null -ne $entry.episode.id) { [int]$entry.episode.id } else { 0 }
        $ep = $episodeMap[[string]$epId]
        # Queue records may have episode objects even when the bulk endpoint
        # response was wrapped in an array. Resolve only missing IDs once.
        if ($null -eq $ep -and $epId -gt 0) {
            if ($null -ne $entry.episode -and [int]$entry.episode.id -eq $epId) {
                $ep = $entry.episode
            } else {
                try { $ep = Get-Api "episode/$epId" }
                catch { Write-Log "SKIP episodeId=${epId}: cannot resolve episode metadata" }
            }
            if ($null -ne $ep) { $episodeMap[[string]$epId] = $ep }
        }
        $size = [long]$entry.size
        $remaining = [long]$entry.sizeleft
        $downloaded = if ($size -gt 0) { [long][Math]::Max(0, ($size - $remaining)) } else { 0L }
        $errorText = [string]$entry.errorMessage
        $meta = ($errorText -match '(?i)downloading metadata') -and $size -eq 0
        $queueWait = ([string]$entry.status -match '(?i)queued|paused|delay') -and -not $meta
        $prior = $state.torrents[$hash]
        if (-not $prior) { $prior = @{ firstSeen = $now.ToString('o'); lastProgress = $now.ToString('o'); lastBytes = $downloaded; lastEpisodeId = $epId; metadataSince = $null } }
        # Normalize missing/corrupt historical timestamps before evaluating thresholds.
        if ((Parse-Time $prior.lastProgress) -eq $now) { $prior.lastProgress = $now.ToString('o') }
        if ($prior.metadataSince -and (Parse-Time $prior.metadataSince) -eq $now) { $prior.metadataSince = $now.ToString('o') }
        if ($downloaded -gt [long]$prior.lastBytes) { $prior.lastProgress = $now.ToString('o') }
        if ($meta) {
            if (-not $prior.metadataSince) { $prior.metadataSince = $now.ToString('o') }
        } else { $prior.metadataSince = $null }
        $prior.lastBytes = $downloaded
        $prior.lastEpisodeId = $epId
        $prior.lastSeen = $now.ToString('o')
        $state.torrents[$hash] = $prior
        $minutesMetadata = if ($meta) { [math]::Round(($now - (Parse-Time $prior.metadataSince)).TotalMinutes, 0) } else { 0 }
        $minutesSinceProgress = [math]::Round(($now - (Parse-Time $prior.lastProgress)).TotalMinutes, 0)
        $epLabel = if ($ep) { 'S{0:D2}E{1:D2}' -f [int]$ep.seasonNumber, [int]$ep.episodeNumber } else { "episodeId=$epId" }
        Write-Log ("OBSERVE $epLabel queueId=$($entry.id) hash=$hash status=$($entry.status) bytes=$downloaded size=$size metadataMinutes=$minutesMetadata idleMinutes=$minutesSinceProgress error='$errorText'")
        if ($downloaded -gt 0 -and $remaining -gt 0 -and $minutesSinceProgress -ge $partialMinutes -and -not $queueWait) {
            Write-Log "FLAG ${epLabel}: partial download idle for $minutesSinceProgress minutes. Manual review only, no automatic removal."
        }
        if (-not $EnableAutoMetadataRecovery -or -not $meta -or $minutesMetadata -lt $metadataMinutes) { continue }
        if ($queueWait -or $epId -le 0 -or $null -eq $ep -or -not [bool]$ep.monitored -or [bool]$ep.hasFile) { continue }
        if ([int]$ep.seriesId -ne $seriesId -or [int]$ep.seasonNumber -ne 1) { continue }
        if ($downloaded -ne 0 -or $size -ne 0 -or $null -eq $entry.id) { continue }
        if (@($records | Where-Object { [string]$_.downloadId -ieq $hash }).Count -ne 1) { Write-Log "SKIP ${epLabel}: shared or duplicate queue hash"; continue }
        $actions.Add([pscustomobject]@{ id=[int]$entry.id; episodeId=$epId; hash=$hash; title=[string]$entry.title; label=$epLabel })
    }
    # Keep only current queue state to avoid growth and accidental use of old observations.
    foreach ($oldHash in @($state.torrents.Keys)) { if (-not $present.ContainsKey($oldHash)) { $state.torrents.Remove($oldHash) } }
    $state.recoveries = @($state.recoveries | Where-Object { (Parse-Time $_.at) -gt $now.AddDays(-7) })
    Save-State $state
    if (-not $EnableAutoMetadataRecovery) { Write-Log 'Monitoring complete. No changes made.'; return }
    foreach ($candidate in $actions) {
        $recent24h = @($state.recoveries | Where-Object { (Parse-Time $_.at) -gt $now.AddHours(-24) })
        if ($recent24h.Count -ge $dailyReplacementLimit) { Write-Log 'STOP: daily recovery limit reached'; break }
        $lastGlobal = @($state.recoveries | Sort-Object { Parse-Time $_.at } -Descending | Select-Object -First 1)
        if ($lastGlobal.Count -gt 0 -and (Parse-Time $lastGlobal[0].at) -gt $now.AddMinutes(-$globalCooldownMinutes)) { Write-Log 'STOP: global cooldown active'; break }
        $episodeRecent = @($state.recoveries | Where-Object { [int]$_.episodeId -eq $candidate.episodeId -and (Parse-Time $_.at) -gt $now.AddHours(-$episodeCooldownHours) })
        if ($episodeRecent.Count -gt 0) { Write-Log "SKIP $($candidate.label): episode cooldown active"; continue }
        # Do not overlap a running Sonarr episode search, including manually requested searches.
        $cmds = @(Get-Api 'command')
        $activeSearch = @($cmds | Where-Object { [string]$_.name -eq 'EpisodeSearch' -and [string]$_.status -in @('queued','started') })
        if ($activeSearch.Count -gt 0) { Write-Log 'STOP: Sonarr already running an EpisodeSearch'; break }
        $fresh = Get-Api 'queue?page=1&pageSize=500&includeUnknownSeriesItems=true'
        if ([int]$fresh.totalRecords -gt 500) { throw 'Fresh queue incomplete; stopping.' }
        $matches = @($fresh.records | Where-Object { [string]$_.downloadId -ieq $candidate.hash })
        if ($matches.Count -ne 1 -or [int]$matches[0].id -ne $candidate.id -or [int]$matches[0].seriesId -ne $seriesId -or [long]$matches[0].size -ne 0 -or [string]$matches[0].errorMessage -notmatch '(?i)downloading metadata') { Write-Log "SKIP $($candidate.label): fresh queue status changed"; continue }
        $currentEp = Get-Api "episode/$($candidate.episodeId)"
        if (-not [bool]$currentEp.monitored -or [bool]$currentEp.hasFile -or [int]$currentEp.seriesId -ne $seriesId) { Write-Log 'SKIP: episode status changed'; continue }
        $url = "$apiBase/queue/$($candidate.id)?removeFromClient=true&blocklist=true&skipRedownload=true&changeCategory=false"
        Write-Log "RECOVER $($candidate.label): blocklisting metadata-only torrent hash=$($candidate.hash)"
        try { Invoke-RestMethod -Uri $url -Method Delete -Headers $headers -TimeoutSec 30 | Out-Null }
        catch { Write-Log "ERROR removing queue item: $($_.Exception.Message)"; continue }
        # Persist the attempt immediately so retries do not bypass rate limits even if a later API call fails.
        $state.recoveries = @($state.recoveries) + @(@{ at=$now.ToString('o'); episodeId=$candidate.episodeId; hash=$candidate.hash; searchSubmitted=$false })
        Save-State $state
        $freshAfter = Get-Api 'queue?page=1&pageSize=500&includeUnknownSeriesItems=true'
        $block = Get-Api 'blocklist?page=1&pageSize=500&sortKey=date&sortDirection=descending'
        $gone = @($freshAfter.records | Where-Object { [string]$_.downloadId -ieq $candidate.hash }).Count -eq 0
        $blocked = @($block.records | Where-Object { ([string]$_.downloadId -ieq $candidate.hash) -or ([int]$_.seriesId -eq $seriesId -and [string]$_.sourceTitle -eq $candidate.title) }).Count -gt 0
        if (-not ($gone -and $blocked)) { Write-Log 'STOP: post-removal blocklist verification failed. No search.'; break }
        $otherQueue = @($freshAfter.records | Where-Object { [int]$_.seriesId -eq $seriesId -and ([int]$_.episodeId -eq $candidate.episodeId -or ([int]$_.episode.id -eq $candidate.episodeId)) })
        if ($otherQueue.Count -gt 0) { Write-Log 'SKIP search: episode already queued under another release'; break }
        $body = @{ name='EpisodeSearch'; episodeIds=@([int]$candidate.episodeId) } | ConvertTo-Json -Depth 4
        try {
            $search = Invoke-RestMethod -Uri "$apiBase/command" -Method Post -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 30
            $state.recoveries[-1].searchSubmitted = $true
            Save-State $state
            Write-Log "SEARCH $($candidate.label): command=$($search.id) status=$($search.status)"
        } catch { Write-Log "ERROR search submission: $($_.Exception.Message)" }
        break # one recovery at most per scheduled run
    }
    Write-Log 'Recovery run complete.'
} finally {
    if ($lock) { $lock.Dispose() }
}

} finally {
    if ($null -ne $__wudGuardHandle) { $__wudGuardHandle.Dispose() }
}

