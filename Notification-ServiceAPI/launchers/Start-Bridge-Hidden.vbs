' Summary: Start the notification bridge without a console.
' Description: Uses Bridge settings to produce Bridge process.
' Name: Start-Bridge-Hidden.vbs
' Component: Notification-ServiceAPI
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: Bridge scheduled task
' Parameters: None
' Dependencies: Python 3.13 and serviceapi_bridge.py
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: Bridge settings
' Outputs: Bridge process
' Logging: Bridge startup logs
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts the local notification bridge
' Recovery: Compare the bridge and canonical hashes with approved-sha256.txt and inspect guard.log
' Example: wscript.exe .\Start-Bridge-Hidden.vbs
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
host = fso.BuildPath(root, "Alerts.Bridge.exe")
If fso.FileExists(host) Then
    shell.Run """" & host & """", 0, False
    WScript.Quit 0
End If
shell.Run """C:\Program Files\Python313\pythonw.exe"" ""D:\Docker\Maintenance\Notification-ServiceAPI\serviceapi_bridge.py"" ""D:\Docker\Maintenance\Notification-ServiceAPI\bridge-settings.json""", 0, False

