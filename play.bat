@echo off
setlocal
cd /d "%~dp0"
if not exist "build\PaRappa2.exe" (
    echo build\PaRappa2.exe not found. Run setup.sh first.
    pause
    exit /b 1
)
if "%PS_SCALE%"=="" set PS_SCALE=3
"build\PaRappa2.exe" %*
