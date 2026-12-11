@echo off
REM agent-garrett - the front door (Windows). Alone it runs the app; with a verb it drives the running
REM server over its API. The CLI is built into the compiled binary. This file lives in scripts\, the
REM repo is one level up.
setlocal
set "DIR=%~dp0..\"
set "BIN=%DIR%zig-out\bin\agent-garrett.exe"
if not exist "%BIN%" set "BIN=%DIR%agent-garrett.exe"
if not exist "%BIN%" (
  where zig >nul 2>nul
  if errorlevel 1 (
    echo agent-garrett: no binary and no zig on PATH. Install zig 0.16+ then run "zig build --release=fast" in %DIR% 1>&2
    exit /b 1
  )
  echo agent-garrett: building the binary ^(first run^)... 1>&2
  pushd "%DIR%" && zig build --release=fast & popd
  set "BIN=%DIR%zig-out\bin\agent-garrett.exe"
)
"%BIN%" %*
