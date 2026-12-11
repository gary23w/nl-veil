# Agent Garrett one-command installer (builds from source) — Windows PowerShell
#   iwr -useb https://raw.githubusercontent.com/gary23w/agent-garrett/main/scripts/install.ps1 | iex
#
# What it does (and nothing more): put the repo at $env:AGENT_GARRETT_HOME (default ~\agent-garrett),
# add its scripts folder to your user PATH so `agent-garrett` works in any new terminal, and tell you
# the next command. Zig 0.16+ is the one thing it won't install for you; on first run the
# `agent-garrett` shim builds the binary with `zig build`. No Python required.
$ErrorActionPreference = "Stop"

$repo = "https://github.com/gary23w/agent-garrett"
$dir = if ($env:AGENT_GARRETT_HOME) { $env:AGENT_GARRETT_HOME } else { Join-Path $HOME "agent-garrett" }

if (-not (Get-Command zig -ErrorAction SilentlyContinue)) {
    Write-Host "! Agent Garrett builds from source and needs Zig 0.16+ first: https://ziglang.org/download/"
    exit 1
}

if (Test-Path (Join-Path $dir ".git")) {
    Write-Host "- updating the existing install at $dir"
    git -C $dir pull --ff-only
}
elseif (Get-Command git -ErrorAction SilentlyContinue) {
    Write-Host "- cloning Agent Garrett into $dir"
    git clone --depth 1 $repo $dir
}
else {
    Write-Host "- git not found; downloading a zip into $dir"
    $zip = Join-Path $env:TEMP "agent-garrett-main.zip"
    Invoke-WebRequest -UseBasicParsing "$repo/archive/refs/heads/main.zip" -OutFile $zip
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($zip)
    try { $archiveRoot = $archive.Entries[0].FullName.Split('/')[0] }
    finally { $archive.Dispose() }
    Expand-Archive $zip -DestinationPath $env:TEMP -Force
    New-Item -ItemType Directory -Force $dir | Out-Null
    Copy-Item (Join-Path $env:TEMP ($archiveRoot + "\*")) $dir -Recurse -Force
    Remove-Item $zip -Force
}

# `agent-garrett.cmd` lives in scripts\ - putting that folder on the user PATH makes `agent-garrett` a command
$shimDir = Join-Path $dir "scripts"
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($userPath -notlike "*$shimDir*") {
    [Environment]::SetEnvironmentVariable("Path", "$userPath;$shimDir", "User")
    Write-Host "  added $shimDir to your user PATH (open a NEW terminal to pick it up)"
}

Write-Host ""
Write-Host "  installed -> $dir"
Write-Host ""
Write-Host "  next (in a new terminal):"
Write-Host "    agent-garrett       # run the app (first run builds the binary)"
