@echo off
cd /d "%~dp0"

where python >nul 2>&1
if errorlevel 1 (
    echo Python not found. Install from https://python.org
    pause
    exit /b 1
)

python -c "import camoufox" 2>nul
if errorlevel 1 (
    echo Dependencies missing. Running setup...
    python setup.py
    if errorlevel 1 pause & exit /b 1
)

python app.py
pause
