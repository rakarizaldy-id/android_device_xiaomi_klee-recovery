@echo off
setlocal
cd /d "%~dp0"

echo =========================================================
echo   YARP Recovery PC Patcher - POCO X8 Pro / Turbo 5 (klee)
echo =========================================================
echo.

set "REPACK=%~dp0bin\yarp_vb_repack.exe"
set "FRAG=%~dp0yarp-klee-recovery-fragment.cpio.lz4"
set "INPUT=%~1"

if "%INPUT%"=="" (
    if exist "%~dp0vendor_boot.img" (
        set "INPUT=%~dp0vendor_boot.img"
    )
)

if not exist "%REPACK%" (
    echo ERROR: Missing bin\yarp_vb_repack.exe
    echo Please extract the entire ZIP archive before running.
    pause
    exit /b 1
)

if not exist "%FRAG%" (
    echo ERROR: Missing yarp-klee-recovery-fragment.cpio.lz4
    echo Please extract the entire ZIP archive before running.
    pause
    exit /b 1
)

if "%INPUT%"=="" (
    echo Usage:
    echo   1. Drag and drop ANY stock vendor_boot.img onto patch-vendor-boot.bat
    echo   2. OR place vendor_boot.img in this folder and double-click this script
    echo.
    pause
    exit /b 2
)

if not exist "%INPUT%" (
    echo ERROR: File not found: "%INPUT%"
    pause
    exit /b 1
)

for %%I in ("%INPUT%") do (
    set "OUT_DIR=%%~dpI"
    set "OUT_NAME=%%~nI_YARP.img"
)
set "OUTPUT=%OUT_DIR%%OUT_NAME%"

echo Input  : %INPUT%
echo Output : %OUTPUT%
echo.
"%REPACK%" "%INPUT%" "%FRAG%" "%OUTPUT%"
set "RC=%ERRORLEVEL%"
echo.

if errorlevel 1 (
    echo =========================================================
    echo   FAILED - exit code %RC%. Input image was not modified.
    echo =========================================================
) else (
    echo =========================================================
    echo   SUCCESS! Ready to flash via Fastboot:
    echo.
    echo     fastboot flash vendor_boot "%OUTPUT%"
    echo     fastboot reboot recovery
    echo =========================================================
)
echo.
pause
exit /b %RC%
