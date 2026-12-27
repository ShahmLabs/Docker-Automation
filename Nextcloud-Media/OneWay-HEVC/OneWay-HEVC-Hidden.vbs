' Launch the one-way HEVC media watcher.
' Name: OneWay-HEVC-Hidden
' Component: Nextcloud-Media
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: ConvertNextcloudMedia when enabled
' Parameters: None
' Dependencies: PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: OneWay-HEVC-Watcher.ps1 -Mode Watch
' Outputs: Watcher process
' Logging: Worker reports
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the media conversion workflow
' Recovery: Review the last conversion report before resuming
Set shell = CreateObject("WScript.Shell")
shell.Run """C:\Program Files\PowerShell\7\pwsh.exe"" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\Docker\Automation\Nextcloud-Media\OneWay-HEVC\OneWay-HEVC-Watcher.ps1"" -Mode Watch", 0, True
