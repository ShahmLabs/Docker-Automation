#requires -Version 7.0
[CmdletBinding()]
param([switch]$Run)
$ErrorActionPreference='Stop'
$logDir='D:\Docker\Reports\PhotoPrism\AI-Metadata'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log=Join-Path $logDir 'worker.log'
function Note([string]$msg){ Add-Content -LiteralPath $log -Value ('{0} {1}' -f (Get-Date -Format o),$msg); Write-Host $msg }
$mutex=[Threading.Mutex]::new($false,'Local\PhotoPrismAIMetadataSingleInstance')
$locked=$false
try {
    try {$locked=$mutex.WaitOne(0)} catch [Threading.AbandonedMutexException] {$locked=$true}
    if(-not $locked){Note 'Another PhotoPrism AI run is active';return}
    $identity=((& docker.exe inspect --type container photoprism --format '{{.Id}} {{.State.Running}} {{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.service"}}' 2>&1) -join '').Trim()
    if($LASTEXITCODE -ne 0 -or $identity -cnotmatch '^([a-f0-9]{64}) true standalone-migration photoprism$') {
        throw 'The expected PhotoPrism container is not running'
    }
    $containerId=$Matches[1]
    foreach($kind in @('caption','labels')) {
        $awacRoot='C:\Program Files\AWAC'
        $awacPython=Join-Path $awacRoot '.venv\Scripts\python.exe'
        $awacHook=Join-Path $awacRoot 'worker_hook.py'
        $awacDb=Join-Path $awacRoot 'photoprism.db'
        $awacReply=& $awacPython $awacHook $awacDb enter photoprism
        if($LASTEXITCODE -ne 0){throw 'AWAC admission unavailable'}
        $awacAdmission=$awacReply | ConvertFrom-Json -ErrorAction Stop
        if($awacAdmission.admitted -eq $false){Note 'AWAC paused PhotoPrism AI';return}
        if($awacAdmission.admitted -ne $true -or $awacAdmission.token -cnotmatch '^[0-9a-f]{32}$'){throw 'Invalid AWAC admission'}
        $visionFailed=$false
        try {
            Note "START $kind"
            $output=@(& docker.exe exec $containerId photoprism vision run --models=$kind --count=20 2>&1)
            $visionExit=$LASTEXITCODE
            foreach($line in $output){Add-Content -LiteralPath $log -Value ([string]$line)}
            if($visionExit -ne 0){throw "PhotoPrism vision $kind exited $visionExit. See $log"}
        } catch {
            $visionFailed=$true
            throw
        } finally {
            try {
                $awacReply=& $awacPython $awacHook $awacDb leave photoprism $awacAdmission.token
                if($LASTEXITCODE -ne 0){throw 'AWAC ticket release failed'}
                if(($awacReply | ConvertFrom-Json -ErrorAction Stop).released -ne $true){throw 'AWAC ticket release not confirmed'}
            } catch {
                if(-not $visionFailed){throw}
                Write-Warning 'AWAC ticket release failed after the PhotoPrism vision error'
            }
        }
        Note "DONE $kind"
    }
} catch {Note "ERROR $($_.Exception.Message)";throw}
finally {if($locked){$mutex.ReleaseMutex()};$mutex.Dispose()}