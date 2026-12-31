// ignore_for_file: deprecated_member_use
// ignore_for_file: unnecessary_override
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart' as ffi_alloc;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart'
    hide NotificationVisibility;
import 'package:local_notifier/local_notifier.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:tray_manager/legacy.dart' as tray;
import 'package:window_manager/legacy.dart' as wm;

/// 息屏推送配置键（保活 isolate 与主 isolate 共享 SharedPreferences）
const String pushEnabledKey = 'anysend_push_enabled';
const String pushServerKey = 'anysend_push_server';
const String pushTopicKey = 'anysend_push_topic';
const String pushIdsKey = 'anysend_push_ids';

/// Android 前台保活服务的后台 isolate 入口。
@pragma('vm:entry-point')
void anysendForegroundTaskCallback() {
  FlutterForegroundTask.setTaskHandler(_AnysendKeepAliveHandler());
}

/// 息屏推送：保活 isolate 里长连自建 ntfy（WebSocket），
/// 息屏 / App 被冻结 / WS 断线后仍能收到「有新消息」系统通知。
/// 正文不在推送里（推送只有提示语），回到 App 再解密拉取，无敏感泄露。
class _AnysendKeepAliveHandler extends TaskHandler {
  WebSocketChannel? _pushWs;
  bool _connecting = false;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    await _ensurePush();
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    // 保活心跳顺带做推送通道健康检查：断了重连、关了断开
    unawaited(_ensurePush());
  }

  @override
  void onReceiveData(Object data) {
    // 主 isolate 更新推送配置后立即生效，不用等下一个心跳
    unawaited(_ensurePush());
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    try {
      _pushWs?.sink.close();
    } catch (_) {}
    _pushWs = null;
  }

  Future<void> _ensurePush() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final enabled = prefs.getBool(pushEnabledKey) ?? false;
      if (!enabled) {
        try {
          await _pushWs?.sink.close();
        } catch (_) {}
        _pushWs = null;
        return;
      }
      if (_pushWs != null) return;
      if (_connecting) return;
      _connecting = true;
      try {
        final server = prefs.getString(pushServerKey) ?? '';
        final topic = prefs.getString(pushTopicKey) ?? '';
        if (server.isEmpty || topic.isEmpty) return;
        await _initIsolateNotifications();
        final base = server.trim().replaceAll(RegExp(r'/+$'), '');
        final wsBase = base.startsWith('https://')
            ? base.replaceFirst('https://', 'wss://')
            : base.replaceFirst('http://', 'ws://');
        final channel = WebSocketChannel.connect(Uri.parse('$wsBase/$topic/ws'));
        _pushWs = channel;
        await channel.ready.catchError((_) => {});
        channel.stream.listen(
          (raw) {
            if (raw is String) _handlePushEvent(raw, topic);
          },
          onError: (_) {
            _pushWs = null;
          },
          onDone: () {
            _pushWs = null;
          },
          cancelOnError: true,
        );
      } catch (_) {
        _pushWs = null;
      } finally {
        _connecting = false;
      }
    } catch (_) {}
  }

  void _handlePushEvent(String raw, String topic) {
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      // ntfy WS 事件：message / open / keepalive，只对 message 发通知
      if (j['event'] != 'message') return;
      final id = (j['id'] as String?) ?? DateTime.now().toIso8601String();
      final title = (j['title'] as String?) ?? 'Anysend';
      final body = (j['message'] as String?) ?? '有新消息';
      unawaited(_notifyPush(id, title, body));
    } catch (_) {}
  }

  Future<void> _notifyPush(String id, String title, String body) async {
    try {
      final plugin = _isolateNotifications;
      if (plugin == null) return;
      // 固定段位 id，主 isolate 回到 App 后按同一 id 集合清除
      final nid = 100000 + (id.hashCode.abs() % 90000);
      final prefs = await SharedPreferences.getInstance();
      final ids = prefs.getStringList(pushIdsKey) ?? <String>[];
      if (!ids.contains('$nid')) ids.add('$nid');
      if (ids.length > 30) ids.removeRange(0, ids.length - 30);
      await prefs.setStringList(pushIdsKey, ids);
      await plugin.show(
        id: nid,
        title: title,
        body: body,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            'anysend_messages',
            'Anysend 新消息',
            channelDescription: '收到新消息时的系统通知',
            importance: Importance.high,
            priority: Priority.high,
            // 锁屏可见 + 横幅：息屏也能看到提醒
            visibility: NotificationVisibility.public,
            category: AndroidNotificationCategory.message,
          ),
        ),
        payload: 'anysend_push',
      );
    } catch (_) {}
  }

  FlutterLocalNotificationsPlugin? _isolateNotifications;

  Future<void> _initIsolateNotifications() async {
    if (_isolateNotifications != null) return;
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
    );
    _isolateNotifications = plugin;
  }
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
_findWindowW = _user32
    .lookupFunction<
      ffi.IntPtr Function(
        ffi.Pointer<ffi_alloc.Utf16>,
        ffi.Pointer<ffi_alloc.Utf16>,
      ),
      int Function(ffi.Pointer<ffi_alloc.Utf16>, ffi.Pointer<ffi_alloc.Utf16>)
    >('FindWindowW');

final bool Function(ffi.Pointer<ffi.Void>) _isWindow = _user32
    .lookupFunction<
      ffi.Bool Function(ffi.Pointer<ffi.Void>),
      bool Function(ffi.Pointer<ffi.Void>)
    >('IsWindow');

/// Flutter Windows 运行器的窗口类名 / 初始标题（闪烁提醒按此定位句柄）
const String _flutterWindowClass = 'FLUTTER_RUNNER_WIN32_WINDOW';
const String _runnerWindowTitle = 'anysend_client';

class PlatformShellService with tray.TrayListener, wm.WindowListener {
  PlatformShellService._();
  static final PlatformShellService instance = PlatformShellService._();

  static const String _runKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String _runValue = 'Anysend';

  /// 开机自启静默参数：带上它启动时只挂托盘、不弹主窗口（runner 与 Dart 双向识别）
  static const String argSilent = '--silent';
  static const String _kMinimizeToTray = 'shell_minimize_to_tray';
  static const String _kDesktopToast = 'shell_desktop_toast';
  static const String _kAutoStart = 'shell_autostart';
  static const String _kAndroidKeepAlive = 'shell_android_keepalive';

  /// 外部文件（拖拽/分享/资源管理器打开）进来时的回调，由 controller 接管入队发送。
  void Function(List<String> paths)? onIncomingFiles;

  /// 外部文本（如浏览器分享网址）进来时的回调，由 controller 接管入队发送。
  void Function(String text)? onIncomingText;

  /// 通知点击回调：payload 携带会话 id，冷启/热启都路由到对应会话。
  void Function(String conversationId)? onNotificationTap;

  /// 托盘「退出」时先执行（断开 WS、清理通知），带超时保护。
  Future<void> Function()? onBeforeQuit;

  bool _initialized = false;
  bool _quitting = false;
  bool _trayReady = false;
  bool _androidNotificationsReady = false;
  int _notifyId = 1000;

  bool minimizeToTray = true;
  bool desktopToastEnabled = true;
  bool autoStartEnabled = false;

  /// 本次进程是否以静默方式启动（开机自启），首帧后由托盘/交互唤出窗口
  bool startSilent = false;
  bool androidKeepAlive = false;

  StreamSubscription<List<SharedMediaFile>>? _shareSub;
  final List<LocalNotification> _openNotifications = [];

  /// 会话 -> 该会话已弹出的 Android 通知 id（查看后按 id 精确清除）
  final Map<String, List<int>> _androidNotifyIds = {};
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
    // 顺序讲究：静默开机时窗口就绪握手可能滞后，托盘与通知必须先就绪，
    // 否则会出现「进程在跑，但用户既看不到窗口也找不到托盘图标」的死角。
    try {
      tray.trayManager.addListener(this);
      await tray.trayManager.setIcon('assets/tray_icon.ico');
      await tray.trayManager.setToolTip('Anysend');
      await _syncTrayMenu();
      _trayReady = true;
      unawaited(_refreshTrayVisual());
    } catch (e) {
      debugPrint('tray init failed: $e');
    }

    try {
      await localNotifier.setup(appName: 'Anysend');
    } catch (e) {
      debugPrint('notifier init failed: $e');
    }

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
        if (startSilent) {
          // 开机静默启动：只保留托盘，不弹主窗口（原生 runner 已跳过首次 Show，
          // 这里再兜一层，避免任何平台把窗口闪出来）
          try {
            await wm.windowManager.hide();
          } catch (_) {}
        } else {
          await wm.windowManager.show();
          await wm.windowManager.focus();
        }
      });
    } catch (e) {
      debugPrint('window init failed: $e');
    }

    try {
      autoStartEnabled = await isAutoStartEnabled();
      // 1.1.5 及更早写入的自启项没有 --silent，开机后会弹窗口：顺手补上
      await _upgradeAutoStartValue();
    } catch (_) {}

    // 开机自启状态读完后再刷新一次托盘菜单文案
    try {
      await _syncTrayMenu();
    } catch (_) {}

    if (startSilent && !_trayReady) {
      // 托盘不可用时不能把窗口藏起来，否则用户再也找不到入口
      startSilent = false;
      await showMainWindow();
    }
  }

  /// 把已存在的 Run 项升级为静默启动（仅在指向当前 exe 且缺参数时重写）
  Future<void> _upgradeAutoStartValue() async {
    if (!_isDesktopWindows || !autoStartEnabled) return;
    try {
      final r = await Process.run('reg', ['query', _runKey, '/v', _runValue]);
      if (r.exitCode != 0) return;
      final value = r.stdout.toString();
      if (value.contains(argSilent)) return;
      if (!value.contains(Platform.resolvedExecutable)) return;
      await setAutoStartEnabled(true);
    } catch (_) {}
  }

  /// 托盘右键菜单（含开机自启开关的当前状态文案）
  Future<void> _syncTrayMenu() async {
    await tray.trayManager.setContextMenu(
      tray.Menu(
        items: [
          tray.MenuItem(key: 'show', label: '打开主窗口'),
          tray.MenuItem(
            key: 'autostart',
            label: autoStartEnabled ? '开机自启：已开启' : '开机自启：已关闭',
          ),
          tray.MenuItem(key: 'exit', label: '退出 Anysend'),
        ],
      ),
    );
  }

  @override
  void onTrayIconMouseDown() {
    showMainWindow();
  }

  @override
  void onTrayIconRightMouseDown() {
    // tray_manager 0.8+ 只在 Linux 自动弹右键菜单；Windows 必须显式 popUpContextMenu，
    // 否则右键永远没有菜单（1.1.7 及之前「找不到退出入口」的根因）。
    // 弹出前刷新一次菜单文案，保证自启开关显示当前状态。
    unawaited(() async {
      try {
        await _syncTrayMenu();
      } catch (_) {}
      try {
        await tray.trayManager.popUpContextMenu();
      } catch (_) {}
    }());
  }

  @override
  void onTrayMenuItemClick(tray.MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        showMainWindow();
        break;
      case 'autostart':
        unawaited(() async {
          try {
            await setAutoStartEnabled(!autoStartEnabled);
            await _syncTrayMenu();
          } catch (_) {}
        }());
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

  /// 供 controller 判断「用户此刻是否在看 App」：
  /// 桌面看窗口焦点，移动端看前后台。用于「会话开着 = 新消息立即已读」。
  bool get autoMarkRead => _isDesktopWindows ? _isWindowFocused : appForeground;

  /// App 是否在前台（前台时不再弹系统通知，回前台时清空旧通知）
  bool appForeground = true;

  /// 窗口重新回到前台时的回调（controller 借此把当前会话立即标记已读）
  void Function()? onWindowFocused;

  @override
  void onWindowFocus() {
    _isWindowFocused = true;
    _clearUnread();
    onWindowFocused?.call();
    // 窗口回到前台，说明用户已经看到消息，桌面 Toast 一并撤掉
    unawaited(cancelAllNotifications());
  }

  @override
  void onWindowBlur() {
    _isWindowFocused = false;
  }

  /// 由 App 生命周期回调调用：回到前台即视为用户已读，清掉通知栏消息
  void handleAppResume() {
    appForeground = true;
    // 用户已经手动打开 App，通知栏里的历史消息一律清掉
    unawaited(cancelAllNotifications());
    unawaited(clearPushNotifications());
  }

  /// App 退到后台：允许继续弹系统通知
  void handleAppPause() {
    appForeground = false;
  }

  /// 收到新消息时调用：窗口不在前台则任务栏闪烁。
  /// 未读数字不再自增，统一由 [syncUnreadBadge] 按真实未读总量刷新，
  /// 这样「进入会话读完」时角标会往下减。
  void notifyIncomingUnread() {
    if (!_isDesktopWindows) return;
    if (_isWindowFocused) return;
    _flashTaskbar();
    // 窗口不在前台时托盘图标闪烁提示（红蓝交替几次后恢复角标/原图标）
    unawaited(flashTrayIncoming());
  }

  /// 由 controller 同步未读总量：Windows 刷新托盘角标，
  /// Android/iOS 尽力刷新应用图标角标（启动器支持才可见）。
  void syncUnreadBadge(int total) {
    final safe = total < 0 ? 0 : total;
    if (_isDesktopWindows) {
      if (safe != unreadCount) {
        unreadCount = safe;
        // 未读清零时立即停掉闪烁；仍有未读则让闪烁按最新数字继续
        if (safe == 0) {
          _trayFlashActive = false;
          _trayFlashOn = false;
          _trayFlashTimer?.cancel();
          _trayFlashTimer = null;
        }
        _trayVisualGen++;
      }
      // 即使数值没变也请求刷新：可能上次同步时托盘尚未就绪
      unawaited(_refreshTrayVisual());
      return;
    }
    if (_isAndroid) {
      // Android 的图标角标由「带 badge 的活跃通知条数」推导：
      // 进入会话会取消该会话的通知（cancelConversationNotifications），
      // 角标自然递减，无需额外插件。
      return;
    }
    // iOS / macOS：当前不参与构建，角标由系统通知横幅承担
  }

  /// 窗口重新获得焦点：只停掉任务栏闪烁。
  /// 托盘数字不清零 —— 以真实未读水位为准，进入会话读完才往下减，
  /// 否则「切出去看一眼再切回来」会把没读的会话角标抹掉。
  void _clearUnread() {
    if (!_isDesktopWindows) return;
    _stopTaskbarFlash();
    _stopTrayFlash();
  }

  int _hwndCache = 0;

  Timer? _trayFlashTimer;
  bool _trayFlashActive = false;
  bool _trayFlashOn = false;

  /// 托盘图标唯一刷新入口的状态：串行渲染 + 代次校验，
  /// 避免「同步未读为 0 后，旧数字的图标渲染才完成」把蓝底数字重新盖回去。
  bool _trayRefreshing = false;
  bool _trayRefreshPending = false;
  int _trayVisualGen = 0;
  String _trayAppliedKey = '';

  void _stopTrayFlash() {
    if (!_isDesktopWindows) return;
    final had = _trayFlashActive || _trayFlashTimer != null;
    _trayFlashActive = false;
    _trayFlashOn = false;
    _trayFlashTimer?.cancel();
    _trayFlashTimer = null;
    if (had) {
      _trayVisualGen++;
      unawaited(_refreshTrayVisual());
    }
  }

  /// 收到新消息：托盘图标红蓝交替闪烁，直到窗口回到前台（用户查看）才停。
  /// 角标状态刷新时会被打断，以最新未读状态为准。
  Future<void> flashTrayIncoming() async {
    if (!_isDesktopWindows || !_trayReady) return;
    _trayFlashTimer?.cancel();
    _trayFlashActive = true;
    _trayFlashOn = true;
    _trayVisualGen++;
    unawaited(_refreshTrayVisual());
    _trayFlashTimer = Timer.periodic(const Duration(milliseconds: 420), (_) {
      if (_isWindowFocused) {
        _stopTrayFlash();
        return;
      }
      _trayFlashOn = !_trayFlashOn;
      _trayVisualGen++;
      unawaited(_refreshTrayVisual());
    });
  }

  /// 找主窗口句柄：先按窗口类名（不依赖标题，最稳），再按标题候选兜底。
  int _findMainWindow() {
    if (_hwndCache != 0 &&
        _isWindow(ffi.Pointer<ffi.Void>.fromAddress(_hwndCache))) {
      return _hwndCache;
    }
    _hwndCache = 0;
    final nullPtr = ffi.Pointer<ffi_alloc.Utf16>.fromAddress(0);
    final candidates = <List<String?>>[
      [_flutterWindowClass, null],
      [null, 'Anysend'],
      [null, _runnerWindowTitle],
      [null, 'anysend'],
    ];
    for (final pair in candidates) {
      final clsPtr = pair[0] == null ? nullPtr : pair[0]!.toNativeUtf16();
      final namePtr = pair[1] == null ? nullPtr : pair[1]!.toNativeUtf16();
      int hwnd = 0;
      try {
        hwnd = _findWindowW(clsPtr, namePtr);
      } finally {
        if (pair[0] != null) ffi_alloc.malloc.free(clsPtr);
        if (pair[1] != null) ffi_alloc.malloc.free(namePtr);
      }
      if (hwnd != 0) {
        _hwndCache = hwnd;
        return hwnd;
      }
    }
    return 0;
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

  /// 把当前未读/闪烁状态渲染成托盘图标。
  /// 同一时刻只有一个刷新在跑；任何异步步骤（渲染、写文件、setIcon）
  /// 完成后都校验代次，过期结果直接丢弃并重跑，保证最终状态与 unreadCount 一致。
  Future<void> _refreshTrayVisual() async {
    if (!_isDesktopWindows || !_trayReady) return;
    if (_trayRefreshing) {
      _trayRefreshPending = true;
      return;
    }
    _trayRefreshing = true;
    try {
      var again = true;
      while (again || _trayRefreshPending) {
        again = false;
        _trayRefreshPending = false;
        final gen = _trayVisualGen;
        final count = unreadCount;
        final flashing = _trayFlashActive && _trayFlashOn;
        final showBadge = flashing || count > 0;
        String iconPath = 'assets/tray_icon.ico';
        if (showBadge) {
          final badgeCount = flashing ? (count < 1 ? 1 : count) : count;
          final path = await _writeTrayBadgePngFile(
            badgeCount,
            flashing ? const ui.Color(0xFFDC2626) : const ui.Color(0xFF2563EB),
            flashing ? 'anysend_tray_flash.png' : 'anysend_tray_badge.png',
          );
          if (gen != _trayVisualGen) {
            again = true;
            continue;
          }
          if (path == null) continue;
          iconPath = path;
        } else if (gen != _trayVisualGen) {
          again = true;
          continue;
        }

        final tooltip = count > 0 ? 'Anysend ($count 条未读)' : 'Anysend';
        final appliedKey = '$iconPath|$tooltip';
        if (appliedKey == _trayAppliedKey) continue;

        await tray.trayManager.setIcon(iconPath);
        if (gen != _trayVisualGen) {
          again = true;
          continue;
        }
        await tray.trayManager.setToolTip(tooltip);
        if (gen != _trayVisualGen) {
          again = true;
          continue;
        }
        _trayAppliedKey = appliedKey;
      }
    } catch (e) {
      debugPrint('tray badge update failed: $e');
    } finally {
      _trayRefreshing = false;
      if (_trayRefreshPending && _trayReady) {
        _trayRefreshPending = false;
        unawaited(_refreshTrayVisual());
      }
    }
  }

  /// 渲染角标 PNG 并写到临时目录，返回文件路径（失败返回 null）
  Future<String?> _writeTrayBadgePngFile(int count, ui.Color color, String name) async {
    final bytes = await _renderTrayBadgePng(count, color);
    if (bytes == null) return null;
    final tmp = await getTemporaryDirectory();
    final f = File(p.join(tmp.path, name));
    await f.writeAsBytes(bytes, flush: true);
    return f.path;
  }

  Future<Uint8List?> _renderTrayBadgePng(int count, ui.Color color) async {
    const side = 64.0;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder, ui.Rect.fromLTWH(0, 0, side, side));
    canvas.drawCircle(
      const ui.Offset(side / 2, side / 2),
      side / 2 - 1,
      ui.Paint()..color = color,
    );
    final label = count > 99 ? '99+' : '$count';
    final fontSize = label.length > 2 ? 20.0 : (label.length > 1 ? 26.0 : 30.0);
    final builder =
        ui.ParagraphBuilder(
            ui.ParagraphStyle(
              textAlign: ui.TextAlign.center,
              fontSize: fontSize,
            ),
          )
          ..pushStyle(
            ui.TextStyle(color: const ui.Color(0xFFFFFFFF), fontSize: fontSize),
          )
          ..addText(label);
    final paragraph = builder.build();
    paragraph.layout(const ui.ParagraphConstraints(width: side));
    canvas.drawParagraph(
      paragraph,
      ui.Offset(0, (side - paragraph.height) / 2),
    );
    final picture = recorder.endRecording();
    final img = await picture.toImage(64, 64);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List();
  }

  // ---- 安卓息屏推送（保活 isolate 内长连 ntfy，配置经 SharedPreferences 传递） ----

  /// 启动息屏推送：写好 ntfy 配置并确保保活前台服务在跑，
  /// 服务里的后台 isolate 会长连订阅 ntfy 主题，息屏/被冻结后仍收通知。
  Future<void> startNtfyPush({
    required String serverUrl,
    required String topic,
  }) async {
    if (!_isAndroid) return;
    if (serverUrl.isEmpty || topic.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(pushServerKey, serverUrl);
      await prefs.setString(pushTopicKey, topic);
      await prefs.setBool(pushEnabledKey, true);
      await _notifyPushConfigChanged();
    } catch (e) {
      debugPrint('ntfy push start failed: $e');
    }
  }

  /// 停止息屏推送（解绑/退出登录时）：关配置并清掉已挂的通知
  Future<void> stopNtfyPush() async {
    if (!_isAndroid) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(pushEnabledKey, false);
      await _notifyPushConfigChanged();
      await clearPushNotifications();
    } catch (_) {}
  }

  /// 通知保活 isolate 重读推送配置（服务在跑时立即生效）
  Future<void> _notifyPushConfigChanged() async {
    try {
      FlutterForegroundTask.sendDataToTask(
        {'push_config': DateTime.now().toIso8601String()},
      );
    } catch (_) {}
  }

  /// 清掉推送服务挂的通知栏消息（回到 App 即视为已看到）
  Future<void> clearPushNotifications() async {
    if (!_isAndroid) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final ids = prefs
          .getStringList(pushIdsKey)
          ?.map((v) => int.tryParse(v))
          .whereType<int>()
          .toList();
      for (final id in ids ?? const <int>[]) {
        await _localNotifications.cancel(id: id);
      }
      await prefs.setStringList(pushIdsKey, <String>[]);
    } catch (_) {}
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

  /// 把窗口从托盘/最小化状态唤到前台并抢焦点（外部分享到达时用）
  Future<void> raiseForIncomingShare() async {
    if (!_isDesktopWindows) return;
    try {
      if (await wm.windowManager.isMinimized()) {
        await wm.windowManager.restore();
      }
      if (!await wm.windowManager.isVisible()) {
        await wm.windowManager.show();
      }
      await wm.windowManager.focus();
    } catch (_) {
      try {
        await wm.windowManager.show();
      } catch (_) {}
    }
    // 仍未获得焦点时闪一下任务栏，避免用户没注意到窗口已弹出
    if (!await _focusedNow()) _flashTaskbar();
  }

  Future<bool> _focusedNow() async {
    try {
      return await wm.windowManager.isFocused();
    } catch (_) {
      return _isWindowFocused;
    }
  }

  /// 关闭所有仍挂在系统里的通知（Windows Toast / Android 通知栏）
  Future<void> cancelAllNotifications() async {
    if (_isAndroid && _androidNotificationsReady) {
      try {
        await _localNotifications.cancelAll();
      } catch (_) {}
    }
    _androidNotifyIds.clear();
    for (final n in List<LocalNotification>.from(_openNotifications)) {
      try {
        await n.close();
      } catch (_) {}
    }
    _openNotifications.clear();
  }

  /// 只清除某个会话的系统通知（打开该会话 / 在该会话里收到新消息时用）
  Future<void> cancelConversationNotifications(String conversationId) async {
    if (conversationId.isEmpty) return;
    final ids = _androidNotifyIds.remove(conversationId);
    if (ids == null) return;
    if (!_isAndroid || !_androidNotificationsReady) return;
    for (final id in ids) {
      try {
        await _localNotifications.cancel(id: id);
      } catch (_) {}
    }
  }

  Future<void> quitApp() async {
    if (_quitting) return;
    _quitting = true;
    // 先断 WS / 清通知，再销毁托盘与窗口，最后结束进程
    try {
      await onBeforeQuit?.call().timeout(const Duration(milliseconds: 900));
    } catch (_) {}
    try {
      await cancelAllNotifications();
    } catch (_) {}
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
          '"${Platform.resolvedExecutable}" $argSilent',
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
        onDidReceiveNotificationResponse: (resp) {
          final pl = resp.payload;
          if (pl != null && pl.isNotEmpty) {
            onNotificationTap?.call(pl);
          }
        },
      );
      await _localNotifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
      _androidNotificationsReady = true;

      // 冷启路由：从通知点击启动 App 时直接进入对应会话
      final launch = await _localNotifications
          .getNotificationAppLaunchDetails();
      final pl = launch?.notificationResponse?.payload;
      if (launch?.didNotificationLaunchApp == true &&
          pl != null &&
          pl.isNotEmpty) {
        onNotificationTap?.call(pl);
      }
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
        autoRunOnBoot: true,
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
  // Android 电池优化白名单（锁屏保活的关键一步）
  // ---------------------------------------------------------------------------

  static const MethodChannel _updaterChannel = MethodChannel('anysend/updater');

  /// 是否已在电池优化白名单（非 Android 或查询失败返回 true，避免误报）
  Future<bool> isIgnoringBatteryOptimizations() async {
    if (!_isAndroid) return true;
    try {
      return await _updaterChannel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ==
          true;
    } catch (_) {
      return false;
    }
  }

  /// 弹出系统「忽略电池优化」授权对话框（部分国产 ROM 还需用户在设置里开自启动）
  Future<bool> requestIgnoreBatteryOptimizations() async {
    if (!_isAndroid) return false;
    try {
      return await _updaterChannel.invokeMethod<bool>(
            'requestIgnoreBatteryOptimizations',
          ) ==
          true;
    } catch (_) {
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
    String conversationId = '',
  }) async {
    if (body.isEmpty) return;
    // 正在 App 里看消息，不需要再往通知栏塞一条
    if (_isAndroid && appForeground) return;
    if (_isDesktopWindows) {
      if (!desktopToastEnabled || _isWindowFocused) return;
      try {
        final n = LocalNotification(title: title, body: body);
        _openNotifications.add(n);
        if (_openNotifications.length > 12) {
          _openNotifications.removeAt(0);
        }
        // K6：Windows Toast 点击也路由到对应会话（同 Android payload 语义）
        final conv = conversationId;
        n.onClick = () {
          _openNotifications.remove(n);
          if (conv.isNotEmpty) {
            unawaited(showMainWindow());
            onNotificationTap?.call(conv);
          }
        };
        await n.show();
      } catch (_) {}
      return;
    }
    if (_isAndroid) {
      if (!_androidNotificationsReady) return;
      try {
        final int nid = _notifyId++;
        await _localNotifications.show(
          id: nid,
          title: title,
          body: body,
          notificationDetails: NotificationDetails(
            android: AndroidNotificationDetails(
              'anysend_messages',
              'Anysend 新消息',
              channelDescription: '收到新消息时的系统通知',
              importance: Importance.high,
              priority: Priority.high,
              // 锁屏可见 + 响铃横幅，锁屏也能收到提醒
              visibility: NotificationVisibility.public,
              category: AndroidNotificationCategory.message,
              // 按会话分组：channel 默认 channelShowBadge=true，
              // 读完一个会话取消该组通知，启动器角标跟着减
              groupKey: conversationId.isEmpty
                  ? 'anysend_messages'
                  : 'anysend_conv_$conversationId',
              setAsGroupSummary: false,
            ),
          ),
          payload: conversationId.isEmpty ? null : conversationId,
        );
        if (conversationId.isNotEmpty) {
          _androidNotifyIds.putIfAbsent(conversationId, () => <int>[]).add(nid);
        }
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
