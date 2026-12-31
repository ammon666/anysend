; Anysend Windows 安装版：per-user 安装到 %LOCALAPPDATA%\Programs\Anysend，全程不需要管理员权限（免 UAC）。
; CI 调用示例：
;   iscc /DSrcDir=<Release 目录> /DAppVersion=1.1.0 /DAppBuild=11 /DOutDir=<输出目录> [ /DZhLang=<中文语言包> ]
#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#ifndef AppBuild
  #define AppBuild "0"
#endif
#ifndef SrcDir
  #define SrcDir "..\..\client\build\windows\x64\runner\Release"
#endif
#ifndef OutDir
  #define OutDir "output"
#endif

#define MyAppName "Anysend"
#define MyAppExeName "anysend_client.exe"
#define MyAppURL "https://github.com/ammon666/anysend"

[Setup]
; AppId 固定，升级/卸载时始终识别同一产品
AppId={{7E1B7D4E-2F33-4E6C-9C21-5A6D3C1F8B70}
AppName={#MyAppName}
AppVersion={#AppVersion}
AppVerName={#MyAppName} {#AppVersion}+{#AppBuild}
AppPublisher=ammon666
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}/issues
AppUpdatesURL={#MyAppURL}/releases
DefaultDirName={localappdata}\Programs\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
DisableFinishedPage=yes
; 关键：per-user 安装，不弹 UAC；若用户显式要求全部用户安装才提权
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputDir={#OutDir}
OutputBaseFilename=anysend-setup-{#AppVersion}+{#AppBuild}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
CloseApplications=yes
RestartApplications=yes
SetupLogging=yes
UninstallDisplayName={#MyAppName}
UninstallDisplayIcon={app}\{#MyAppExeName}

[Languages]
#if defined(ZhLang)
Name: "chinesesimplified"; MessagesFile: "{#ZhLang}"
#else
Name: "english"; MessagesFile: "compiler:Default.isl"
#endif

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "{#SrcDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon
; 「发送到」目录同样做成二级子菜单（与应用内注册保持一致）
Name: "{sendto}\Anysend\发送给自己"; Filename: "{app}\{#MyAppExeName}"; Parameters: "--send-self ""%1"""
Name: "{sendto}\Anysend\发送给…"; Filename: "{app}\{#MyAppExeName}"; Parameters: "--send-pick ""%1"""

[Run]
; 安装结束即自动拉起新版本（/SILENT 静默升级同样执行，保证替换后无缝重启）
Filename: "{app}\{#MyAppExeName}"; Flags: nowait

[Registry]
; 开机自启由应用自己写当前用户 Run 项（HKCU...\Run\Anysend，值里带 --silent）。
; 安装器不创建该项，只在卸载时删除，避免留下指向已卸载 exe 的失效启动项。
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "Anysend"; Flags: dontcreatekey uninsdeletevalue

[Registry]
; 按微软 ExtendedSubCommandsKey 结构注册静态级联菜单（HKCU，无需管理员权限）。
; 迁移/清理此前错误的直接子键及单层命令，防止新旧菜单重复出现。
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\SendSelf"; ValueType: none; Flags: deletekey
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\SendPick"; ValueType: none; Flags: deletekey
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\command"; ValueType: none; Flags: deletekey
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend"; ValueType: none; ValueName: ""; Flags: deletevalue
; 父级以 MUIVerb 显示名称；ExtendedSubCommandsKey\Shell 下定义两个 verb。
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend"; ValueType: string; ValueName: "MUIVerb"; ValueData: "发送到 Anysend"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\{#MyAppExeName}"",0"
; 父键必须写入同名 REG_SZ 值指向子命令树，否则 Explorer 无法展开二级菜单，点击会报“没有关联应用”。
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend"; ValueType: string; ValueName: "ExtendedSubCommandsKey"; ValueData: "*\shell\Anysend\ExtendedSubCommandsKey"
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\ExtendedSubCommandsKey\Shell\SendSelf"; ValueType: string; ValueName: "MUIVerb"; ValueData: "发送给自己"
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\ExtendedSubCommandsKey\Shell\SendSelf"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\{#MyAppExeName}"",0"
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\ExtendedSubCommandsKey\Shell\SendSelf\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#MyAppExeName}"" --send-self ""%1"""
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\ExtendedSubCommandsKey\Shell\SendPick"; ValueType: string; ValueName: "MUIVerb"; ValueData: "发送给…"
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\ExtendedSubCommandsKey\Shell\SendPick"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\{#MyAppExeName}"",0"
Root: HKCU; Subkey: "Software\Classes\*\shell\Anysend\ExtendedSubCommandsKey\Shell\SendPick\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#MyAppExeName}"" --send-pick ""%1"""

[UninstallDelete]
Type: filesandordirs; Name: "{app}\data"

[Code]
// 已有同名放行规则时不再重复添加（避免每次交互式升级都弹 UAC）
function FirewallNeedsAdd: Boolean;
var
  R: Integer;
begin
  Exec(ExpandConstant('{sys}\netsh.exe'),
    'advfirewall firewall show rule name="AnysendLAN"', '', SW_HIDE,
    ewWaitUntilTerminated, R);
  Result := R <> 0;
end;

// 安装完成后默认放行防火墙（弹一次 UAC；静默升级跳过——
// 规则按 exe 路径持久生效，路径固定，无需重复添加；应用内按钮可兜底）
procedure CurStepChanged(CurStep: TSetupStep);
var
  R: Integer;
begin
  if CurStep = ssPostInstall then
  begin
    if (not WizardSilent) and FirewallNeedsAdd then
    begin
      try
        ShellExec('runas', ExpandConstant('{sys}\netsh.exe'),
          'advfirewall firewall add rule name="AnysendLAN" dir=in action=allow program="' +
          ExpandConstant('{app}\{#MyAppExeName}') + '" enable=yes profile=any',
          '', SW_HIDE, ewWaitUntilTerminated, R);
      except
        // 用户取消 UAC：跳过，应用内「防火墙放行」按钮可兜底
      end;
    end;
  end;
end;

// 卸载时清理防火墙放行规则（弹一次 UAC，用户取消则跳过不阻塞卸载）
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  R: Integer;
begin
  if CurUninstallStep = usUninstall then
  begin
    try
      ShellExec('runas', ExpandConstant('{sys}\netsh.exe'),
        'advfirewall firewall delete rule name="AnysendLAN" dir=in', '',
        SW_HIDE, ewWaitUntilTerminated, R);
    except
      // 用户拒绝 UAC：继续卸载，规则留待手动清理
    end;
  end;
end;
