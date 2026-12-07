@echo off
chcp 65001 >nul
cd /d "%~dp0"

rem Prefer PowerShell 7, fall back to Windows PowerShell 5.1.
rem -ExecutionPolicy Bypass: local scripts are not signed.
where pwsh >nul 2>nul
if %errorlevel%==0 (
  pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-public.ps1" %*
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-public.ps1" %*
)

rem Keep the window open after exit so the message is visible.
pause
