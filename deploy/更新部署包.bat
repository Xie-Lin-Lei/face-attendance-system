@echo off
rem Refresh the deployment package (rebuild exe, pg_dump, copy app exe+data).
rem Double-click to run. Pass -Images to also re-export Docker images.
setlocal
chcp 65001 >nul
set "PS1=%~dp0update-package.ps1"
if not exist "%PS1%" (
  echo [ERROR] update-package.ps1 not found: "%PS1%"
  set "RC=1"
  goto :finish
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" (
  echo [OK] Package update completed.
) else (
  echo [FAILED] Package update failed, exit code %RC%.
)

:finish
if not "%RC%"=="0" (
  echo.
  echo Please check the messages above.
)
rem Keep window open for 30s when interactive; exits immediately if stdin is redirected.
timeout /t 30 >nul 2>&1
endlocal & exit /b %RC%
