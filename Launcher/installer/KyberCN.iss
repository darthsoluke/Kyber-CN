#define Name "KyberCN"
#define Exe "kyber_launcher.exe"
#define Repo "https://github.com/darthsoluke/Kyber-CN"
#ifndef Payload
  #error Specify the staged Windows x64 payload with /DPayload
#endif
#ifndef ChineseMessages
  #error Specify the simplified Chinese language file with /DChineseMessages
#endif
#if !FileExists(Payload + "\dedicated_runtime\cli_bundle\bundle\bin\kyber_cli.exe") || !FileExists(Payload + "\module\Kyber.dll") || !FileExists(Payload + "\dedicated_runtime\module_runtime\Kyber.dll")
  #error Incomplete KyberCN release
#endif

[Setup]
AppId=KyberCN.Win64
AppName={#Name}
AppVersion=2.0.0-rc.6
AppVerName=KyberCN 2.0 RC6
VersionInfoVersion=2.0.0.6
AppPublisher=KyberCN
AppPublisherURL={#Repo}
AppSupportURL={#Repo}/issues
AppUpdatesURL={#Repo}/releases
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
DefaultDirName={localappdata}\Programs\KyberCN
DisableDirPage=no
DisableProgramGroupPage=yes
DefaultGroupName=KyberCN
AllowNoIcons=yes
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#Exe}
OutputDir=..\..\artifacts
OutputBaseFilename=KyberCN-2.0.0-rc6-Setup-Win64
Compression=lzma2/fast
SolidCompression=yes
WizardStyle=modern
RestartApplications=no
CloseApplications=no

[Languages]
Name: "zhcn"; MessagesFile: "{#ChineseMessages}"
Name: "en"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#Payload}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "*.local.ps1,*.log,*.pdb,*.dmp,.sentry-native\*,*.pid,*.env"
Source: "{#Payload}\dedicated_runtime\config\*.local.ps1"; DestDir: "{app}\dedicated_runtime\config"; Flags: onlyifdoesntexist uninsneveruninstall
Source: "vc_redist.x64.exe"; DestDir: "{tmp}"; Flags: dontcopy

[Icons]
Name: "{autoprograms}\KyberCN"; Filename: "{app}\{#Exe}"; WorkingDir: "{app}"; Check: not WizardNoIcons
Name: "{autodesktop}\KyberCN"; Filename: "{app}\{#Exe}"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#Exe}"; Description: "{cm:LaunchProgram,KyberCN}"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent

[CustomMessages]
zhcn.RuntimeError=无法安装 Microsoft Visual C++ 运行库。请安装 x64 运行库后重试。错误代码：
en.RuntimeError=Install the Microsoft Visual C++ x64 runtime and try again. Error code:

[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Installed, Major, Minor: Cardinal;
  Code: Integer;
  Key: String;
begin
  Result := '';
  Key := 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64';
  if RegQueryDWordValue(HKLM64, Key, 'Installed', Installed) and (Installed = 1)
    and RegQueryDWordValue(HKLM64, Key, 'Major', Major)
    and RegQueryDWordValue(HKLM64, Key, 'Minor', Minor)
    and ((Major > 14) or ((Major = 14) and (Minor >= 44))) then
    Exit;
  ExtractTemporaryFile('vc_redist.x64.exe');
  if not Exec(ExpandConstant('{tmp}\vc_redist.x64.exe'), '/quiet /norestart',
    '', SW_HIDE, ewWaitUntilTerminated, Code) or ((Code <> 0) and (Code <> 3010)) then
    Result := CustomMessage('RuntimeError') + ' ' + IntToStr(Code);
  NeedsRestart := Code = 3010;
end;
