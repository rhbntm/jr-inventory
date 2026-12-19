@echo off
rem Runs scripts\jr.ps1 without changing Windows' script policy. Usage: .\jr help
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\jr.ps1" %*
exit /b %ERRORLEVEL%
