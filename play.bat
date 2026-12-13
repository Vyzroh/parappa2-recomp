@echo off
setlocal
cd /d "%~dp0"
if "%PS_SCALE%"=="" set PS_SCALE=3
if "%PS_SCREENSHOT_DIR%"=="" set PS_SCREENSHOT_DIR=%CD%\screenshots

if exist "build\PaRappa2Runner.exe" if exist "build\PaRappa2Prepare.exe" (
    if not exist ".local\Recomp\native.bin" (
        "build\PaRappa2Prepare.exe" --data ".local" --game="PaRappa the Rapper 2 (USA) (En,Ja).iso"
        if errorlevel 1 (
            pause
            exit /b 1
        )
    )
    "build\PaRappa2Runner.exe" --user-dir ".local" %*
    exit /b %ERRORLEVEL%
)

if not exist "build\PaRappa2.exe" (
    echo build\PaRappa2Runner.exe not found. Run setup.sh launcher first.
    pause
    exit /b 1
)
"build\PaRappa2.exe" %*
