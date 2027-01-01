' Summary: Launch the scheduled Kuma health collector.
' Description: Uses Collect-KumaHealth.ps1 to produce Collector process.
' Name: Run-Collector-Hidden.vbs
' Component: Kuma-Collectors
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: Scheduled collector
' Parameters: None
' Dependencies: Python 3.13 and PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: Collect-KumaHealth.ps1
' Outputs: Collector process
' Logging: collector.log
' ExitCodes: Forwards PowerShell status
' SideEffects: Starts monitor checks
' Recovery: Inspect the worker log and monitor status before retrying
' Example: wscript.exe .\Run-Collector-Hidden.vbs
Set shell = CreateObject("WScript.Shell")
WScript.Quit shell.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & WScript.Arguments(0) & """", 0, True)
