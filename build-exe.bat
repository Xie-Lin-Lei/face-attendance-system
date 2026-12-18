@echo off
setlocal
cd /d "%~dp0"
set "VENV=%~dp0.venv"
if defined KAOQIN_BUILD_VENV set "VENV=%KAOQIN_BUILD_VENV%"
set "PY=%VENV%\Scripts\python.exe"
if not exist "%PY%" set "PY=python"
"%PY%" "%~dp0build_exe.py" %*
set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
