' Summary: Launch the subtitle quality workflow without a console.
' Description: Uses RunQuality.ps1 to produce Child process.
' Name: Run-Hidden.vbs
' Component: WhisperSubs-Quality
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: ReviewSubtitleQuality every 15 minutes
' Parameters: None
' Dependencies: PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: RunQuality.ps1
' Outputs: Child process
' Logging: scheduler.log
' ExitCodes: See worker output and scheduler result
' SideEffects: Waits for the review to finish
' Recovery: Inspect scheduler.log before retrying
' Example: wscript.exe .\Run-Hidden.vbs
Dim sh
Set sh = CreateObject("WScript.Shell")
sh.Run """C:\Program Files\PowerShell\7\pwsh.exe"" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\Docker\Automation\WhisperSubs-Quality\RunQuality.ps1""", 0, True
