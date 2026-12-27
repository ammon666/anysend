import 'dart:io';
import 'package:flutter/material.dart';
import 'screens/home_screen.dart';
import 'screens/setup_screen.dart';
import 'services/anysend_controller.dart';
import 'services/windows_integration_service.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  final fileArgs = args.where((a) => File(a).existsSync()).toList();
  if (Platform.isWindows && fileArgs.isNotEmpty) {
    final forwarded =
        await WindowsIntegrationService.forwardFilesToRunningInstance(fileArgs);
    if (forwarded) {
      exit(0);
    }
  }

  runApp(AnysendApp(initialFilePaths: fileArgs));
}

class AnysendApp extends StatefulWidget {
  final List<String> initialFilePaths;
  const AnysendApp({super.key, this.initialFilePaths = const []});

  @override
  State<AnysendApp> createState() => _AnysendAppState();
}

class _AnysendAppState extends State<AnysendApp> {
  final AnysendController _controller = AnysendController();

  @override
  void initState() {
    super.initState();
    _controller.init(initialFilePaths: widget.initialFilePaths);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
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
