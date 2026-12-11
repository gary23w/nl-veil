# ============================================================================
# build-release.ps1 - package a self-contained Agent Garrett release bundle (Windows).
#
# Produces dist\agent-garrett-v<ver>-windows-x86_64.zip containing the app (agent-garrett.exe -
# ONE binary: the desktop GUI is compiled in and runs in-process alongside its
# server), the memory engine (bin\neuron.exe), and a start.cmd. There is no
# separate veil-desk.exe in the bundle any more.
#
#   scripts\build-release.ps1
#
# Env: ZIG=<zig>  NEURON=<path to prebuilt neuron.exe>  VERSION=<override>
# ============================================================================
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
# Read the version from the BINARY'S OWN literal (same as build-official.sh) rather than hardcoding it: a
# second hardcoded default drifts the moment src/main.zig is bumped for a release, and the artifacts this
# script names would keep the old number. $env:VERSION still wins when set.
$Version = if ($env:VERSION) { $env:VERSION } else {
  $m = Select-String -Path (Join-Path $Root 'src/main.zig') -Pattern '^const VERSION = "(.*)";$' | Select-Object -First 1
  if (-not $m) { throw 'could not read VERSION from src/main.zig' }
  $m.Matches[0].Groups[1].Value
}
$Dist = Join-Path $Root 'dist'
$Os = 'windows'; $Arch = 'x86_64'

function Say($m) { Write-Host "> $m" -ForegroundColor Red }

# ---- 0. bootstrap the toolchain (unless opted out) ----
. (Join-Path $PSScriptRoot 'lib-deps.ps1')
if ($env:NO_BOOTSTRAP -ne '1') {
  $Zig = Ensure-Zig
  if (-not $env:NEURON -and -not (Test-Path (Join-Path $Root 'bin\neuron.exe'))) {
    Assert-CC | Out-Null
    Ensure-Cargo | Out-Null
  }
} else {
  $Zig = if ($env:ZIG) { $env:ZIG } else { 'zig' }
}

# ---- 1. build the app (ONE binary - the desktop GUI is compiled into veil.exe) ----
# No separate veil-desk build: `zig build` (-Dapp defaults to true) links raylib and the desk sources
# straight into veil.exe, and a bare `veil` runs the window in-process.
Say 'building the app (zig build - desktop GUI compiled in)'
Push-Location $Root
& $Zig build --cache-dir C:\zig-nlveil
$BuildCode = $LASTEXITCODE
Pop-Location
if ($BuildCode -ne 0) { throw "app build failed (exit $BuildCode); refusing to package an older executable" }
$Server = Join-Path $Root 'zig-out\bin\agent-garrett.exe'
if (-not (Test-Path $Server)) { throw "agent-garrett binary not found at $Server" }

# ---- 2. locate or build the neuron memory engine ----
$Neuron = $null
if ($env:NEURON -and (Test-Path $env:NEURON)) { $Neuron = $env:NEURON }
elseif (Test-Path (Join-Path $Root 'bin\neuron.exe')) { $Neuron = Join-Path $Root 'bin\neuron.exe' }
else {
  $core = Join-Path $Root '..\neuron-db\rust\neuron-core'
  if ((Test-Path $core) -and (Get-Command cargo -ErrorAction SilentlyContinue)) {
    Say 'building the neuron memory engine (cargo --release)'
    Push-Location $core
    cargo build --release --features "sqlite secure server trust semantic semantic-db fisher topics"
    Pop-Location
    $cand = Join-Path $core 'target\release\neuron.exe'
    if (Test-Path $cand) { $Neuron = $cand }
  }
}
if (-not $Neuron) { Say '! no neuron binary found - commit one to bin/ or build neuron-db before bundling' }

# ---- 3. assemble the bundle ----
$Name = "agent-garrett-v$Version-$Os-$Arch"
$Out  = Join-Path $Dist $Name
if (Test-Path $Out) { Remove-Item -Recurse -Force $Out }
New-Item -ItemType Directory -Force -Path (Join-Path $Out 'bin') | Out-Null
Copy-Item $Server (Join-Path $Out 'agent-garrett.exe')
if ($Neuron) { Copy-Item $Neuron (Join-Path $Out 'bin\neuron.exe') }
if (-not $Neuron) { throw 'refusing incomplete desktop release: neuron is required' }
'veil-bundle-v1' | Set-Content -Encoding ascii (Join-Path $Out 'veil-install.txt')
Copy-Item -LiteralPath (Join-Path $Root 'LICENSE') -Destination (Join-Path $Out 'LICENSE')
Copy-Item $Server (Join-Path $Dist "agent-garrett-update-v$Version-$Os-$Arch-app")
Copy-Item $Neuron (Join-Path $Dist "agent-garrett-update-v$Version-$Os-$Arch-neuron")

# A bare `agent-garrett.exe` IS the app now (window + server in one process) - no flag, no second binary to start.
@"
@echo off
cd /d "%~dp0"
agent-garrett.exe %*
"@ | Set-Content -Encoding ascii (Join-Path $Out 'start.cmd')

@"
Agent Garrett - v$Version ($Os/$Arch)

LICENSES
  Agent Garrett: MIT (LICENSE). Dependencies retain their own licenses.
  https://github.com/gary23w/agent-garrett/blob/v$Version/LICENSE

Run:  double-click start.cmd  (or agent-garrett.exe directly - same thing)
It opens the desktop app and runs its local server, both inside the one process.
Then choose "Sign in with Agent Garrett" in Settings.
Server-only:  agent-garrett.exe --server-only     (no window)

Updates: Settings -> App updates -> Update & restart. Finish active work first.
Keep veil-install.txt and bin/neuron.exe with the app in a writable folder. No Git needed.

https://github.com/gary23w/agent-garrett
"@ | Set-Content -Encoding ascii (Join-Path $Out 'README.txt')

# ---- 4. archive ----
New-Item -ItemType Directory -Force -Path $Dist | Out-Null
$Zip = Join-Path $Dist "$Name.zip"
if (Test-Path $Zip) { Remove-Item -Force $Zip }
Compress-Archive -Path $Out -DestinationPath $Zip
Say "packaged dist\$Name.zip"
Say "done -> $Dist"
