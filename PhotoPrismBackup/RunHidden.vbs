' Summary: Launch the PhotoPrism snapshot worker without an interactive console.
' Name: RunHidden.vbs
' Component: PhotoPrism
' Maintainer: HomeLab
' Execution: Scheduled
' Trigger: \HomeLab\Services\PhotoPrism\BackupSnapshot
' Parameters: No command-line arguments
' Dependencies: Windows Script Host, Python 3.13 and PowerShell 7
' Permissions: Scheduled account with access to the source and backup disk
' Inputs: Backup.ps1 and its working environment
' Outputs: Worker exit status
' Logging: Task Scheduler and Logs/backup.log
' ExitCodes: Passes through the worker exit code.
' SideEffects: Starts the snapshot worker and its automatic retention checks.
' Recovery: Review the worker log and confirm no copy is in progress before retrying.
Option Explicit
Dim shell, cmd, result
Set shell = CreateObject("WScript.Shell")
cmd = Chr(34) & "C:\Program Files\PowerShell\7\pwsh.exe" & Chr(34)
cmd = cmd & " -NoLogo -NoProfile -NonInteractive"
cmd = cmd & " -File " & Chr(34)
cmd = cmd & "D:\Docker\Maintenance\PhotoPrismBackup\Backup.ps1"
cmd = cmd & Chr(34)
result = shell.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & cmd, 0, True)
WScript.Quit result
