; The installer of Syncliko for Windows: per machine, one file for x64 and one for arm64. Needs Inno Setup 6.7 or newer:
;   ISCC /DVersion=0.6.0 /DArch=x64 /DAgent=<folder with syncliko.exe> /DWindow=<folder with SynclikoWindow.exe> syncliko.iss
; With /DSign it also signs itself and the uninstaller with the sign tool called "syncliko" (/Ssyncliko=…).

#ifndef Version
  #error Version is missing
#endif
#if Arch == "x64"
  #define System "x64os"
#elif Arch == "arm64"
  #define System "arm64"
#else
  #error Arch has to be x64 or arm64
#endif
#define Guid "6E0C1B0E-5D0B-4C53-9B1E-6B0B7B0E2F4D"
; These two are the same in src/Syncliko.Window/Agent.cs.
#define UserModelId "io.github.kdanet.Syncliko"
#define Start "run"
#define RunKey "Software\Microsoft\Windows\CurrentVersion\Run"
#define ApprovedKey "Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run"
; The same in src/Syncliko.Agent/Win32/Toasts.cs.
#define Activator "5d8f7b52-3c1e-4b7a-9d0c-1f6e2a94c7b3"

[Setup]
AppId={{{#Guid}}
AppName=Syncliko
AppVersion={#Version}
AppVerName=Syncliko {#Version}
AppPublisher=Danil Kuksenok
AppPublisherURL=https://kdanet.github.io/syncliko/
; Only numbers here: 0.7.0 of 0.7.0-beta.1.
VersionInfoVersion={#Pos("-", Version) ? Copy(Version, 1, Pos("-", Version) - 1) : Version}
VersionInfoTextVersion={#Version}
; Windows 11: older ones have no TLS 1.3.
MinVersion=10.0.22000
ArchitecturesAllowed={#System}
ArchitecturesInstallIn64BitMode={#System}
; The firewall and the PATH of the machine need an administrator.
PrivilegesRequired=admin
DefaultDirName={autopf}\Syncliko
DisableDirPage=yes
DisableProgramGroupPage=yes
WizardStyle=modern
SetupIconFile=..\src\Syncliko.Window\Assets\Syncliko.ico
UninstallDisplayIcon={app}\SynclikoWindow.exe
OutputBaseFilename=Syncliko-{#Arch}
Compression=lzma2/max
SolidCompression=yes
ChangesEnvironment=yes
; PrepareToInstall closes Syncliko itself. The agent has no window that the Restart Manager could ask.
CloseApplications=no
#ifdef Sign
SignTool=syncliko
SignedUninstaller=yes
#endif

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "ru"; MessagesFile: "compiler:Languages\Russian.isl"

[CustomMessages]
en.Autostart=Start Syncliko with Windows
ru.Autostart=Запускать Syncliko вместе с Windows
en.Open=Open Syncliko
ru.Open=Открыть Syncliko
en.Firewall=Letting your devices through the firewall…
ru.Firewall=Разрешаем вашим устройствам подключаться…
en.Forget=Forget your devices, too?%n%nYes: this computer leaves the network and its key is deleted. To come back it has to be paired again.%nNo: everything stays for the next installation. Received files stay in any case.
ru.Forget=Забыть и ваши устройства?%n%nДа: компьютер выйдет из сети, его ключ будет удалён. Чтобы вернуться, его нужно сопрячь заново.%nНет: всё останется до следующей установки. Полученные файлы останутся в любом случае.
en.OtherUser=The uninstaller runs as another user, so it can’t reach your devices: this computer stays in your network, and your key and what was copied lately stay in your profile.%n%nTo leave the network, choose No, open Syncliko, Settings, Leave the network, and uninstall it then.%n%nUninstall now?
ru.OtherUser=Удаление идёт от имени другого пользователя, и ваши устройства ему недоступны: компьютер останется в вашей сети, а ключ и недавние копии останутся в вашем профиле.%n%nЧтобы выйти из сети, выберите «Нет», откройте в Syncliko «Настройки», «Выйти из сети», и удалите программу после этого.%n%nУдалить сейчас?

[Tasks]
; Later there is a switch in the settings, so an update doesn't ask again.
Name: "autostart"; Description: "{cm:Autostart}"; Check: IsFirst

[Files]
Source: "{#Agent}\syncliko.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#Window}\*"; DestDir: "{app}"; Excludes: "*.pdb"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Syncliko"; Filename: "{app}\SynclikoWindow.exe"; AppUserModelID: "{#UserModelId}"

[Registry]
Root: HKLM; Subkey: "SYSTEM\CurrentControlSet\Control\Session Manager\Environment"; ValueType: expandsz; ValueName: "Path"; ValueData: "{olddata};{app}"; Check: IsNotOnPath

[Run]
; Whoever had clicked "Cancel" at a question of the firewall has a rule that blocks, and that one would win.
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=all program=""{app}\syncliko.exe"""; Flags: runhidden; StatusMsg: "{cm:Firewall}"
; Public networks, too: Windows takes the one at home for public, and strangers fail at the check of the key. Any port: if the usual one is taken, the agent has another.
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""Syncliko"" dir=in action=allow profile=any program=""{app}\syncliko.exe"" protocol=TCP"; Flags: runhidden; StatusMsg: "{cm:Firewall}"
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""Syncliko (discovery)"" dir=in action=allow profile=any program=""{app}\syncliko.exe"" protocol=UDP localport=5353"; Flags: runhidden; StatusMsg: "{cm:Firewall}"
; As the user who installs, not as the administrator whose password was asked for.
Filename: "{sys}\reg.exe"; Parameters: "add ""HKCU\{#RunKey}"" /v Syncliko /t REG_SZ /d ""\""{app}\syncliko.exe\"" {#Start}"" /f"; Flags: runhidden runasoriginaluser; Tasks: autostart
Filename: "{app}\syncliko.exe"; Parameters: "{#Start}"; Flags: nowait runhidden runasoriginaluser
Filename: "{app}\SynclikoWindow.exe"; Description: "{cm:Open}"; Flags: nowait postinstall skipifsilent runasoriginaluser

[Code]
const
  Environment = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment';
  Installed = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{{#Guid}}_is1';

function IsFirst: Boolean;
begin
  Result := not RegKeyExists(HKLM, Installed);
end;

function IsNotOnPath: Boolean;
var
  Path: String;
begin
  Result := not RegQueryStringValue(HKLM, Environment, 'Path', Path)
    or (Pos(';' + Lowercase(ExpandConstant('{app}')) + ';', ';' + Lowercase(Path) + ';') = 0);
end;

procedure TakeOffPath;
var
  Path, Rest: String;
  At: Integer;
begin
  if not RegQueryStringValue(HKLM, Environment, 'Path', Path) then Exit;
  Rest := ';' + Path + ';';
  At := Pos(';' + Lowercase(ExpandConstant('{app}')) + ';', Lowercase(Rest));
  if At = 0 then Exit;
  Delete(Rest, At, Length(ExpandConstant('{app}')) + 1);
  RegWriteExpandStringValue(HKLM, Environment, 'Path', Copy(Rest, 2, Length(Rest) - 2));
end;

procedure Hidden(FileName, Parameters: String);
var
  Code: Integer;
begin
  Exec(ExpandConstant(FileName), ExpandConstant(Parameters), '', SW_HIDE, ewWaitUntilTerminated, Code);
  Log(Format('%s %s: %d', [FileName, Parameters, Code]));
end;

{ Nobody can write to a program that runs. }
function IsFree(FileName: String): Boolean;
begin
  Result := True;
  if not FileExists(FileName) then Exit;
  try
    TFileStream.Create(FileName, fmOpenReadWrite or fmShareExclusive).Free;
  except
    Result := False;
  end;
end;

{ First politely, so that the agent can say goodbye to the other devices. }
procedure CloseSyncliko;
var
  I: Integer;
begin
  Hidden('{sys}\taskkill.exe', '/im SynclikoWindow.exe');
  if FileExists(ExpandConstant('{app}\syncliko.exe')) then
    Hidden('{app}\syncliko.exe', 'service stop');
  Sleep(500);
  { Windows may take a while to let go of a program that has ended, and one that somebody else started meanwhile has to go, too. }
  for I := 1 to 20 do
  begin
    Hidden('{sys}\taskkill.exe', '/f /im SynclikoWindow.exe');
    Hidden('{sys}\taskkill.exe', '/f /im syncliko.exe');
    Sleep(500);
    if IsFree(ExpandConstant('{app}\syncliko.exe')) and IsFree(ExpandConstant('{app}\SynclikoWindow.exe')) then Exit;
    Log('Syncliko is still in use');
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  CloseSyncliko;
  Result := '';
end;

function GetCurrentProcessId: DWORD;
external 'GetCurrentProcessId@kernel32.dll stdcall';
function ProcessIdToSessionId(Process: DWORD; var Session: DWORD): BOOL;
external 'ProcessIdToSessionId@kernel32.dll stdcall';

{ Somebody without the rights of an administrator has had one type a password. Then the folder and the key of this process are those of the administrator.
  Windows writes down who is signed in at each session. }
function IsOtherUser: Boolean;
var
  Session: DWORD;
  User: String;
begin
  Result := False;
  if not ProcessIdToSessionId(GetCurrentProcessId, Session) then Exit;
  if not RegQueryStringValue(HKLM, 'SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\LogonUI\SessionData\' + IntToStr(Session), 'LoggedOnSAMUser', User) then Exit;
  Result := (User <> '') and (CompareText(User, GetEnv('USERDOMAIN') + '\' + GetUserNameString) <> 0);
  Log(Format('signed in: %s, here: %s', [User, GetUserNameString]));
end;

function InitializeUninstall: Boolean;
begin
  Result := not IsOtherUser or (SuppressibleMsgBox(CustomMessage('OtherUser'), mbConfirmation, MB_YESNO or MB_DEFBUTTON2, IDYES) = IDYES);
end;

{ The agent leaves the network, which tells the other devices. Then its folder and its key go. }
procedure Forget;
var
  Code: Integer;
begin
  Exec(ExpandConstant('{app}\syncliko.exe'), 'leave --yes', '', SW_HIDE, ewNoWait, Code);
  Sleep(4000);
  CloseSyncliko;
  DelTree(ExpandConstant('{localappdata}\Syncliko'), True, True, True);
  Hidden('{sys}\certutil.exe', '-user -csp "Microsoft Software Key Storage Provider" -delkey "Syncliko device"');
end;

{ Everybody who is signed in has a switch of their own, the "off" of Windows for it, and what the agent wrote for its notifications. }
procedure RemoveSettings;
var
  Users: TArrayOfString;
  I: Integer;
begin
  if RegGetSubkeyNames(HKU, '', Users) then
    for I := 0 to GetArrayLength(Users) - 1 do
    begin
      RegDeleteValue(HKU, Users[I] + '\{#RunKey}', 'Syncliko');
      RegDeleteValue(HKU, Users[I] + '\{#ApprovedKey}', 'Syncliko');
      RegDeleteKeyIncludingSubkeys(HKU, Users[I] + '\Software\Syncliko');
      RegDeleteKeyIncludingSubkeys(HKU, Users[I] + '\Software\Classes\AppUserModelId\{#UserModelId}.Agent');
      RegDeleteKeyIncludingSubkeys(HKU, Users[I] + '\Software\Classes\CLSID\{{#Activator}}');
    end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
  begin
    if IsOtherUser then
      CloseSyncliko
    else if SuppressibleMsgBox(CustomMessage('Forget'), mbConfirmation, MB_YESNO or MB_DEFBUTTON2, IDNO) = IDYES then
      Forget
    else
      CloseSyncliko;
    RemoveSettings;
    TakeOffPath;
    Hidden('{sys}\netsh.exe', 'advfirewall firewall delete rule name=all program="{app}\syncliko.exe"');
  end;
end;
