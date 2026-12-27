#requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root='D:\Docker\Automation\Media-HEVC-Worker'
$source=Join-Path $root 'Invoke-HEVC-ServiceAPI-Notifications.ps1'
$logDir=Join-Path $root 'Logs\Notifications'
$pwshPath='C:\Program Files\PowerShell\7\pwsh.exe'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$dayLog=Join-Path $logDir ('Poll-'+(Get-Date -Format 'yyyyMMdd')+'.log')
$runId=(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$PID
$outFile=Join-Path $logDir ('.stdout-'+$runId+'.tmp')
$errFile=Join-Path $logDir ('.stderr-'+$runId+'.tmp')
function Redact([string]$v) {
    $v=[regex]::Replace($v,'(?i)Bearer\s+[^\s"''<>]+','Bearer [REDACTED]')
    $v=[regex]::Replace($v,'https://(?:discord(?:app)?\.com)/api/webhooks/[^\s"''<>]+','[REDACTED DISCORD WEBHOOK]')
    return $v
}
function Record([string]$message) {
    $entry='['+(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')+'] '+(Redact $message)
    [IO.File]::AppendAllText($dayLog,$entry+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
}
$code=1
try {
    Record ('START: HEVC notification poll pid='+$PID+' run='+$runId)
    if(-not (Test-Path -LiteralPath $source -PathType Leaf)){throw 'Installed notification bridge missing'}
    $proc=Start-Process -FilePath $pwshPath -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"'+$source+'"'),'-Mode','Run') -WindowStyle Hidden -RedirectStandardOutput $outFile -RedirectStandardError $errFile -Wait -PassThru
    $code=[int]$proc.ExitCode
    $stdout=if(Test-Path -LiteralPath $outFile){[IO.File]::ReadAllText($outFile)}else{''}
    $stderr=if(Test-Path -LiteralPath $errFile){[IO.File]::ReadAllText($errFile)}else{''}
    foreach($line in @($stdout -split '\r?\n')) {if($line.Trim()){Record ('BRIDGE: '+$line)}}
    foreach($line in @($stderr -split '\r?\n')) {if($line.Trim()){Record ('ERROR: '+$line)}}
    if($code -ne 0){Record ('FAIL: bridge exited code='+$code)}else{Record 'COMPLETE: exit=0'}
} catch {
    Record ('FATAL: '+$_.Exception.Message)
    $code=1
} finally {
    foreach($file in @($outFile,$errFile)){if(Test-Path -LiteralPath $file){Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue}}
}
exit $code