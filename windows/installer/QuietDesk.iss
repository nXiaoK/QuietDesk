; QuietDesk Inno Setup 6 installer script (UTF-8 with BOM).
; Built via scripts/package-windows-installer.py for x64 and arm64.

#ifndef MyAppVersion
  #error MyAppVersion must be defined
#endif
#ifndef MyAppBuild
  #error MyAppBuild must be defined
#endif
#ifndef TargetArch
  #error TargetArch must be defined (x64 or arm64)
#endif
#ifndef BinaryPath
  #error BinaryPath must be defined
#endif
#ifndef OutputDir
  #error OutputDir must be defined
#endif
#ifndef RepoRoot
  #error RepoRoot must be defined
#endif

#define AppExe "QuietDesk.exe"
#define AppTitle "QuietDesk"

[Setup]
#if Defined(CodeSigning)
SignTool=managed
SignedUninstaller=yes
SignedUninstallerDir={#OutputDir}
#endif
AppId={{8D6E4E92-7C2F-4B5A-9E3A-1F6D8B4C2A10}
DefaultDirName={autopf}\QuietDesk
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputBaseFilename=QuietDesk-{#MyAppVersion}-Windows-{#TargetArch}-Setup
AppName={#AppTitle}
AppVersion={#MyAppVersion}
AppVerName={#AppTitle} {#MyAppVersion} ({#TargetArch})
VersionInfoVersion={#MyAppVersion}.{#MyAppBuild}
VersionInfoProductName=QuietDesk
VersionInfoProductTextVersion={#MyAppVersion}
VersionInfoDescription=QuietDesk 远程桌面安装程序
AppPublisher=QuietDesk
AppSupportURL=https://github.com/nXiaoK/QuietDesk
AppUpdatesURL=https://github.com/nXiaoK/QuietDesk/releases
DefaultGroupName={#AppTitle}
DisableProgramGroupPage=yes
LicenseFile={#RepoRoot}\LICENSE
OutputDir={#OutputDir}
SetupIconFile={#RepoRoot}\windows\app\resources\QuietDesk.ico
UninstallDisplayIcon={app}\{#AppExe}
UninstallDisplayName={#AppTitle}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no
#if TargetArch == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#elif TargetArch == "x64"
  #if Ver >= 0x06030000
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
  #else
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
  #endif
#else
  #error Unsupported TargetArch (expected x64 or arm64)
#endif

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Default.isl"

[Messages]
SetupAppTitle=安装 QuietDesk
SetupWindowTitle=安装 - %1
UninstallAppTitle=卸载 QuietDesk
UninstallAppFullTitle=卸载 %1
WelcomeLabel1=欢迎使用 [name] 安装向导
WelcomeLabel2=本向导将在你的电脑上安装 [name/ver]（{#TargetArch}）。%n%n默认安装到当前用户目录，无需管理员权限，并支持后续在软件内直接检查与安装更新。%n%n选择为所有用户安装到默认的 Program Files 目录后，可在应用里启用开机无人值守。
ClickNext=点击“下一步”继续，或点击“取消”退出安装。
ButtonNext=下一步(&N) >
ButtonBack=< 上一步(&B)
ButtonInstall=安装(&I)
ButtonFinish=完成(&F)
ButtonCancel=取消
WizardLicense=许可协议
LicenseLabel=安装前请阅读以下 MIT 许可证说明。
LicenseLabel3=请阅读下列许可协议。必须接受协议条款后才能继续安装。
LicenseAccepted=我接受协议(&A)
LicenseNotAccepted=我不接受协议(&D)
WizardSelectDir=选择安装位置
SelectDirDesc=要将 [name] 安装到何处？
SelectDirLabel3=安装程序会将 [name] 安装到以下文件夹。
SelectDirBrowseLabel=若要继续，请点击“下一步”。若要选择其他文件夹，请点击“浏览”。
ButtonWizardBrowse=浏览(&R)...
WizardSelectTasks=选择附加任务
SelectTasksDesc=要执行哪些附加任务？
SelectTasksLabel2=请选择安装 [name] 时希望执行的附加任务，然后点击“下一步”。
WizardReady=准备安装
ReadyLabel1=安装程序已准备好在你的电脑上安装 [name]。
ReadyLabel2a=点击“安装”开始安装；如需查看或修改设置，请点击“上一步”。
WizardInstalling=正在安装
InstallingLabel=正在安装 [name]，请稍候...
FinishedHeadingLabel=[name] 安装向导已完成
FinishedLabelNoIcons=安装程序已在你的电脑上完成 [name] 的安装。
FinishedLabel=安装程序已在你的电脑上完成 [name] 的安装。可通过开始菜单或已选快捷方式启动应用。
ClickFinish=点击“完成”退出安装程序。
ConfirmUninstall=确定要卸载 %1 吗？（已保存的连接记录与本机配对设置会保留在用户目录中，不会被删除。）
UninstalledAll=%1 已成功从你的电脑移除。

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式(&D)"; GroupDescription: "附加选项："; Flags: unchecked
Name: "autostart"; Description: "登录 Windows 后在后台启动 QuietDesk(&A)"; GroupDescription: "附加选项："; Flags: unchecked

[Files]
Source: "{#BinaryPath}"; DestDir: "{app}"; DestName: "{#AppExe}"; Flags: ignoreversion
Source: "{#ExtractFileDir(BinaryPath)}\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#RepoRoot}\windows\licenses\THIRD-PARTY-OPUS.txt"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#RepoRoot}\windows\licenses\THIRD-PARTY-MP4.txt"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#AppTitle}"; Filename: "{app}\{#AppExe}"
Name: "{autodesktop}\QuietDesk"; Filename: "{app}\QuietDesk.exe"; Tasks: desktopicon

[Registry]
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "QuietDesk"; ValueData: """{app}\QuietDesk.exe"" --background"; Check: EnableAutostart
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "QuietDesk"; Flags: deletevalue; Check: DisableAutostart

[UninstallDelete]
Type: files; Name: "{app}\.QuietDesk-update-backup-*.exe"

[Run]
Filename: "{app}\QuietDesk.exe"; Description: "立即启动 QuietDesk"; Flags: nowait postinstall shellexec skipifsilent

[Code]
const
  RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run';
  Stopped = 1;
  StartPending = 2;
  StopPending = 3;
  Running = 4;

var
  TasksInitialized: Boolean;
  PausedImage, PreviousImage: String;
  InstallationCompleted: Boolean;

type
#if Ver >= 0x07000000
  TServiceHandle = THandle;
#else
  TServiceHandle = LongWord;
#endif
  TBootStatus = record
    ServiceType, CurrentState, ControlsAccepted, Win32ExitCode: Cardinal;
    ServiceSpecificExitCode, CheckPoint, WaitHint: Cardinal;
  end;

function CopyFileW(Source, Destination: String; FailIfExists: Boolean): Boolean;
  external 'CopyFileW@kernel32.dll stdcall';
function OpenSCManagerW(Machine, Database: TServiceHandle; Access: Cardinal): TServiceHandle;
  external 'OpenSCManagerW@advapi32.dll stdcall';
function OpenServiceW(Manager: TServiceHandle; Name: String; Access: Cardinal): TServiceHandle;
  external 'OpenServiceW@advapi32.dll stdcall';
function QueryServiceStatus(Service: TServiceHandle; var Status: TBootStatus): Boolean;
  external 'QueryServiceStatus@advapi32.dll stdcall';
function ControlService(Service: TServiceHandle; Control: Cardinal; var Status: TBootStatus): Boolean;
  external 'ControlService@advapi32.dll stdcall';
function StartServiceW(Service: TServiceHandle; Count: Cardinal; Args: TServiceHandle): Boolean;
  external 'StartServiceW@advapi32.dll stdcall';
function DeleteService(Service: TServiceHandle): Boolean;
  external 'DeleteService@advapi32.dll stdcall';
function CloseServiceHandle(Handle: TServiceHandle): Boolean;
  external 'CloseServiceHandle@advapi32.dll stdcall';

function OwnsBootService(const Image: String): Boolean;
var
  Command, Quoted: String;
begin
  Result := False;
  if not IsAdminInstallMode or (CompareText(Image, ExpandConstant('{commonpf}\QuietDesk\QuietDesk.exe')) <> 0) then
    Exit;
  if not RegQueryStringValue(HKLM, 'SYSTEM\CurrentControlSet\Services\QuietDeskUnattended', 'ImagePath', Command) then
    Exit;
  Command := Trim(Command) + ' ';
  StringChangeEx(Command, #9, ' ', True);
  Quoted := '"' + Image + '" ';
  Result := (CompareText(Copy(Command, 1, Length(Quoted)), Quoted) = 0) or
            (CompareText(Copy(Command, 1, Length(Image) + 1), Image + ' ') = 0);
end;

{ Recheck ImagePath while holding the service handle. The handle prevents
  another registration from taking this service name during the operation. }
function ChangeBootService(const Image: String; Resume, Remove: Boolean): Boolean;
var
  Manager, Service: TServiceHandle;
  Access: Cardinal;
  Status: TBootStatus;
  I: Integer;
  Sent: Boolean;
begin
  Result := False;
  Manager := OpenSCManagerW(0, 0, 1);
  if Manager = 0 then
    Exit;
  try
    Access := $0004; { SERVICE_QUERY_STATUS }
    if Resume then
      Access := Access or $0010
    else
      Access := Access or $0020;
    if Remove then
      Access := Access or $10000;
    Service := OpenServiceW(Manager, 'QuietDeskUnattended', Access);
    if Service = 0 then
      Exit;
    try
      Sent := False;
      for I := 1 to 150 do
      begin
        if not QueryServiceStatus(Service, Status) or not OwnsBootService(Image) then
          Exit;
        if Resume then
        begin
          if Status.CurrentState = Running then
          begin
            Result := True;
            Exit;
          end;
          if Status.CurrentState = Stopped then
          begin
            if Sent or not StartServiceW(Service, 0, 0) then
              Exit;
            Sent := True;
          end;
        end
        else if Status.CurrentState = Stopped then
        begin
          Result := True;
          if Remove then
            Result := DeleteService(Service);
          Exit;
        end
        else if not Sent and (Status.CurrentState <> StopPending) and (Status.CurrentState <> StartPending) then
        begin
          if not ControlService(Service, 1, Status) then
            Exit;
          Sent := True;
          if not Remove then
            PausedImage := Image;
        end;
        Sleep(200);
      end;
    finally
      CloseServiceHandle(Service);
    end;
  finally
    CloseServiceHandle(Manager);
  end;
end;

procedure ResumeBootService;
begin
  if PausedImage <> '' then
  begin
    if ChangeBootService(PausedImage, True, False) then
      PausedImage := ''
    else
      Log('Unable to restart QuietDeskUnattended. Check service ownership and status.');
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Image: String;
begin
  Result := '';
  Image := ExpandConstant('{app}\QuietDesk.exe');
  if OwnsBootService(Image) then
  begin
    if not ChangeBootService(Image, False, False) then
    begin
      ResumeBootService;
      Result := '无法暂停开机无人值守服务。请稍后重试。';
      Exit;
    end;
    { Keep the previous image in the protected install directory until commit.
      Never restore a SYSTEM executable from a user-writable staging directory. }
    if (PausedImage <> '') and (PreviousImage = '') then
    begin
      { Discard any interrupted upgrade's backup before creating a fresh file. }
      DeleteFile(Image + '.unattended-backup');
      if CopyFileW(Image, Image + '.unattended-backup', True) then
        PreviousImage := Image + '.unattended-backup'
      else
      begin
        ResumeBootService;
        Result := '无法备份开机无人值守程序。请检查安装目录和可用磁盘空间。';
      end;
    end;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    InstallationCompleted := True;
    ResumeBootService;
  end;
end;

procedure DeinitializeSetup;
begin
  { Cancellation, failed installation or a failed first restart. }
  if (PreviousImage <> '') and not InstallationCompleted and (PausedImage <> '') then
    if OwnsBootService(PausedImage) then
      if not CopyFileW(PreviousImage, PausedImage, False) then
        Log('Could not restore the previous unattended executable.');
  ResumeBootService;
  if (PreviousImage <> '') and (PausedImage = '') then
    DeleteFile(PreviousImage);
  if PausedImage <> '' then
    SuppressibleMsgBox('开机无人值守服务未能重新启动。请检查服务状态。', mbError, MB_OK, IDOK);
end;

procedure RemoveBootService;
var
  Image, State: String;
  ExitCode: Integer;
begin
  if not IsAdminInstallMode then
    Exit;
  Image := ExpandConstant('{app}\QuietDesk.exe');
  State := ExpandConstant('{app}\UnattendedState');
  { The profile can outlive registration. Never elevate an executable from
    a custom installation directory, which may be writable by other users. }
  if DirExists(State) and FileExists(Image) and
     (CompareText(Image, ExpandConstant('{commonpf}\QuietDesk\QuietDesk.exe')) = 0) then
    Exec(Image, '--unattended-setup disable', ExpandConstant('{app}'), SW_HIDE, ewWaitUntilTerminated, ExitCode);
  { The account helper may fail or the executable may be missing. }
  if OwnsBootService(Image) then
    if not ChangeBootService(Image, False, True) then
      RaiseException('无法移除开机无人值守服务。请检查服务状态后重试卸载。');
  DeleteFile(Image + '.unattended-backup');
  if DirExists(State) then
    if not DelTree(State, True, True, True) then
      RaiseException('无法清除开机无人值守状态。请关闭占用目录的程序后重试卸载。');
end;

function OwnsStartup: Boolean;
var
  Command, Exe: String;
begin
  Exe := ExpandConstant('{app}\QuietDesk.exe');
  Result := RegQueryStringValue(HKA, RunKey, 'QuietDesk', Command) and
    ((CompareText(Command, Exe) = 0) or (CompareText(Command, '"' + Exe + '"') = 0) or
     (CompareText(Command, '"' + Exe + '" --background') = 0));
end;

function ExplicitTasks: Boolean;
var
  I: Integer;
begin
  Result := True;
  for I := 1 to ParamCount do
    if (Pos('/TASKS=', Uppercase(ParamStr(I))) = 1) or (Pos('/MERGETASKS=', Uppercase(ParamStr(I))) = 1) then
      Exit;
  Result := False;
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if (CurPageID = wpSelectTasks) and not TasksInitialized and not ExplicitTasks then
  begin
    TasksInitialized := True;
    if OwnsStartup then
      WizardSelectTasks('autostart')
    else
      WizardSelectTasks('!autostart');
  end;
end;

function EnableAutostart: Boolean;
begin
  { The in-app updater runs silently. Its saved installer tasks can predate a change in Settings. }
  if WizardSilent and not ExplicitTasks then
    Result := OwnsStartup
  else
    Result := WizardIsTaskSelected('autostart');
end;

function DisableAutostart: Boolean;
begin
  Result := not EnableAutostart and OwnsStartup;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
    RemoveBootService;
  if (CurUninstallStep = usUninstall) and OwnsStartup then
    RegDeleteValue(HKA, RunKey, 'QuietDesk');
end;
