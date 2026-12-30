import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_models.dart';

/// 局域网自动发现 (UDP 53318) + 内嵌 HTTP 直传服务
/// 同一局域网下消息与文件直接点对点传输，不经过 VPS
class LanService {
  static const int discoveryPort = 53318;
  RawDatagramSocket? _udpSocket;
  HttpServer? _httpServer;
  Timer? _beaconTimer;
  Timer? _pruneTimer;

  final Map<String, LanPeer> peers = {};
  int? _httpPort;

  /// 诊断信息：最近一次信标的目标地址数（含定向广播），0 = 未发出
  int lastBeaconTargetCount = 0;
  DateTime? lastBeaconAt;
  // 直连诊断计数（设置页展示，定位发现成功率问题）
  int beaconsSent = 0;
  int packetsReceived = 0;
  String lastPacketSource = '';
  int directOk = 0;
  int directFail = 0;
  String lastDirectError = '';

  /// 设置页展示的诊断快照
  Map<String, dynamic> diagnostics() => {
        'beaconsSent': beaconsSent,
        'lastBeaconTargets': lastBeaconTargetCount,
        'packetsReceived': packetsReceived,
        'lastPacketSource': lastPacketSource,
        'peerCount': peers.values.where((v) => v.isFresh).length,
        'directOk': directOk,
        'directFail': directFail,
        'lastDirectError': lastDirectError,
      };

  /// 由 IP + 子网掩码自算定向广播地址。
  /// 安卓上 InterfaceAddress.broadcast 几乎恒为 null，
  /// 不自算的话手机只能发 255.255.255.255，常被路由器/VPN 吞掉，
  /// 电脑端收不到声标 → 发现成功率低。
  String? _directedBroadcast(String ip, String netmask) {
    int toInt(String s) {
      final v = int.tryParse(s);
      return (v == null || v < 0 || v > 255) ? -1 : v;
    }

    final ipParts = ip.split('.');
    final mParts = netmask.split('.');
    if (ipParts.length != 4 || mParts.length != 4) return null;
    var v = 0;
    var m = 0;
    for (var i = 0; i < 4; i++) {
      final a = toInt(ipParts[i]);
      final b = toInt(mParts[i]);
      if (a < 0 || b < 0) return null;
      v = (v << 8) | a;
      m = (m << 8) | b;
    }
    // 掩码必须是从高位开始的连续 1；异常掩码按 /24 兜底
    var prefix = 0;
    for (var i = 31; i >= 0; i--) {
      if ((m >> i) & 1 == 1) {
        prefix++;
      } else {
        break;
      }
    }
    final inv = (~m) & 0xFFFFFFFF;
    if (prefix == 0 || (inv & (inv + 1)) != 0) m = 0xFFFFFF00;
    final host = (~m) & 0xFFFFFFFF;
    final bc = (v & m) | host;
    return '${(bc >> 24) & 255}.${(bc >> 16) & 255}.${(bc >> 8) & 255}.${bc & 255}';
  }

  void Function(Map<String, dynamic> messageJson)? onDirectMessage;
  void Function(String fileName, String savedPath, Map<String, String> meta)?
  onDirectFileReceived;
  void Function()? onPeersChanged;

  static const String _kKnownPeersKey = 'lan_known_peers_v1';
  final Map<String, String> _rememberedIps = {};

  static bool _isVirtualInterface(String name) {
    final lower = name.toLowerCase();
    return lower.contains('vethernet') ||
        lower.contains('wsl') ||
        lower.contains('docker') ||
        lower.contains('vmware') ||
        lower.contains('virtualbox') ||
        lower.contains('vbox') ||
        lower.contains('hyper-v') ||
        lower.contains('tailscale') ||
        lower.contains('clash') ||
        lower.contains('mihomo') ||
        lower.startsWith('tun') ||
        lower.startsWith('tap') ||
        lower.startsWith('wg') ||
        lower.startsWith('utun') ||
        lower.startsWith('br-');
  }

  Future<void> _loadRememberedPeers() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kKnownPeersKey);
      if (raw == null || raw.isEmpty) return;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      _rememberedIps.clear();
      m.forEach((k, v) {
        if (v is String && v.isNotEmpty) _rememberedIps[k] = v;
      });
    } catch (_) {}
  }

  Future<void> _rememberPeerIp(String deviceId, String ip) async {
    if (deviceId.isEmpty || ip.isEmpty) return;
    if (_rememberedIps[deviceId] == ip) return;
    _rememberedIps[deviceId] = ip;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kKnownPeersKey, jsonEncode(_rememberedIps));
    } catch (_) {}
  }

  Future<void> start(ClientSession session) async {
    await stop();
    await _loadRememberedPeers();
    try {
      _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      _httpPort = _httpServer!.port;
      _httpServer!.listen((req) => _handleHttpRequest(req));
    } catch (_) {
      return;
    }

    try {
      _udpSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
        reusePort: false,
      );
      _udpSocket!.broadcastEnabled = true;
      _udpSocket!.listen((event) {
        if (event == RawSocketEvent.read) {
          final dg = _udpSocket?.receive();
          if (dg == null) return;
          _handleUdpPacket(dg, session);
        }
      });

      _sendBeacon(session);
      _beaconTimer = Timer.periodic(
        const Duration(seconds: 3),
        (_) => _sendBeacon(session),
      );
      _pruneTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        final before = peers.length;
        peers.removeWhere((_, v) => !v.isFresh);
        if (peers.length != before) {
          onPeersChanged?.call();
        }
      });
    } catch (_) {
      // 某些受限网络环境无法绑定广播端口时静默降级至 Hub 通道
    }
  }

  Future<void> _sendBeacon(ClientSession session) async {
    if (_udpSocket == null || _httpPort == null) return;
    final payload = jsonEncode({
      'magic': 'anysend-lan-v1',
      'device_id': session.deviceId,
      'user_id': session.userId,
      'device_name': session.deviceName,
      'http_port': _httpPort,
      'public_key': session.publicKey,
    });
    final data = utf8.encode(payload);

    // 1. 过滤虚拟网卡（WSL/Docker/VPN tun），只对真实物理网卡发定向广播
    // 2. 叠加已记住的对端历史内网 IP 做单播探测，绕过路由器 AP 隔离/广播抑制
    final targets = <String>{'255.255.255.255', ..._rememberedIps.values};
    try {
      final ifs = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final itf in ifs) {
        if (_isVirtualInterface(itf.name)) continue;
        for (final a in itf.addresses) {
          final ip = a.address;
          final p = a.prefixLength;
          final inv = p <= 0 || p > 32 ? 24 : p; // 异常前缀按 /24 兜底
          final m = inv >= 32
              ? 0xFFFFFFFF
              : (0xFFFFFFFF << (32 - inv)) & 0xFFFFFFFF;
          final mask = [
            (m >> 24) & 0xFF,
            (m >> 16) & 0xFF,
            (m >> 8) & 0xFF,
            m & 0xFF,
          ].join('.');
          final bc = a.broadcast?.address ?? _directedBroadcast(ip, mask);
          if (bc != null && bc.isNotEmpty && bc != '255.255.255.255') {
            targets.add(bc);
          }
        }
      }
    } catch (_) {}

    var sent = 0;
    for (final t in targets) {
      try {
        final n = _udpSocket!.send(data, InternetAddress(t), discoveryPort);
        if (n > 0) sent++;
      } catch (_) {}
    }
    lastBeaconTargetCount = sent;
    lastBeaconAt = DateTime.now();
    beaconsSent++;
  }

  void _handleUdpPacket(Datagram dg, ClientSession session) {
    try {
      final raw = utf8.decode(dg.data);
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['magic'] != 'anysend-lan-v1') return;
      packetsReceived++;
      lastPacketSource = dg.address.address;
      final deviceId = j['device_id'] as String?;
      if (deviceId == null || deviceId == session.deviceId) return;

      final peer = LanPeer(
        deviceId: deviceId,
        userId: j['user_id'] as String? ?? '',
        deviceName: j['device_name'] as String? ?? 'Unknown',
        ip: dg.address.address,
        httpPort: (j['http_port'] as num?)?.toInt() ?? 0,
        publicKey: j['public_key'] as String? ?? '',
        lastSeen: DateTime.now(),
      );
      final existed = peers.containsKey(deviceId);
      peers[deviceId] = peer;
      unawaited(_rememberPeerIp(deviceId, peer.ip));
      if (!existed) {
        onPeersChanged?.call();
      }
    } catch (_) {}
  }

  LanPeer? findFreshPeerByDeviceId(String deviceId) {
    final peer = peers[deviceId];
    if (peer == null || !peer.isFresh || peer.httpPort <= 0) return null;
    return peer;
  }

  Future<bool> sendDirectMessage(
    LanPeer peer,
    Map<String, dynamic> payload,
  ) async {
    try {
      final resp = await http
          .post(
            Uri.parse('http://${peer.ip}:${peer.httpPort}/lan/message'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(const Duration(milliseconds: 1600));
      if (resp.statusCode == 200) {
        directOk++;
        return true;
      }
      directFail++;
      lastDirectError = 'HTTP ${resp.statusCode}';
      return false;
    } catch (e) {
      directFail++;
      lastDirectError = e.toString();
      return false;
    }
  }

  Future<bool> sendDirectFile(
    LanPeer peer, {
    required String fileName,
    required Uint8List bytes,
    required Map<String, String> metaHeaders,
  }) async {
    try {
      final resp = await http
          .post(
            Uri.parse(
              'http://${peer.ip}:${peer.httpPort}/lan/file?name=${Uri.encodeQueryComponent(fileName)}',
            ),
            headers: {
              'Content-Type': 'application/octet-stream',
              ...metaHeaders,
            },
            body: bytes,
          )
          .timeout(const Duration(minutes: 5));
      if (resp.statusCode == 200) {
        directOk++;
        return true;
      }
      directFail++;
      lastDirectError = 'HTTP ${resp.statusCode}';
      return false;
    } catch (e) {
      directFail++;
      lastDirectError = e.toString();
      return false;
    }
  }

  Future<void> _handleHttpRequest(HttpRequest req) async {
    try {
      if (req.method == 'POST' && req.uri.path == '/lan/message') {
        final body = await utf8.decoder.bind(req).join();
        final data = jsonDecode(body) as Map<String, dynamic>;
        onDirectMessage?.call(data);
        req.response.statusCode = HttpStatus.ok;
        req.response.write('{"ok":true}');
      } else if (req.method == 'POST' && req.uri.path == '/lan/file') {
        final fileName =
            req.uri.queryParameters['name'] ??
            'file_${DateTime.now().millisecondsSinceEpoch}';
        final safeName = p.basename(fileName);
        final dir = await getApplicationDocumentsDirectory();
        final saveDir = Directory(p.join(dir.path, 'Anysend'));
        if (!saveDir.existsSync()) {
          saveDir.createSync(recursive: true);
        }
        final savePath = p.join(
          saveDir.path,
          '${DateTime.now().millisecondsSinceEpoch}_$safeName',
        );
        final sink = File(savePath).openWrite();
        await sink.addStream(req);
        await sink.flush();
        await sink.close();
        final meta = <String, String>{};
        req.headers.forEach((name, values) {
          if (name.startsWith('x-anysend-') && values.isNotEmpty) {
            meta[name] = Uri.decodeComponent(values.first);
          }
        });
        onDirectFileReceived?.call(safeName, savePath, meta);
        req.response.statusCode = HttpStatus.ok;
        req.response.write('{"ok":true}');
        await req.response.close();
        return;
      } else {
        req.response.statusCode = HttpStatus.notFound;
      }
    } catch (_) {
      req.response.statusCode = HttpStatus.internalServerError;
    }
    await req.response.close();
  }

  Future<void> stop() async {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _pruneTimer?.cancel();
    _pruneTimer = null;
    _udpSocket?.close();
    _udpSocket = null;
    await _httpServer?.close(force: true);
    _httpServer = null;
    peers.clear();
  }
}
