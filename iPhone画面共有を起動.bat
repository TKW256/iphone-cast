@echo off
cd /d "%~dp0"
set "PYW=C:\Users\user\Desktop\bridge-rl-ai\.venv\Scripts\pythonw.exe"
set "PY=C:\Users\user\Desktop\bridge-rl-ai\.venv\Scripts\python.exe"
if exist "%PYW%" (
    start "" "%PYW%" "%~dp0pc\viewer.py"
    exit /b 0
)
if exist "%PY%" (
    start "" "%PY%" "%~dp0pc\viewer.py"
    exit /b 0
)
echo Python venv not found: %PYW%
pause
