<#
.SYNOPSIS
Apply the approved original backup retention policy at a scan boundary.
.DESCRIPTION
Uses Verified original backups to produce Retention receipts.
.EXAMPLE
Get-Help .\Invoke-OriginalRetention.ps1 -Full
.NOTES
Name: Invoke-OriginalRetention.ps1
Component: Nextcloud-Media
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Upload watcher
Parameters: -ScanBoundary, -Preview . Defaults and requirements — ScanBoundary = off, Preview = off
Dependencies: Approved.csv and retention mutex
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Verified original backups
Outputs: Retention receipts
Logging: Retention journal and cycle log
ExitCodes: See worker output and scheduler result
SideEffects: May permanently delete expired originals outside preview
Recovery: Check HOLD receipts and restore from separate backups if required
#>
[CmdletBinding()]
param([switch]$ScanBoundary,[switch]$Preview)
$ErrorActionPreference='Stop'
$root='D:\Docker\Reports\PhotoPrism\Upload-Compression'
$backupRoot=Join-Path $root 'original-backups'
$policyDir=$PSScriptRoot
$manifest=Join-Path $policyDir 'Approved.csv'
$expected='7BFBCC8B06862226736C9FD8C567C5744ECB16A1B52BBAE71E3585392AFF72A1'
$journal=Join-Path $root 'retention-v25.jsonl'
$mutex=[Threading.Mutex]::new($false,'Global\NextcloudOriginalRetentionV25')
$held=$false
function Assert-SafePath([string]$path){
 $full=[IO.Path]::GetFullPath($path)
 if([IO.Path]::GetDirectoryName($full) -ne $backupRoot -or [IO.Path]::GetFileName($full) -notmatch '^[a-fA-F0-9]{32}\.original\.mp4$'){throw 'Outside approved original backup boundary'}
 $p=$full
 while($p){if(Test-Path -LiteralPath $p){$item=Get-Item -LiteralPath $p -Force;if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Reparse point'}};$p=[IO.Path]::GetDirectoryName($p)}
 return $full
}
function Read-Snapshot {
 $paths=@((Join-Path $root 'state.json'),(Join-Path $root 'state.json.previous'))
 $maps=@();$hashes=@()
 foreach($p in $paths){$raw=[IO.File]::ReadAllBytes($p);$hashes += [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($raw));$s=[Text.Encoding]::UTF8.GetString($raw).TrimStart([char]0xFEFF)|ConvertFrom-Json -AsHashtable -DateKind String;if($s -isnot [Collections.IDictionary]){throw 'Invalid state schema'};$m=@{};foreach($v in $s.Values){if($v -is [Collections.IDictionary] -and $v.Backup){$k=[IO.Path]::GetFullPath([string]$v.Backup);if(-not $m.ContainsKey($k)){$m[$k]=[Collections.Generic.List[object]]::new()};$m[$k].Add($v)}};$maps+= ,$m}
 for($i=0;$i -lt 2;$i++){if((Get-FileHash -LiteralPath $paths[$i]).Hash -ne $hashes[$i]){throw 'State changed during read'}}
 [pscustomobject]@{Maps=$maps;Hashes=$hashes;Paths=$paths}
}
function Get-Decision($path,$snap){
 $path=Assert-SafePath $path
 $a=$snap.Maps[0][$path];$b=$snap.Maps[1][$path]
 if(-not (Test-Path -LiteralPath $path -PathType Leaf)){return [pscustomobject]@{Path=$path;Decision='ExternallyRemoved';Reason='Missing original, presumed user removal';Bytes=0;OriginalHash='';OutputHash='';Updated=''}}
 $f=Get-Item -LiteralPath $path -Force
 $row=[ordered]@{Path=$path;Decision='HOLD';Reason='Missing or ambiguous state reference';Bytes=$f.Length;OriginalHash='';OutputHash='';Updated=''}
 if($null -ne $a -and $null -ne $b -and $a.Count -eq 1 -and $b.Count -eq 1){
 $x=$a[0];$y=$b[0]
 if($x.Status -ne 'AppliedVerified' -or $y.Status -ne 'AppliedVerified'){$row.Reason='Uncertain or unsuccessful replacement'}
 elseif($x.OriginalHash -notmatch '^[a-fA-F0-9]{64}$' -or $x.Hash -notmatch '^[a-fA-F0-9]{64}$' -or $x.OriginalHash -ne $y.OriginalHash -or $x.Hash -ne $y.Hash -or $x.Path -ne $y.Path){$row.Reason='State disagreement'}
 else{$d1=[DateTimeOffset]::Parse([string]$x.Updated,[Globalization.CultureInfo]::InvariantCulture);$d2=[DateTimeOffset]::Parse([string]$y.Updated,[Globalization.CultureInfo]::InvariantCulture);$d=if($d1 -gt $d2){$d1}else{$d2};$row.OriginalHash=$x.OriginalHash;$row.OutputHash=$x.Hash;$row.Updated=$d.ToUniversalTime().ToString('o');if($d -le [DateTimeOffset]::UtcNow.AddDays(-14)){$row.Decision='PROPOSED';$row.Reason='Verified replacement record older than 14 days'}else{$row.Decision='KEEP';$row.Reason='Within 14 days'}}
 }
 [pscustomobject]$row
}function Write-Receipt($p,$status,$reason,$bytes){
 $entry=[ordered]@{Utc=[datetime]::UtcNow.ToString('o');Path=$p;Status=$status;Reason=$reason;Bytes=$bytes}
 [IO.File]::AppendAllText($journal,($entry|ConvertTo-Json -Compress)+[Environment]::NewLine)
 Write-Host "$status : $p ($reason)"
}
function Assert-Owner {
 if($ScanBoundary){return}
 $t=Get-ScheduledTask -TaskPath '\HomeLab\Services\Nextcloud\' -TaskName 'CompressUploads' -ErrorAction Stop
 if($t.State -ne 'Disabled'){throw 'Compression owner is not disabled; use natural scan boundary instead'}
 if(@(Get-CimInstance Win32_Process | Where-Object {$_.ProcessId -ne $PID -and $_.CommandLine -match '(?:Nextcloud-Upload-Compression|CompressNextcloudUploads)\.ps1'}).Count){throw 'Compression worker still active'}
}
try {
 try{$held=$mutex.WaitOne(0)}catch [Threading.AbandonedMutexException]{$held=$true}
 if(-not $held){throw 'Retention already running'}
 if((Get-FileHash -LiteralPath $manifest).Hash -ne $expected){throw 'Approved manifest hash mismatch'}
 if(-not $Preview){Assert-Owner}
 $snap=Read-Snapshot
 $approved=@(Import-Csv -LiteralPath $manifest)
 if($approved.Count -ne 653 -or @($approved.Path|Sort-Object -Unique).Count -ne 653){throw 'Approved manifest count mismatch'}
 $initialDone=Join-Path $policyDir 'InitialBatchComplete.flag'
 $initial=-not (Test-Path -LiteralPath $initialDone -PathType Leaf)
 $paths=if($initial){$approved.Path}else{@(Get-ChildItem -LiteralPath $backupRoot -File -Filter '*.original.mp4'|Select-Object -ExpandProperty FullName)}
 $byPath=@{};foreach($r in $approved){$byPath[$r.Path]=$r}
 $count=0;$holds=0;$deleted=0;[long]$bytes=0
 foreach($p in @($paths)){
  $count++;Write-Progress -Activity '14-day original retention' -Status "$count / $(@($paths).Count)" -PercentComplete (100*$count/[math]::Max(1,@($paths).Count))
  try{
   $d=Get-Decision $p $snap
   if($d.Decision -eq 'ExternallyRemoved'){if($initial -and -not $Preview){Write-Receipt $p 'ExternallyRemoved' 'Already absent' 0};continue}
   if($d.Decision -ne 'PROPOSED'){if($initial){$holds++;if(-not $Preview){Write-Receipt $p 'HOLD' $d.Reason 0}};continue}
   if($initial){$r=$byPath[$p];if($d.Bytes -ne [long]$r.Bytes -or $d.OriginalHash -ne $r.OriginalHash -or $d.OutputHash -ne $r.OutputHash -or $d.Updated -ne $r.Updated){throw 'Approved identity changed'}}
   if($Preview){Write-Host "PROPOSED : $p";continue}
   Assert-Owner
   $safe=Assert-SafePath $p
   $stream=[IO.File]::Open($safe,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None)
   try{$hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream));if($hash -ne $d.OriginalHash -or $stream.Length -ne $d.Bytes){throw 'Original identity mismatch'}}finally{$stream.Dispose()}
   for($j=0;$j -lt 2;$j++){if((Get-FileHash -LiteralPath $snap.Paths[$j]).Hash -ne $snap.Hashes[$j]){throw 'State changed during retention'}}
   Write-Receipt $safe 'INTENT' 'Expired verified original' $d.Bytes
   Remove-Item -LiteralPath $safe -ErrorAction Stop
   if(Test-Path -LiteralPath $safe){throw 'Removal not confirmed'}
   Write-Receipt $safe 'DELETED' 'Expired verified original' $d.Bytes
   $deleted++;$bytes+=$d.Bytes
  }catch{$holds++;if(-not $Preview){Write-Receipt $p 'HOLD' $_.Exception.Message 0}else{Write-Host "HOLD : $p ($($_.Exception.Message))"}}
 }
 if($initial -and -not $Preview -and $holds -eq 0){[IO.File]::WriteAllText($initialDone,[datetime]::UtcNow.ToString('o'))}
 Write-Host "Retention complete: deleted=$deleted bytes=$bytes hold=$holds initial=$initial preview=$Preview"
 if(-not $Preview){
  $cycle=[ordered]@{Utc=[datetime]::UtcNow.ToString('o');WorkerPid=$PID;Initial=[bool]$initial;Scanned=$count;Deleted=$deleted;Bytes=$bytes;Holds=$holds;ScanBoundary=[bool]$ScanBoundary}
  [IO.File]::AppendAllText((Join-Path $root 'retention-v45-cycles.jsonl'),($cycle|ConvertTo-Json -Compress)+[Environment]::NewLine)
 }
}finally{Write-Progress -Activity '14-day original retention' -Completed;if($held){$mutex.ReleaseMutex()};$mutex.Dispose()}
