' Invoke-AutoUpdate.vbs - launcher for the Scheduled Task Docker-Auto-Update
' Same method as Invoke-ComposeDriftCheck.vbs: wscript.exe is a GUI subsystem
' program, so no console window opens. It returns the real exit code of pwsh
' (LastTaskResult). The arguments of the task go to the script, so the task
' definition shows if the job runs with -Execute.

Dim shell, exitCode, extra, item
For Each item In WScript.Arguments
    extra = extra & " " & item
Next
Set shell = CreateObject("WScript.Shell")
exitCode = shell.Run("pwsh.exe -NoProfile -ExecutionPolicy Bypass -File ""S:\github\homelab\tools\claude-ops\Invoke-AutoUpdate.ps1""" & extra, 0, True)
WScript.Quit(exitCode)
