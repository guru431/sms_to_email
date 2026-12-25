[Setup]
AppId={{F10F650D-8B51-45F4-B748-B4C132A1BE9A}
AppName=SMS to Email
AppVersion={#AppVersion}
VersionInfoVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\SmsToEmail
DefaultGroupName=SMS to Email
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
AppMutex=Local\SmsToEmail.SingleInstance
RestartApplications=no
CloseApplications=no
UsePreviousTasks=no
DisableWelcomePage=no
DisableDirPage=no
DisableProgramGroupPage=yes
AllowNoIcons=yes
UninstallDisplayIcon={app}\SmsToEmail.exe
SetupIconFile=..\docs\app.ico
WizardStyle=modern dynamic windows11
OutputBaseFilename=SmsToEmail-{#AppVersion}-Setup-x64
Compression=lzma2
SolidCompression=yes

[Languages]
Name: "ru"; MessagesFile: "compiler:Languages\Russian.isl"

[Messages]
ru.WelcomeLabel1=Установка SMS to Email
ru.WelcomeLabel2=Программа принимает SMS с USB-модема, сохраняет их в архив и отправляет на почту или в Telegram.%n%nПосле установки выберите модем и включите приём. Существующие архивы и настройки сохранятся.

[Tasks]
Name: "desktopicon"; Description: "Создать ярлык на рабочем столе"; Flags: unchecked
Name: "autostart"; Description: "Запускать в трее при входе в Windows"; Flags: unchecked; Check: NoStartup

[Files]
Source: "{#Binary}"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\scripts\register-server-startup.ps1"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\SMS to Email"; Filename: "{app}\SmsToEmail.exe"
Name: "{group}\Удалить SMS to Email"; Filename: "{uninstallexe}"
Name: "{userdesktop}\SMS to Email"; Filename: "{app}\SmsToEmail.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "SmsToEmail"; ValueData: """{app}\SmsToEmail.exe"" --tray"; Tasks: autostart; Flags: createvalueifdoesntexist

[Run]
Filename: "{app}\SmsToEmail.exe"; Description: "Открыть SMS to Email"; Flags: postinstall nowait skipifsilent

[Code]
const
  RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run';

function NoStartup: Boolean;
begin
  Result := not RegValueExists(HKCU, RunKey, 'SmsToEmail');
end;

procedure CurUninstallStepChanged(Step: TUninstallStep);
var
  Value: String;
begin
  if (Step = usUninstall) and RegQueryStringValue(HKCU, RunKey, 'SmsToEmail', Value)
    and (Value = ExpandConstant('"{app}\SmsToEmail.exe" --tray')) then
    RegDeleteValue(HKCU, RunKey, 'SmsToEmail');
end;
