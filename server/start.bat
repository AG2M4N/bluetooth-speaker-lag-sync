@echo off
rem Double-click this on Windows to start Speaker Room.
cd /d "%~dp0"
where py >nul 2>nul && (set "PY=py -3") || (set "PY=python")
.venv\Scripts\python -c "import aiohttp, segno" >nul 2>nul && goto run
echo Setting up (first run only)...
%PY% -m venv .venv || (echo Python 3 is needed. Get it from https://www.python.org/downloads/ & pause & exit /b 1)
.venv\Scripts\python -m pip install --quiet --disable-pip-version-check -r requirements.txt || (pause & exit /b 1)
:run
.venv\Scripts\python room_server.py %*
pause
