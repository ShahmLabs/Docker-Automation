<#
.SYNOPSIS
Check recovery health and report it to Kuma.
.DESCRIPTION
Uses Recovery state and task result to produce Health report.
.EXAMPLE
Get-Help .\MonitorSonarrRecovery.ps1 -Full
.NOTES
Name: MonitorSonarrRecovery.ps1
Component: Sonarr-Stall-Recovery
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: MonitorRecovery or operator
Parameters: -Check, -NoPush, -Install, -PushUrl, -Repair, -Uninstall . Defaults and requirements — Install = off, PushUrl = required for Install, Check = off, NoPush = off, Uninstall = off, Repair = off
Dependencies: Task Scheduler, DPAPI, Kuma
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Recovery state and task result
Outputs: Health report
Logging: kuma-watch.log
ExitCodes: See worker output and scheduler result
SideEffects: Pushes status unless suppressed and manages its schedule on request
Recovery: Check the saved push configuration and the recovery task status
#>
#requires -Version 7.0
[CmdletBinding(DefaultParameterSetName='Check')]
param(
    [Parameter(ParameterSetName='Install',Mandatory)][switch]$Install,
    [Parameter(ParameterSetName='Install',Mandatory)][string]$PushUrl,
    [Parameter(ParameterSetName='Check')][switch]$Check,
    [Parameter(ParameterSetName='Check')][switch]$NoPush,
    [Parameter(ParameterSetName='Uninstall',Mandatory)][switch]$Uninstall,
    [Parameter(ParameterSetName='Repair',Mandatory)][switch]$Repair
)
$ErrorActionPreference = 'Stop'
$root = 'D:\Docker\Automation\Sonarr-Stall-Recovery'
$workerTask = 'RecoverMetadata'
$watchTask = 'MonitorRecovery'
$watchPath = Join-Path $root 'MonitorSonarrRecovery.ps1'
$vbsPath = Join-Path $root 'Run-Sonarr-Kuma-Watch-Hidden.vbs'
$secretPath = Join-Path $root 'kuma-push.dpapi'
$statePath = Join-Path $root 'state.json'
$logPath = Join-Path $root 'recovery.log'
$watchLog = Join-Path $root 'kuma-watch.log'

function Log([string]$message) {
    $line = ('{0} {1}' -f [DateTimeOffset]::UtcNow.ToString('u'),$message)
    Write-Host $line
    Add-Content -LiteralPath $watchLog -Value $line -Encoding utf8
}
function Get-StoredPushUrl {
    if (-not (Test-Path -LiteralPath $secretPath)) { throw 'Kuma push token is not configured. Run -Install -PushUrl first.' }
    $encoded = (Get-Content -LiteralPath $secretPath -Raw -ErrorAction Stop).Trim()
    if ([string]::IsNullOrWhiteSpace($encoded)) { throw 'Stored Kuma Push URL is empty.' }
    $secret = ConvertTo-SecureString -String $encoded -ErrorAction Stop
    $p = [IntPtr]::Zero
    try {
        $p = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($p)
    } finally { if ($p -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($p) } }
}
function Save-PushUrl([string]$url) {
    $secure = ConvertTo-SecureString -String $url -AsPlainText -Force
    $encoded = ConvertFrom-SecureString -SecureString $secure
    # Write without a trailing newline, otherwise ConvertTo-SecureString rejects the DPAPI blob.
    [System.IO.File]::WriteAllText($secretPath, $encoded, [System.Text.Encoding]::ASCII)
}
# KUMA-PUSH-RELIABILITY-V2
function Push-Kuma([string]$status,[string]$message) {
    $uri = [uri](Get-StoredPushUrl)
    $builder = [uriBuilder]::new($uri)

    $builder.Query = 'status={0}&msg={1}' -f `
        [uri]::EscapeDataString($status),
        [uri]::EscapeDataString($message)

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $result = Invoke-RestMethod `
                -Uri $builder.Uri.AbsoluteUri `
                -Method Get `
                -TimeoutSec 12

            if ($null -eq $result -or $result.ok -ne $true) {
                throw 'Kuma did not acknowledge heartbeat.'
            }

            Log "PUSH status=$status attempt=$attempt message=$message"
            return
        }
        catch {
            $type = $_.Exception.GetType().Name
            $http = 'none'

            if ($_.Exception.PSObject.Properties['Response']) {
                $response = $_.Exception.Response
                if ($response -and $response.PSObject.Properties['StatusCode']) {
                    $http = [int]$response.StatusCode
                }
            }

            Log "PUSH FAILED attempt=$attempt type=$type HTTP=$http"

            if ($attempt -eq 3 -or $http -in @(401,403,404)) {
                throw 'Kuma heartbeat delivery failed.'
            }

            Start-Sleep -Seconds ($attempt * 2)
        }
    }
}
function Save-Transition([string]$path,[hashtable]$data) {
    $tmp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $data | ConvertTo-Json -Compress | Set-Content -LiteralPath $tmp -Encoding utf8
        [IO.File]::Move($tmp,$path,$true)
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
}
function Get-WorkerHealth {
    # Only worker availability can make Kuma DOWN. Torrent outcomes are informational.
    $now = Get-Date
    $scheduler = New-Object -ComObject Schedule.Service
    $scheduler.Connect()
    $worker = $scheduler.GetFolder('\HomeLab\Media\Sonarr').GetTask($workerTask)
    $workerState = @('Unknown','Disabled','Queued','Ready','Running')[[int]$worker.State]
    $lastRun = $worker.LastRunTime
    # MEDIA-MAINTENANCE-EXIT-V2: persist the observed transition, never extend grace on restart.
    $transitionPath = Join-Path $root 'kuma-maintenance-transition.json'
    $maintenanceFlag = 'D:\Services\HEVC\State\MaintenanceDrain.request.json'
    $utc = [DateTimeOffset]::UtcNow
    $transition = @{ phase='normal'; since=$null }
    if (Test-Path -LiteralPath $transitionPath) {
        $transition = Get-Content -LiteralPath $transitionPath -Raw | ConvertFrom-Json -DateKind String -AsHashtable
        if ($transition.phase -notin @('normal','maintenance','resuming')) { throw 'Invalid maintenance transition state' }
    }
    if (Test-Path -LiteralPath $maintenanceFlag) {
        try {
            $maintenance = Get-Content -LiteralPath $maintenanceFlag -Raw | ConvertFrom-Json -ErrorAction Stop
            if (-not $maintenance) { throw 'Invalid maintenance request' }
        } catch { return @{up=$false; msg='Invalid media maintenance request'} }
        if ($transition.phase -ne 'maintenance') {
            $transition = @{phase='maintenance'; since=$utc.ToString('o')}
            Save-Transition $transitionPath $transition
        }
        return @{up=$true; msg='Maintenance active | recovery intentionally suspended'}
    }
    if ($transition.phase -eq 'maintenance') {
        $transition = @{phase='resuming'; since=$utc.ToString('o')}
        Save-Transition $transitionPath $transition
    }
    $resumeSince = $null
    if ($transition.phase -eq 'resuming') {
        $resumeSince = [DateTimeOffset]::Parse([string]$transition.since)
        if ($resumeSince -gt $utc) { throw 'Invalid future maintenance release time' }
    }
    $grace = $null -ne $resumeSince -and ($utc-$resumeSince).TotalMinutes -lt 20
    $deferred = @{up=$true; msg='Resuming after maintenance | awaiting fresh successful recovery scan (bounded grace)'}
    if ($workerState -eq 'Disabled') {
        return @{ up=$false; msg='Recovery worker task is disabled' }
    }
    if ($grace -and ($lastRun.Year -lt 2020 -or ($now - $lastRun).TotalMinutes -gt 35)) { return $deferred }
    if ($lastRun.Year -lt 2020 -or ($now - $lastRun).TotalMinutes -gt 35) {
        return @{ up=$false; msg='Recovery worker has not launched in 35 minutes' }
    }
    if (-not (Test-Path -LiteralPath $logPath)) {
        if ($grace) { return $deferred }
        return @{ up=$false; msg='Recovery worker heartbeat log missing' }
    }
    $lines = @(Get-Content -LiteralPath $logPath -Tail 2000 -ErrorAction Stop)
    $lastStartIndex = -1
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if ($lines[$i] -match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z Starting mode=') {
            $lastStartIndex = $i
            break
        }
    }
    if ($lastStartIndex -lt 0) {
        if ($grace) { return $deferred }
        return @{ up=$false; msg='Recovery worker has no run heartbeat' }
    }
    $timeText = [regex]::Match($lines[$lastStartIndex],'^([0-9-]{10} [0-9:]{8}Z)').Groups[1].Value
    $logStartTime = [DateTimeOffset]::ParseExact($timeText,'yyyy-MM-dd HH:mm:ssZ',[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal)
    $scanAge = [math]::Floor(([DateTimeOffset]::UtcNow - $logStartTime).TotalMinutes)
    if ($scanAge -lt 0) { return @{up=$false; msg='Recovery worker heartbeat is in the future'} }
    if ($null -ne $resumeSince -and $logStartTime -lt $resumeSince) {
        if ($grace) { return $deferred }
        return @{up=$false; msg='No fresh recovery scan after maintenance grace expired'}
    }
    if ($scanAge -gt 35) {
        return @{ up=$false; msg='Recovery worker log heartbeat older than 35 minutes' }
    }

    # Information from the latest scan only, not historical failures.
    # Sonarr represents a season pack as multiple queue records with one torrent hash.
    $scanLines = @($lines[$lastStartIndex..($lines.Count - 1)])
    $byHash = @{}
    $completed = $false
    $recoveryActions = 0
    foreach ($line in $scanLines) {
        if ($line -match ' Recovery run complete\.$' -or $line -match ' Monitoring complete\. No changes made\.$') { $completed = $true }
        if ($line -match ' RECOVER S\d+E\d+:') { $recoveryActions++ }
        $observation = [regex]::Match($line, ' OBSERVE (S\d+E\d+|episodeId=\d+) queueId=\d+ hash=([A-F0-9]{40}) status=(.*?) bytes=(\d+) size=(\d+) metadataMinutes=(\d+) idleMinutes=(\d+) error=')
        if (-not $observation.Success) { continue }
        $episodeLabel = $observation.Groups[1].Value
        if ($episodeLabel -match '^episodeId=(\d+)$') { $episodeLabel = "id$($Matches[1])" }
        $hash = $observation.Groups[2].Value
        $status = $observation.Groups[3].Value
        $bytes = [long]$observation.Groups[4].Value
        $size = [long]$observation.Groups[5].Value
        $metadataMinutes = [long]$observation.Groups[6].Value
        $idleMinutes = [long]$observation.Groups[7].Value
        # Preserve a meaningful diagnostic rather than displaying corrupt durations.
        if ($metadataMinutes -gt 525600) { $metadataMinutes = -1 }
        if ($idleMinutes -gt 525600) { $idleMinutes = -1 }
        $entry = $byHash[$hash]
        if ($null -eq $entry) {
            $entry = @{
                episodes = [System.Collections.Generic.List[string]]::new()
                status = $status
                bytes = $bytes
                size = $size
                meta = $metadataMinutes
                idle = $idleMinutes
                metadataFailure = $false
                partialStall = $false
            }
            $byHash[$hash] = $entry
        }
        if (-not $entry.episodes.Contains($episodeLabel)) { $entry.episodes.Add($episodeLabel) }
        if ($line -match "error='qBittorrent is downloading metadata'") { $entry.metadataFailure = $true }
        if ($bytes -gt 0 -and $line -match "error='The download is stalled with no connections'") { $entry.partialStall = $true }
    }

    $recoveries24h = 0
    $lastRecovery = 'none'
    try {
        if (Test-Path -LiteralPath $statePath) {
            $state = Get-Content -LiteralPath $statePath -Raw -ErrorAction Stop | ConvertFrom-Json -DateKind String -AsHashtable -ErrorAction Stop
            $recent = @($state.recoveries | Where-Object {
                $_.at -and ([DateTimeOffset]::UtcNow - [DateTimeOffset]::Parse([string]$_.at)).TotalHours -lt 24
            })
            $recoveries24h = $recent.Count
            if ($recent.Count -gt 0) {
                $last = @($recent | Sort-Object { [DateTimeOffset]::Parse([string]$_.at) } -Descending | Select-Object -First 1)[0]
                $lastRecovery = 'E{0:D2}/{1}' -f [int]$last.episodeId, $(if ($last.searchSubmitted) {'searched'} else {'blocked'})
            }
        }
    } catch {
        # Bad or unavailable diagnostic state never changes the UP/DOWN decision.
        $lastRecovery = 'unavailable'
    }

    $meta = [System.Collections.Generic.List[string]]::new()
    $partial = [System.Collections.Generic.List[string]]::new()
    $other = 0
    foreach ($entry in $byHash.Values) {
        $label = if ($entry.episodes.Count -eq 1) { $entry.episodes[0] } else { "pack($($entry.episodes.Count)ep)" }
        if ($entry.metadataFailure) {
            $meta.Add(('{0}:{1}m' -f $label,$entry.meta))
        } elseif ($entry.partialStall) {
            $percent = if ($entry.size -gt 0) { [math]::Round(100 * $entry.bytes / $entry.size) } else { 0 }
            $partial.Add(('{0}:{1}%/{2}m' -f $label,$percent,$entry.idle))
        } else { $other++ }
    }
    $metaText = if ($meta.Count) { ($meta | Sort-Object) -join ',' } else { 'none' }
    $partialText = if ($partial.Count) { ($partial | Sort-Object) -join ',' } else { 'none' }
    # Keep push text bounded and readable in Kuma's status history and Discord notifications.
    if ($metaText.Length -gt 110) { $metaText = $metaText.Substring(0,107) + '...' }
    if ($partialText.Length -gt 110) { $partialText = $partialText.Substring(0,107) + '...' }
    if (-not $completed) {
        if ($workerState -eq 'Running' -and ($utc-$logStartTime).TotalMinutes -lt 10) {
            if ($grace) { return $deferred }
            return @{up=$true; msg='Recovery scan running | completion not yet verified'}
        }
        return @{up=$false; msg='Latest recovery scan did not complete'}
    }
    if ($null -ne $resumeSince) {
        Save-Transition $transitionPath @{phase='normal'; since=$null}
    }
    $scanState = if ($completed) { 'done' } else { 'incomplete' }
    $message = 'Worker active | scan={0} ({1}m ago) | torrents={2} | metadata={3} | stalledPartial={4} | other={5} | recoveries24h={6} | lastRecovery={7} | actionsThisScan={8}' -f `
        $scanState,$scanAge,$byHash.Count,$metaText,$partialText,$other,$recoveries24h,$lastRecovery,$recoveryActions
    return @{ up=$true; msg=$message }
}

if ($Uninstall) {
    $t = Get-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $watchTask -ErrorAction SilentlyContinue
    if ($t) { Unregister-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $watchTask -Confirm:$false }
    Log 'Watch task unregistered; worker task and monitor URL untouched.'
    return
}
if ($Repair) {
    if ($env:OS -ne 'Windows_NT') { throw 'Windows is required.' }
    $oldUrl = Get-StoredPushUrl
    $oldUri = [uri]$oldUrl
    if ($oldUri.AbsolutePath -notmatch '^/api/push/[^/]+/?$') { throw 'Stored Kuma Push URL does not have the expected path.' }
    $newUri = [uriBuilder]::new($oldUri)
    if ($oldUri.Host -in @('localhost','127.0.0.1') -and $oldUri.Port -eq 3001) {
        $newUri.Scheme = 'https'
        $newUri.Host = 'kuma.lab.home.arpa'
        $newUri.Port = -1
    }
    $newUri.Query = ''
    $newUri.Fragment = ''
    $oldSource = (Resolve-Path -LiteralPath $PSCommandPath).Path
    if ($oldSource -ne $watchPath) {
        if (Test-Path -LiteralPath $watchPath) {
            Copy-Item -LiteralPath $watchPath -Destination ($watchPath + '.pre-v5.bak') -Force
        }
        Copy-Item -LiteralPath $oldSource -Destination $watchPath -Force
    }
    Save-PushUrl $newUri.Uri.AbsoluteUri
    Log ('REPAIRED: Push URL encryption and destination host={0}; worker and scheduled task unchanged' -f $newUri.Host)
    $health = Get-WorkerHealth
    Push-Kuma $(if ($health.up) {'up'} else {'down'}) $health.msg
    return
}
if ($Install) {
    if ($env:OS -ne 'Windows_NT') { throw 'Windows is required.' }
    if (-not (Get-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $workerTask -ErrorAction SilentlyContinue)) { throw 'Install the Sonarr recovery task first.' }
    $uri = $null
    if (-not [uri]::TryCreate($PushUrl,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -notin @('http','https') -or $uri.AbsolutePath -notmatch '/api/push/[^/]+/?$') {
        throw 'Paste a Kuma Push monitor URL ending in /api/push/<token> (optional query string allowed).'
    }
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    Save-PushUrl $PushUrl
    $source = (Resolve-Path -LiteralPath $PSCommandPath).Path
    if ($source -ne $watchPath) { Copy-Item -LiteralPath $source -Destination $watchPath -Force }
    $exe = (Get-Command pwsh.exe -ErrorAction Stop).Source
    $cmd = '"{0}" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{1}" -Check' -f $exe,$watchPath
    $vbs = @"
Set shell = CreateObject("WScript.Shell")
WScript.Quit shell.Run("$($cmd.Replace('"','""'))", 0, True)
"@
    Set-Content -LiteralPath $vbsPath -Value $vbs -Encoding ascii
    $action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\wscript.exe" -Argument ('//B //Nologo "{0}"' -f $vbsPath)
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -StartWhenAvailable
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $watchTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    $verify = Get-ScheduledTask -TaskPath '\HomeLab\Media\Sonarr\' -TaskName $watchTask -ErrorAction Stop
    if ($verify.Actions[0].Execute -notmatch '(?i)wscript\.exe$' -or $verify.Triggers[0].Repetition.Interval -ne 'PT5M') { throw 'Installed monitor task verification failed.' }
    Log "INSTALLED: $watchTask; 5-minute hidden watch; Kuma URL protected via DPAPI"
    Log 'Running initial health check and push.'
    $health = Get-WorkerHealth
    Push-Kuma $(if ($health.up) {'up'} else {'down'}) $health.msg
    return
}
try {
    $health = Get-WorkerHealth
    if ($NoPush) { Log "CHECK only: status=$(if ($health.up) {'up'} else {'down'}) message=$($health.msg)" }
    else { Push-Kuma $(if ($health.up) {'up'} else {'down'}) $health.msg }
} catch {
    $errorMessage = $_.Exception.Message
    # Do not print a push URL or other token-bearing exception details.
    Log ("ERROR: Watcher failed | type={0} | line={1}" -f $_.Exception.GetType().Name,$_.InvocationInfo.ScriptLineNumber)
    exit 1
}
