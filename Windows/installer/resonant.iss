; Resonant for Windows — Inno Setup 6 Installer Script
; Built via Windows/scripts/package_windows.ps1

#ifndef AppVersion
  #define AppVersion "0.1.112"
#endif

#ifndef DistDir
  #define DistDir "..\dist\Resonant"
#endif

#ifndef OutputDir
  #define OutputDir "..\release"
#endif

#define AppName "Resonant"
#define AppPublisher "Resonant"
#define AppURL "https://www.onresonant.com"
#define AppSupportURL "https://www.onresonant.com/support"
#define AppUpdatesURL "https://www.onresonant.com/download?platform=windows&auto=0"
#define AppExeName "resonant.exe"
#define WebView2ClientGuid "{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
#define WebView2BootstrapperURL "https://go.microsoft.com/fwlink/p/?LinkId=2124703"

[Setup]
AppId={{8D4F6C2B-3F7E-4D1A-9B3C-2E5A7F1D8C4E}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppURL}
AppSupportURL={#AppSupportURL}
AppUpdatesURL={#AppUpdatesURL}
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
PrivilegesRequired=lowest
OutputDir={#OutputDir}
OutputBaseFilename=Resonant-{#AppVersion}-x64-setup
SetupIconFile=..\assets\resonant.ico
UninstallDisplayIcon={app}\{#AppExeName}
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern dynamic
CloseApplications=force
CloseApplicationsFilter={#AppExeName}
RestartApplications=no
VersionInfoVersion={#AppVersion}.0
VersionInfoProductName={#AppName}
VersionInfoProductVersion={#AppVersion}
VersionInfoDescription=Resonant for Windows Installer
VersionInfoCompany={#AppPublisher}

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#DistDir}\resonant.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#DistDir}\DirectML.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#DistDir}\vcruntime140.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#DistDir}\vcruntime140_1.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#DistDir}\msvcp140.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#DistDir}\msvcp140_1.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#DistDir}\transcribe\*"; DestDir: "{app}\transcribe"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#DistDir}\assets\*"; DestDir: "{app}\assets"; Excludes: "app.manifest"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Registry]
; Deep-link URL protocol registration (resonant:// and resonantmac://)
Root: HKCU; Subkey: "Software\Classes\resonant"; ValueType: string; ValueName: ""; ValueData: "URL:Resonant Protocol"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\resonant"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\resonant\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExeName}"",0"
Root: HKCU; Subkey: "Software\Classes\resonant\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExeName}"" --open-url ""%1"""

Root: HKCU; Subkey: "Software\Classes\resonantmac"; ValueType: string; ValueName: ""; ValueData: "URL:Resonant Protocol"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\resonantmac"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\resonantmac\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExeName}"",0"
Root: HKCU; Subkey: "Software\Classes\resonantmac\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExeName}"" --open-url ""%1"""

[Run]
Filename: "{app}\{#AppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(AppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

[Code]
function IsWebView2Installed(): Boolean;
var
  Version: String;
begin
  Result := False;
  if RegQueryStringValue(HKEY_LOCAL_MACHINE, 'SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{#WebView2ClientGuid}', 'pv', Version) and (Version <> '') and (Version <> '0.0.0.0') then
  begin
    Result := True;
    Exit;
  end;
  if RegQueryStringValue(HKEY_LOCAL_MACHINE, 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{#WebView2ClientGuid}', 'pv', Version) and (Version <> '') and (Version <> '0.0.0.0') then
  begin
    Result := True;
    Exit;
  end;
  if RegQueryStringValue(HKEY_CURRENT_USER, 'Software\Microsoft\EdgeUpdate\Clients\{#WebView2ClientGuid}', 'pv', Version) and (Version <> '') and (Version <> '0.0.0.0') then
  begin
    Result := True;
    Exit;
  end;
end;

procedure ShowWebView2ManualHint();
begin
  if not WizardSilent then
  begin
    MsgBox(
      'Resonant requires the Microsoft Edge WebView2 Runtime, which could not be installed automatically.' + #13#10 + #13#10 +
      'If Resonant does not open, install WebView2 from https://developer.microsoft.com/microsoft-edge/webview2/ and try again.',
      mbInformation, MB_OK
    );
  end;
end;

procedure EnsureWebView2Runtime();
var
  BootstrapperPath: String;
  ResultCode: Integer;
  InstalledOk: Boolean;
begin
  if IsWebView2Installed() then
    Exit;

  InstalledOk := False;
  Log('Microsoft Edge WebView2 Runtime not detected; downloading Evergreen Bootstrapper...');
  WizardForm.StatusLabel.Caption := 'Installing Microsoft Edge WebView2 Runtime...';
  try
    DownloadTemporaryFile('{#WebView2BootstrapperURL}', 'MicrosoftEdgeWebview2Setup.exe', '', nil);
    BootstrapperPath := ExpandConstant('{tmp}\MicrosoftEdgeWebview2Setup.exe');
    if FileExists(BootstrapperPath) then
    begin
      if Exec(BootstrapperPath, '/silent /install', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
      begin
        if (ResultCode = 0) or IsWebView2Installed() then
          InstalledOk := True
        else
          Log(Format('WebView2 bootstrapper exited with code %d', [ResultCode]));
      end
      else
      begin
        Log(Format('Failed to launch WebView2 bootstrapper (error %d)', [ResultCode]));
      end;
    end;
  except
    Log('Could not download WebView2 Runtime automatically: ' + GetExceptionMessage);
  end;

  if not InstalledOk then
    ShowWebView2ManualHint();
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    EnsureWebView2Runtime();
  end;
end;

function InitializeUninstall(): Boolean;
var
  ResultCode: Integer;
begin
  Result := True;
  if CheckForMutexes('Local\ResonantWindowsSingleInstance') then
  begin
    Exec(ExpandConstant('{sys}\taskkill.exe'), '/IM resonant.exe /F', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'Resonant');
    RegDeleteKeyIncludingSubkeys(HKEY_CURRENT_USER, 'Software\Classes\AppUserModelId\Resonant.Desktop');
  end;
end;
