param([Parameter(Mandatory)][ValidateSet('staged','live')][string]$Channel)
$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'Requires a disposable hosted runner' }
$release = 'https://github.com/gary23w/agent-garrett/releases/download/v1.1.51'
$previous = "$release/install-previous-v1.1.51.ps1"
$location = Join-Path $env:LOCALAPPDATA 'Programs\Garrett'
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Garrett'
$linkPath = Join-Path ([Environment]::GetFolderPath('Programs')) 'Agent Garrett.lnk'
if ((Test-Path -LiteralPath $location) -or (Test-Path -LiteralPath $linkPath) -or (Test-Path -LiteralPath $key)) {
    throw 'Expected a clean profile'
}
if ($env:PROCESSOR_ARCHITECTURE -eq 'AMD64') {
    $prior = Join-Path $env:RUNNER_TEMP 'prior-install.ps1'
    Invoke-WebRequest -UseBasicParsing -Uri $previous -OutFile $prior
    if ((Get-FileHash -LiteralPath $prior).Hash -ne 'af4745edf2f8d2ac59b5eb10c897c5bd9da49dd6768503cf783fde2df0b61890') { throw 'Original installer changed' }
    & $prior
    if (!(Test-Path -LiteralPath "$location\garrett.exe")) { throw 'Original installation failed' }
}
$mark = Join-Path $location 'data\saved-history.txt'
New-Item -ItemType Directory -Path "$location\data" -Force | Out-Null
Set-Content -LiteralPath $mark -Value 'my history'
$expected = [IO.File]::ReadAllText((Resolve-Path -LiteralPath 'scripts/install.ps1').Path)
$source = if ($Channel -eq 'live') {
    Invoke-RestMethod -UseBasicParsing -Uri 'https://agent.garrettstimpson.ca/install.ps1'
} else { $expected }
if ($source -isnot [string] -or $source -cne $expected) { throw 'Unexpected installer response' }
# The published one-liner runs the script from memory, with no local script path or pinned version.
Remove-Item -LiteralPath Env:GARRETT_VERSION
& ([scriptblock]::Create($source))
if ((Get-ItemProperty -LiteralPath $key).InstallLocation -ne $location) { throw 'Missing install entry' }
if ((New-Object -ComObject WScript.Shell).CreateShortcut($linkPath).TargetPath -ne "$location\garrett.exe") { throw 'Wrong shortcut' }
if ((Get-FileHash -LiteralPath "$location\uninstall.ps1").Hash -ne (Get-FileHash -LiteralPath 'scripts/install.ps1').Hash) { throw 'Wrong uninstaller' }
if ((& "$location\garrett.exe" --build-version) -ne '1.1.51') { throw 'Wrong app version' }
$env:GARRETT_UNINSTALL = '1'
& "$location\uninstall.ps1"
if ((Test-Path -LiteralPath $key) -or (Test-Path -LiteralPath $linkPath) -or (Test-Path -LiteralPath "$location\garrett.exe")) { throw 'Incomplete removal' }
if ((Get-Content -LiteralPath $mark) -ne 'my history') { throw 'History lost' }
Write-Output 'PASS Windows online installation, shortcut, uninstall registration and profile retention'
