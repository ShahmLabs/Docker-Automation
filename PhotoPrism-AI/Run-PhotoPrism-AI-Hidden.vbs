' Start scheduled PhotoPrism metadata processing.
' Name: Run-PhotoPrism-AI-Hidden
' Component: PhotoPrism-AI
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: ProcessMetadata
' Parameters: None
' Dependencies: PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: Run-PhotoPrism-AI.ps1 -Run
' Outputs: Metadata processing job
' Logging: PhotoPrism worker reports
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the configured AI metadata pipeline
' Recovery: Review worker reports before retrying
Sub WaitForStorage()
    Dim svc, disk, quiet, busy, found, mem, low
    On Error Resume Next
    Set svc = GetObject("winmgmts:\\.\root\cimv2")
    If Err.Number <> 0 Then Exit Sub
    quiet = 0
    Do
        low = False
        For Each mem In svc.ExecQuery("SELECT AvailableMBytes, CommitLimit, CommittedBytes FROM Win32_PerfFormattedData_PerfOS_Memory")
            low = CDbl(mem.AvailableMBytes) < 4096 Or CDbl(mem.CommitLimit) - CDbl(mem.CommittedBytes) < 4294967296.0
        Next
        found = False
        For Each disk In svc.ExecQuery("SELECT Name, PercentIdleTime, AvgDiskQueueLength FROM Win32_PerfFormattedData_PerfDisk_PhysicalDisk WHERE Name LIKE '% D:%'")
            found = True
            busy = low Or CDbl(disk.PercentIdleTime) < 10 Or CDbl(disk.AvgDiskQueueLength) >= 4
            If quiet = 0 And Not busy Then Exit Sub
            If Not low And CDbl(disk.PercentIdleTime) >= 25 And CDbl(disk.AvgDiskQueueLength) <= 1 Then
                quiet = quiet + 1
            Else
                quiet = 1
            End If
        Next
        If Err.Number <> 0 Or (Not found And Not low) Or quiet >= 3 Then Exit Sub
        WScript.Sleep 11000
    Loop
End Sub
WaitForStorage
Dim shell, cmd, q
Set shell = CreateObject("WScript.Shell")
q = Chr(34)
cmd = q & "C:\Program Files\PowerShell\7\pwsh.exe" & q & _
      " -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " & _
      q & "D:\Docker\Automation\PhotoPrism-AI\Run-PhotoPrism-AI.ps1" & q & " -Run"
shell.Run """C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & cmd, 0, False
