' Summary: Launch AuditSonarrQueue.ps1 in the background.
' Description: Uses AuditSonarrQueue.ps1 to produce Worker process.
' Name: Run-Queue-Audit-Hidden.vbs
' Component: Sonarr-Queue-Audit
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: AuditQueue
' Parameters: None
' Dependencies: Windows Script Host and PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: AuditSonarrQueue.ps1
' Outputs: Worker process
' Logging: Task output and local reports
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the scheduled worker
' Recovery: Use preview to check the queue before retrying
' Example: wscript.exe .\Run-Queue-Audit-Hidden.vbs
Set shell = CreateObject("WScript.Shell")
WScript.Quit shell.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoProfile -ExecutionPolicy Bypass -File ""D:\Docker\Maintenance\Sonarr-Queue-Audit\AuditSonarrQueue.ps1"" -Mode Run", 0, True)
