# Run on a fresh Windows runner using an isolated install path and synthetic data.
param([Parameter(Mandatory)][string]$Installer, [Parameter(Mandatory)][string]$Version, [string]$OtherLauncher)
$ErrorActionPreference = 'Stop'
$base = Join-Path $env:RUNNER_TEMP ('Agent Garrett test ' + [Guid]::NewGuid().ToString('N'))
function Invoke-TestInstaller([string]$File, [string[]]$Switches) {
    $p = Start-Process -FilePath $File -ArgumentList $Switches -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit(120000)) { throw 'Installer did not finish' }
    if ($p.ExitCode -ne 0) { throw "Installer returned $($p.ExitCode)" }
}
$sentinel = Join-Path $base 'data\test-state.txt'
$exe = Join-Path $base 'garrett.exe'
$neuron = Join-Path $base 'bin\neuron.exe'
$ok = [Guid]::NewGuid().ToString()
$opts = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-')
foreach ($step in @('install', 'repair', 'reinstall')) {
    Invoke-TestInstaller $Installer ($opts + ('/DIR="' + $base + '"'))
    if ((& $exe --build-version) -ne $Version -or $LASTEXITCODE -ne 0) { throw "Wrong version after $step" }
    if (-not (Test-Path -LiteralPath $neuron) -or (Test-Path -LiteralPath "$base\veil-install.txt")) { throw "Invalid layout after $step" }
    if ($step -eq 'install') {
        if ($OtherLauncher) {
            python "$PSScriptRoot/test-coexistence.py" $exe $OtherLauncher $Version
        } else {
            python "$PSScriptRoot/smoke-managed.py" $exe $Version
        }
        if ($LASTEXITCODE) { throw 'Installed app failed to launch' }
        New-Item -ItemType Directory -Path "$base\data" -Force | Out-Null
        Set-Content -LiteralPath $sentinel -Value $ok
    }
    if ((Get-Content -LiteralPath $sentinel) -ne $ok) { throw "Data changed after $step" }
    if ($OtherLauncher -and (!(Test-Path -LiteralPath "$base\data\auth.sqlite") -or !(Test-Path -LiteralPath $OtherLauncher))) {
        throw "Profile or second install missing after $step"
    }
    if ($step -ne 'install') {
        # Inno may allocate a different uninstaller number during a rapid reinstall.
        $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{A5B0F04F-B3A5-4E11-AE75-E9AEFA19450C}_is1'
        $uninstall = (Get-ItemPropertyValue -LiteralPath $key -Name UninstallString).Trim('"')
        if ((Split-Path -Parent $uninstall) -ne $base -or (Split-Path -Leaf $uninstall) -notmatch '^unins\d+\.exe$') { throw 'Uninstaller outside test directory' }
        Invoke-TestInstaller $uninstall $opts
        if ((Test-Path -LiteralPath $exe) -or (Test-Path -LiteralPath $neuron) -or (Get-Content -LiteralPath $sentinel) -ne $ok) { throw "Unexpected uninstall result" }
    }
    Write-Output "PASS $step"
}
