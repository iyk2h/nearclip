#define AppVersion GetEnv("PACKAGE_VERSION")
[Setup]
AppId=dev.nearclip.windows
AppName=NearClip
AppVersion={#AppVersion}
AppPublisher=NearClip
AppPublisherURL=https://github.com/iyk2h/nearclip-releases
DefaultDirName={localappdata}\Programs\NearClip
DefaultGroupName=NearClip
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
MinVersion=10.0
OutputDir=..\dist
OutputBaseFilename=NearClip-Setup
Compression=none
WizardStyle=modern
DisableProgramGroupPage=yes
UninstallDisplayIcon={app}\NearClip.exe
CloseApplications=yes
RestartApplications=no
[Files]
Source: "..\dist\NearClip.exe"; DestDir: "{app}"; Flags: replacesameversion
[Icons]
Name: "{userprograms}\NearClip"; Filename: "{app}\NearClip.exe"
[Run]
Filename: "{app}\NearClip.exe"; Description: "Open NearClip"; Flags: nowait postinstall skipifsilent
