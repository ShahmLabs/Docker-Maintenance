' Summary: Launch Watch-Docker-Network.ps1 in the background.
' Description: Uses Watch-Docker-Network.ps1 to produce Worker process.
' Name: Launch-Hidden.vbs
' Component: Docker-Network-Watchdog
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: Scheduled network watchdog
' Parameters: None
' Dependencies: Windows Script Host and PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: Watch-Docker-Network.ps1
' Outputs: Worker process
' Logging: smart-watchdog.log
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the scheduled worker
' Recovery: Check the engine and network in Audit mode
' Example: wscript.exe .\Launch-Hidden.vbs
Set shell = CreateObject("WScript.Shell")
command = """C:\Program Files\PowerShell\7\pwsh.exe"" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\Docker\Maintenance\Docker-Network-Watchdog\Watch-Docker-Network.ps1"""
WScript.Quit shell.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & command, 0, True)
