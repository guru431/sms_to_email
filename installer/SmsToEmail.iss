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
Name: "en"; MessagesFile: "compiler:Default.isl"

[Messages]
ru.WelcomeLabel1=Установка SMS to Email
ru.WelcomeLabel2=Программа принимает SMS с USB-модема, сохраняет их в архив и отправляет на почту или в Telegram.%n%nПосле установки выберите модем и включите приём. Существующие архивы и настройки сохранятся.
en.WelcomeLabel1=Install SMS to Email
en.WelcomeLabel2=SMS to Email receives messages through a USB modem, saves them to an archive and forwards them by email or Telegram.%n%nAfter installation, choose a modem and start reception. Your existing archives and settings will be kept.

[CustomMessages]
ru.CreateDesktopIcon=Создать ярлык на рабочем столе
en.CreateDesktopIcon=Create a desktop shortcut
ru.StartInTray=Запускать в трее при входе в Windows
en.StartInTray=Start in the tray at Windows sign-in
ru.UninstallApp=Удалить SMS to Email
en.UninstallApp=Uninstall SMS to Email
ru.LaunchApp=Открыть SMS to Email
en.LaunchApp=Open SMS to Email

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; Flags: unchecked
Name: "autostart"; Description: "{cm:StartInTray}"; Flags: unchecked; Check: NoStartup

[Files]
Source: "{#Binary}"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\scripts\register-server-startup.ps1"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\SMS to Email"; Filename: "{app}\SmsToEmail.exe"
Name: "{group}\{cm:UninstallApp}"; Filename: "{uninstallexe}"
Name: "{userdesktop}\SMS to Email"; Filename: "{app}\SmsToEmail.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "SmsToEmail"; ValueData: """{app}\SmsToEmail.exe"" --tray"; Tasks: autostart; Flags: createvalueifdoesntexist

[Run]
Filename: "{app}\SmsToEmail.exe"; Description: "{cm:LaunchApp}"; Flags: postinstall nowait skipifsilent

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
