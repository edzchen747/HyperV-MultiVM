@echo off
cd /d "%~dp0"
where pwsh >nul 2>&1
if %ERRORLEVEL% NEQ 0 (
    echo PowerShell 7 ^(pwsh^) is required. Please install PowerShell 7.
    pause
    exit /b 1
)
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0VM-Manager.ps1" %*
