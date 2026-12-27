' Summary: Launch the Sonarr recovery health check.
' Description: Uses MonitorSonarrRecovery.ps1 -Check to produce Worker exit status.
' Name: Run-Sonarr-Kuma-Watch-Hidden.vbs
' Component: Sonarr-Stall-Recovery
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: MonitorRecovery
' Parameters: None
' Dependencies: PowerShell 7, Python 3.13
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: MonitorSonarrRecovery.ps1 -Check
' Outputs: Worker exit status
' Logging: kuma-watch.log
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the Kuma reporter
' Recovery: Check the saved push configuration and the recovery task status
' Example: wscript.exe .\Run-Sonarr-Kuma-Watch-Hidden.vbs
Set shell = CreateObject("WScript.Shell")
WScript.Quit shell.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ""D:\Docker\Automation\Sonarr-Stall-Recovery\MonitorSonarrRecovery.ps1"" -Check", 0, True)
