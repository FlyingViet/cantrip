@echo off
setlocal
set "ELECTRON_RUN_AS_NODE=1"
"%~dp0..\..\Cantrip.exe" "%~dp0..\app.asar\dist\main\host\cantripCli.js" %*
exit /b %ERRORLEVEL%
