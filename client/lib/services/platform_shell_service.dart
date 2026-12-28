// ignore_for_file: deprecated_member_use
import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart' as ffi_alloc;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:local_notifier/local_notifier.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/legacy.dart' as tray;
import 'package:window_manager/legacy.dart' as wm;

/// Android 前台保活服务的后台 isolate 入口。
@pragma('vm:entry-point')
void anysendForegroundTaskCallback() {
  FlutterForegroundTask.setTaskHandler(_AnysendKeepAliveHandler());
}

class _AnysendKeepAliveHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

/// 平台系统集成（Phase 2）：
///
/// * Windows：系统托盘（最小化到托盘/右键菜单）、原生 Toast 通知、开机自启（HKCU Run 注册表）；
/// * Android：系统分享接收（分享到 Anysend）、系统通知、前台保活服务。
///
/// 所有能力都在“支持时生效、失败时降级”的包络里，不会因为托盘/通知不可用而阻断主流程。
/// Win32 FLASHWINFO，用于任务栏图标闪烁（QQ 式提醒）。
final class _Flashwinfo extends ffi.Struct {
  @ffi.Uint32()
  external int cbSize;

  external ffi.Pointer<ffi.Void> hwnd;

  @ffi.Uint32()
  external int dwFlags;

  @ffi.Uint32()
  external int uCount;

  @ffi.Uint32()
  external int dwTimeout;
}

final ffi.DynamicLibrary _user32 = ffi.DynamicLibrary.open('user32.dll');

final int Function(ffi.Pointer<_Flashwinfo>) _flashWindowEx = _user32
    .lookupFunction<
      ffi.Int32 Function(ffi.Pointer<_Flashwinfo>),
      int Function(ffi.Pointer<_Flashwinfo>)
    >('FlashWindowEx');

final int Function(ffi.Pointer<ffi_alloc.Utf16>, ffi.Pointer<ffi_alloc.Utf16>)
_findWindowW = _user32.lookupFunction<
  ffi.IntPtr Function(ffi.Pointer<ffi_alloc.Utf16>, ffi.Pointer<ffi_alloc.Utf16>),
  int Function(ffi.Pointer<ffi_alloc.Utf16>, ffi.Pointer<ffi_alloc.Utf16>)
>('FindWindowW');

class PlatformShellService with tray.TrayListener, wm.WindowListener {
  PlatformShellService._();
  static final PlatformShellService instance = PlatformShellService._();

  static const String _runKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String _runValue = 'Anysend';
  static const String _kMinimizeToTray = 'shell_minimize_to_tray';
  static const String _kDesktopToast = 'shell_desktop_toast';
  static const String _kAutoStart = 'shell_autostart';
  static const String _kAndroidKeepAlive = 'shell_android_keepalive';

  /// 外部文件（拖拽/分享/资源管理器打开）进来时的回调，由 controller 接管入队发送。
  void Function(List<String> paths)? onIncomingFiles;

  /// 外部文本（如浏览器分享网址）进来时的回调，由 controller 接管入队发送。
  void Function(String text)? onIncomingText;

  bool _initialized = false;
  bool _quitting = false;
  bool _trayReady = false;
  bool _androidNotificationsReady = false;
  int _notifyId = 1000;

  bool minimizeToTray = true;
  bool desktopToastEnabled = true;
  bool autoStartEnabled = false;
  bool androidKeepAlive = false;

  StreamSubscription<List<SharedMediaFile>>? _shareSub;
  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  bool get _isDesktopWindows => !kIsWeb && Platform.isWindows;
  bool get _isAndroid => !kIsWeb && Platform.isAndroid;

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      minimizeToTray = prefs.getBool(_kMinimizeToTray) ?? true;
      desktopToastEnabled = prefs.getBool(_kDesktopToast) ?? true;
      autoStartEnabled = prefs.getBool(_kAutoStart) ?? false;
      androidKeepAlive = prefs.getBool(_kAndroidKeepAlive) ?? false;
    } catch (_) {}

    if (_isDesktopWindows) {
      await _initWindows();
    } else if (_isAndroid) {
      await _initAndroid();
    }
  }

  // ---------------------------------------------------------------------------
  // Windows
  // ---------------------------------------------------------------------------

  Future<void> _initWindows() async {
    try {
      await wm.windowManager.ensureInitialized();
      const options = wm.WindowOptions(
        size: ui.Size(1080, 720),
        minimumSize: ui.Size(920, 600),
        center: true,
        title: 'Anysend',
      );
      wm.windowManager.addListener(this);
      await wm.windowManager.waitUntilReadyToShow(options, () async {
        await wm.windowManager.setPreventClose(true);
        await wm.windowManager.show();
        await wm.windowManager.focus();
      });
    } catch (e) {
      debugPrint('window init failed: $e');
    }

    try {
      tray.trayManager.addListener(this);
      await tray.trayManager.setIcon('assets/tray_icon.ico');
      await tray.trayManager.setToolTip('Anysend');
      await tray.trayManager.setContextMenu(
        tray.Menu(
          items: [
            tray.MenuItem(key: 'show', label: '显示主窗口'),
            tray.MenuItem(key: 'exit', label: '退出 Anysend'),
          ],
        ),
      );
      _trayReady = true;
    } catch (e) {
      debugPrint('tray init failed: $e');
    }

    try {
      await localNotifier.setup(appName: 'Anysend');
    } catch (e) {
      debugPrint('notifier init failed: $e');
    }

    try {
      autoStartEnabled = await isAutoStartEnabled();
    } catch (_) {}
  }

  @override
  void onTrayIconMouseDown() {
    showMainWindow();
  }

  @override
  void onTrayMenuItemClick(tray.MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        showMainWindow();
        break;
      case 'exit':
        quitApp();
        break;
    }
  }

  @override
  void onWindowClose() async {
    if (_quitting || !_isDesktopWindows) return;
    if (!minimizeToTray) {
      await quitApp();
      return;
    }
    try {
      await wm.windowManager.hide();
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // 未读提醒：任务栏闪烁 + 托盘角标（Windows）
  // ---------------------------------------------------------------------------

  static const int _flashwAll = 0x3;
  static const int _flashwTimerNoFg = 0xC;

  int unreadCount = 0;
  bool _isWindowFocused = false;
  bool _badgeActive = false;

  @override
  void onWindowFocus() {
    _isWindowFocused = true;
    _clearUnread();
  }

  @override
  void onWindowBlur() {
    _isWindowFocused = false;
  }

  /// 收到新消息时调用：窗口不在前台则任务栏闪烁并叠加托盘未读角标。
  void notifyIncomingUnread() {
    if (!_isDesktopWindows) return;
    if (_isWindowFocused) return;
    unreadCount++;
    _flashTaskbar();
    unawaited(_updateTrayBadge());
  }

  void _clearUnread() {
    if (!_isDesktopWindows) return;
    if (unreadCount == 0 && !_badgeActive) return;
    unreadCount = 0;
    _badgeActive = false;
    _stopTaskbarFlash();
    unawaited(_updateTrayBadge());
  }

  int _findMainWindow() {
    final name = 'Anysend'.toNativeUtf16();
    final cls = ffi.Pointer<ffi_alloc.Utf16>.fromAddress(0);
    try {
      return _findWindowW(cls, name);
    } finally {
      ffi_alloc.malloc.free(name);
    }
  }

  void _flashTaskbar() {
    try {
      final hwnd = _findMainWindow();
      if (hwnd == 0) return;
      final info = ffi_alloc.calloc<_Flashwinfo>();
      info.ref.cbSize = ffi.sizeOf<_Flashwinfo>();
      info.ref.hwnd = ffi.Pointer<ffi.Void>.fromAddress(hwnd);
      info.ref.dwFlags = _flashwAll | _flashwTimerNoFg;
      info.ref.uCount = 0;
      info.ref.dwTimeout = 0;
      _flashWindowEx(info);
      ffi_alloc.calloc.free(info);
    } catch (_) {}
  }

  void _stopTaskbarFlash() {
    try {
      final hwnd = _findMainWindow();
      if (hwnd == 0) return;
      final info = ffi_alloc.calloc<_Flashwinfo>();
      info.ref.cbSize = ffi.sizeOf<_Flashwinfo>();
      info.ref.hwnd = ffi.Pointer<ffi.Void>.fromAddress(hwnd);
      info.ref.dwFlags = 0; // FLASHW_STOP
      info.ref.uCount = 0;
      info.ref.dwTimeout = 0;
      _flashWindowEx(info);
      ffi_alloc.calloc.free(info);
    } catch (_) {}
  }

  Future<void> _updateTrayBadge() async {
    if (!_isDesktopWindows || !_trayReady) return;
    try {
      if (unreadCount <= 0) {
        await tray.trayManager.setIcon('assets/tray_icon.ico');
        await tray.trayManager.setToolTip('Anysend');
        return;
      }
      _badgeActive = true;
      final bytes = await _renderTrayBadgePng(unreadCount);
      if (bytes == null) return;
      final tmp = await getTemporaryDirectory();
      final f = File(p.join(tmp.path, 'anysend_tray_badge.png'));
      await f.writeAsBytes(bytes, flush: true);
      await tray.trayManager.setIcon(f.path);
      await tray.trayManager.setToolTip('Anysend ($unreadCount 条未读)');
    } catch (e) {
      debugPrint('tray badge update failed: $e');
    }
  }

  Future<Uint8List?> _renderTrayBadgePng(int count) async {
    const side = 64.0;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder, ui.Rect.fromLTWH(0, 0, side, side));
    canvas.drawCircle(
      const ui.Offset(side / 2, side / 2),
      side / 2 - 1,
      ui.Paint()..color = const ui.Color(0xFF2563EB),
    );
    final label = count > 99 ? '99+' : '$count';
    final fontSize = label.length > 2
        ? 20.0
        : (label.length > 1 ? 26.0 : 30.0);
    final builder = ui.ParagraphBuilder(
          ui.ParagraphStyle(textAlign: ui.TextAlign.center, fontSize: fontSize),
        )
      ..pushStyle(
        ui.TextStyle(color: const ui.Color(0xFFFFFFFF), fontSize: fontSize),
      )
      ..addText(label);
    final paragraph = builder.build();
    paragraph.layout(const ui.ParagraphConstraints(width: side));
    canvas.drawParagraph(paragraph, ui.Offset(0, (side - paragraph.height) / 2));
    final picture = recorder.endRecording();
    final img = await picture.toImage(64, 64);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List();
  }

  Future<void> showMainWindow() async {
    if (!_isDesktopWindows) return;
    try {
      if (!await wm.windowManager.isVisible()) {
        await wm.windowManager.show();
      }
      await wm.windowManager.focus();
    } catch (_) {}
  }

  Future<void> quitApp() async {
    _quitting = true;
    try {
      if (_trayReady) await tray.trayManager.destroy();
    } catch (_) {}
    try {
      await wm.windowManager.destroy();
    } catch (_) {}
    exit(0);
  }

  Future<void> setMinimizeToTray(bool value) async {
    minimizeToTray = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kMinimizeToTray, value);
  }

  Future<void> setDesktopToastEnabled(bool value) async {
    desktopToastEnabled = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kDesktopToast, value);
  }

  /// 开机自启：写当前用户的 HKCU Run 注册表项（无需管理员权限）。
  Future<bool> isAutoStartEnabled() async {
    if (!_isDesktopWindows) return false;
    try {
      final r = await Process.run('reg', ['query', _runKey, '/v', _runValue]);
      autoStartEnabled = r.exitCode == 0;
      return autoStartEnabled;
    } catch (_) {
      return autoStartEnabled;
    }
  }

  Future<bool> setAutoStartEnabled(bool value) async {
    if (!_isDesktopWindows) return false;
    try {
      ProcessResult r;
      if (value) {
        r = await Process.run('reg', [
          'add',
          _runKey,
          '/v',
          _runValue,
          '/t',
          'REG_SZ',
          '/d',
          '"${Platform.resolvedExecutable}"',
          '/f',
        ]);
      } else {
        r = await Process.run('reg', [
          'delete',
          _runKey,
          '/v',
          _runValue,
          '/f',
        ]);
      }
      if (r.exitCode == 0 || !value) {
        autoStartEnabled = value;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_kAutoStart, value);
        return true;
      }
    } catch (_) {}
    return false;
  }

  // ---------------------------------------------------------------------------
  // Android
  // ---------------------------------------------------------------------------

  Future<void> _initAndroid() async {
    try {
      await _localNotifications.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        ),
      );
      await _localNotifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
      _androidNotificationsReady = true;
    } catch (e) {
      debugPrint('android notification init failed: $e');
    }

    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'anysend_keepalive',
        channelName: 'Anysend 后台保活',
        channelDescription: '保持 WebSocket 在线，及时接收消息',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(60000),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );

    try {
      androidKeepAlive = await FlutterForegroundTask.isRunningService;
      if (androidKeepAlive) {
        // 已经开启过，确保任务 isolate 已注册。
        await FlutterForegroundTask.startService(
          serviceId: 4201,
          serviceTypes: const [ForegroundServiceTypes.remoteMessaging],
          notificationTitle: 'Anysend 运行中',
          notificationText: '保持后台在线，及时接收消息',
          callback: anysendForegroundTaskCallback,
        );
      }
    } catch (_) {}

    _listenSharing();
  }

  /// 接收系统「分享到 Anysend」的文件（图片/视频/任意文件）。
  Future<void> _listenSharing() async {
    try {
      final initial = await ReceiveSharingIntent.instance.getInitialMedia();
      _handleShared(initial);
      _shareSub = ReceiveSharingIntent.instance.getMediaStream().listen(
        _handleShared,
        onError: (_) {},
      );
    } catch (e) {
      debugPrint('share intent init failed: $e');
    }
  }

  void _handleShared(List<SharedMediaFile> items) {
    if (items.isEmpty) return;
    final paths = <String>[];
    for (final it in items) {
      if (it.type == SharedMediaType.text) {
        // 浏览器/应用分享的纯文本（如网址）：交给文本发送流程
        final text = it.path.trim();
        if (text.isNotEmpty) onIncomingText?.call(text);
        continue;
      }
      try {
        if (File(it.path).existsSync()) paths.add(it.path);
      } catch (_) {}
    }
    if (paths.isNotEmpty) {
      onIncomingFiles?.call(paths);
    }
    ReceiveSharingIntent.instance.reset();
  }

  Future<bool> setAndroidKeepAlive(bool value) async {
    if (!_isAndroid) return false;
    try {
      if (value) {
        final result = await FlutterForegroundTask.startService(
          serviceId: 4201,
          serviceTypes: const [ForegroundServiceTypes.remoteMessaging],
          notificationTitle: 'Anysend 运行中',
          notificationText: '保持后台在线，及时接收消息',
          callback: anysendForegroundTaskCallback,
        );
        if (result is ServiceRequestFailure) {
          debugPrint('foreground start failed: ${result.error}');
          return false;
        }
      } else {
        await FlutterForegroundTask.stopService();
      }
      androidKeepAlive = value;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kAndroidKeepAlive, value);
      return true;
    } catch (e) {
      debugPrint('foreground toggle failed: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // 通知
  // ---------------------------------------------------------------------------

  /// 新消息到达时的系统通知：Windows 用原生 Toast，Android 用系统通知。
  Future<void> showIncomingNotification({
    required String title,
    required String body,
  }) async {
    if (body.isEmpty) return;
    if (_isDesktopWindows) {
      if (!desktopToastEnabled) return;
      try {
        final n = LocalNotification(title: title, body: body);
        await n.show();
      } catch (_) {}
      return;
    }
    if (_isAndroid) {
      if (!_androidNotificationsReady) return;
      try {
        await _localNotifications.show(
          id: _notifyId++,
          title: title,
          body: body,
          notificationDetails: const NotificationDetails(
            android: AndroidNotificationDetails(
              'anysend_messages',
              'Anysend 新消息',
              channelDescription: '收到新消息时的系统通知',
              importance: Importance.high,
              priority: Priority.high,
            ),
          ),
        );
      } catch (_) {}
    }
  }

  Future<void> dispose() async {
    await _shareSub?.cancel();
    try {
      if (_isDesktopWindows) {
        tray.trayManager.removeListener(this);
        wm.windowManager.removeListener(this);
      }
    } catch (_) {}
  }
}
