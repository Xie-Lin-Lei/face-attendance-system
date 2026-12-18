@echo off
cd /d "%~dp0"
set "PY=pythonw"
where pythonw >nul 2>nul || set "PY=python"
start "" %PY% app.py
ping -n 3 127.0.0.1 >nul
start "" http://127.0.0.1:5050
echo Attendance system started: http://127.0.0.1:5050
echo Run stop.bat to stop the service.
