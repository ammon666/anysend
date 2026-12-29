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

[Run]
; 安装结束即自动拉起新版本（/SILENT 静默升级同样执行，保证替换后无缝重启）
Filename: "{app}\{#MyAppExeName}"; Flags: nowait

[Registry]
; 开机自启由应用自己写当前用户 Run 项（HKCU...\Run\Anysend，值里带 --silent）。
; 安装器不创建该项，只在卸载时删除，避免留下指向已卸载 exe 的失效启动项。
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "Anysend"; Flags: dontcreatekey uninsdeletevalue

[UninstallDelete]
Type: filesandordirs; Name: "{app}\data"
