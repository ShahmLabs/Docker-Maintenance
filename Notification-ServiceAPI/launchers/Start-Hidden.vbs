' Summary: Run a PowerShell entry point without a console.
' Description: Uses Task argument to produce Background worker.
' Name: Start-Hidden.vbs
' Component: Notification-ServiceAPI
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: ServiceAPI scheduled task
' Parameters: First argument is the script path
' Dependencies: Python 3.13 and PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: Task argument
' Outputs: Background worker
' Logging: Worker logs
' ExitCodes: See worker output and scheduler result
' SideEffects: Launches the supplied scheduled script
' Recovery: Check the gateway health and delivery record before retrying to avoid duplicate alerts
' Example: wscript.exe .\Start-Hidden.vbs <launcher arguments>
Set w = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
If WScript.Arguments.Count = 1 Then
    If LCase(WScript.Arguments(0)) = LCase(fso.BuildPath(root, "Start-ServiceAPI.ps1")) Then
        host = fso.BuildPath(root, "Alerts.API.exe")
        If fso.FileExists(host) Then
            w.Run """" & host & """", 0, False
            WScript.Quit 0
        End If
    End If
End If
w.Run """C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & "pwsh.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File """ & WScript.Arguments(0) & """", 0, False
