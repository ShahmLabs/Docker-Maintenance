' Summary: Launch the Nextcloud originals backup without an interactive console.
' Name: RunNextcloudOriginalsHidden.vbs
' Component: Nextcloud
' Maintainer: HomeLab
' Execution: Scheduled
' Trigger: \HomeLab\Services\Nextcloud\BackupOriginals
' Parameters: No command-line arguments
' Dependencies: Windows Script Host, Python 3.13 and PowerShell 7
' Permissions: Scheduled account with access to the source and backup disk
' Inputs: Backup-NextcloudOriginals.ps1 and its working environment
' Outputs: Worker exit status
' Logging: Task Scheduler history
' ExitCodes: Passes through the worker exit code.
' SideEffects: Creates a verified copy of the originals through the backup worker.
' Recovery: Check for an incomplete snapshot and retain the previous copy before retrying.
Option Explicit
Dim shell, cmd, result, worker
Set shell = CreateObject("WScript.Shell")
cmd = Chr(34) & "C:\Program Files\PowerShell\7\pwsh.exe" & Chr(34) & " -NoLogo -NoProfile -NonInteractive -File " & Chr(34) & "D:\Docker\Maintenance\PhotoPrismBackup\Backup-NextcloudOriginals.ps1" & Chr(34)
worker = """C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & cmd
result = shell.Run(worker, 0, True)
If result <> 0 Then
    WScript.Sleep 300000
    result = shell.Run(worker, 0, True)
End If
WScript.Quit result
