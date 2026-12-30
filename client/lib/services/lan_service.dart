import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_models.dart';
import 'lan_network_utils.dart';

/// LAN discovery (UDP 53318) and the embedded HTTP direct-transfer service.
/// Outbound traffic is bound to a physical LAN IPv4 address so a VPN/TUN
/// default route or system proxy cannot silently take over a local transfer.
class LanService {
  static const int discoveryPort = 53318;
  static const int _maxDirectInterfaces = 3;
  static const Duration _probeTimeout = Duration(milliseconds: 450);

  RawDatagramSocket? _udpSocket;
  final Map<String, RawDatagramSocket> _sendSockets = {};
  HttpServer? _httpServer;
  Timer? _beaconTimer;
  Timer? _pruneTimer;
  bool _beaconInProgress = false;

  final Map<String, LanPeer> peers = {};
  int? _httpPort;

  /// Diagnostic snapshot fields shown in Settings.
  int lastBeaconTargetCount = 0;
  DateTime? lastBeaconAt;
  int beaconsSent = 0;
  int packetsReceived = 0;
  String lastPacketSource = '';
  int directOk = 0;
  int directFail = 0;
  int beaconSendErrors = 0;
  String lastBeaconError = '';
  String lastBeaconInterfaces = '';
  String lastDirectSource = '';
  String lastDirectError = '';
  String lastStartError = '';
  String lastIncomingError = '';

  String _diagnosticDetailsForSettings() {
    final details = <String>[];
    if (lastDirectError.isNotEmpty) details.add('direct: $lastDirectError');
    if (lastBeaconError.isNotEmpty) details.add('beacon: $lastBeaconError');
    if (lastStartError.isNotEmpty) details.add('start: $lastStartError');
    if (lastIncomingError.isNotEmpty) {
      details.add('incoming: $lastIncomingError');
    }
    if (lastBeaconInterfaces.isNotEmpty) {
      details.add('interfaces: $lastBeaconInterfaces');
    }
    if (lastDirectSource.isNotEmpty) {
      details.add('direct path: $lastDirectSource');
    }
    return details.join('; ');
  }

  Map<String, dynamic> diagnostics() => {
    'beaconsSent': beaconsSent,
    'lastBeaconTargets': lastBeaconTargetCount,
    'packetsReceived': packetsReceived,
    'lastPacketSource': lastPacketSource,
    'peerCount': peers.values.where((v) => v.isFresh).length,
    'directOk': directOk,
    'directFail': directFail,
    'lastDirectSource': lastDirectSource,
    // The existing Settings diagnostic UI reads this field. Include LAN
    // discovery/start/incoming errors too so failures remain visible without
    // requiring a change to unrelated controller/UI code.
    'lastDirectError': _diagnosticDetailsForSettings(),
    'lastDirectFailure': lastDirectError,
    'beaconSendErrors': beaconSendErrors,
    'lastBeaconError': lastBeaconError,
    'lastBeaconInterfaces': lastBeaconInterfaces,
    'lastStartError': lastStartError,
    'lastIncomingError': lastIncomingError,
  };

  void Function(Map<String, dynamic> messageJson)? onDirectMessage;
  void Function(String fileName, String savedPath, Map<String, String> meta)?
  onDirectFileReceived;
  void Function()? onPeersChanged;

  static const String _kKnownPeersKey = 'lan_known_peers_v1';
  final Map<String, String> _rememberedIps = {};

  Future<void> _loadRememberedPeers() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kKnownPeersKey);
      if (raw == null || raw.isEmpty) return;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      _rememberedIps
        ..clear()
        ..addAll(m.map((key, value) => MapEntry(key, value as String)));
    } catch (_) {
      // Stale/corrupt cache must not prevent discovery from starting.
    }
  }

  Future<void> _rememberPeerIp(String deviceId, String ip) async {
    if (deviceId.isEmpty || ip.isEmpty || _rememberedIps[deviceId] == ip) {
      return;
    }
    _rememberedIps[deviceId] = ip;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kKnownPeersKey, jsonEncode(_rememberedIps));
    } catch (_) {}
  }

  Future<void> start(ClientSession session) async {
    await stop();
    lastStartError = '';
    lastBeaconError = '';
    await _loadRememberedPeers();

    try {
      _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      _httpPort = _httpServer!.port;
      _httpServer!.listen(_handleHttpRequest);
    } catch (e) {
      lastStartError = 'HTTP LAN listener bind failed: $e';
      return;
    }

    try {
      // Listen on all interfaces, but never use this wildcard-bound socket to
      // send. Each outbound datagram uses a separate socket bound to the
      // physical interface's local IPv4 address.
      _udpSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
        reusePort: false,
      );
      _udpSocket!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _udpSocket?.receive();
        if (dg != null) _handleUdpPacket(dg, session);
      });
      unawaited(_sendBeacon(session));
      _beaconTimer = Timer.periodic(
        const Duration(seconds: 3),
        (_) => unawaited(_sendBeacon(session)),
      );
      _pruneTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        final before = peers.length;
        peers.removeWhere((_, peer) => !peer.isFresh);
        if (peers.length != before) onPeersChanged?.call();
      });
    } catch (e) {
      lastStartError = 'UDP discovery listener bind failed: $e';
      lastBeaconError = lastStartError;
      // HTTP direct listener remains available; discovery falls back to Hub.
    }
  }

  Future<List<_LanInterfaceAddress>> _eligibleInterfaceAddresses() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
    final result = <_LanInterfaceAddress>[];
    for (final interface in interfaces) {
      if (LanNetworkUtils.isVirtualInterfaceName(interface.name)) continue;
      for (final address in interface.addresses) {
        final ip = address.address;
        if (!LanNetworkUtils.isUsableIpv4Address(ip)) continue;
        result.add(
          _LanInterfaceAddress(
            interfaceName: interface.name,
            interfaceIndex: interface.index,
            ip: ip,
            prefixLength: address.prefixLength,
            broadcast: address.broadcast?.address,
          ),
        );
      }
    }
    result.sort((a, b) {
      final byPriority = a.priority.compareTo(b.priority);
      if (byPriority != 0) return byPriority;
      final byName = a.interfaceName.toLowerCase().compareTo(
        b.interfaceName.toLowerCase(),
      );
      if (byName != 0) return byName;
      return a.interfaceIndex.compareTo(b.interfaceIndex);
    });
    return result;
  }

  Future<List<String>> _refreshSendSockets(
    List<_LanInterfaceAddress> interfaces,
  ) async {
    final failures = <String>[];
    final activeIps = interfaces.map((interface) => interface.ip).toSet();
    for (final ip in _sendSockets.keys.toList()) {
      if (activeIps.contains(ip)) continue;
      _sendSockets.remove(ip)?.close();
    }
    for (final interface in interfaces) {
      if (_sendSockets.containsKey(interface.ip)) continue;
      try {
        final socket = await RawDatagramSocket.bind(
          InternetAddress(interface.ip),
          0,
          reuseAddress: false,
        );
        socket.broadcastEnabled = true;
        _sendSockets[interface.ip] = socket;
      } catch (e) {
        beaconSendErrors++;
        failures.add(
          'bind ${interface.interfaceName}/${interface.ip} for UDP send failed: $e',
        );
      }
    }
    return failures;
  }

  Future<void> _sendBeacon(ClientSession session) async {
    if (_udpSocket == null || _httpPort == null || _beaconInProgress) return;
    _beaconInProgress = true;
    try {
      final interfaces = await _eligibleInterfaceAddresses();
      final failures = await _refreshSendSockets(interfaces);
      lastBeaconInterfaces = interfaces
          .where((interface) => _sendSockets.containsKey(interface.ip))
          .map((interface) => '${interface.interfaceName}/${interface.ip}')
          .join(', ');

      final payload = jsonEncode({
        'magic': 'anysend-lan-v1',
        'device_id': session.deviceId,
        'user_id': session.userId,
        'device_name': session.deviceName,
        'http_port': _httpPort,
        'public_key': session.publicKey,
      });
      final data = utf8.encode(payload);
      var sent = 0;

      for (final interface in interfaces) {
        final socket = _sendSockets[interface.ip];
        if (socket == null) continue;
        final targets = <String>{'255.255.255.255'};
        final directed =
            interface.broadcast ??
            LanNetworkUtils.directedBroadcast(
              interface.ip,
              interface.prefixLength,
            );
        if (directed != null && directed != '255.255.255.255') {
          targets.add(directed);
        }
        for (final rememberedIp in _rememberedIps.values) {
          if (LanNetworkUtils.isInSameSubnet(
            interface.ip,
            interface.prefixLength,
            rememberedIp,
          )) {
            targets.add(rememberedIp);
          }
        }

        for (final target in targets) {
          if (target == interface.ip) continue;
          try {
            if (socket.send(data, InternetAddress(target), discoveryPort) > 0) {
              sent++;
            }
          } catch (e) {
            beaconSendErrors++;
            failures.add(
              '${interface.interfaceName}/${interface.ip}->$target: $e',
            );
          }
        }
      }

      lastBeaconTargetCount = sent;
      lastBeaconAt = DateTime.now();
      beaconsSent++;
      if (interfaces.isEmpty) {
        lastBeaconError = 'no eligible physical IPv4 LAN interface found';
      } else if (sent == 0) {
        lastBeaconError = failures.isNotEmpty
            ? failures.last
            : 'no UDP beacon could be sent; interfaces: $lastBeaconInterfaces';
      } else {
        lastBeaconError = failures.isEmpty
            ? ''
            : '${failures.length} send error(s), last: ${failures.last}';
      }
    } catch (e) {
      beaconSendErrors++;
      lastBeaconError = 'LAN interface enumeration/beacon failed: $e';
    } finally {
      _beaconInProgress = false;
    }
  }

  void _handleUdpPacket(Datagram datagram, ClientSession session) {
    try {
      final raw = utf8.decode(datagram.data);
      final json = jsonDecode(raw) as Map<String, dynamic>;
      if (json['magic'] != 'anysend-lan-v1') return;
      packetsReceived++;
      lastPacketSource = datagram.address.address;
      final deviceId = json['device_id'] as String?;
      if (deviceId == null || deviceId == session.deviceId) return;

      final peer = LanPeer(
        deviceId: deviceId,
        userId: json['user_id'] as String? ?? '',
        deviceName: json['device_name'] as String? ?? 'Unknown',
        ip: datagram.address.address,
        httpPort: (json['http_port'] as num?)?.toInt() ?? 0,
        publicKey: json['public_key'] as String? ?? '',
        lastSeen: DateTime.now(),
      );
      final existed = peers.containsKey(deviceId);
      peers[deviceId] = peer;
      unawaited(_rememberPeerIp(deviceId, peer.ip));
      if (!existed) onPeersChanged?.call();
    } catch (_) {
      // Ignore non-AnySend packets on the shared discovery port.
    }
  }

  LanPeer? findFreshPeerByDeviceId(String deviceId) {
    final peer = peers[deviceId];
    if (peer == null || !peer.isFresh || peer.httpPort <= 0) return null;
    return peer;
  }

  Future<List<_LanInterfaceAddress>> _candidateInterfacesForPeer(
    String peerIp,
  ) async {
    final peer = InternetAddress.tryParse(peerIp);
    if (peer == null || peer.type != InternetAddressType.IPv4) return const [];
    final interfaces = await _eligibleInterfaceAddresses();
    return interfaces
        .where(
          (interface) => LanNetworkUtils.isInSameSubnet(
            interface.ip,
            interface.prefixLength,
            peerIp,
          ),
        )
        .take(_maxDirectInterfaces)
        .toList();
  }

  Future<_LanInterfaceAddress?> _probeDirectRoute(LanPeer peer) async {
    late final List<_LanInterfaceAddress> candidates;
    try {
      candidates = await _candidateInterfacesForPeer(peer.ip);
    } catch (e) {
      lastDirectSource = '';
      lastDirectError = 'physical LAN interface lookup failed: $e';
      return null;
    }
    if (candidates.isEmpty) {
      lastDirectSource = '';
      lastDirectError =
          'no physical LAN interface shares a subnet with ${peer.ip}';
      return null;
    }

    for (final candidate in candidates) {
      Socket? socket;
      try {
        socket = await Socket.connect(
          peer.ip,
          peer.httpPort,
          sourceAddress: InternetAddress(candidate.ip),
          timeout: _probeTimeout,
        );
        socket.destroy();
        lastDirectSource =
            '${candidate.interfaceName}/${candidate.ip} -> ${peer.ip}:${peer.httpPort}';
        return candidate;
      } catch (e) {
        socket?.destroy();
        lastDirectSource =
            '${candidate.interfaceName}/${candidate.ip} -> ${peer.ip}:${peer.httpPort}';
        lastDirectError = 'TCP probe failed: $e';
      }
    }
    return null;
  }

  Future<http.Response?> _postDirect(
    LanPeer peer, {
    required String path,
    Map<String, String>? queryParameters,
    required Map<String, String> headers,
    required Object body,
    required Duration timeout,
  }) async {
    final source = await _probeDirectRoute(peer);
    if (source == null) return null;

    final ioClient = HttpClient();
    ioClient.findProxy = (_) => 'DIRECT';
    ioClient.connectionTimeout = _probeTimeout;
    ioClient.connectionFactory = (uri, proxyHost, proxyPort) {
      if (proxyHost != null || proxyPort != null) {
        throw HttpException('LAN direct request unexpectedly selected proxy');
      }
      return Socket.startConnect(
        uri.host,
        uri.port,
        sourceAddress: InternetAddress(source.ip),
      );
    };
    final client = IOClient(ioClient);
    final uri = Uri(
      scheme: 'http',
      host: peer.ip,
      port: peer.httpPort,
      path: path,
      queryParameters: queryParameters,
    );
    try {
      return await client
          .post(uri, headers: headers, body: body)
          .timeout(timeout);
    } catch (e) {
      lastDirectError =
          'HTTP direct request via ${source.interfaceName}/${source.ip} '
          'to ${peer.ip}:${peer.httpPort} failed: $e';
      return null;
    } finally {
      client.close();
    }
  }

  Future<bool> sendDirectMessage(
    LanPeer peer,
    Map<String, dynamic> payload,
  ) async {
    final response = await _postDirect(
      peer,
      path: '/lan/message',
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode(payload),
      timeout: const Duration(milliseconds: 1600),
    );
    if (response?.statusCode == HttpStatus.ok) {
      directOk++;
      lastDirectError = '';
      return true;
    }
    directFail++;
    if (response != null) {
      lastDirectError =
          'HTTP ${response.statusCode} from ${peer.ip}:${peer.httpPort}';
    }
    return false;
  }

  Future<bool> sendDirectFile(
    LanPeer peer, {
    required String fileName,
    required Uint8List bytes,
    required Map<String, String> metaHeaders,
  }) async {
    final response = await _postDirect(
      peer,
      path: '/lan/file',
      queryParameters: {'name': fileName},
      headers: {'Content-Type': 'application/octet-stream', ...metaHeaders},
      body: bytes,
      timeout: const Duration(minutes: 5),
    );
    if (response?.statusCode == HttpStatus.ok) {
      directOk++;
      lastDirectError = '';
      return true;
    }
    directFail++;
    if (response != null) {
      lastDirectError =
          'HTTP ${response.statusCode} from ${peer.ip}:${peer.httpPort}';
    }
    return false;
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    try {
      if (request.method == 'POST' && request.uri.path == '/lan/message') {
        final body = await utf8.decoder.bind(request).join();
        final data = jsonDecode(body) as Map<String, dynamic>;
        onDirectMessage?.call(data);
        request.response.statusCode = HttpStatus.ok;
        request.response.write('{"ok":true}');
      } else if (request.method == 'POST' && request.uri.path == '/lan/file') {
        final fileName =
            request.uri.queryParameters['name'] ??
            'file_${DateTime.now().millisecondsSinceEpoch}';
        final safeName = p.basename(fileName);
        final dir = await getApplicationDocumentsDirectory();
        final saveDir = Directory(p.join(dir.path, 'Anysend'));
        if (!saveDir.existsSync()) saveDir.createSync(recursive: true);
        final savePath = p.join(
          saveDir.path,
          '${DateTime.now().millisecondsSinceEpoch}_$safeName',
        );
        final sink = File(savePath).openWrite();
        await sink.addStream(request);
        await sink.flush();
        await sink.close();
        final meta = <String, String>{};
        request.headers.forEach((name, values) {
          if (name.startsWith('x-anysend-') && values.isNotEmpty) {
            meta[name] = Uri.decodeComponent(values.first);
          }
        });
        onDirectFileReceived?.call(safeName, savePath, meta);
        request.response.statusCode = HttpStatus.ok;
        request.response.write('{"ok":true}');
        await request.response.close();
        return;
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
    } catch (e) {
      lastIncomingError = 'incoming LAN HTTP request failed: $e';
      request.response.statusCode = HttpStatus.internalServerError;
    }
    await request.response.close();
  }

  Future<void> stop() async {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _pruneTimer?.cancel();
    _pruneTimer = null;
    _udpSocket?.close();
    _udpSocket = null;
    for (final socket in _sendSockets.values) {
      socket.close();
    }
    _sendSockets.clear();
    await _httpServer?.close(force: true);
    _httpServer = null;
    _httpPort = null;
    peers.clear();
  }
}

class _LanInterfaceAddress {
  final String interfaceName;
  final int interfaceIndex;
  final String ip;
  final int prefixLength;
  final String? broadcast;

  const _LanInterfaceAddress({
    required this.interfaceName,
    required this.interfaceIndex,
    required this.ip,
    required this.prefixLength,
    required this.broadcast,
  });

  int get priority {
    final lower = interfaceName.toLowerCase();
    if (lower.contains('ethernet') ||
        lower.contains('wi-fi') ||
        lower.contains('wifi') ||
        lower.contains('wlan')) {
      return 0;
    }
    return 1;
  }
}
