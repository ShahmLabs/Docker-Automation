#requires -Version 7.0
# Shared policy functions. No actions on dot-source.
function RP-Require($Condition,[string]$Message){if(-not $Condition){throw $Message}}
function RP-Hash([string]$Path){(Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash}
function RP-Json([string]$Path){Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop}
function RP-Safe([string]$Path,[string]$Base){
    $p=[IO.Path]::GetFullPath($Path); $b=[IO.Path]::GetFullPath($Base).TrimEnd('\')
    RP-Require ($p.StartsWith($b+'\',[StringComparison]::OrdinalIgnoreCase)) "Outside approved root: $p"
    $item=Get-Item -LiteralPath $p -Force -ErrorAction Stop
    while($null -ne $item){
        RP-Require (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) "Reparse point: $($item.FullName)"
        if($item.FullName -ieq $b){return}
        $item=Get-Item -LiteralPath (Split-Path -Parent $item.FullName) -Force -ErrorAction Stop
    }
    throw 'Root not reached'
}
function RP-Bytes {
    [int64]$sum=0
    foreach($f in Get-ChildItem -LiteralPath 'F:\Media\HEVC-Rollback' -File -Recurse -Force -ErrorAction Stop){$sum += [int64]$f.Length}
    return $sum
}
function RP-ProofPath($Receipt){
    $key=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(([string]$Receipt.Backup).ToLowerInvariant())))
    Join-Path 'D:\Docker\Automation\Media-HEVC-Worker\RollbackRetirement' ($key+'.json')
}
function RP-VerifiedHash($Receipt){
    if(Test-Path -LiteralPath ([string]$Receipt.Backup) -PathType Leaf){
        RP-Safe ([string]$Receipt.Backup) 'F:\Media\HEVC-Rollback\Automated-HEVC'
        return RP-Hash ([string]$Receipt.Backup)
    }
    $proof=RP-Json (RP-ProofPath $Receipt)
    RP-Require ($proof.State -eq 'CONFIRMED') 'Rollback retirement not confirmed'
    foreach($key in @('EpisodeFileId','HistoryKey','Backup','Library','Torrent','OriginalHash','EncodedHash')){
        RP-Require ([string]$proof.$key -ceq [string]$Receipt.$key) "Retirement identity mismatch: $key"
    }
    RP-Require ((RP-Hash ([string]$proof.ReceiptPath)) -eq $proof.ReceiptSHA256) 'Retired receipt changed'
    RP-Require ((RP-Hash ([string]$Receipt.Library)) -eq [string]$Receipt.EncodedHash) 'Retired backup library hash mismatch'
    return [string]$proof.OriginalHash
}
function RP-Flatten($Value){foreach($v in $Value){if($v -is [array]){RP-Flatten $v}elseif($null -ne $v){$v}}}
function RP-CheckExpiry($Manifest){
    Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
    $cred=Import-Clixml -LiteralPath 'D:\Docker\Automation\Media-HEVC-Worker\qbittorrent.credential.xml'
    $session=[Microsoft.PowerShell.Commands.WebRequestSession]::new()
    $base='http://127.0.0.1:9432'; $headers=@{Referer="$base/";Origin=$base}
    $login=Invoke-WebRequest -Uri "$base/api/v2/auth/login" -Method Post -WebSession $session -Headers $headers -Body @{username=$cred.UserName;password=$cred.GetNetworkCredential().Password} -TimeoutSec 30
    RP-Require ($login.StatusCode -in @(200,204) -and ($login.Content -match '^Ok\.?\s*$' -or $login.StatusCode -eq 204)) 'qBittorrent login failed'
    $hash=[string]$Manifest.TorrentHash
    RP-Require ($hash -match '^[a-fA-F0-9]{40}$') 'Invalid torrent identity'
    $items=@(RP-Flatten (Invoke-RestMethod -Uri "$base/api/v2/torrents/info?hashes=$hash" -WebSession $session -Headers $headers -TimeoutSec 30))
    RP-Require ($items.Count -eq 1) 'Torrent not unique'
    $t=$items[0]; $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); $added=[int64]$t.added_on; $ratio=[double]$t.ratio
    $path=([string]$t.content_path).Replace('/','\') -replace '^\\data\\','F:\Media\'
    RP-Require ($path -ieq [string]$Manifest.TorrentDownload -and [string]$t.hash -ieq $hash -and $t.category -eq 'sonarr') 'Torrent identity changed'
    RP-Require ($t.state -eq 'stoppedUP' -and [double]$t.progress -ge 0.999999 -and [int64]$t.amount_left -eq 0 -and $added -gt 0 -and $added -le $now -and [double]::IsFinite($ratio) -and $ratio -ge 0 -and ($ratio -ge 2 -or $now-$added -ge 1209600)) 'Torrent has not expired under ratio-or-calendar policy'
}
function RP-Plan([int64]$ReserveBytes=0){
    $initial=RP-Bytes
    if($initial+$ReserveBytes -le 15GB){return [pscustomobject]@{UsedBytes=$initial;ReserveBytes=$ReserveBytes;ReclaimBytes=0;ProjectedBytes=$initial+$ReserveBytes;Selected=@()}}
    $root='D:\Docker\Automation\Media-HEVC-Worker'; $base='F:\Media\HEVC-Rollback\Automated-HEVC'
    $history=@{}; foreach($line in Get-Content -LiteralPath (Join-Path $root 'processing-history.jsonl')){if($line.Trim()){$h=$line|ConvertFrom-Json -ErrorAction Stop;$history[[string]$h.Key]=$h}}
    $events=@(); foreach($line in Get-Content -LiteralPath (Join-Path $root 'torrent-cleanup-transactions.jsonl')){if($line.Trim()){$events+=($line|ConvertFrom-Json -ErrorAction Stop)}}
    [xml]$config=Get-Content -LiteralPath 'D:\Docker\Volumes\sonarr\config.xml' -Raw
    $headers=@{'X-Api-Key'=[string]$config.Config.ApiKey}
    $candidates=@()
    foreach($folder in Get-ChildItem -LiteralPath $base -Directory -ErrorAction Stop){
        try {
            RP-Safe $folder.FullName $base
            $receipts=@(Get-ChildItem -LiteralPath $folder.FullName -File -Filter 'commit-*.json' | ForEach-Object {[pscustomobject]@{Path=$_.FullName;Record=(RP-Json $_.FullName)}})
            RP-Require (@($receipts|Where-Object {$_.Record.Status -notin @('COMMITTED','SUPERSEDED','ROLLED_BACK')}).Count -eq 0) 'Unresolved receipt'
            $active=@($receipts|Where-Object {$_.Record.Status -eq 'COMMITTED'})
            RP-Require ($active.Count -eq 1) 'No unique committed receipt'
            $entry=$active[0];$r=$entry.Record;$id=[int]$r.EpisodeFileId
            if(-not (Test-Path -LiteralPath ([string]$r.Backup) -PathType Leaf)){continue}
            RP-Require ($folder.Name -eq [string]$id -and $r.SonarrVerifiedUtc -and [double]$r.VMAF -ge 95 -and [double]$r.SavingsPct -ge 10) 'Quality or final receipt not verified'
            RP-Require ($history.ContainsKey([string]$r.HistoryKey) -and $history[[string]$r.HistoryKey].Status -eq 'COMMITTED' -and $history[[string]$r.HistoryKey].SourceSHA256 -ieq $r.OriginalHash) 'History not committed'
            $m=RP-Json (Join-Path "F:\Media\HEVC-Staging\$id" 'Result.json')
            RP-Require ($m.Status -eq 'VALIDATED_STAGED_ONLY' -and $m.HistoryKey -ceq $r.HistoryKey -and $m.OriginalSHA256 -ieq $r.OriginalHash -and $m.EncodedSHA256 -ieq $r.EncodedHash -and $m.Original -ieq $r.Library -and $m.TorrentDownload -ieq $r.Torrent) 'Manifest mismatch'
            RP-Safe ([string]$r.Backup) $folder.FullName; RP-Safe ([string]$r.Library) 'F:\Media\TV Shows'; RP-Safe $entry.Path $folder.FullName
            RP-Require ((Split-Path -Leaf $r.Backup) -match '^original-\d{8}-\d{6}\.mkv$') 'Unexpected backup name'
            RP-Require (-not (Test-Path -LiteralPath (RP-ProofPath $r))) 'Prior retirement record exists'
            $sonarr=Invoke-RestMethod -Uri "http://127.0.0.1:8989/api/v3/episodefile/$id" -Headers $headers -TimeoutSec 30
            $local=([string]$sonarr.path).Replace('/','\') -replace '^\\data\\','F:\Media\'
            RP-Require ([int]$sonarr.id -eq $id -and $local -ieq $r.Library -and [int64]$sonarr.size -eq (Get-Item -LiteralPath $r.Library).Length) 'Sonarr metadata mismatch'
            $cleaned=$false
            if(Test-Path -LiteralPath $r.Torrent -PathType Leaf){RP-Safe $r.Torrent 'F:\Media\Downloads\Complete\sonarr'}else{
                $matches=@($events|Where-Object {$_.Hash -ieq $m.TorrentHash})
                RP-Require ($matches.Count -gt 0 -and $matches[-1].State -eq 'CONFIRMED' -and [int]$matches[-1].EpisodeFileId -eq $id -and $matches[-1].Path -ieq $r.Torrent) 'Missing source without confirmed cleanup'
                $cleaned=$true
            }
            $candidates += [pscustomobject]@{Id=$id;ReceiptPath=$entry.Path;ReceiptSHA256=(RP-Hash $entry.Path);Receipt=$r;Bytes=[int64](Get-Item -LiteralPath $r.Backup).Length;Cleaned=$cleaned;Time=[datetimeoffset]$r.TimeUtc}
        }catch{Write-Host "HOLD $($folder.Name): $($_.Exception.Message)"}
    }
    $used=RP-Bytes; [int64]$needed=$used+$ReserveBytes-15GB; $selected=@(); [int64]$reclaim=0
    # Prefer already cleaned originals, then oldest verified commits. Preserve manual backups.
    foreach($c in @($candidates|Sort-Object @{Expression='Cleaned';Descending=$true},Time)){
        if($reclaim -ge $needed){break}
        $r=$c.Receipt
        Write-Host "VERIFY retirement ID=$($c.Id) bytes=$($c.Bytes)"
        RP-Require ((RP-Hash $r.Backup) -ieq $r.OriginalHash -and (RP-Hash $r.Library) -ieq $r.EncodedHash) "Media hash mismatch ID $($c.Id)"
        if(-not $c.Cleaned){RP-Require ((RP-Hash $r.Torrent) -ieq $r.OriginalHash) "Torrent hash mismatch ID $($c.Id)"}
        $selected+=$c;$reclaim+=$c.Bytes
    }
    RP-Require ($used+$ReserveBytes-$reclaim -le 15GB) 'Insufficient safe retirement candidates; commit blocked'
    return [pscustomobject]@{UsedBytes=$used;ReserveBytes=$ReserveBytes;ReclaimBytes=$reclaim;ProjectedBytes=$used+$ReserveBytes-$reclaim;Selected=$selected}
}
function RP-Apply($Plan){
    foreach($c in $Plan.Selected){
        $r=$c.Receipt;$path=RP-ProofPath $r
        RP-Require (-not (Test-Path -LiteralPath $path)) 'Retirement already started'
        RP-Safe $r.Backup 'F:\Media\HEVC-Rollback\Automated-HEVC';RP-Safe $r.Library 'F:\Media\TV Shows'
        RP-Require ((RP-Hash $c.ReceiptPath) -eq $c.ReceiptSHA256 -and (RP-Hash $r.Backup) -ieq $r.OriginalHash -and (RP-Hash $r.Library) -ieq $r.EncodedHash) 'Retirement evidence changed'
        if(-not $c.Cleaned){RP-Require ((RP-Hash $r.Torrent) -ieq $r.OriginalHash) 'Original torrent changed'}
        $proof=[ordered]@{State='INTENT';WhenUtc=[datetime]::UtcNow.ToString('o');ReceiptPath=$c.ReceiptPath;ReceiptSHA256=$c.ReceiptSHA256;Bytes=$c.Bytes}
        foreach($key in @('EpisodeFileId','HistoryKey','Backup','Library','Torrent','OriginalHash','EncodedHash')){$proof[$key]=$r.$key}
        $null=New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
        $temp=$path+'.tmp-'+[guid]::NewGuid().ToString('N'); [IO.File]::WriteAllText($temp,($proof|ConvertTo-Json -Depth 8)); [IO.File]::Move($temp,$path)
        Remove-Item -LiteralPath $r.Backup -Force -ErrorAction Stop
        RP-Require (-not (Test-Path -LiteralPath $r.Backup)) 'Backup removal not confirmed'
        $proof.State='CONFIRMED';$proof['ConfirmedUtc']=[datetime]::UtcNow.ToString('o')
        [IO.File]::WriteAllText($temp,($proof|ConvertTo-Json -Depth 8)); [IO.File]::Replace($temp,$path,($path+'.intent'),$true)
        Write-Host "RETIRED ID=$($c.Id) bytes=$($c.Bytes)"
    }
    RP-Require ((RP-Bytes)+[int64]$Plan.ReserveBytes -le 15GB) 'Rollback capacity still exceeded'
}
