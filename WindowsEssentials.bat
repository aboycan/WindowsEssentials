@echo off
rem ==========================================================================
rem  WindowsEssentials.bat - launcher for Download-WindowsEssentials.ps1
rem
rem  Usage:
rem    WindowsEssentials.bat                       (interactive menu)
rem    WindowsEssentials.bat -All                  (all eligible FOSS applications)
rem    WindowsEssentials.bat -All -IncludeFreeware
rem    WindowsEssentials.bat -All -Destination "D:\My Software"
rem    WindowsEssentials.bat -List
rem    WindowsEssentials.bat -Search java
rem    WindowsEssentials.bat -App Firefox
rem    WindowsEssentials.bat -Category Security
rem    WindowsEssentials.bat -Category Browsers -IncludeFreeware
rem    WindowsEssentials.bat -App 7zip -Destination "D:\Software"
rem    WindowsEssentials.bat -Help
rem    WindowsEssentials.bat -UI                   (browser interface)
rem
rem  Downloads only; nothing is installed unless you run -Install yourself.
rem  Uses PowerShell 7 (pwsh.exe) when installed, otherwise Windows PowerShell
rem  5.1. Set WE_POWERSHELL=powershell to force Windows PowerShell.
rem  The script's exit code is returned to the caller.
rem ==========================================================================
setlocal EnableExtensions DisableDelayedExpansion

set "WE_SCRIPT=%~dp0Download-WindowsEssentials.ps1"
set "WE_EXIT=0"
set "WE_PAUSE=0"

rem Detect a double-click from Explorer so the window stays open at the end.
rem Explorer starts:  cmd.exe /c ""C:\path with spaces\WindowsEssentials.bat" "
rem An interactive CMD window's command line does not contain this file name.
rem Delayed expansion is used only here (no pipe, no parsing of the command line),
rem so paths containing spaces, parentheses, & or ! are handled safely.
setlocal EnableDelayedExpansion
set "WE_CL=!CMDCMDLINE!"
set "WE_P=0"
if not "!WE_CL:%~nx0=!"=="!WE_CL!" set "WE_P=1"
endlocal & set "WE_PAUSE=%WE_P%"

if not exist "%WE_SCRIPT%" (
    echo [ERROR] Download-WindowsEssentials.ps1 was not found next to this file:
    echo         "%WE_SCRIPT%"
    echo         Keep WindowsEssentials.bat, Download-WindowsEssentials.ps1 and
    echo         SoftwareCatalog.json together in the same folder.
    set "WE_EXIT=2"
    goto :finish
)
if not exist "%~dp0SoftwareCatalog.json" (
    echo [ERROR] SoftwareCatalog.json was not found in "%~dp0".
    set "WE_EXIT=2"
    goto :finish
)

rem Choose the PowerShell host.
set "WE_PS="
if /i "%WE_POWERSHELL%"=="powershell" goto :use_winps
where pwsh.exe >nul 2>&1 && set "WE_PS=pwsh.exe"
if defined WE_PS goto :have_ps
:use_winps
if exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" (
    set "WE_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
) else (
    where powershell.exe >nul 2>&1 && set "WE_PS=powershell.exe"
)
:have_ps
if not defined WE_PS (
    echo [ERROR] Windows PowerShell or PowerShell 7 was not found on this system.
    set "WE_EXIT=4"
    goto :finish
)

rem Arguments are forwarded unchanged (percent-star), so quoted values with spaces such as
rem -Destination "D:\My Software" or -Search "password manager" arrive intact.
rem Avoid a trailing backslash inside quotes ("D:\Soft\"): Windows treats \" as an
rem escaped quote. The script strips a stray trailing quote if that happens.
rem -NoProfile: ignore user profiles. -ExecutionPolicy Bypass applies only to this
rem process so the unsigned script can run without changing system policy.
rem -UI (or -WebUI) starts the browser interface instead of the console tool.
set "WE_UI=0"
if /i "%~1"=="-UI" set "WE_UI=1"
if /i "%~1"=="-WebUI" set "WE_UI=1"
if "%WE_UI%"=="1" goto :run_ui

if "%~1"=="" (
    "%WE_PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%WE_SCRIPT%" -Menu
) else (
    "%WE_PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%WE_SCRIPT%" %*
)
set "WE_EXIT=%ERRORLEVEL%"
goto :report

:run_ui
if not exist "%~dp0WindowsEssentialsUI.ps1" (
    echo [ERROR] WindowsEssentialsUI.ps1 was not found next to this file.
    set "WE_EXIT=2"
    goto :finish
)
if not exist "%~dp0ui\index.html" (
    echo [ERROR] ui\index.html was not found next to this file.
    set "WE_EXIT=2"
    goto :finish
)
"%WE_PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0WindowsEssentialsUI.ps1" %*
set "WE_EXIT=%ERRORLEVEL%"

:report

if not "%WE_EXIT%"=="0" (
    echo.
    if "%WE_EXIT%"=="1" echo [WARN] Finished with errors. See the Logs folder for details.
    if "%WE_EXIT%"=="2" echo [ERROR] Invalid arguments. Run: WindowsEssentials.bat -Help
    if "%WE_EXIT%"=="3" echo [ERROR] No internet connection, or it was lost during the run.
    if "%WE_EXIT%"=="4" echo [ERROR] Unsupported operating system.
    if "%WE_EXIT%"=="5" echo [ERROR] Unexpected error. See the Logs folder for details.
    if "%WE_EXIT%"=="6" echo [ERROR] Run stopped: the destination is full or not writable.
)

:finish
if "%WE_PAUSE%"=="1" (
    echo.
    pause
)
endlocal & exit /b %WE_EXIT%
