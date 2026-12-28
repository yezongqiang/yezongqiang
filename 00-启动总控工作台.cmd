@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0control\start-hub.ps1" -Background
if errorlevel 1 (
  echo 总控工作台启动失败。
  exit /b %errorlevel%
)
echo 访问地址：http://127.0.0.1:18800/
