@echo off
rem ===========================================================================
rem  OrangeFox for gaokun3 - Windows launcher
rem
rem  This file only starts deploy.ps1 (PowerShell 7 if present, otherwise the
rem  built-in Windows PowerShell). All logic lives in deploy.ps1, so Linux and
rem  macOS can run that same flow with "bash deploy.sh" instead.
rem
rem  ASCII only on purpose: cmd.exe parses .cmd files with the console code page
rem  (936 on Chinese Windows), and non-ASCII text there can swallow line endings
rem  and turn comments into "'xxx' is not recognized as a command".
rem ===========================================================================
setlocal
chcp 65001 >nul 2>&1

set "HERE=%~dp0"
if "%HERE:~-1%"=="\" set "HERE=%HERE:~0,-1%"

if not exist "%HERE%\deploy.ps1" (
    echo.
    echo   [X] deploy.ps1 not found next to this file.
    echo       Make sure the whole zip was extracted, not just deploy.cmd.
    echo.
    pause
    exit /b 1
)

set "PS="
for %%P in (pwsh.exe) do if not "%%~$PATH:P"=="" set "PS=%%~$PATH:P"
if not defined PS if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "PS=%ProgramFiles%\PowerShell\7\pwsh.exe"
if not defined PS set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"

"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%HERE%\deploy.ps1" %*
set "RC=%ERRORLEVEL%"

echo.
if not "%RC%"=="0" (
    echo   Script exited with code %RC%.
)
rem Double-click closes the window immediately; keep it open in that case only.
echo %CMDCMDLINE% | findstr /i /c:"%~nx0" >nul && pause
exit /b %RC%
