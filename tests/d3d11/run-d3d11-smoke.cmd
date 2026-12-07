@echo off
setlocal
set "ROOT=%USERPROFILE%\Desktop\code"
set "EXE=%ROOT%\output\build\d3d11-smoke\d3d11-smoke.exe"
set "LOG=%ROOT%\output\logs\d3d11-smoke-interactive.log"

if not exist "%EXE%" (
  echo D3D11 smoke test is missing: %EXE%
  pause
  exit /b 2
)
if not exist "%ROOT%\output\logs" mkdir "%ROOT%\output\logs"

"%EXE%" > "%LOG%" 2>&1
set "RESULT=%ERRORLEVEL%"
type "%LOG%"
echo.
echo Exit code: %RESULT%
echo Log: %LOG%
pause
exit /b %RESULT%
