@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0Install-SshHelper.ps1" -SkipServiceConfig
set "INSTALL_RESULT=%ERRORLEVEL%"
echo.
if "%INSTALL_RESULT%"=="0" echo Installation completed. Open the SSH Helper shortcut on your desktop.
if not "%INSTALL_RESULT%"=="0" echo Installation failed. Read the error above before retrying.
pause
exit /b %INSTALL_RESULT%
