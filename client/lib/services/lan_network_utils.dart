/// Pure IPv4 helpers shared by LAN discovery and its unit tests.
class LanNetworkUtils {
  LanNetworkUtils._();

  static const _virtualNameMarkers = <String>[
    'vethernet',
    'wsl',
    'docker',
    'vmware',
    'virtualbox',
    'vbox',
    'hyper-v',
    'hyperv',
    'tailscale',
    'zerotier',
    'clash',
    'mihomo',
    'sing-box',
    'hiddify',
    'nekoray',
    'wintun',
    'wireguard',
    'openvpn',
    'protonvpn',
    'windscribe',
    'tunnel',
    'proxy',
    'vpn',
    'utun',
    'br-',
    'veth',
    'ppp',
  ];

  static bool isVirtualInterfaceName(String name) {
    final lower = name.toLowerCase();
    return _virtualNameMarkers.any(lower.contains) ||
        lower.startsWith('tun') ||
        lower.startsWith('tap') ||
        lower.startsWith('wg');
  }

  /// Rejects addresses that cannot be a useful IPv4 LAN source.
  static bool isUsableIpv4Address(String address) {
    final value = _parseIpv4(address);
    if (value == null) return false;
    final first = (value >> 24) & 0xff;
    final second = (value >> 16) & 0xff;
    final inBenchmarkRange = first == 198 && (second == 18 || second == 19);
    return value != 0 &&
        first != 127 && // loopback
        !(first == 169 && second == 254) && // link-local/APIPA
        !inBenchmarkRange && // commonly assigned to VPN/TUN adapters
        !(first >= 224 && first <= 239) && // multicast
        value != 0xffffffff;
  }

  static bool isInSameSubnet(
    String localAddress,
    int prefixLength,
    String peerAddress,
  ) {
    final local = _parseIpv4(localAddress);
    final peer = _parseIpv4(peerAddress);
    if (local == null ||
        peer == null ||
        prefixLength < 1 ||
        prefixLength > 32) {
      return false;
    }
    final mask = prefixLength == 32
        ? 0xffffffff
        : (0xffffffff << (32 - prefixLength)) & 0xffffffff;
    return (local & mask) == (peer & mask);
  }

  /// Returns a directed broadcast address for ordinary subnets (/1..../30).
  static String? directedBroadcast(String address, int prefixLength) {
    final ip = _parseIpv4(address);
    if (ip == null || prefixLength < 1 || prefixLength >= 31) return null;
    final mask = (0xffffffff << (32 - prefixLength)) & 0xffffffff;
    final broadcast = (ip & mask) | (~mask & 0xffffffff);
    return '${(broadcast >> 24) & 0xff}.'
        '${(broadcast >> 16) & 0xff}.'
        '${(broadcast >> 8) & 0xff}.'
        '${broadcast & 0xff}';
  }

  static int? _parseIpv4(String address) {
    final parts = address.split('.');
    if (parts.length != 4) return null;
    var value = 0;
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return null;
      value = (value << 8) | octet;
    }
    return value;
  }
}
