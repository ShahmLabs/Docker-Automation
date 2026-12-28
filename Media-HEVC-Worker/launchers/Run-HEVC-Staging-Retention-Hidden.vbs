Set sh = CreateObject("WScript.Shell")
cmd = "pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " & Chr(34) & "D:\Docker\Automation\Media-HEVC-Worker\Invoke-HEVC-Staging-Retention.ps1" & Chr(34) & " -Mode Apply -ConfirmDeletion"
WScript.Quit sh.Run(cmd, 0, True)