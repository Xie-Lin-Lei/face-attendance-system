@echo off
for /f "tokens=5" %%a in ('netstat -ano ^| findstr ":5050 " ^| findstr "LISTENING"') do (
  taskkill /f /pid %%a >nul 2>nul
)
echo Attendance system stopped.
