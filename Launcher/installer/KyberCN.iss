#define Name "KyberCN"
#define Exe "kyber_launcher.exe"
#define Repo "https://github.com/darthsoluke/Kyber-CN"
#define CliBin "dedicated_runtime\cli_bundle\bundle\bin"
#ifndef Payload
  #error Specify the staged Windows x64 payload with /DPayload
#endif
#ifndef ChineseMessages
  #error Specify the simplified Chinese language file with /DChineseMessages
#endif
#if !FileExists(Payload + "\dedicated_runtime\cli_bundle\bundle\bin\kyber_cli.exe") || !FileExists(Payload + "\module\Kyber.dll") || !FileExists(Payload + "\dedicated_runtime\module_runtime\Kyber.dll")
  #error Incomplete KyberCN release
#endif
#if !FileExists(Payload + "\" + Exe) || !FileExists(Payload + "\maxima-bootstrap.exe") || !FileExists(Payload + "\maxima-service.exe")
  #error Missing Launcher or Maxima runtime
#endif
#if !FileExists(Payload + "\" + CliBin + "\maxima-bootstrap.exe") || !FileExists(Payload + "\" + CliBin + "\maxima-service.exe")
  #error Missing dedicated Maxima runtime
#endif

[Setup]
AppId=KyberCN.Win64
AppName={#Name}
AppVersion=2.0.0-rc.12
AppVerName=KyberCN 2.0 RC12
VersionInfoVersion=2.0.0.12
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
OutputBaseFilename=KyberCN-2.0.0-rc12-Setup-Win64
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
Filename: "{app}\{#Exe}"; Description: "{cm:LaunchProgram,KyberCN}"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent; Check: CanLaunch

[CustomMessages]
zhcn.RuntimeError=无法安装 Microsoft Visual C++ 运行库。请安装 x64 运行库后重试。错误代码：
en.RuntimeError=Install the Microsoft Visual C++ x64 runtime and try again. Error code:
zhcn.WebViewError=请先安装 Microsoft Edge WebView2 Evergreen 运行时，然后重试：%nhttps://developer.microsoft.com/microsoft-edge/webview2/
en.WebViewError=Install the Microsoft Edge WebView2 Evergreen Runtime, then retry:%nhttps://developer.microsoft.com/microsoft-edge/webview2/
zhcn.FileBusy=无法写入以下文件。请退出此目录的启动器、游戏和独立服，检查写入权限后重试：%n
en.FileBusy=Close the launcher, game and host using this folder and check write access to:%n
zhcn.ServiceConflict=MaximaBackgroundService 仍注册在此目录。请由管理员迁移或解除该服务的注册后重试，或安装到其他目录：%n
en.ServiceConflict=MaximaBackgroundService is registered here. Ask an administrator to relocate or unregister it before retrying, or install elsewhere:%n
zhcn.OtherService=检测到已有 MaximaBackgroundService。安装程序会保留现有服务且不会启动 KyberCN。运行前请确认服务路径。
en.OtherService=An existing MaximaBackgroundService was found. Setup will leave it unchanged and will not launch KyberCN. Check its path before use.

[Code]
const
  ServiceKey = 'SYSTEM\CurrentControlSet\Services\MaximaBackgroundService';
  WebViewKey = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';

function HasWebView(Root: Integer): Boolean;
var
  Value: String;
  Version: Int64;
begin
  Result := RegQueryStringValue(Root, WebViewKey, 'pv', Value) and
    StrToVersion(Value, Version) and (Version > 0);
end;

function CanLaunch: Boolean;
begin
  Result := not RegKeyExists(HKLM64, ServiceKey);
end;

function ExpandEnvironmentStrings(Source, Dest: String; Size: Cardinal): Cardinal;
  external 'ExpandEnvironmentStringsW@kernel32.dll stdcall';

function ServiceUses(const Image, Target: String): Boolean;
begin
  Result := PathSame(Image, Target) or
    (FileExists(Target) and PathSame(GetShortName(Image), GetShortName(Target)));
end;

function TargetConflict(Uninstalling: Boolean): String;
var
  App, Bin, Image, Path, Expanded: String;
  Files: TArrayOfString;
  I: Integer;
  Stream: TFileStream;
begin
  Result := '';
  App := AddBackslash(ExpandConstant('{app}'));
  Bin := App + '{#CliBin}\';
  { Upgrades keep the same service path; uninstall may not remove it. }
  if Uninstalling and RegQueryStringValue(HKLM64, ServiceKey, 'ImagePath', Image) then begin
    Image := Trim(Image);
    SetLength(Expanded, 32768);
    I := ExpandEnvironmentStrings(Image, Expanded, Length(Expanded));
    if (I > 0) and (I <= Length(Expanded)) then
      Image := Copy(Expanded, 1, I - 1);
    if Copy(Image, 1, 1) = '"' then begin
      Delete(Image, 1, 1);
      I := Pos('"', Image) - 1;
    end else begin
      I := Pos('.exe', Lowercase(Image));
      if I > 0 then I := I + 3;
    end;
    if I > 0 then begin
      Image := Copy(Image, 1, I);
      if (Copy(Image, 1, 4) = '\\?\') or (Copy(Image, 1, 4) = '\??\') then
        Delete(Image, 1, 4);
      Image := ExpandFileName(Image);
      if ServiceUses(Image, App + 'maxima-service.exe') or
         ServiceUses(Image, Bin + 'maxima-service.exe') then begin
        Result := CustomMessage('ServiceConflict') + Image;
        Exit;
      end;
    end;
  end;

  Files := [App + '{#Exe}', App + 'maxima-bootstrap.exe', App + 'maxima-service.exe',
    App + 'rust_lib.dll', App + 'module\Kyber.dll', App + 'module\vivoxsdk.dll',
    Bin + 'kyber_cli.exe', Bin + 'maxima-bootstrap.exe', Bin + 'maxima-service.exe',
    Bin + 'rust_lib.dll', App + 'dedicated_runtime\module_runtime\Kyber.dll',
    App + 'dedicated_runtime\module_runtime\vivoxsdk.dll'];
  for I := 0 to GetArrayLength(Files) - 1 do begin
    Path := Files[I];
    if FileExists(Path) then begin
      try
        { Open existing files for writing without creating or truncating them. }
        Stream := TFileStream.Create(Path, $0041);
        Stream.Free;
      except
        Result := CustomMessage('FileBusy') + Path;
        Exit;
      end;
    end;
  end;
end;

function InitializeUninstall: Boolean;
var
  Conflict: String;
begin
  Conflict := TargetConflict(True);
  Result := Conflict = '';
  if not Result then
    SuppressibleMsgBox(Conflict, mbError, MB_OK, IDOK);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Installed, Major, Minor: Cardinal;
  Code: Integer;
  Key: String;
begin
  Result := TargetConflict(False);
  if Result <> '' then Exit;
  if not (HasWebView(HKLM32) or HasWebView(HKCU)) then begin
    Result := CustomMessage('WebViewError');
    Exit;
  end;
  if not CanLaunch and not WizardSilent then
    SuppressibleMsgBox(CustomMessage('OtherService'), mbInformation, MB_OK, IDOK);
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
