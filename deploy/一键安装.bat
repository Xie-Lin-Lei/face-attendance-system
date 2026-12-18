@echo off
setlocal
chcp 65001 >nul
title Attendance System Installer

rem ============================================================
rem  Face Attendance System - installer entry
rem  Keep this file ASCII-only with CRLF line endings.
rem  It elevates to administrator, then runs install\install.ps1.
rem ============================================================

net session >nul 2>&1
if not errorlevel 1 goto :elevated

echo.
echo Requesting administrator privileges...
echo Please click "Yes" on the UAC prompt.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command "try { Start-Process -FilePath '%~f0' -Verb RunAs -ArgumentList ([string][char]34 + $env:USERNAME + [string][char]34) -ErrorAction Stop } catch { Write-Host ('UAC cancelled or failed: ' + $_.Exception.Message); exit 1 }"
if errorlevel 1 (
    echo.
    echo Administrator privileges are required to install.
    echo Please run this file again and click "Yes" on the UAC prompt.
    pause
)
exit /b

:elevated
set "LOGIN_USER=%~1"
if defined LOGIN_USER set "LOGIN_USER=%LOGIN_USER:"=%"
if "%LOGIN_USER%"=="" set "LOGIN_USER=%USERNAME%"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0install\install.ps1" -LoginUser "%LOGIN_USER%"
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
    echo.
    echo Installation did not complete. Exit code: %RC%
    echo See C:\kaoqin\install.log for details.
    pause
)
exit /b %RC%
