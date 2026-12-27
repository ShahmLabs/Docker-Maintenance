' Summary: Launch the inference probe and return its exit status.
' Description: Uses ReportOllamaInference.ps1 to produce Worker exit status.
' Name: Run-Ollama-Inference-Hidden.vbs
' Component: Kuma-Collectors
' Maintainer: HomeLab
' Execution: Windows Script Host
' Trigger: Scheduled inference check
' Parameters: None
' Dependencies: Python 3.13 and PowerShell 7
' Permissions: Existing task or operator account with access to the listed inputs and outputs
' Inputs: ReportOllamaInference.ps1
' Outputs: Worker exit status
' Logging: ollama-inference.log
' ExitCodes: See worker output and scheduler result
' SideEffects: Starts inference checks
' Recovery: Inspect the worker log and monitor status before retrying
' Example: wscript.exe .\Run-Ollama-Inference-Hidden.vbs
Option Explicit

Dim shell, command, result

Set shell = CreateObject("WScript.Shell")

command = "pwsh.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ""D:\Docker\Maintenance\Kuma-Collectors\ReportOllamaInference.ps1"""

result = shell.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & command, 0, True)

WScript.Quit result
