import 'dart:io';

import 'package:flutter/material.dart';

import 'screens/home_screen.dart';
import 'screens/setup_screen.dart';
import 'services/anysend_controller.dart';
import 'widgets/update_dialog.dart';
import 'services/windows_integration_service.dart';

/// 右键菜单 / 「发送到」传进来的参数：文件路径 + 发送模式标记
List<String> _sharedPaths(List<String> args) =>
    args.where((a) => !a.startsWith('--') && File(a).existsSync()).toList();

String _sendMode(List<String> args) =>
    args.contains(WindowsIntegrationService.argSelf) ? 'self' : 'pick';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  final fileArgs = _sharedPaths(args);
  final mode = _sendMode(args);
  if (Platform.isWindows && fileArgs.isNotEmpty) {
    final forwarded =
        await WindowsIntegrationService.forwardFilesToRunningInstance(
          fileArgs,
          mode: mode,
        );
    if (forwarded) {
      exit(0);
    }
  }

  runApp(AnysendApp(initialFilePaths: fileArgs, initialSendMode: mode));
}

class AnysendApp extends StatefulWidget {
  final List<String> initialFilePaths;
  final String initialSendMode;
  const AnysendApp({
    super.key,
    this.initialFilePaths = const [],
    this.initialSendMode = 'pick',
  });

  @override
  State<AnysendApp> createState() => _AnysendAppState();
}

/// 全局导航 key：启动时的更新提醒要脱离页面树弹框
final GlobalKey<NavigatorState> rootNavKey = GlobalKey<NavigatorState>();

class _AnysendAppState extends State<AnysendApp> {
  final AnysendController _controller = AnysendController();

  @override
  void initState() {
    super.initState();
    _controller
        .init(
          initialFilePaths: widget.initialFilePaths,
          initialSendMode: widget.initialSendMode,
        )
        .whenComplete(_maybePromptUpdate);
  }

  /// 启动静默检查更新（12 小时内不重复，可跳过某版本）
  Future<void> _maybePromptUpdate() async {
    final info = await _controller.updates.checkOnStartup();
    if (info == null) return;
    final ctx = rootNavKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    await showUpdateDialog(ctx, _controller.updates);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: rootNavKey,
      title: 'Anysend',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2563EB)),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2563EB),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          if (_controller.loading) {
            return const Scaffold(
              body: Center(child: CircularProgressIndicator()),
            );
          }
          if (_controller.session == null) {
            return SetupScreen(controller: _controller);
          }
          return HomeScreen(controller: _controller);
        },
      ),
    );
  }
}
