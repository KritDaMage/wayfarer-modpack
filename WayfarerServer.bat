@echo off
rem Wayfarer server: updates the pack, starts the server, and does both again after the server stopped.
rem This file never changes: the real updater is downloaded on every start.
setlocal
title Wayfarer Server
if not defined WAYFARER_URL set "WAYFARER_URL=https://raw.githubusercontent.com/KritDaMage/wayfarer-modpack/main"
if not defined WAYFARER_DIR set "WAYFARER_DIR=%~dp0Wayfarer Server"
set "WAYFARER_SIDE=server"

:start
if not exist "%WAYFARER_DIR%\updater" mkdir "%WAYFARER_DIR%\updater"
pushd "%WAYFARER_DIR%\updater" || goto :nofolder
where curl.exe >nul 2>nul || goto :nocurl
curl.exe -fsSL --connect-timeout 15 --retry 2 -o updater.new "%WAYFARER_URL%/updater.ps1" 2>nul && move /y updater.new updater.ps1 >nul
if not exist updater.ps1 goto :offline
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File updater.ps1
set "RC=%ERRORLEVEL%"
popd
if "%RC%"=="3" goto :start
if not "%RC%"=="0" pause
exit /b %RC%

:nofolder
echo Nem hozhato letre a mappa: %WAYFARER_DIR%
pause
exit /b 1

:nocurl
popd
echo Hianyzik a curl.exe. Frissitsd a Windowst, aztan probald ujra.
pause
exit /b 1

:offline
popd
echo Nem sikerult letolteni a telepitot. Van internetkapcsolat?
pause
exit /b 1
