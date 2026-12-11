# Agent Garrett installer for Windows.
#   irm https://github.com/gary23w/agent-garrett/releases/latest/download/install.ps1 | iex
#
# Downloads the latest release for this computer, checks its SHA-256 against the release's checksum list,
# and installs it for the current user only (no administrator rights):
#   program   %LOCALAPPDATA%\Programs\Garrett          (GARRETT_INSTALL_DIR overrides)
#   shortcut  Start Menu > Agent Garrett
#   command   `garrett` in any new terminal (the program folder is added to your user PATH)
#   remove    Settings > Apps > Agent Garrett, or run this script with GARRETT_UNINSTALL=1
#
# Your data (chats, sign-in, settings) is the `data` folder inside the program folder. Installing over an
# existing install replaces the program files only. Uninstalling keeps `data` unless GARRETT_PURGE=1.
#
# Environment switches:
#   GARRETT_VERSION=v1.2.3     install that release instead of the latest
#   GARRETT_INSTALL_DIR=path   install somewhere else
#   GARRETT_NO_INTEGRATION=1   files only: no shortcut, PATH entry or Apps entry
#   GARRETT_UNINSTALL=1        remove the install     GARRETT_PURGE=1   also delete `data`
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$repo = 'gary23w/agent-garrett'
$dir = if ($env:GARRETT_INSTALL_DIR) { $env:GARRETT_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA 'Programs\Garrett' }
$integrate = $env:GARRETT_NO_INTEGRATION -ne '1'
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Garrett'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'Agent Garrett.lnk'
# What a release bundle puts in the program folder. `agent-garrett.exe` is the binary's name through v1.1.50.
$programFiles = @('garrett.exe', 'agent-garrett.exe', 'start', 'start.cmd', 'veil-install.txt', 'LICENSE', 'README.txt', 'uninstall.ps1')

function Get-AppExe([string]$folder) {
    foreach ($name in 'garrett.exe', 'agent-garrett.exe') {
        $path = Join-Path $folder $name
        if (Test-Path -LiteralPath $path) { return $path }
    }
    return $null
}

function Stop-IfRunning([string]$folder) {
    $prefix = (Resolve-Path -LiteralPath $folder).Path.TrimEnd('\') + '\'
    $running = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) }
    if ($running) { throw "Agent Garrett is running from $folder. Quit it (tray icon > Quit), then run this again." }
}

function Remove-UserPath([string]$folder) {
    $parts = @([Environment]::GetEnvironmentVariable('Path', 'User') -split ';' | Where-Object { $_ -and ($_.TrimEnd('\') -ne $folder.TrimEnd('\')) })
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')
}

if ($env:GARRETT_UNINSTALL -eq '1') {
    if (Test-Path -LiteralPath $dir) {
        Stop-IfRunning $dir
        foreach ($name in $programFiles) { Remove-Item -LiteralPath (Join-Path $dir $name) -Force -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath (Join-Path $dir 'bin') -Recurse -Force -ErrorAction SilentlyContinue
        if ($env:GARRETT_PURGE -eq '1') { Remove-Item -LiteralPath $dir -Recurse -Force }
        elseif (-not (Get-ChildItem -LiteralPath $dir -Force)) { Remove-Item -LiteralPath $dir -Force }
    }
    if ($integrate) {
        Remove-Item -LiteralPath $shortcut -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $uninstallKey -Recurse -Force -ErrorAction SilentlyContinue
        Remove-UserPath $dir
    }
    Write-Host "Agent Garrett is removed."
    if ((Test-Path -LiteralPath $dir) -and $env:GARRETT_PURGE -ne '1') { Write-Host "Your data is kept in $dir. Delete that folder to remove it too." }
    return
}

if (-not [Environment]::Is64BitOperatingSystem -or $env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { throw 'Agent Garrett for Windows needs a 64-bit x86 computer.' }

$tag = $env:GARRETT_VERSION
if (-not $tag) {
    $tag = (Invoke-RestMethod -UseBasicParsing -Headers @{ 'User-Agent' = 'garrett-install' } "https://api.github.com/repos/$repo/releases/latest").tag_name
}
if ($tag -notmatch '^v\d+\.\d+\.\d+$') { throw "Unexpected release name: $tag" }

$platform = 'windows-x86_64'
$archive = "agent-garrett-$tag-$platform.zip"
$base = "https://github.com/$repo/releases/download/$tag"
$work = Join-Path ([IO.Path]::GetTempPath()) ('garrett-install-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    Write-Host "Downloading Agent Garrett $tag..."
    $zip = Join-Path $work $archive
    Invoke-WebRequest -UseBasicParsing "$base/$archive" -OutFile $zip
    $sums = (Invoke-WebRequest -UseBasicParsing "$base/SHA256SUMS-$platform.txt").Content
    if ($sums -is [byte[]]) { $sums = [Text.Encoding]::UTF8.GetString($sums) }
    $want = $null
    foreach ($line in $sums -split "`n") {
        $fields = $line.Trim() -split '\s+', 2
        if ($fields.Count -eq 2 -and $fields[1].TrimStart('*') -eq $archive) { $want = $fields[0].ToLowerInvariant() }
    }
    if (-not $want) { throw "The release's checksum list has no entry for $archive." }
    $got = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($got -ne $want) { throw "Checksum mismatch for $archive. Expected $want, got $got. Nothing was installed." }

    Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $work 'x')
    $roots = @(Get-ChildItem -LiteralPath (Join-Path $work 'x') -Directory)
    if ($roots.Count -ne 1) { throw 'The release archive is not laid out as expected.' }
    $bundle = $roots[0].FullName
    if (-not (Get-AppExe $bundle) -or -not (Test-Path -LiteralPath (Join-Path $bundle 'bin\neuron.exe'))) { throw 'The release archive is missing the app.' }

    if (Test-Path -LiteralPath $dir) { Stop-IfRunning $dir } else { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # Program files only: `data` and anything else already in the folder is left as it is.
    Copy-Item -Path (Join-Path $bundle '*') -Destination $dir -Recurse -Force
    $exe = Get-AppExe $dir
    if ((Split-Path -Leaf $exe) -eq 'garrett.exe') { Remove-Item -LiteralPath (Join-Path $dir 'agent-garrett.exe') -Force -ErrorAction SilentlyContinue }
    $version = (& $exe --version | Select-Object -First 1)

    $self = Join-Path $dir 'uninstall.ps1'
    try { Invoke-WebRequest -UseBasicParsing "$base/install.ps1" -OutFile $self } catch { Remove-Item -LiteralPath $self -Force -ErrorAction SilentlyContinue }

    if ($integrate) {
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($shortcut)
        $link.TargetPath = $exe
        $link.WorkingDirectory = $dir
        $link.Description = 'Agent Garrett'
        $link.Save()

        Remove-UserPath $dir
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        [Environment]::SetEnvironmentVariable('Path', (@($userPath, $dir) | Where-Object { $_ }) -join ';', 'User')

        New-Item -Path $uninstallKey -Force | Out-Null
        $remove = "powershell.exe -NoProfile -ExecutionPolicy Bypass -Command `"`$env:GARRETT_UNINSTALL='1'; `$env:GARRETT_INSTALL_DIR='$dir'; & '$self'`""
        Set-ItemProperty -Path $uninstallKey -Name DisplayName -Value 'Agent Garrett'
        Set-ItemProperty -Path $uninstallKey -Name DisplayVersion -Value $tag.TrimStart('v')
        Set-ItemProperty -Path $uninstallKey -Name Publisher -Value 'Agent Garrett'
        Set-ItemProperty -Path $uninstallKey -Name InstallLocation -Value $dir
        Set-ItemProperty -Path $uninstallKey -Name DisplayIcon -Value $exe
        Set-ItemProperty -Path $uninstallKey -Name UninstallString -Value $remove
        Set-ItemProperty -Path $uninstallKey -Name NoModify -Value 1 -Type DWord
        Set-ItemProperty -Path $uninstallKey -Name NoRepair -Value 1 -Type DWord
    }

    Write-Host ''
    Write-Host "Installed $version in $dir"
    if ($integrate) {
        Write-Host 'Open it from the Start Menu (Agent Garrett), or type `garrett` in a new terminal.'
    } else {
        Write-Host "Run it: $exe"
    }
    Write-Host 'Then choose "Sign in with Agent Garrett" in Settings.'
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
