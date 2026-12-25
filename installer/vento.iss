; Vento installer script (Inno Setup 6)
; Build: ISCC.exe installer\vento.iss  ->  dist\VentoSetup-1.0.0.exe

#define AppName "Vento"
; CI can override with: ISCC /DAppVersion=x.y.z  (keep in sync with app.ps1)
#ifndef AppVersion
#define AppVersion "1.10.0"
#endif
#define AppPublisher "Blakfy"
#define AppURL "https://github.com/Henkerr/vento"

[Setup]
AppId={{7E4A2C1B-9D63-4F1A-B6E8-C0FFEE100001}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
AppSupportURL={#AppURL}
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
LicenseFile=..\LICENSE
OutputDir=..\dist
; Version-less on purpose: the app's updater picks the .exe asset off the
; latest release, so a stable asset name keeps every release consistent.
OutputBaseFilename=VentoSetup
SetupIconFile=..\assets\vento.ico
WizardSmallImageFile=..\assets\wizard-small.bmp
WizardImageFile=..\assets\wizard-large.bmp
UninstallDisplayIcon={app}\Vento.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=admin
ArchitecturesInstallIn64BitMode=x64compatible
; The app holds this mutex while it runs, so the wizard tells the user to
; close Vento instead of overwriting files in use. The in-app silent updater
; is unaffected: it releases the mutex (Quit-App) before launching setup.
AppMutex=Global\VentoSingleInstance
; ETW FPS tracing, toasts and SetWindowDisplayAffinity all want Windows 10+.
MinVersion=10.0

[Tasks]
Name: "startup"; Description: "&Start Vento automatically when Windows starts"
Name: "desktopicon"; Description: "Create a &desktop icon"; Flags: unchecked

[Files]
Source: "..\Vento.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\app.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\guard.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\assets\vento.ico"; DestDir: "{app}\assets"; Flags: ignoreversion
Source: "..\assets\logo.png"; DestDir: "{app}\assets"; Flags: ignoreversion
Source: "..\assets\logo\*.png"; DestDir: "{app}\assets\logo"; Flags: ignoreversion
; 1.8 Glass UI: the main window and its styles load from these at startup
Source: "..\ui\*.xaml"; DestDir: "{app}\ui"; Flags: ignoreversion
Source: "..\lib\*.dll"; DestDir: "{app}\lib"; Flags: ignoreversion
Source: "..\fonts\*.ttf"; DestDir: "{app}\fonts"; Flags: ignoreversion
Source: "..\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\THIRD-PARTY-NOTICES.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\README.md"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\Vento.exe"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\Vento.exe"; Tasks: desktopicon

[Run]
; Autostart is a highest-privilege scheduled task, so logon skips UAC.
; app.ps1 owns that registration (same code path as Settings -> "Start with
; Windows"), so the wizard checkbox just calls it. skipifsilent keeps the
; app's own silent updater from re-enabling autostart a user switched off.
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\app.ps1"" -RegisterAutostart"; StatusMsg: "Registering the startup task..."; Flags: runhidden skipifsilent; Tasks: startup

; shellexec is required: Vento.exe's manifest demands elevation and plain
; CreateProcess cannot elevate (error 740). No skipifsilent: silent updates
; relaunch the app when they finish.
Filename: "{app}\Vento.exe"; Description: "Launch {#AppName}"; Flags: nowait postinstall shellexec

[Code]
{ The fan guard outlives Vento by a moment (it gives the fans back). It uses
  the files in lib and writes to vento.log: let it finish first. }
procedure WaitForGuard;
var
  I: Integer;
begin
  for I := 1 to 75 do
  begin
    if not CheckForMutexes('Global\VentoGuard') then Break;
    Sleep(200);
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  WaitForGuard;
  Result := '';
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then WaitForGuard;
end;

[UninstallRun]
; Remove the autostart task if the user enabled it in-app
Filename: "schtasks.exe"; Parameters: "/Delete /F /TN ""{#AppName}"""; Flags: runhidden; RunOnceId: "DelVentoTask"

[UninstallDelete]
; Runtime state the app writes next to itself
Type: files; Name: "{app}\settings.json"
Type: files; Name: "{app}\error.log"
Type: files; Name: "{app}\fan-default.json"
Type: files; Name: "{app}\vento.log"
Type: files; Name: "{app}\vento.old.log"
