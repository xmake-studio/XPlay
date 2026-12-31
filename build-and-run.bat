@echo off
rem Builds XPlay for Windows and starts it.
rem
rem   build-and-run.bat          release build, copied to dist\windows, then started
rem   build-and-run.bat debug    flutter run in this window (hot reload: r, quit: q)
rem   build-and-run.bat start    start dist\windows\xplay.exe without building
rem
rem Double-clicking it is the same as the first form. A running XPlay is closed
rem first: Windows will not let the build overwrite an exe that is in use, and
rem the app only ever runs one copy of itself, so the old window would simply
rem be brought to the front instead of the new build starting.

setlocal EnableExtensions
title XPlay - build and run

set "ROOT=%~dp0"
set "APP=%ROOT%app"
set "RELEASE=%APP%\build\windows\x64\runner\Release"
set "DIST=%ROOT%dist\windows"
set "MODE=%~1"
if "%MODE%"=="" set "MODE=release"

rem smtc_windows is a Rust plugin, and the browser engine's plugin shells out
rem to nuget. Both are on the user PATH once installed, but a shell opened
rem before the install still has the old PATH.
if exist "%USERPROFILE%\.cargo\bin" set "PATH=%USERPROFILE%\.cargo\bin;%PATH%"
if exist "%LOCALAPPDATA%\Microsoft\WinGet\Links\nuget.exe" set "PATH=%LOCALAPPDATA%\Microsoft\WinGet\Links;%PATH%"

if /i "%MODE%"=="start" goto launch
if /i "%MODE%"=="release" goto release
if /i "%MODE%"=="debug" goto debug

echo Unknown option "%MODE%". Use: release, debug or start.
goto fail

:release
call :close_running
call :check_tools || goto fail
call :msvc_check

echo.
echo ==^> Building release
pushd "%APP%"
call flutter build windows --release
set "BUILD_RESULT=%ERRORLEVEL%"
popd
if not "%BUILD_RESULT%"=="0" (
    echo.
    echo Build failed. The error is above.
    goto fail
)

echo.
echo ==^> Copying to dist\windows
rem /MIR keeps dist an exact copy of the build, so a DLL dropped from the build
rem does not linger. Robocopy reports success with codes below 8.
robocopy "%RELEASE%" "%DIST%" /MIR /NFL /NDL /NJH /NJS /NP >nul
if errorlevel 8 (
    echo Could not copy the build to "%DIST%".
    goto fail
)
rem The browser extension ships beside the app; Settings - Browser extension
rem installs it from there. Copied after the mirror, which would remove it.
robocopy "%ROOT%extension" "%DIST%\extension" /MIR /XF smoke.mjs README.md /NFL /NDL /NJH /NJS /NP >nul
if errorlevel 8 (
    echo Could not copy the browser extension to "%DIST%\extension".
    goto fail
)
goto launch

:debug
call :close_running
call :check_tools || goto fail
call :msvc_check

echo.
echo ==^> flutter run (r = hot reload, R = restart, q = quit)
pushd "%APP%"
call flutter run -d windows
popd
goto end

:launch
if not exist "%DIST%\xplay.exe" (
    echo No build in "%DIST%". Run build-and-run.bat without "start" first.
    goto fail
)
echo.
echo ==^> Starting XPlay
start "" "%DIST%\xplay.exe"
goto end

rem ---------------------------------------------------------------- helpers

:close_running
tasklist /FI "IMAGENAME eq xplay.exe" 2>nul | find /i "xplay.exe" >nul
if errorlevel 1 exit /b 0
echo ==^> Closing the running XPlay
taskkill /IM xplay.exe >nul 2>&1
rem Give it a moment to close by itself before insisting.
timeout /t 2 /nobreak >nul
taskkill /F /IM xplay.exe >nul 2>&1
timeout /t 1 /nobreak >nul
exit /b 0

:check_tools
where flutter >nul 2>&1
if errorlevel 1 (
    echo flutter is not on PATH. Install Flutter, or open a new terminal after installing it.
    exit /b 1
)
where cargo >nul 2>&1
if errorlevel 1 (
    echo cargo is missing. smtc_windows needs Rust: install rustup, then open a new terminal.
    exit /b 1
)
where nuget >nul 2>&1
if errorlevel 1 (
    echo nuget is missing. Install it with: winget install --id Microsoft.NuGet -e
    exit /b 1
)
exit /b 0

:msvc_check
rem Visual Studio updates replace the MSVC toolset and remove the old one; a
rem build directory configured with the old toolset then fails to generate with
rem "CMAKE_CXX_COMPILER ... is not a full path to an existing compiler tool".
rem tool\ensure-msvc.ps1 finds the newest installed MSVC and clears the stale
rem CMake state when the cache points at an older or removed toolset, so the
rem build re-detects it. It never aborts the build: if detection fails, the
rem cache is left alone and flutter proceeds as before.
if not exist "%ROOT%tool\ensure-msvc.ps1" exit /b 0
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%tool\ensure-msvc.ps1" -BuildDir "%APP%\build\windows\x64"
exit /b 0

:fail
echo.
pause
endlocal
exit /b 1

:end
endlocal
exit /b 0
