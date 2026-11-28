@echo off
setlocal
set "DISKCARE_SCRIPT=%~dp0DiskCare.ps1"
start "" /min "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -NoProfile -STA -ExecutionPolicy RemoteSigned -Command "$ErrorActionPreference='Stop'; try { & $env:DISKCARE_SCRIPT } catch { Add-Type -AssemblyName System.Windows.Forms; [void][Windows.Forms.MessageBox]::Show($_.Exception.Message,'DiskCare'); exit 1 }"
exit /b %errorlevel%
