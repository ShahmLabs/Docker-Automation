' Summary: Run automatic Sonarr metadata recovery.
' Description: Uses RecoverSonarrMetadata.ps1 -Run -EnableAutoMetadataRecovery to produce Worker exit status.
' Name: Run-Sonarr-Recovery-Hidden.vbs
' Component: Sonarr-Stall-Recovery
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: RecoverMetadata
' Parameters: None
' Dependencies: PowerShell 7, Python 3.13
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: RecoverSonarrMetadata.ps1 -Run -EnableAutoMetadataRecovery
' Outputs: Worker exit status
' Logging: recovery.log
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the recovery worker
' Recovery: Inspect recovery.log and the Sonarr queue before retrying
' Example: wscript.exe .\Run-Sonarr-Recovery-Hidden.vbs
Set shell = CreateObject("WScript.Shell")
WScript.Quit shell.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ""D:\Docker\Automation\Sonarr-Stall-Recovery\RecoverSonarrMetadata.ps1"" -Run -EnableAutoMetadataRecovery", 0, True)
