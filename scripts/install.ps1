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
if ($dir -notmatch '^[A-Za-z]:[\\/]' -or $dir -match '[;''"]') { throw 'Choose a dedicated local directory without quotes or semicolons.' }
$dir = [IO.Path]::GetFullPath($dir).TrimEnd('\')
if ($dir -eq $env:USERPROFILE -or $dir -eq $env:LOCALAPPDATA -or $dir.Length -lt 4) { throw 'Choose a dedicated program directory.' }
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

$programFiles += '.agent-garrett-script'
$marker = Join-Path $dir '.agent-garrett-script'
$legacy = Join-Path $dir 'veil-install.txt'
$helper = Join-Path $dir 'bin\neuron.exe'
foreach ($relative in @('', 'data', 'bin', 'bin\neuron.exe') + $programFiles) {
    $path = if ($relative) { Join-Path $dir $relative } else { $dir }
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Refusing to modify a linked path at $path." }
    if ($item -and $relative -and $relative -notin @('data','bin') -and $item.PSIsContainer) { throw "A directory occupies $path." }
}
$known = ((Test-Path -LiteralPath $marker) -and (Get-Content -LiteralPath $marker -TotalCount 1) -eq 'agent-garrett-script-v1') -or
         ((Test-Path -LiteralPath $legacy) -and (Get-Content -LiteralPath $legacy -TotalCount 1) -eq 'veil-bundle-v1')
$owned = $known -and (Get-AppExe $dir) -and (Test-Path -LiteralPath $helper -PathType Leaf)
if (!$owned) {
    foreach ($relative in $programFiles + @('bin\neuron.exe')) {
        if (Test-Path -LiteralPath (Join-Path $dir $relative)) { throw "Another installation or file occupies $dir. Choose a dedicated folder." }
    }
}
if ($integrate) {
    if ((Test-Path -LiteralPath $uninstallKey) -and (Get-ItemProperty -LiteralPath $uninstallKey).InstallLocation -ne $dir) {
        throw 'A different installation owns the Windows Apps entry. Use GARRETT_NO_INTEGRATION=1 for a second copy.'
    }
    if (Test-Path -LiteralPath $shortcut) {
        $existing = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut).TargetPath
        if ($existing -notin @("$dir\garrett.exe","$dir\agent-garrett.exe")) { throw 'A different app owns this Start menu shortcut.' }
    }
}

if ($env:GARRETT_UNINSTALL -eq '1') {
    if (!$owned) { Write-Host 'No script installation found.'; return }
    if (Test-Path -LiteralPath $dir) {
        Stop-IfRunning $dir
        foreach ($name in $programFiles) { Remove-Item -LiteralPath (Join-Path $dir $name) -Force -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $helper -Force
        $bin = Join-Path $dir 'bin'
        if (!(Get-ChildItem -LiteralPath $bin -Force)) { Remove-Item -LiteralPath $bin -Force }
        $data = Join-Path $dir 'data'
        if ($env:GARRETT_PURGE -eq '1' -and (Test-Path -LiteralPath $data -PathType Container)) {
            $resolved = (Resolve-Path -LiteralPath $data).Path
            if ($resolved -ne "$dir\data") { throw 'Unexpected data directory.' }
            Remove-Item -LiteralPath $resolved -Recurse -Force
        }
        if (!(Get-ChildItem -LiteralPath $dir -Force)) { Remove-Item -LiteralPath $dir -Force }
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

if (-not [Environment]::Is64BitOperatingSystem) { throw 'Agent Garrett requires 64-bit Windows.' }
$nativeCpu = Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE

$tag = $env:GARRETT_VERSION
if (-not $tag) {
    $tag = (Invoke-RestMethod -UseBasicParsing -Headers @{ 'User-Agent' = 'garrett-install' } "https://api.github.com/repos/$repo/releases/latest").tag_name
}
if ($tag -notmatch '^v\d+\.\d+\.\d+$') { throw "Unexpected release name: $tag" }

$platform = if ($nativeCpu -eq 'ARM64') { 'windows-arm64' } else { 'windows-x86_64' }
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
    $reported = & (Get-AppExe $bundle) --build-version
    if ($LASTEXITCODE -ne 0 -or $reported -ne $tag.TrimStart('v')) { throw 'The downloaded app failed its startup check.' }
    New-Item -ItemType Directory -Force -Path (Join-Path $dir 'bin') | Out-Null
    foreach ($name in $programFiles + @('bin\neuron.exe')) {
        $source = Join-Path $bundle $name
        if (Test-Path -LiteralPath $source -PathType Leaf) { Copy-Item -LiteralPath $source -Destination (Join-Path $dir $name) -Force }
    }
    Set-Content -LiteralPath $marker -Value 'agent-garrett-script-v1' -Encoding Ascii
    $exe = Get-AppExe $dir
    if ((Split-Path -Leaf $exe) -eq 'garrett.exe') { Remove-Item -LiteralPath (Join-Path $dir 'agent-garrett.exe') -Force -ErrorAction SilentlyContinue }
    $version = (& $exe --version | Select-Object -First 1)

    $self = Join-Path $dir 'uninstall.ps1'
    if ($PSCommandPath -and (Split-Path -Leaf $PSCommandPath) -in @('install.ps1','install-user.ps1')) {
        Copy-Item -LiteralPath $PSCommandPath -Destination $self -Force
    } elseif ($PSCommandPath -ne $self) {
        $installerName = if ($tag -eq 'v1.1.51') { 'install-user.ps1' } else { 'install.ps1' }
        Invoke-WebRequest -UseBasicParsing "$base/$installerName" -OutFile $self
    }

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
