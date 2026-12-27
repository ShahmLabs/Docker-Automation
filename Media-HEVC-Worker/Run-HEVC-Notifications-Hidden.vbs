Option Explicit

Dim shell, cmd, rc, fso, log

Set shell = CreateObject("WScript.Shell")

cmd = Chr(34) & "C:\Program Files\PowerShell\7\pwsh.exe" & Chr(34)
cmd = cmd & " -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "
cmd = cmd & Chr(34) & "D:\Docker\Automation\Media-HEVC-Worker\Invoke-HEVC-Notifications-Logged.ps1" & Chr(34)

On Error Resume Next

rc = shell.Run(cmd, 0, True)

If Err.Number <> 0 Then
    Dim errCode
    errCode = Err.Number
    Err.Clear

    Set fso = CreateObject("Scripting.FileSystemObject")
    Set log = fso.OpenTextFile("D:\Docker\Automation\Media-HEVC-Worker\Logs\Notifications\Launcher-Errors.log", 8, True)

    log.WriteLine Now & " | Launcher error: " & errCode
    log.Close

    WScript.Quit 1
End If

WScript.Quit rc