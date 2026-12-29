import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/app_models.dart';

class WsService {
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  Timer? _pingTimer;
  Timer? _reconnectTimer;
  bool _disposed = false;
  bool connected = false;
  int _reconnectAttempt = 0;
  DateTime _lastPongAt = DateTime.now();

  void Function(Map<String, dynamic> event)? onEvent;
  void Function(bool connected)? onStatusChanged;

  void connect(ClientSession session) {
    _disposed = false;
    _openSocket(session);
  }

  void _openSocket(ClientSession session) {
    if (_disposed) return;
    _cleanupSocket();

    final base = session.serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final wsBase = base.startsWith('https://')
        ? base.replaceFirst('https://', 'wss://')
        : base.replaceFirst('http://', 'ws://');
    final uri = Uri.parse(
      '$wsBase/ws?token=${Uri.encodeQueryComponent(session.deviceToken)}',
    );

    try {
      final channel = WebSocketChannel.connect(uri);
      _channel = channel;
      _lastPongAt = DateTime.now();
      _setConnected(true);

      _sub = channel.stream.listen(
        (raw) {
          if (raw is String) {
            try {
              final data = jsonDecode(raw) as Map<String, dynamic>;
              // 收到服务端任何回包都刷新活性时间（pong/welcome/事件），
              // 连接确认存活：重置退避，下次断线从 4s 重新开始
              _lastPongAt = DateTime.now();
              _reconnectAttempt = 0;
              onEvent?.call(data);
            } catch (_) {}
          }
        },
        onError: (_) => _scheduleReconnect(session),
        onDone: () => _scheduleReconnect(session),
        cancelOnError: true,
      );

      _pingTimer = Timer.periodic(const Duration(seconds: 25), (_) {
        // 心跳看门狗：超过 75s 没收到服务端任何回包，视为死链强制重连
        if (DateTime.now().difference(_lastPongAt) >
            const Duration(seconds: 75)) {
          _scheduleReconnect(session);
          return;
        }
        try {
          _channel?.sink.add('ping');
        } catch (_) {}
      });
    } catch (_) {
      _scheduleReconnect(session);
    }
  }

  void _scheduleReconnect(ClientSession session) {
    _setConnected(false);
    _cleanupSocket();
    if (_disposed) return;
    _reconnectTimer?.cancel();
    // 指数退避 + 随机抖动：4s 起步，每次翻倍封顶 30s，±20% 抖动打散重连风暴
    _reconnectAttempt = (_reconnectAttempt + 1).clamp(1, 6);
    final baseMs = (4000 * (1 << (_reconnectAttempt - 1))).clamp(4000, 30000);
    final jitter = (baseMs * (Random().nextDouble() * 0.4 - 0.2)).round();
    final delayMs = (baseMs + jitter).clamp(4000, 30000);
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      _openSocket(session);
    });
  }

  void _setConnected(bool value) {
    if (connected == value) return;
    connected = value;
    onStatusChanged?.call(value);
  }

  void _cleanupSocket() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _sub?.cancel();
    _sub = null;
    try {
      _channel?.sink.close();
    } catch (_) {}
    _channel = null;
  }

  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _cleanupSocket();
    _setConnected(false);
  }
}
