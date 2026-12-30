@echo off
rem ==== git shim: github.com SSH-first, HTTPS fallback; both fail => stop ====
setlocal
set /p REALGIT=<"%~dp0real-git.path"
set "PS=%USERPROFILE%\.meituan-catpaw\runtimes\powershell\versions\7.5.2\pwsh.exe"
if not exist "%PS%" set "PS=pwsh.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0git-fallback.ps1" %*
if errorlevel 9009 (
  rem pwsh unavailable: degrade to native git
  "%REALGIT%" %*
  exit /b %ERRORLEVEL%
)
exit /b %ERRORLEVEL%
