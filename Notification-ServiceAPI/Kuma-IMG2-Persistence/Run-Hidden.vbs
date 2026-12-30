' Summary: Start the Kuma formatter guard in the background.
' Description: Uses GuardKumaIMG2.ps1 to produce Guard process.
' Name: Run-Hidden.vbs
' Component: Notification-ServiceAPI
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: Formatter guard task
' Parameters: None
' Dependencies: Python 3.13 and PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: GuardKumaIMG2.ps1
' Outputs: Guard process
' Logging: guard.log
' ExitCodes: See worker output and scheduler result
' SideEffects: Invokes the bridge integrity check and repair workflow
' Recovery: Compare the bridge and canonical hashes with approved-sha256.txt and inspect guard.log
' Example: wscript.exe .\Run-Hidden.vbs
Set sh = CreateObject("WScript.Shell")
WScript.Quit sh.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File ""D:\Docker\Maintenance\Notification-ServiceAPI\Kuma-IMG2-Persistence\GuardKumaIMG2.ps1""", 0, True)
