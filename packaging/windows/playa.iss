; playa — Windows installer (Inno Setup 6)
;
; Policy (same as paalam):
;   - per-user install ({localappdata}\Programs\playa). No administrator rights needed.
;   - Start menu shortcut + uninstaller.
;   - win-x64 / win-arm64 shipped as one setup.exe per architecture.
;   - Contents are the self-contained publish output (.NET runtime bundled, so startup
;     does not depend on a machine-wide .NET install or on any environment variable).
;   - File association is NOT done by the installer. playa registers per-user
;     associations itself from Settings -> File association (HKCU, no admin), so
;     leaving it out keeps the installer from fighting the in-app state.
;
; Compile via build.ps1 (publish -> ISCC). By hand:
;   ISCC.exe /DArch=x64 packaging\windows\playa.iss
; A self-contained publish must already exist in dist\publish-win-<Arch>\.

#ifndef Arch
  #define Arch "x64"          ; build.ps1 overrides this via /DArch=...
#endif

; publish output dir (relative to this .iss)
#ifndef SourceDir
  #define SourceDir "..\..\dist\publish-win-" + Arch
#endif

#define MyAppName "playa"
#define MyAppPublisher "SANO Masatoshi"
#define MyAppURL "https://github.com/snmsts/playa"
#define MyAppExe "playa.exe"

; Version comes from the published apphost (csproj <Version>).
#define MyAppVersion GetVersionNumbersString(SourceDir + "\" + MyAppExe)

[Setup]
; AppId is fixed. It is the upgrade/uninstall identity, so never change it.
AppId={{D014E40B-EC5B-4F97-A34F-B6FBBE4ED3A8}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}/issues
AppUpdatesURL={#MyAppURL}/releases

; per-user: no admin needed. Under lowest privileges {autopf} is {localappdata}\Programs.
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
AllowNoIcons=yes

; x64 build -> x64compatible (so it also installs under emulation on arm64),
; arm64 build -> arm64 machines only.
#if Arch == "arm64"
  ArchitecturesAllowed=arm64
  ArchitecturesInstallIn64BitMode=arm64
#else
  ArchitecturesAllowed=x64compatible
  ArchitecturesInstallIn64BitMode=x64compatible
#endif

SetupIconFile=..\..\playa.ico
UninstallDisplayIcon={app}\{#MyAppExe}
WizardStyle=modern
LicenseFile=..\..\LICENSE
Compression=lzma2/max
SolidCompression=yes

OutputDir=..\..\dist
OutputBaseFilename=playa-setup-{#Arch}

[Languages]
Name: "japanese"; MessagesFile: "compiler:Languages\Japanese.isl"
Name: "english";  MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
; Everything except libvlc: apphost, managed dlls, native bits, dotcl-fasl, contrib.
Source: "{#SourceDir}\*"; DestDir: "{app}"; \
  Flags: recursesubdirs createallsubdirs ignoreversion; Excludes: "\libvlc\*"

; VideoLAN.LibVLC.Windows ships win-x86, win-x64 and win-arm64 side by side, and a
; publish keeps all three -- roughly 100 MB of engine + plugins each. Ship only the
; one this installer targets. The path layout must stay <app>\libvlc\win-<arch>\,
; because on Windows playa calls LibVLCSharp's Core.Initialize() with no explicit
; directory and that is where it looks. *.lib are import libraries, link-time only.
Source: "{#SourceDir}\libvlc\win-{#Arch}\*"; DestDir: "{app}\libvlc\win-{#Arch}"; \
  Flags: recursesubdirs createallsubdirs ignoreversion; Excludes: "*.lib"

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExe}"
Name: "{group}\{cm:UninstallProgram,{#MyAppName}}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExe}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExe}"; Description: "{cm:LaunchProgram,{#MyAppName}}"; Flags: nowait postinstall skipifsilent
