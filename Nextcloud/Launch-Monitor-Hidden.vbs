' Summary: Launch MonitorNextcloud.ps1 in the background.
' Description: Uses MonitorNextcloud.ps1 to produce Worker process.
' Name: Launch-Monitor-Hidden.vbs
' Component: Nextcloud
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: Scheduled monitor
' Parameters: None
' Dependencies: Windows Script Host and PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: MonitorNextcloud.ps1
' Outputs: Worker process
' Logging: monitor.log
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the scheduled worker
' Recovery: Check the status endpoint and monitor settings before retrying
' Example: wscript.exe .\Launch-Monitor-Hidden.vbs
Set shell = CreateObject("WScript.Shell")
shell.Run """C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\Docker\Maintenance\Nextcloud\MonitorNextcloud.ps1""", 0, False
