<#
.SYNOPSIS
Watch uploads and verify compressed replacements through WebDAV.
.DESCRIPTION
Uses Stable uploads to produce Verified replacements and original backups.
.EXAMPLE
Get-Help .\CompressNextcloudUploads.ps1 -Full
.NOTES
Name: CompressNextcloudUploads.ps1
Component: Nextcloud-Media
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: CompressUploads or operator
Parameters: -Mode, -Root, -InstallDir, -WorkDir, scan and savings thresholds . Defaults and requirements — Mode = 'Status', Root = 'D:\Services\Nextcloud\Data\Shahm\files', InstallDir = 'D:\Docker\Automation\Nextcloud-Media', WorkDir = 'D:\Docker\Reports\PhotoPrism\Upload-Compression', NextcloudUrl = 'https://nextcloud.lab.home.arpa', NextcloudUser = 'Shahm', ScanSeconds = 300, StableSeconds = 90, MinSavingsPercent = 15
Dependencies: Nextcloud WebDAV, FFmpeg, stored credentials
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Stable uploads
Outputs: Verified replacements and original backups
Logging: Upload-Compression reports
ExitCodes: See worker output and scheduler result
SideEffects: May replace files, run retention at scan boundaries or configure the task
Recovery: Inspect the compression report and restore the verified original if necessary
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Install','Watch','Once','Status','Uninstall')][string]$Mode = 'Status',
    [string]$Root = 'D:\Services\Nextcloud\Data\Shahm\files',
    [string]$InstallDir = 'D:\Docker\Automation\Nextcloud-Media',
    [string]$WorkDir = 'D:\Docker\Reports\PhotoPrism\Upload-Compression',
    [string]$NextcloudUrl = 'https://nextcloud.lab.home.arpa',
    [string]$NextcloudUser = 'Shahm',
    [int]$ScanSeconds = 300,
    [int]$StableSeconds = 90,
    [int]$MinSavingsPercent = 15
)
$ErrorActionPreference = 'Stop'
# Independent FFmpeg binary selection (managed by 02-FFmpeg-Local-Fixed.ps1)
function ffmpeg { & "$env:LOCALAPPDATA\Microsoft\WinGet\Links\ffmpeg.exe" @args }
function ffprobe { & "$env:LOCALAPPDATA\Microsoft\WinGet\Links\ffprobe.exe" @args }
# END independent FFmpeg pinning
Set-StrictMode -Version Latest
$taskName = 'CompressUploads'
$oldTask = 'Custom - Nextcloud Media - Compression & Verification'
$credentialPath = Join-Path $InstallDir 'nextcloud-credential.xml'
$statePath = Join-Path $WorkDir 'state.json'
$logDir = Join-Path $WorkDir 'logs'
$backupDir = Join-Path $WorkDir 'original-backups'
$stagingDir = Join-Path $WorkDir 'staging'
$selfPath = Join-Path $InstallDir 'CompressNextcloudUploads.ps1'
$launcher = Join-Path $InstallDir 'Nextcloud.UploadWatch.exe'
$mutexName = 'Local\NextcloudUploadCompressionSingleInstance'
$extensions = @('.mp4') # Other formats need container-aware handling

function Log([string]$message) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $message
    Write-Host $line
    if (Test-Path $logDir) { Add-Content -LiteralPath (Join-Path $logDir 'events.log') -Value $line -Encoding utf8 }
}
function CheckExit([string]$operation) {
    if ($LASTEXITCODE -ne 0) { throw "$operation failed (exit $LASTEXITCODE)" }
}
function HashFile([string]$path) { return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash }
function ReadState {
    if (-not (Test-Path -LiteralPath $statePath)) { return @{} }
    $raw = Get-Content -LiteralPath $statePath -Raw
    if ([string]::IsNullOrWhiteSpace($raw)) { throw 'Empty state file. Repair from backup before continuing.' }
    $obj = ConvertFrom-Json -InputObject $raw -AsHashtable
    if ($obj -isnot [System.Collections.IDictionary]) { throw 'Invalid state structure' }
    return $obj
}
function SaveState([System.Collections.IDictionary]$state) {
    $tmp = "$statePath.tmp"
    $json = ConvertTo-Json -InputObject $state -Depth 12
    [IO.File]::WriteAllText($tmp,$json,[Text.UTF8Encoding]::new($false))
    # File.Replace maintains last known-good state when the destination already exists
    if (Test-Path -LiteralPath $statePath) {
        [IO.File]::Replace($tmp,$statePath,"$statePath.previous",$true)
    } else { Move-Item -LiteralPath $tmp -Destination $statePath }
}
function GetRelative([string]$full) {
    $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
    $resolved = [IO.Path]::GetFullPath($full)
    if (-not $resolved.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe source path' }
    return $resolved.Substring($prefix.Length).Replace('\','/')
}
function DavUrl([string]$relative) {
    $segments = @($relative.Split('/') | ForEach-Object { [uri]::EscapeDataString($_) })
    return $NextcloudUrl.TrimEnd('/') + '/remote.php/dav/files/' + [uri]::EscapeDataString($NextcloudUser) + '/' + ($segments -join '/')
}
function Probe([string]$path) {
    $raw = & "$env:LOCALAPPDATA\Microsoft\WinGet\Links\ffprobe.exe" -v error -show_format -show_streams -of json $path
    CheckExit 'ffprobe'
    $data = $raw | ConvertFrom-Json
    if (-not $data -or -not $data.streams) { throw 'Invalid ffprobe data' }
    return $data
}
function DisplaySize($stream) {
    $rotation = 0
    $side = @()
    if ($stream.PSObject.Properties['side_data_list']) { $side = @($stream.side_data_list | Where-Object { $_.PSObject.Properties['rotation'] }) }
    if ($side.Count) { $rotation = [int][math]::Round([double]$side[0].rotation) }
    elseif ($stream.PSObject.Properties['tags'] -and $stream.tags.PSObject.Properties['rotate']) { $rotation = [int]$stream.tags.rotate }
    $r = (($rotation % 360) + 360) % 360
    if ($r -notin @(0,90,180,270)) { throw 'Unsupported rotation' }
    if ($r -in @(90,270)) { return @([int]$stream.height,[int]$stream.width) }
    return @([int]$stream.width,[int]$stream.height)
}
function ValidateStreams($a,$b) {
    $av = @($a.streams | Where-Object codec_type -eq 'video')
    $bv = @($b.streams | Where-Object codec_type -eq 'video')
    $aa = @($a.streams | Where-Object codec_type -eq 'audio')
    $ba = @($b.streams | Where-Object codec_type -eq 'audio')
    $other = @($a.streams | Where-Object { $_.codec_type -notin @('video','audio') })
    if ($av.Count -ne 1 -or $bv.Count -ne 1 -or $aa.Count -gt 1 -or $other.Count -gt 0) { throw 'Unsupported stream layout' }
    if ($av[0].codec_name -ne 'h264' -or $av[0].pix_fmt -ne 'yuv420p') { throw 'Source is not SDR H.264 yuv420p' }
    if ($av[0].PSObject.Properties['color_transfer'] -and $av[0].color_transfer -in @('smpte2084','arib-std-b67')) { throw 'HDR is not eligible' }
    if ($av[0].PSObject.Properties['sample_aspect_ratio'] -and $av[0].sample_aspect_ratio -notin @('1:1','0:1','N/A')) { throw 'Non-square pixels not supported' }
    if ($aa.Count -eq 1 -and $aa[0].codec_name -ne 'aac') { throw 'Source audio is not AAC' }
    if ($bv[0].codec_name -ne 'hevc' -or $ba.Count -ne $aa.Count) { throw 'Output streams changed' }
    if ($aa.Count -eq 1 -and $ba[0].codec_name -ne 'aac') { throw 'Audio codec changed' }
    $da = DisplaySize $av[0]
    $db = DisplaySize $bv[0]
    if ($da[0] -ne $db[0] -or $da[1] -ne $db[1]) { throw 'Displayed resolution changed' }
    if ([math]::Abs([double]$a.format.duration - [double]$b.format.duration) -gt 0.25) { throw 'Duration changed' }
}
# NEXTCLOUD-MAINTENANCE-DRAIN-V1
function Test-MediaMaintenance {
    return (Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')
}

function ProcessVideo([string]$full,[System.Collections.IDictionary]$state) {
    if (Test-MediaMaintenance) { return }
    $relative = GetRelative $full
    $file = Get-Item -LiteralPath $full
    $stamp = [string]$file.LastWriteTimeUtc.Ticks
    $length = [long]$file.Length
    if ($length -le 0) { return }
    $key = $relative.ToLowerInvariant()
    $prior = $state[$key]
    $hash = HashFile $full
    if ($prior -and $prior.Contains('Hash') -and $prior.Hash -eq $hash -and $prior.Status -in @('AppliedVerified','InsufficientSavings','Unsupported','Failed','UploadingUncertain')) { return }
    $state[$key] = @{ Path=$relative; Hash=$hash; Size=$length; Status='Encoding'; Updated=(Get-Date).ToUniversalTime().ToString('o') }
    SaveState $state
    $guid = [guid]::NewGuid().ToString('N')
    $out = Join-Path $stagingDir "$guid.mp4"
    $before = Join-Path $stagingDir "$guid-before.tmp"
    $after = Join-Path $stagingDir "$guid-after.tmp"
    $backup = Join-Path $backupDir "$guid.original.mp4"
    $putAttempted = $false
    try {
        $sourceInfo = Probe $full
        $videos = @($sourceInfo.streams | Where-Object codec_type -eq 'video')
        if ($videos.Count -ne 1 -or $videos[0].codec_name -ne 'h264' -or $videos[0].pix_fmt -ne 'yuv420p') { throw 'Unsupported input codec or pixel format' }
        Log "Encoding $relative"
                # FFMPEG_STDERR_DIAGNOSTICS_V1: preserve real FFmpeg failure details.
        $ffmpegErrorPath = Join-Path $logDir ("ffmpeg-failure-{0}.log" -f $guid)
        & "$env:LOCALAPPDATA\Microsoft\WinGet\Links\ffmpeg.exe" -hide_banner -loglevel error -nostdin -n -i $full -map '0:v:0' -map '0:a?' -map_metadata 0 -map_chapters 0 -c:v libx265 -preset medium -crf 27 -pix_fmt yuv420p -tag:v hvc1 -c:a copy -movflags +faststart $out 2> $ffmpegErrorPath
        $ffmpegExitCode = $LASTEXITCODE
        if ($ffmpegExitCode -ne 0) {
            $ffmpegDetails = if (Test-Path -LiteralPath $ffmpegErrorPath) { (Get-Content -LiteralPath $ffmpegErrorPath -Tail 30 -ErrorAction SilentlyContinue) -join ' | ' } else { 'stderr log was not created' }
            throw "FFmpeg encoding failed (exit $ffmpegExitCode): $ffmpegDetails [stderr: $ffmpegErrorPath]"
        }
        & "$env:LOCALAPPDATA\Microsoft\WinGet\Links\ffmpeg.exe" -v error -xerror -nostdin -i $out -f null NUL
        CheckExit 'FFmpeg decoding'
        $outputInfo = Probe $out
        ValidateStreams $sourceInfo $outputInfo
        $encodedSize = (Get-Item -LiteralPath $out).Length
        $saved = [math]::Round(100 * (1 - $encodedSize / $length),2)
        if ($saved -lt $MinSavingsPercent) {
            $state[$key] = @{Path=$relative;Hash=$hash;SourceSignature=('{0}:{1}' -f $length,$stamp);Status='InsufficientSavings';Savings=$saved;Updated=(Get-Date).ToUniversalTime().ToString('o')}
            SaveState $state
            Log "Skipped (savings $saved%): $relative"
            return
        }
        # Do not write anything if a local upload modified the source during encoding
        $fresh = Get-Item -LiteralPath $full
        if ($fresh.Length -ne $length -or $fresh.LastWriteTimeUtc.Ticks.ToString() -ne $stamp -or (HashFile $full) -ne $hash) { throw 'Source changed during encoding' }
        $cred = Import-Clixml -LiteralPath $credentialPath
        if ($cred -isnot [pscredential] -or $cred.UserName -ne $NextcloudUser) { throw 'Invalid encrypted Nextcloud credential' }
        $url = DavUrl $relative
        $head = Invoke-WebRequest -Uri $url -Method Head -Authentication Basic -Credential $cred -MaximumRedirection 0
        $etag = [string]$head.Headers.ETag
        if ([string]::IsNullOrWhiteSpace($etag)) { throw 'Missing remote ETag' }
        $serverLength = [string]$head.Headers.'Content-Length'
        if ($serverLength -and [long]$serverLength -ne $length) { throw 'Remote file size changed' }
        # Ensure Nextcloud's file is byte-identical to the version that was encoded
        Invoke-WebRequest -Uri $url -Method Get -Authentication Basic -Credential $cred -OutFile $before -MaximumRedirection 0 | Out-Null
        if ((HashFile $before) -ne $hash) { throw 'Remote content changed, refusing replacement' }
        Copy-Item -LiteralPath $full -Destination $backup
        if ((HashFile $backup) -ne $hash) { throw 'Backup failed hash verification' }
        if ((HashFile $full) -ne $hash) { throw 'Source changed while backing up' }
        $encodedHash = HashFile $out
        $state[$key] = @{Path=$relative;Hash=$hash;OutputHash=$encodedHash;Status='UploadingUncertain';Backup=$backup;Savings=$saved;Updated=(Get-Date).ToUniversalTime().ToString('o')}
        SaveState $state
        $putAttempted = $true
        $mtime = [DateTimeOffset]::new($file.LastWriteTimeUtc).ToUnixTimeSeconds()
        Invoke-WebRequest -Uri $url -Method Put -Authentication Basic -Credential $cred -Headers @{'If-Match'=$etag;'X-OC-MTime'=[string]$mtime} -InFile $out -ContentType 'video/mp4' -MaximumRedirection 0 | Out-Null
        Invoke-WebRequest -Uri $url -Method Get -Authentication Basic -Credential $cred -OutFile $after -MaximumRedirection 0 | Out-Null
        if ((HashFile $after) -ne $encodedHash) { throw 'Remote verification failed. Original backup retained.' }
        $state[$key] = @{Path=$relative;Hash=$encodedHash;OriginalHash=$hash;Status='AppliedVerified';Backup=$backup;Savings=$saved;Updated=(Get-Date).ToUniversalTime().ToString('o')}
        SaveState $state
        Log "Applied and verified $relative, saved $saved%, backup $backup"
    } catch {
        $reason = $_.Exception.Message
        $status = if ($putAttempted) { 'UploadingUncertain' } elseif ($reason -match 'Unsupported|not SDR|HDR|codec|pixel format|streams|rotation|square pixels') { 'Unsupported' } else { 'Failed' }
        $state[$key] = @{Path=$relative;Hash=$hash;SourceSignature=('{0}:{1}' -f $length,$stamp);Status=$status;Reason=$reason;Backup=$(if (Test-Path $backup) {$backup} else {''});Updated=(Get-Date).ToUniversalTime().ToString('o')}
        SaveState $state
        Log "$status $relative : $reason"
    } finally {
        foreach ($p in @($out,$before,$after)) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
    }
}
function ScanOnce([System.Collections.IDictionary]$state,[System.Collections.IDictionary]$observed) {
    if (Test-MediaMaintenance) {
        Log 'DEFERRED: media maintenance requested'
        return 0
    }
    $now = Get-Date
    $files = @(Get-ChildItem -LiteralPath $Root -File -Recurse -Filter '*.mp4' -ErrorAction Stop | Where-Object { $_.Length -gt 0 } | Sort-Object LastWriteTime)
    foreach ($file in $files) {
        $relative = GetRelative $file.FullName
        $key = $relative.ToLowerInvariant()
        $signature = "$($file.Length):$($file.LastWriteTimeUtc.Ticks)"
        if (-not $observed.ContainsKey($key) -or $observed[$key].Sig -ne $signature) {
            $observed[$key] = @{ Sig=$signature; Since=$now }
            continue
        }
        if (($now - $observed[$key].Since).TotalSeconds -lt $StableSeconds) { continue }
        $last = $state[$key]
        # Fast path for unchanged skipped/failed files, avoiding full-file hashes on every scan.
        if ($last -and $last.Status -in @('InsufficientSavings','Unsupported','Failed','UploadingUncertain') -and $last['SourceSignature'] -eq $signature) { continue }
        # One hash only after a candidate has stabilized. Fast-path future scans via signature.
        if ($last -and $last.Status -eq 'AppliedVerified') {
            if ($last['SourceSignature'] -eq $signature) { continue }
            if ($last.Hash -eq (HashFile $file.FullName)) {
                $last['SourceSignature'] = $signature
                SaveState $state
                continue
            }
        }
        if ($last -and $last.Status -in @('InsufficientSavings','Unsupported','Failed','UploadingUncertain') -and $last.Hash -eq (HashFile $file.FullName)) {
            $last['SourceSignature'] = $signature
            SaveState $state
            continue
        }
        try { ProcessVideo $file.FullName $state }
        catch { Log "Failed to process $relative : $($_.Exception.Message)" }
    }
    return $files.Count
}

if ($ScanSeconds -lt 5 -or $StableSeconds -lt 30) { throw 'Invalid scan or upload-settle interval' }
if ($MinSavingsPercent -lt 1 -or $MinSavingsPercent -gt 90) { throw 'Invalid savings threshold' }

if ($Mode -eq 'Status') {
    $t = Get-ScheduledTask -TaskPath '\HomeLab\Services\Nextcloud\' -TaskName $taskName -ErrorAction SilentlyContinue
    if ($t) { $t | Select-Object TaskName,State }
    else { Write-Host 'Upload watcher is not installed.' }
    if (Test-Path $statePath) {
        $state = ReadState
        $state.Values | Group-Object Status | Select-Object Name,Count | Format-Table -AutoSize
    }
    if (Test-Path (Join-Path $logDir 'events.log')) { Get-Content (Join-Path $logDir 'events.log') -Tail 12 }
    return
}
if ($Mode -eq 'Uninstall') {
    Unregister-ScheduledTask -TaskPath '\HomeLab\Services\Nextcloud\' -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host 'Watcher task removed. Existing backups, logs and originals preserved.'
    return
}
if ($Mode -eq 'Install') {
    if (-not $IsWindows) { throw 'Windows required' }
    foreach ($p in @($Root,$credentialPath)) { if (-not (Test-Path $p)) { throw "Missing: $p" } }
    foreach ($exe in @('ffmpeg','ffprobe','pwsh')) { if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { throw "Missing executable: $exe" } }
    $cred = Import-Clixml -LiteralPath $credentialPath
    if ($cred -isnot [pscredential] -or $cred.UserName -ne $NextcloudUser) { throw 'Wrong Nextcloud credential or Windows user' }
    $old = Get-ScheduledTask -TaskName $oldTask -ErrorAction SilentlyContinue
    if ($old -and $old.State -ne 'Disabled') { throw 'Disable the old daily compression task before installing the watcher' }
    New-Item -ItemType Directory -Path $InstallDir,$WorkDir,$logDir,$backupDir,$stagingDir -Force | Out-Null
    $source = [IO.Path]::GetFullPath($PSCommandPath)
    if (-not [string]::Equals($source,[IO.Path]::GetFullPath($selfPath),[StringComparison]::OrdinalIgnoreCase)) { Copy-Item -LiteralPath $source -Destination $selfPath -Force }
    $hostSource = Join-Path $PSScriptRoot 'UploadWatch.cs'
    $hostCopy = Join-Path $InstallDir 'UploadWatch.cs'
    if ([IO.Path]::GetFullPath($hostSource) -ine [IO.Path]::GetFullPath($hostCopy)) {
        Copy-Item -LiteralPath $hostSource -Destination $hostCopy -Force
    }
    $compiler = [Diagnostics.ProcessStartInfo]::new("$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe")
    $compiler.UseShellExecute = $false
    $compiler.CreateNoWindow = $true
    foreach ($option in '/nologo','/target:winexe','/platform:x64','/optimize+',"/out:$launcher",$hostCopy) {
        $compiler.ArgumentList.Add($option)
    }
    $build = [Diagnostics.Process]::Start($compiler)
    try {
        $build.WaitForExit()
        if ($build.ExitCode) { throw 'Upload watcher compilation failed.' }
    } finally { $build.Dispose() }
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute $launcher -WorkingDirectory $InstallDir
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([timespan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskPath '\HomeLab\Services\Nextcloud\' -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Nextcloud upload scans with CPU HEVC and verified conditional WebDAV replacement' -Force | Out-Null
    Write-Host "Registered logon-triggered watcher: $taskName"
    Write-Host 'It runs while this Windows user is logged on. Originals and prior catalog are not modified by installation.'
    Write-Host "Start it now using: Start-ScheduledTask -TaskName '$taskName'"
    return
}

if (-not (Test-Path -LiteralPath $Root -PathType Container)) { throw "Nextcloud root missing: $Root" }
if (-not (Test-Path -LiteralPath $credentialPath -PathType Leaf)) { throw 'Encrypted Nextcloud credential missing' }
foreach ($exe in @('ffmpeg','ffprobe')) { if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { throw "Executable missing: $exe" } }
New-Item -ItemType Directory -Force -Path $WorkDir,$logDir,$stagingDir,$backupDir | Out-Null
$mutex = [Threading.Mutex]::new($false,$mutexName)
$locked = $false
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { Log 'Upload watcher already running; second instance stopped.'; return }
    $state = ReadState
    $observed = @{}
    if ($Mode -eq 'Once') {
        # First observation and second after settle window
        [void](ScanOnce $state $observed)
        Start-Sleep -Seconds $StableSeconds
        [void](ScanOnce $state $observed)
        return
    }
    $watchHost = (Get-Process -Id $PID).Parent
    if ($null -ne $watchHost -and $watchHost.ProcessName -ne 'Nextcloud.UploadWatch') { $watchHost = $null }
    Log 'Started Nextcloud upload watcher; recovery scan active.'
    # Five-minute polling replaces the event watcher. ScanOnce retains its
    # persistent state, stabilization checks, and existing retry safeguards.
    while ($null -eq $watchHost -or -not $watchHost.HasExited) {
        # Wait only between scans. A maintenance drain must still get its receipt.
        if (-not (Test-Path 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) {
            $disk = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name LIKE '% D:%'" -ErrorAction SilentlyContinue
            $mem = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction SilentlyContinue
            if (($mem -and ($mem.AvailableMBytes -lt 4096 -or ($mem.CommitLimit - $mem.CommittedBytes) -lt 4GB)) -or
                ($disk -and ($disk.PercentIdleTime -lt 10 -or $disk.AvgDiskQueueLength -ge 4))) {
                Start-Sleep -Seconds 23
                continue
            }
        }
        # ORIGINAL-RETENTION-V25: run once daily at a watcher iteration boundary.
        if (-not (Get-Variable -Name OriginalRetentionV25LastRun -Scope Script -ErrorAction SilentlyContinue) -or ([datetime]::UtcNow - $script:OriginalRetentionV25LastRun).TotalHours -ge 24) {
            $script:OriginalRetentionV25LastRun = [datetime]::UtcNow
            try { & 'D:\Docker\Automation\Nextcloud-Media\OriginalRetentionV25\Invoke-OriginalRetention.ps1' -ScanBoundary }
            catch { Write-Warning ('Original retention V25: ' + $_.Exception.Message) }
        }
        $scanStarted = [Diagnostics.Stopwatch]::StartNew()
        try {
            # NEXTCLOUD-DRAIN-RECEIPT-V2: acknowledge only a completed scan boundary.
            $drainPath = 'D:\Services\HEVC\State\MaintenanceDrain.request.json'
            $drainHash = if ([IO.File]::Exists($drainPath)) { HashFile $drainPath } else { $null }
            [void](ScanOnce $state $observed)
            if ($drainHash -and [IO.File]::Exists($drainPath) -and (HashFile $drainPath) -ceq $drainHash) {
                $receiptPath = Join-Path $WorkDir 'maintenance-drain.receipt.json'
                $receiptTemp = "$receiptPath.$([guid]::NewGuid().ToString('N')).tmp"
                try {
                    $receipt = [ordered]@{
                        RequestSHA256 = $drainHash
                        WorkerPid = $PID
                        WorkerStartUtc = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().ToString('o')
                        AcknowledgedUtc = [datetime]::UtcNow.ToString('o')
                        Boundary = 'ScanCompleted'
                    }
                    [IO.File]::WriteAllText($receiptTemp, ($receipt | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
                    [IO.File]::Move($receiptTemp, $receiptPath, $true)
                } finally {
                    if ([IO.File]::Exists($receiptTemp)) { [IO.File]::Delete($receiptTemp) }
                }
            }
        }
        catch { Log "Recovery scan failed: $($_.Exception.Message)" }
        $scanStarted.Stop()
        # Aim for starts five minutes apart; never run overlapping scans.
        $remainingMs = [math]::Max(0, ($ScanSeconds * 1000) - [int]$scanStarted.ElapsedMilliseconds)
        if ($remainingMs -gt 0) {
            if ($null -eq $watchHost) { Start-Sleep -Milliseconds $remainingMs }
            elseif ($watchHost.WaitForExit([int]$remainingMs)) { break }
        }
    }
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

