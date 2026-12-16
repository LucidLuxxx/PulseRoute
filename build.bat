@echo off
setlocal
cd /d "%~dp0"

set "APP_NAME=PulseRoute"
set "SRC=%APP_NAME%.ps1"
set "ICON=%APP_NAME%.ico"
set "OUT=%APP_NAME%.exe"

echo ==========================================
echo  Building %APP_NAME%
echo ==========================================

if not exist "%SRC%" (
    echo ERROR: %SRC% not found in %CD%
    goto :fail
)
if not exist "%ICON%" (
    echo ERROR: %ICON% not found in %CD%
    goto :fail
)

echo.
echo [1/2] Checking for the ps2exe module...
powershell -NoProfile -ExecutionPolicy Bypass -Command "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; if (-not (Get-Module -ListAvailable -Name ps2exe)) { Write-Host 'Installing ps2exe for the current user...'; Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force | Out-Null; Install-Module -Name ps2exe -Scope CurrentUser -Force -AllowClobber } else { Write-Host 'ps2exe already installed.' }"
if errorlevel 1 (
    echo ERROR: Could not install ps2exe. Check your internet connection.
    goto :fail
)

echo.
echo [2/2] Compiling %SRC% to %OUT% ...
if exist "%OUT%" del /f /q "%OUT%"

powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module ps2exe; Invoke-ps2exe -inputFile '%SRC%' -outputFile '%OUT%' -iconFile '%ICON%' -noConsole -STA -title 'PulseRoute' -product 'PulseRoute' -description 'PingPlotter-style network route and latency monitor' -version '1.0.0.0'"

if not exist "%OUT%" (
    echo.
    echo ERROR: Build failed - %OUT% was not created.
    goto :fail
)

echo.
echo ==========================================
echo  Success! Created: %CD%\%OUT%
echo ==========================================
echo.
pause
exit /b 0

:fail
echo.
echo Build did not complete.
echo.
pause
exit /b 1
