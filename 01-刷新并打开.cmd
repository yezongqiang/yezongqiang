@echo off
setlocal
chcp 65001 >nul
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp003-刷新.ps1" -Open
if errorlevel 1 (
  pause
  exit /b 1
)
exit /b 0
