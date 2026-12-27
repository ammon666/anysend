import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;

/// Windows 右键菜单（"使用 Anysend 发送" & "发送到 -> Anysend"）与单实例文件转发 IPC
class WindowsIntegrationService {
  static const int ipcPort = 53319;
  static const String _regKey = r'HKCU\Software\Classes\*\shell\Anysend';
  static const String _regCmdKey = r'HKCU\Software\Classes\*\shell\Anysend\command';

  HttpServer? _ipcServer;

  /// 若已有实例在运行，将文件路径转发过去并返回 true
  static Future<bool> forwardFilesToRunningInstance(List<String> paths) async {
    if (!Platform.isWindows || paths.isEmpty) return false;
    try {
      final resp = await http
          .post(
            Uri.parse('http://127.0.0.1:$ipcPort/ipc/send-files'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'paths': paths}),
          )
          .timeout(const Duration(milliseconds: 800));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<void> startIpcServer(
    void Function(List<String> paths) onFilesReceived,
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
            if (paths.isNotEmpty) {
              onFilesReceived(paths);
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
      // 端口已被占用时忽略
    }
  }

  Future<void> stop() async {
    await _ipcServer?.close(force: true);
    _ipcServer = null;
  }

  static Future<bool> isRegistered() async {
    if (!Platform.isWindows) return false;
    final res = await Process.run('reg', ['query', _regKey]);
    return res.exitCode == 0;
  }

  /// 注册 Windows 右键菜单（无需管理员权限，写入当前用户 HKCU 与 SendTo 目录）
  static Future<void> registerContextMenu() async {
    if (!Platform.isWindows) return;
    final exe = Platform.resolvedExecutable;

    // 1. 注册 HKCU 文件右键菜单: "使用 Anysend 发送"
    await Process.run('reg', [
      'add',
      _regKey,
      '/ve',
      '/t',
      'REG_SZ',
      '/d',
      '使用 Anysend 发送',
      '/f',
    ]);
    await Process.run('reg', [
      'add',
      _regKey,
      '/v',
      'Icon',
      '/t',
      'REG_SZ',
      '/d',
      '"$exe",0',
      '/f',
    ]);
    await Process.run('reg', [
      'add',
      _regCmdKey,
      '/ve',
      '/t',
      'REG_SZ',
      '/d',
      '"$exe" "%1"',
      '/f',
    ]);

    // 2. 创建 "发送到 -> Anysend.lnk" 快捷方式
    final escapedExe = exe.replaceAll("'", "''");
    final psScript = '''
\$ws = New-Object -ComObject WScript.Shell
\$sendTo = [Environment]::GetFolderPath('SendTo')
\$lnk = Join-Path \$sendTo 'Anysend.lnk'
\$sc = \$ws.CreateShortcut(\$lnk)
\$sc.TargetPath = '$escapedExe'
\$sc.IconLocation = '$escapedExe,0'
\$sc.Save()
''';
    await Process.run(
      'powershell',
      ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', psScript],
    );
  }

  static Future<void> unregisterContextMenu() async {
    if (!Platform.isWindows) return;
    await Process.run('reg', ['delete', _regKey, '/f']);
    const psScript = r'''
$sendTo = [Environment]::GetFolderPath('SendTo')
$lnk = Join-Path $sendTo 'Anysend.lnk'
if (Test-Path $lnk) { Remove-Item $lnk -Force }
''';
    await Process.run(
      'powershell',
      ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', psScript],
    );
  }
}
