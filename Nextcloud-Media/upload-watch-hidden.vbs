' Summary: Launch the Nextcloud upload watcher.
' Description: Uses CompressNextcloudUploads.ps1 -Mode Watch to produce Watcher process.
' Name: upload-watch-hidden.vbs
' Component: Nextcloud-Media
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: CompressUploads
' Parameters: None
' Dependencies: Python 3.13 and PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: CompressNextcloudUploads.ps1 -Mode Watch
' Outputs: Watcher process
' Logging: Upload-Compression reports
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the upload workflow
' Recovery: Inspect the compression report and restore the verified original if necessary
' Example: wscript.exe .\upload-watch-hidden.vbs
Set s=CreateObject("WScript.Shell")
s.Run """C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\Docker\Automation\Nextcloud-Media\CompressNextcloudUploads.ps1"" -Mode Watch",0,True
