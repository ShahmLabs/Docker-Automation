#requires -Version 7.0
[CmdletBinding()]
param(
  [ValidateSet('Watch','Once','Status','Test')][string]$Mode = 'Status',
  [string]$Root = 'D:\Nextcloud\Data\Shahm\files\InstantUpload',
  [string]$WorkDir = 'D:\Docker\Reports\PhotoPrism\OneWay-HEVC',
  [string]$CredentialPath = 'D:\Docker\Automation\Nextcloud-Media\nextcloud-credential.xml',
  [string]$NextcloudUrl = 'https://nextcloud.lab.home.arpa',
  [string]$NextcloudUser = 'Shahm',
  [string]$Destination = 'ProcessedMedia',
  [int]$ScanSeconds = 60,
  [int]$StableSeconds = 120,
  [int]$MinSavingsPercent = 15,
  [switch]$Backfill
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$ffmpeg = 'C:\Users\LabUser\AppData\Local\Microsoft\WinGet\Links\ffmpeg.exe'
$ffprobe = 'C:\Users\LabUser\AppData\Local\Microsoft\WinGet\Links\ffprobe.exe'
$stateFile = Join-Path $WorkDir 'ledger.json'
$logFile = Join-Path $WorkDir 'events.log'
$stageDir = Join-Path $WorkDir 'staging'
$mutexName = 'Local\ShahmNextcloudOneWayHEVC'
function Log([string]$message) {
  $msg = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $message
  Write-Host $msg
  Add-Content -LiteralPath $logFile -Value $msg -Encoding utf8
}
function AtomicSave($value) {
  $tmp = "$stateFile.tmp"
  $json = ConvertTo-Json -InputObject $value -Depth 12
  [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
  if (Test-Path -LiteralPath $stateFile) {
    [IO.File]::Replace($tmp, $stateFile, "$stateFile.previous", $true)
  } else {
    Move-Item -LiteralPath $tmp -Destination $stateFile
  }
}
function ReadLedger {
  if (-not (Test-Path -LiteralPath $stateFile)) { return @{ Schema=1; CreatedUtc=(Get-Date).ToUniversalTime().ToString('o'); Items=@{}; Seen=@{} } }
  $r = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $stateFile -Raw) -AsHashtable
  if (-not $r -or -not $r.ContainsKey('Items') -or -not $r.ContainsKey('Seen')) { throw 'Invalid ledger, refusing to continue' }
  return $r
}
function Url([string]$path) {
  $pieces = @($path.Replace('\','/').Split('/') | Where-Object { $_ -ne '' } | ForEach-Object { [Uri]::EscapeDataString($_) })
  return $NextcloudUrl.TrimEnd('/') + '/remote.php/dav/files/' + [Uri]::EscapeDataString($NextcloudUser) + '/' + ($pieces -join '/')
}
function Request([string]$method,[string]$uri,$cred,[hashtable]$headers=@{},[string]$file='') {
  $args = @{Uri=$uri;Authentication='Basic';Credential=$cred;MaximumRedirection=0;ErrorAction='Stop';Headers=$headers}
  if ($method -eq 'MKCOL') { $args['CustomMethod']='MKCOL' } else { $args['Method']=$method }
  if ($file) { $args['InFile']=$file; $args['ContentType']='video/mp4' }
  return Invoke-WebRequest @args
}
function RemoteExists([string]$url,$cred) {
  try { $null = Request 'HEAD' $url $cred; return $true }
  catch { if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) {return $false}; throw }
}
function EnsureFolder($cred) {
  $parts = @($Destination.Replace('\','/').Split('/') | Where-Object { $_ -ne '' })
  if ($parts.Count -eq 0 -or $parts -contains '..') { throw 'Invalid destination' }
  $p = ''
  foreach ($part in $parts) {
    $p = if ($p) { "$p/$part" } else {$part}
    $url = Url $p
    if (-not (RemoteExists $url $cred)) {
      try { $null = Request 'MKCOL' $url $cred }
      catch { if (-not (RemoteExists $url $cred)) { throw } }
    }
  }
}
function Probe([string]$file) {
  $out = & $ffprobe -v error -show_format -show_streams -of json $file
  if ($LASTEXITCODE -ne 0) { throw "ffprobe exited $LASTEXITCODE" }
  return $out | ConvertFrom-Json
}
function CheckMedia($src,$dst) {
  $a = @( $src.streams | Where-Object codec_type -eq 'video' )
  $b = @( $dst.streams | Where-Object codec_type -eq 'video' )
  $aa = @( $src.streams | Where-Object codec_type -eq 'audio' )
  $ba = @( $dst.streams | Where-Object codec_type -eq 'audio' )
  if ($a.Count -ne 1 -or $b.Count -ne 1 -or $a[0].codec_name -ne 'h264' -or $a[0].pix_fmt -ne 'yuv420p') { throw 'Unsupported source format' }
    if ($b[0].codec_name -ne 'hevc') { throw 'Output video codec verification failed' }
  # FFmpeg autorotates portrait videos; the stored frame dimensions then swap.
  $rotation = 0.0
  $rotationFound = $false
  $sides = if ($null -ne $a[0].PSObject.Properties['side_data_list']) { @($a[0].side_data_list) } else { @() }
  foreach ($side in $sides) {
    if ($null -ne $side -and $null -ne $side.PSObject.Properties['rotation']) {
      $rotation = [double]$side.rotation
      $rotationFound = $true
      break
    }
  }
  if (-not $rotationFound -and $null -ne $a[0].PSObject.Properties['tags'] -and $null -ne $a[0].tags.PSObject.Properties['rotate']) {
    $rotation = [double]$a[0].tags.rotate
    $rotationFound = $true
  }
  $normalizedRotation = (([math]::Round($rotation) % 360) + 360) % 360
  $rotate90 = $rotationFound -and ($normalizedRotation -eq 90 -or $normalizedRotation -eq 270)
  $expectedWidth = if ($rotate90) { [int]$a[0].height } else { [int]$a[0].width }
  $expectedHeight = if ($rotate90) { [int]$a[0].width } else { [int]$a[0].height }
  if ([int]$b[0].width -ne $expectedWidth -or [int]$b[0].height -ne $expectedHeight) {
    throw "Output dimensions mismatch: expected ${expectedWidth}x${expectedHeight}, got $($b[0].width)x$($b[0].height); input rotation=$rotation"
  }
  if ($aa.Count -gt 1 -or $ba.Count -ne $aa.Count) { throw 'Unsupported audio layout' }
  if ($aa.Count -eq 1 -and ($aa[0].codec_name -ne 'aac' -or $ba[0].codec_name -ne 'aac')) { throw 'Unsupported audio codec' }
  if ([math]::Abs([double]$src.format.duration - [double]$dst.format.duration) -gt 0.25) { throw 'Output duration mismatch' }
}
function Process($file,$ledger,$cred) {
  $rel = [IO.Path]::GetRelativePath($Root,$file.FullName).Replace('\','/')
  $initialLength = [long]$file.Length
  $initialTicks = $file.LastWriteTimeUtc.Ticks
  $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($ledger.Items.ContainsKey($hash)) {
    $ledger.Seen[$rel] = @{Hash=$hash;Status='AlreadyRecorded';Time=(Get-Date).ToUniversalTime().ToString('o')}
    AtomicSave $ledger
    Log "Already recorded: $rel"
    return
  }
  $out = Join-Path $stageDir (([guid]::NewGuid().ToString('N')) + '.mp4')
  $errorPath = "$out.stderr.log"
  try {
    $original = Probe $file.FullName
    $video = @($original.streams | Where-Object codec_type -eq 'video')
    if ($video.Count -ne 1 -or $video[0].codec_name -ne 'h264' -or $video[0].pix_fmt -ne 'yuv420p') {
      Log "Skipped unsupported codec: $rel"
      $ledger.Seen[$rel] = @{Hash=$hash;Status='Unsupported';Time=(Get-Date).ToUniversalTime().ToString('o')}
      AtomicSave $ledger
      return
    }
    Log "Encoding: $rel"
    # Capture native stderr independently, preserving the actual exit code and errors.
    $args = @('-hide_banner','-loglevel','error','-nostdin','-n','-i',$file.FullName,'-map','0:v:0','-map','0:a?','-map_metadata','0','-map_chapters','0','-c:v','libx265','-preset','medium','-crf','27','-pix_fmt','yuv420p','-tag:v','hvc1','-c:a','copy','-movflags','+faststart',$out)
    $awacRoot='C:\Program Files\AWAC'
    $awacPython=Join-Path $awacRoot '.venv\Scripts\python.exe'
    $awacHook=Join-Path $awacRoot 'worker_hook.py'
    $awacDb=Join-Path $awacRoot 'hevc.db'
    $awacReply=& $awacPython $awacHook $awacDb enter nextcloud-hevc
    if ($LASTEXITCODE -ne 0) { throw 'AWAC Nextcloud admission unavailable' }
    $awacAdmission=$awacReply | ConvertFrom-Json -ErrorAction Stop
    if ($awacAdmission.admitted -eq $false) { Log 'DEFERRED: AWAC Nextcloud admission closed'; return }
    if ($awacAdmission.admitted -ne $true -or $awacAdmission.token -cnotmatch '^[0-9a-f]{32}$') { throw 'Invalid AWAC admission' }
    & $ffmpeg @args 2> $errorPath | Out-Null
    $exitCode = $LASTEXITCODE
    $awacReply=& $awacPython $awacHook $awacDb leave nextcloud-hevc $awacAdmission.token
    if ($LASTEXITCODE -ne 0) { throw 'AWAC Nextcloud ticket release failed' }
    if (($awacReply | ConvertFrom-Json -ErrorAction Stop).released -ne $true) { throw 'AWAC Nextcloud release not confirmed' }
    if ($exitCode -ne 0) { throw "FFmpeg exit ${exitCode}: $((Get-Content $errorPath -Tail 8) -join ' ')" }
    $encoded = Probe $out
    CheckMedia $original $encoded
    $size = (Get-Item -LiteralPath $out).Length
    $saved = [math]::Round(100*(1-$size/$initialLength),2)
    if ($saved -lt $MinSavingsPercent) {
      Log "Skipped insufficient savings ($saved%): $rel"
      $ledger.Seen[$rel] = @{Hash=$hash;Status='InsufficientSavings';Time=(Get-Date).ToUniversalTime().ToString('o')}
      AtomicSave $ledger
      return
    }
    $fresh = Get-Item -LiteralPath $file.FullName
    if ($fresh.Length -ne $initialLength -or $fresh.LastWriteTimeUtc.Ticks -ne $initialTicks -or (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash) { throw 'Source changed during compression' }
    $destName = "$hash.hevc.mp4"
    $destRel = $Destination.Trim([char[]]@('/','\')) + '/' + $destName
    $destUrl = Url $destRel
    if (RemoteExists $destUrl $cred) {
      throw "Destination already exists but is not in ledger: $destRel (manual review required)"
    }
    $outHash = (Get-FileHash -LiteralPath $out -Algorithm SHA256).Hash.ToLowerInvariant()
    # If-None-Match avoids overwriting a prior output, including concurrent writers.
    $null = Request 'PUT' $destUrl $cred @{'If-None-Match'='*'} $out
    # Verify remote by GET to an independent staging file; never overwrite originals.
    $verify = "$out.verify"
    try {
      Invoke-WebRequest -Uri $destUrl -Method Get -Authentication Basic -Credential $cred -OutFile $verify -MaximumRedirection 0 | Out-Null
      if ((Get-FileHash -LiteralPath $verify -Algorithm SHA256).Hash.ToLowerInvariant() -ne $outHash) { throw 'Remote SHA256 mismatch' }
    } finally { Remove-Item -LiteralPath $verify -Force -ErrorAction SilentlyContinue }
    $ledger.Items[$hash] = @{OriginalPath=$rel;OutputPath=$destRel;OutputHash=$outHash;OriginalBytes=$initialLength;CompressedBytes=$size;SavingsPercent=$saved;TimeUtc=(Get-Date).ToUniversalTime().ToString('o')}
    $ledger.Seen[$rel] = @{Hash=$hash;Status='AppliedVerified';Time=(Get-Date).ToUniversalTime().ToString('o')}
    AtomicSave $ledger
    Log "Applied and verified: $rel -> $destRel ($saved% saved)"
  } catch {
    $message = $_.Exception.Message
    # Never delete remote output after an uncertain PUT. Future retries require manual review.
    $ledger.Seen[$rel] = @{Hash=$hash;Status='Failed';Reason=$message;Time=(Get-Date).ToUniversalTime().ToString('o')}
    AtomicSave $ledger
    Log "FAILED: $rel : $message"
  } finally {
    Remove-Item -LiteralPath $out,$errorPath -Force -ErrorAction SilentlyContinue
  }
}
function Scan($ledger,$observed,$cred) {
  $count=0
  foreach ($file in (Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.mp4' -ErrorAction Stop)) {
    if ($file.Length -le 0) { continue }
    $rel = [IO.Path]::GetRelativePath($Root,$file.FullName).Replace('\','/')
    $signature = "$($file.Length):$($file.LastWriteTimeUtc.Ticks)"
    if ($ledger.Seen.ContainsKey($rel)) {
      $entry = $ledger.Seen[$rel]
      if ($entry.ContainsKey('Signature') -and $entry.Signature -eq $signature) { continue }
      if ($entry.Status -in @('Failed','Unsupported','InsufficientSavings') -and -not $Backfill -and $entry.ContainsKey('Signature') -and $entry.Signature -eq $signature) { continue }
    }
    if (-not $observed.ContainsKey($rel) -or $observed[$rel].Signature -ne $signature) {
      $observed[$rel] = @{Signature=$signature;Since=(Get-Date)}
      continue
    }
    if (((Get-Date)-$observed[$rel].Since).TotalSeconds -lt $StableSeconds) { continue }
    Process $file $ledger $cred
    if ($ledger.Seen.ContainsKey($rel)) { $ledger.Seen[$rel]['Signature']=$signature; AtomicSave $ledger }
    $count++
    if ($count -ge 1) { break }
  }
}
if ($Mode -eq 'Test') {
  foreach ($p in @($Root,$ffmpeg,$ffprobe,$CredentialPath)) { if (-not (Test-Path -LiteralPath $p)) { throw "Missing: $p" } }
  $cred = Import-Clixml -LiteralPath $CredentialPath
  if ($cred -isnot [pscredential] -or $cred.UserName -ne $NextcloudUser) { throw 'Wrong Nextcloud credential' }
  $null = Request 'HEAD' (Url '') $cred
  Write-Host 'PASS: source folder, FFmpeg, FFprobe, credential and Nextcloud WebDAV reachable. No changes made.'
  return
}
if ($Mode -eq 'Status') {
  if (Test-Path -LiteralPath $stateFile) {
    $ledger = ReadLedger
    Write-Host "Verified compressed content hashes: $($ledger.Items.Count)"
    $ledger.Seen.Values | Group-Object Status | Select-Object Name,Count | Format-Table -AutoSize
  } else { Write-Host 'No ledger exists yet.' }
  if (Test-Path -LiteralPath $logFile) { Get-Content -LiteralPath $logFile -Tail 20 }
  return
}
if ($ScanSeconds -lt 10 -or $StableSeconds -lt 30) { throw 'Invalid scan intervals' }
foreach ($p in @($Root,$ffmpeg,$ffprobe,$CredentialPath)) { if (-not (Test-Path -LiteralPath $p)) { throw "Missing: $p" } }
New-Item -ItemType Directory -Path $WorkDir,$stageDir -Force | Out-Null
$cred = Import-Clixml -LiteralPath $CredentialPath
if ($cred -isnot [pscredential] -or $cred.UserName -ne $NextcloudUser) { throw 'Wrong Nextcloud credential' }
$mutex = [Threading.Mutex]::new($false,$mutexName)
$hasLock = $false
try {
  try { $hasLock=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $hasLock=$true }
  if (-not $hasLock) { Log 'Already running'; return }
  EnsureFolder $cred
  $ledger=ReadLedger
  $observed=@{}
  Log 'One-way HEVC watcher started. Incoming originals are never changed.'
  if ($Mode -eq 'Once') {
    Scan $ledger $observed $cred
    Start-Sleep -Seconds $StableSeconds
    Scan $ledger $observed $cred
  } else {
    while ($true) {
      try { Scan $ledger $observed $cred } catch { Log "SCAN ERROR: $($_.Exception.Message)" }
      Start-Sleep -Seconds $ScanSeconds
    }
  }
} finally {
  if ($hasLock) {$mutex.ReleaseMutex()}
  $mutex.Dispose()
}
