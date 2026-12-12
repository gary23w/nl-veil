#ifndef AppVersion
  #error AppVersion is required
#endif
#ifndef TargetCPU
  #define TargetCPU "x64"
#endif
[Setup]
AppId={{A5B0F04F-B3A5-4E11-AE75-E9AEFA19450C}
AppName=Agent Garrett
AppPublisher=Garrett Stimpson
AppPublisherURL=https://agent.garrettstimpson.ca
AppSupportURL=https://github.com/gary23w/agent-garrett/issues
AppVersion={#AppVersion}
VersionInfoVersion={#AppVersion}.0
DefaultDirName={localappdata}\Programs\AgentGarrett
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
MinVersion=10.0
#if TargetCPU == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif
OutputBaseFilename=Agent-Garrett-{#AppVersion}-windows-{#TargetCPU}-setup
OutputDir=output
UninstallDisplayIcon={app}\garrett.exe
Compression=lzma2
SolidCompression=yes
SetupIconFile=..\..\desk\assets\veil.ico
WizardStyle=modern
CloseApplications=yes
RestartApplications=no
[Files]
Source: "stage\garrett.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "stage\bin\neuron.exe"; DestDir: "{app}\bin"; Flags: ignoreversion
Source: "stage\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
[Icons]
Name: "{userprograms}\Agent Garrett (Desktop)"; Filename: "{app}\garrett.exe"; WorkingDir: "{app}"
[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\App Paths\agent-garrett.exe"; ValueType: string; ValueData: "{app}\garrett.exe"; Flags: uninsdeletekeyifempty uninsdeletevalue
[Run]
Filename: "{app}\garrett.exe"; WorkingDir: "{app}"; Description: "Open Agent Garrett"; Flags: nowait postinstall skipifsilent unchecked
[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := '';
  if not FileExists(ExpandConstant('{sys}\vcruntime140.dll')) then
    Result := 'Install the Microsoft Visual C++ v14 runtime for {#TargetCPU} from https://aka.ms/vc14/vc_redist.{#TargetCPU}.exe and run Setup again.';
  if FileExists(ExpandConstant('{app}\veil-install.txt')) then
    Result := 'This directory contains a portable install. Choose a different directory with /DIR to keep both installs separate.';
end;
