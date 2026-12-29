import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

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

  void Function(Map<String, dynamic> messageJson)? onDirectMessage;
  void Function(String fileName, String savedPath, Map<String, String> meta)?
  onDirectFileReceived;
  void Function()? onPeersChanged;

  Future<void> start(ClientSession session) async {
    await stop();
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
        const Duration(seconds: 4),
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

    // 关键修复：除了受限广播 255.255.255.255，还要对本机每个网卡的
    // 子网定向广播地址各发一份（系统已算好，如 192.168.5.255）。开着 VPN /
    // 虚拟网卡时，受限广播通常从默认路由（VPN 隧道）出去，局域网里根本收
    // 不到；定向广播命中各网段的直连路由，不会被 VPN 默认路由吞掉。
    final targets = <String>{'255.255.255.255'};
    try {
      final ifs = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final itf in ifs) {
        for (final a in itf.addresses) {
          final bc = a.broadcast?.address;
          if (bc != null && bc != '255.255.255.255') targets.add(bc);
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
  }

  void _handleUdpPacket(Datagram dg, ClientSession session) {
    try {
      final raw = utf8.decode(dg.data);
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['magic'] != 'anysend-lan-v1') return;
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
      return resp.statusCode == 200;
    } catch (_) {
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
      return resp.statusCode == 200;
    } catch (_) {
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
