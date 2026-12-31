import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:path/path.dart' as p;

/// Windows 集成：右键菜单（二级子菜单「发送给自己 / 发送给…」）、「发送到」子菜单，
/// 以及单实例文件转发 IPC（把外部分享的第二实例参数转交给已运行实例）。
class WindowsIntegrationService {
  static const int ipcPort = 53319;

  /// 命令行模式标记（右键子菜单与「发送到」快捷方式都用它区分行为）
  static const String argSelf = '--send-self';
  static const String argPick = '--send-pick';

  /// Windows 官方 ExtendedSubCommandsKey 静态级联菜单注册路径（当前用户，无需管理员权限）。
  static const String _regParent = r'HKCU\Software\Classes\*\shell\Anysend';
  static const String _regExtended = '$_regParent\\ExtendedSubCommandsKey';
  static const String _regShell = '$_regExtended\\Shell';
  static const String _regSelf = '$_regShell\\SendSelf';
  static const String _regSelfCmd = '$_regSelf\\command';
  static const String _regPick = '$_regShell\\SendPick';
  static const String _regPickCmd = '$_regPick\\command';

  /// 父键上必须写入的 REG_SZ 值（相对 HKCR 的路径），指向静态子命令树。
  /// 只建 ExtendedSubCommandsKey 子键而不写这个值时，Explorer 不会展开二级菜单，
  /// 点击父项会被当作无命令，弹出“该文件没有与之关联的应用…”。
  static const String _regExtendedTarget =
      r'*\shell\Anysend\ExtendedSubCommandsKey';

  /// 旧版错误级联结构：子项直接挂在父项下，及更早的单层命令。
  static const String _regLegacySelf = '$_regParent\\SendSelf';
  static const String _regLegacyPick = '$_regParent\\SendPick';
  static const String _regLegacyCmd = '$_regParent\\command';

  HttpServer? _ipcServer;

  /// 若已有实例在运行，把文件路径与发送模式转发过去并返回 true
  static Future<bool> forwardFilesToRunningInstance(
    List<String> paths, {
    String mode = 'pick',
  }) async {
    if (!Platform.isWindows || paths.isEmpty) return false;
    try {
      final resp = await http
          .post(
            Uri.parse('http://127.0.0.1:$ipcPort/ipc/send-files'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'paths': paths, 'mode': mode}),
          )
          .timeout(const Duration(milliseconds: 800));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// 回调：文件路径列表 + 发送模式（self = 直接发给自己其它设备）
  Future<void> startIpcServer(
    void Function(List<String> paths, String mode) onFilesReceived,
  ) async {
    if (!Platform.isWindows) return;
    await stop();
    try {
      _ipcServer = await HttpServer.bind(InternetAddress.loopbackIPv4, ipcPort);
      _ipcServer!.listen((req) async {
        try {
          if (req.method == 'POST' && req.uri.path == '/ipc/send-files') {
            final body = await utf8.decoder.bind(req).join();
            final j = jsonDecode(body) as Map<String, dynamic>;
            final paths = (j['paths'] as List<dynamic>? ?? const [])
                .map((e) => e.toString())
                .where((p) => File(p).existsSync())
                .toList();
            final mode = (j['mode'] as String?) ?? 'pick';
            if (paths.isNotEmpty) {
              onFilesReceived(paths, mode);
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.write('{"ok":true}');
          } else {
            req.response.statusCode = HttpStatus.notFound;
          }
        } catch (_) {
          req.response.statusCode = HttpStatus.internalServerError;
        }
        await req.response.close();
      });
    } catch (_) {
      // 端口被占用时忽略
    }
  }

  Future<void> stop() async {
    await _ipcServer?.close(force: true);
    _ipcServer = null;
  }

  /// 局域网直连防火墙放行规则名（ASCII，避免编码问题）
  static const String _fwRuleName = 'AnysendLAN';

  /// 检测是否已添加 Anysend 入站放行规则（局域网直连必需）
  static Future<bool> hasLanFirewallRule() async {
    if (!Platform.isWindows) return false;
    try {
      final res = await Process.run('netsh', [
        'advfirewall',
        'firewall',
        'show',
        'rule',
        'name=$_fwRuleName',
      ]);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// 修复开始菜单/桌面上指向旧安装位置的 Anysend 快捷方式。
  /// 快捷方式指向已删除的旧 exe（如 Downloads 里解压后删掉的目录）时，
  /// Windows 任务栏按钮的图标解析断链，显示成白色空块。
  /// 启动时自愈：把名字含 Anysend、目标失效或指向旧 anysend_client.exe
  /// 的快捷方式改写到当前安装位置。
  static Future<void> fixStaleShortcuts() async {
    if (!Platform.isWindows) return;
    final exe = Platform.resolvedExecutable.replaceAll('"', '');
    final exeDir = p.dirname(exe);
    final dirs = <String>[
      if (Platform.environment['APPDATA'] != null)
        p.join(Platform.environment['APPDATA']!, r'Microsoft\Windows\Start Menu\Programs'),
      if (Platform.environment['USERPROFILE'] != null)
        p.join(Platform.environment['USERPROFILE']!, 'Desktop'),
    ];
    final ps = [
      "\$dirs = @(${dirs.map((d) => "'${d.replaceAll("'", "''")}'").join(',')})",
      "foreach (\$d in \$dirs) { if (Test-Path \$d) { \$list += \$d } }",
      "\$wsh = New-Object -ComObject WScript.Shell",
      "\$exe = '${exe.replaceAll("'", "''")}'",
      "\$exeDir = '${exeDir.replaceAll("'", "''")}'",
      "\$fixed = 0",
      "foreach (\$d in \$list) {",
      "  Get-ChildItem \$d -Recurse -Filter *.lnk -ErrorAction SilentlyContinue | Where-Object { \$_.BaseName -like '*Anysend*' } | ForEach-Object {",
      "    try {",
      "      \$s = \$wsh.CreateShortcut(\$_.FullName)",
      "      \$t = \$s.TargetPath",
      "      if (\$t -and \$t -ne \$exe) {",
      "        \$tExists = Test-Path \$t",
      "        \$tName = [System.IO.Path]::GetFileName(\$t).ToLower()",
      "        if (-not \$tExists -or \$tName -eq 'anysend_client.exe') {",
      "          \$s.TargetPath = \$exe",
      "          \$s.IconLocation = \$exe + ',0'",
      "          \$s.WorkingDirectory = \$exeDir",
      "          \$s.Save()",
      "          \$fixed++",
      "        }",
      "      }",
      "    } catch {}",
      "  }",
      "}",
      "Write-Output \$fixed",
    ].join("; ");
    try {
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        ps,
      ]);
      debugPrint('fixStaleShortcuts fixed=${(res.stdout as String).trim()}');
    } catch (e) {
      debugPrint('fixStaleShortcuts failed: \$e');
    }
  }

  /// 添加入站放行规则（安装器已默认注册，此为兜底入口）。
  /// 弹 UAC 提权执行 netsh（用户点「是」一次即可，规则永久生效）。
  static Future<bool> addLanFirewallRule() async {
    if (!Platform.isWindows) return false;
    final exe = Platform.resolvedExecutable.replaceAll('"', '');
    try {
      // Start-Process 直接拉起 netsh 并用参数数组传参，绕开 cmd 二次引号解析；
      // 旧实现走 cmd /c 单字符串，引号被吃掉导致 netsh 静默失败、UAC 也不弹。
      final exeEsc = exe.replaceAll("'", "''");
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        "Start-Process netsh -ArgumentList @('advfirewall','firewall','add','rule',"
        "'name=$_fwRuleName','dir=in','action=allow',"
        "'program=$exeEsc','enable=yes','profile=any') "
        '-Verb RunAs -Wait',
      ]);
      if (res.exitCode != 0) return false;
      // Start-Process -Wait 只等 cmd 拉起，netsh 写规则是异步的，稍候复查
      await Future<void>.delayed(const Duration(milliseconds: 800));
      return await hasLanFirewallRule();
    } catch (_) {
      return false;
    }
  }

  /// 注册表中必须存在的键/值。逐项验证，旧错误结构或半成品不会被显示为“已注册”。
  @visibleForTesting
  static List<List<String>> requiredContextMenuRegistryQueries() => [
    ['query', _regParent, '/v', 'MUIVerb'],
    ['query', _regParent, '/v', 'Icon'],
    ['query', _regParent, '/v', 'ExtendedSubCommandsKey'],
    ['query', _regExtended],
    ['query', _regShell],
    ['query', _regSelf, '/v', 'MUIVerb'],
    ['query', _regSelf, '/v', 'Icon'],
    ['query', _regSelfCmd, '/ve'],
    ['query', _regPick, '/v', 'MUIVerb'],
    ['query', _regPick, '/v', 'Icon'],
    ['query', _regPickCmd, '/ve'],
  ];

  @visibleForTesting
  static List<List<String>> obsoleteContextMenuRegistryQueries() => [
    ['query', _regParent, '/ve'],
    ['query', _regLegacySelf],
    ['query', _regLegacyPick],
    ['query', _regLegacyCmd],
  ];

  /// 生成可直接传给 reg.exe 的操作序列。保留 argv 传参，路径含空格/撇号时不经 cmd 解析。
  @visibleForTesting
  static List<List<String>> contextMenuRegistryCommands(String exe) {
    final icon = '"$exe",0';
    final commands = <List<String>>[
      // 先迁移清理旧的错误菜单，避免 Explorer 同时显示两套子命令。
      ['delete', _regLegacySelf, '/f'],
      ['delete', _regLegacyPick, '/f'],
      ['delete', _regLegacyCmd, '/f'],
      ['delete', _regParent, '/ve', '/f'],
      // 父级用 MUIVerb 命名；ExtendedSubCommandsKey\Shell 下才定义静态子命令。
      [
        'add',
        _regParent,
        '/v',
        'MUIVerb',
        '/t',
        'REG_SZ',
        '/d',
        '发送到 Anysend',
        '/f',
      ],
      ['add', _regParent, '/v', 'Icon', '/t', 'REG_SZ', '/d', icon, '/f'],
      [
        'add',
        _regParent,
        '/v',
        'ExtendedSubCommandsKey',
        '/t',
        'REG_SZ',
        '/d',
        _regExtendedTarget,
        '/f',
      ],
      ['add', _regSelf, '/v', 'MUIVerb', '/t', 'REG_SZ', '/d', '发送给自己', '/f'],
      ['add', _regSelf, '/v', 'Icon', '/t', 'REG_SZ', '/d', icon, '/f'],
      [
        'add',
        _regSelfCmd,
        '/ve',
        '/t',
        'REG_SZ',
        '/d',
        '"$exe" $argSelf "%1"',
        '/f',
      ],
      ['add', _regPick, '/v', 'MUIVerb', '/t', 'REG_SZ', '/d', '发送给…', '/f'],
      ['add', _regPick, '/v', 'Icon', '/t', 'REG_SZ', '/d', icon, '/f'],
      [
        'add',
        _regPickCmd,
        '/ve',
        '/t',
        'REG_SZ',
        '/d',
        '"$exe" $argPick "%1"',
        '/f',
      ],
    ];
    return commands.map(List<String>.unmodifiable).toList(growable: false);
  }

  static Future<bool> isRegistered() async {
    if (!Platform.isWindows) return false;
    for (final args in requiredContextMenuRegistryQueries()) {
      final res = await Process.run('reg', args);
      if (res.exitCode != 0) return false;
    }
    for (final args in obsoleteContextMenuRegistryQueries()) {
      final res = await Process.run('reg', args);
      if (res.exitCode == 0) return false;
    }
    return true;
  }

  /// 旧版菜单缺少 ExtendedSubCommandsKey 值：仅当父键仍存在（用户没有主动移除菜单）
  /// 且结构校验不通过时自动重写，修复升级后残留的错误注册表。
  static Future<void> repairContextMenuIfNeeded() async {
    if (!Platform.isWindows) return;
    final parent = await Process.run('reg', ['query', _regParent]);
    if (parent.exitCode != 0) return;
    if (await isRegistered()) return;
    await registerContextMenu();
  }

  static Future<void> _reg(List<String> args) async {
    await Process.run('reg', args);
  }

  /// 注册右键菜单（当前用户 HKCU + SendTo 目录，无需管理员权限）
  static Future<void> registerContextMenu() async {
    if (!Platform.isWindows) return;
    final exe = Platform.resolvedExecutable;

    for (final args in contextMenuRegistryCommands(exe)) {
      await _reg(args);
    }

    // 4) 「发送到」目录同样做成二级：SendTo\Anysend\ 下放两个快捷方式
    final escapedExe = exe.replaceAll("'", "''");
    const psTemplate = r'''
$ws = New-Object -ComObject WScript.Shell
$sendTo = [Environment]::GetFolderPath('SendTo')
$dir = Join-Path $sendTo 'Anysend'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$old = Join-Path $sendTo 'Anysend.lnk'
if (Test-Path $old) { Remove-Item $old -Force }
function New-Lnk([string]$name, [string]$target, [string]$arg) {
  $lnk = Join-Path $dir ($name + '.lnk')
  $sc = $ws.CreateShortcut($lnk)
  $sc.TargetPath = $target
  $sc.Arguments = $arg
  $sc.IconLocation = $target + ',0'
  $sc.Save()
}
New-Lnk '发送给自己' '__EXE__' '--send-self'
New-Lnk '发送给…' '__EXE__' '--send-pick'
''';
    final psScript = psTemplate.replaceAll('__EXE__', escapedExe);
    await Process.run('powershell', [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-Command',
      psScript,
    ]);
  }

  static Future<void> unregisterContextMenu() async {
    if (!Platform.isWindows) return;
    await _reg(['delete', _regParent, '/f']);
    const psScript = r'''
$sendTo = [Environment]::GetFolderPath('SendTo')
$dir = Join-Path $sendTo 'Anysend'
if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
$old = Join-Path $sendTo 'Anysend.lnk'
if (Test-Path $old) { Remove-Item $old -Force }
''';
    await Process.run('powershell', [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-Command',
      psScript,
    ]);
  }
}
