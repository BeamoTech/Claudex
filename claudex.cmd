@echo off
setlocal
set "PSModulePath="
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0claudex.ps1" %*
endlocal & exit /b %ERRORLEVEL%
