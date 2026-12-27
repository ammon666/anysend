import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// 收到对端经由 iroh P2P / relay 投递过来的 E2EE 信封（已加密 JSON）。
typedef P2pEnvelopeHandler = void Function(Map<String, dynamic> envelope);

/// 发送结果回调（由 rust_core 异步触发）。
typedef P2pSendResultHandler = void Function(String peerEndpointId, bool ok);

/// `iroh 1.0` P2P 传输的 Dart 侧封装。
///
/// 实网寻址/QUIC 打洞/relay 回退全部在 `rust_core/`（Rust crate `anysend_iroh`，C ABI 见
/// `rust_core/README.md`）。本类只做 `dart:ffi` 加载与 JSON 信封的收发，**不做任何加解密**：
/// 投递的 payload 就是发送端已为每台目标设备单独加好的 E2EE envelope JSON。
///
/// 当本机没有动态库（尚未构建 rust_core 或平台不支持）时，[available] 为 false，
/// 上层自动退回 Hub WebSocket 转发，不影响 MVP 已有能力。
class P2pService extends ChangeNotifier {
  static const String alpn = 'anysend/p2p/1';

  bool available = false;
  bool started = false;
  String? endpointId;
  String? lastError;

  /// 收到对方通过 P2P 投递的信封。
  P2pEnvelopeHandler? onEnvelope;

  /// 发送结果（成功/失败）。
  P2pSendResultHandler? onSendResult;

  ffi.Pointer<ffi.Char> Function()? _fnEndpointId;
  ffi.NativeCallable<
      ffi.Void Function(ffi.Int32, ffi.Pointer<ffi.Char>, ffi.Pointer<ffi.Char>,
          ffi.Pointer<ffi.Void>)>? _nativeCallback;

  static String get _libraryName {
    if (Platform.isWindows) return 'anysend_iroh.dll';
    if (Platform.isAndroid) return 'libanysend_iroh.so';
    if (Platform.isMacOS) return 'libanysend_iroh.dylib';
    return 'libanysend_iroh.so';
  }

  bool _load() {
    if (available) return true;
    try {
      final lib = ffi.DynamicLibrary.open(_libraryName);
      _fnStart = lib.lookupFunction<
          ffi.Int32 Function(
              ffi.Pointer<Utf8>, ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Void>),
          int Function(ffi.Pointer<Utf8>, ffi.Pointer<ffi.Void>,
              ffi.Pointer<ffi.Void>)>('anysend_iroh_start');
      _fnSend = lib.lookupFunction<
          ffi.Int32 Function(ffi.Pointer<ffi.Char>, ffi.Pointer<ffi.Char>),
          int Function(
              ffi.Pointer<ffi.Char>, ffi.Pointer<ffi.Char>)>('anysend_iroh_send');
      _fnStop = lib.lookupFunction<ffi.Void Function(), void Function()>(
          'anysend_iroh_stop');
      _fnEndpointId = lib.lookupFunction<
          ffi.Pointer<ffi.Char> Function(),
          ffi.Pointer<ffi.Char> Function()>('anysend_iroh_endpoint_id');
      available = true;
      lastError = null;
    } catch (e) {
      available = false;
      lastError = '$e';
    }
    return available;
  }

  int Function(ffi.Pointer<Utf8>, ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Void>)?
      _fnStart;
  int Function(ffi.Pointer<ffi.Char>, ffi.Pointer<ffi.Char>)? _fnSend;
  void Function()? _fnStop;

  String _readCString(ffi.Pointer<ffi.Char> p) {
    if (p == ffi.nullptr) return '';
    return p.cast<Utf8>().toDartString();
  }

  /// 原生回调：kind 1=就绪(peer=endpoint_id)；2=收到信封(peer, payload=json)；3=发送结果(peer, payload="ok"/"err")。
  void _onNativeEvent(int kind, ffi.Pointer<ffi.Char> peer,
      ffi.Pointer<ffi.Char> payload, ffi.Pointer<ffi.Void> user) {
    final peerId = _readCString(peer);
    final body = _readCString(payload);
    switch (kind) {
      case 1:
        endpointId = peerId.isEmpty ? endpointId : peerId;
        started = true;
        notifyListeners();
        break;
      case 2:
        try {
          final decoded = jsonDecode(body);
          if (decoded is Map<String, dynamic>) {
            onEnvelope?.call(decoded);
          }
        } catch (_) {}
        break;
      case 3:
        onSendResult?.call(peerId, body == 'ok');
        break;
    }
  }

  /// 启动 iroh endpoint。relayUrl 为自建 iroh-relay 地址（如 http://1.2.3.4:3340）。
  Future<bool> start({String relayUrl = ''}) async {
    if (started) return true;
    if (!available && !_load()) {
      notifyListeners();
      return false;
    }
    try {
      _nativeCallback ??= ffi.NativeCallable<
          ffi.Void Function(ffi.Int32, ffi.Pointer<ffi.Char>,
              ffi.Pointer<ffi.Char>, ffi.Pointer<ffi.Void>)>.listener(_onNativeEvent);
      final cfgPtr = jsonEncode({
        'relay_url': relayUrl,
        'alpn': alpn,
      }).toNativeUtf8();
      try {
        final rc = _fnStart!(
            cfgPtr, _nativeCallback!.nativeFunction.cast<ffi.Void>(), ffi.nullptr);
        if (rc != 0) {
          lastError = 'anysend_iroh_start returned $rc';
          notifyListeners();
          return false;
        }
      } finally {
        malloc.free(cfgPtr);
      }
      started = true;
      try {
        final ptr = _fnEndpointId?.call() ?? ffi.nullptr;
        final id = _readCString(ptr);
        if (id.isNotEmpty) endpointId = id;
      } catch (_) {}
      notifyListeners();
      return true;
    } catch (e) {
      lastError = '$e';
      started = false;
      notifyListeners();
      return false;
    }
  }

  /// 向指定 iroh_endpoint_id 投递已加密的信封 JSON。返回 true 表示已交给底层队列。
  Future<bool> sendEnvelope(
      String peerEndpointId, Map<String, dynamic> envelope) async {
    if (!started || _fnSend == null || peerEndpointId.isEmpty) return false;
    try {
      final peerPtr = peerEndpointId.toNativeUtf8();
      final payloadPtr = jsonEncode(envelope).toNativeUtf8();
      try {
        final rc = _fnSend!(peerPtr.cast<ffi.Char>(), payloadPtr.cast<ffi.Char>());
        return rc == 0;
      } finally {
        malloc.free(peerPtr);
        malloc.free(payloadPtr);
      }
    } catch (e) {
      lastError = '$e';
      return false;
    }
  }

  Future<void> stop() async {
    if (!started) return;
    try {
      _fnStop?.call();
    } catch (_) {}
    started = false;
    notifyListeners();
  }
}