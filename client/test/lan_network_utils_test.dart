import 'package:anysend_client/services/lan_network_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('LanNetworkUtils', () {
    test('filters common Windows and VPN virtual adapter names', () {
      for (final name in [
        'vEthernet (Default Switch)',
        'Wintun Userspace Tunnel',
        'Mihomo',
        'Clash Verge',
        'WireGuard Tunnel',
        'TAP-Windows Adapter',
        'Docker Network',
      ]) {
        expect(
          LanNetworkUtils.isVirtualInterfaceName(name),
          isTrue,
          reason: name,
        );
      }
      expect(LanNetworkUtils.isVirtualInterfaceName('Wi-Fi'), isFalse);
      expect(LanNetworkUtils.isVirtualInterfaceName('Ethernet'), isFalse);
    });

    test(
      'accepts ordinary IPv4 sources and rejects non-LAN utility addresses',
      () {
        expect(LanNetworkUtils.isUsableIpv4Address('192.168.1.25'), isTrue);
        expect(LanNetworkUtils.isUsableIpv4Address('10.0.0.8'), isTrue);
        expect(LanNetworkUtils.isUsableIpv4Address('0.0.0.0'), isFalse);
        expect(LanNetworkUtils.isUsableIpv4Address('127.0.0.1'), isFalse);
        expect(LanNetworkUtils.isUsableIpv4Address('169.254.1.2'), isFalse);
        expect(LanNetworkUtils.isUsableIpv4Address('224.0.0.1'), isFalse);
        expect(LanNetworkUtils.isUsableIpv4Address('198.18.0.1'), isFalse);
        expect(LanNetworkUtils.isUsableIpv4Address('999.1.1.1'), isFalse);
      },
    );

    test('matches peers only on the local interface subnet', () {
      expect(
        LanNetworkUtils.isInSameSubnet('192.168.10.5', 24, '192.168.10.90'),
        isTrue,
      );
      expect(
        LanNetworkUtils.isInSameSubnet('192.168.10.5', 24, '192.168.11.90'),
        isFalse,
      );
      expect(
        LanNetworkUtils.isInSameSubnet('10.20.1.4', 16, '10.20.90.3'),
        isTrue,
      );
      expect(
        LanNetworkUtils.isInSameSubnet('10.20.1.4', 0, '10.20.1.4'),
        isFalse,
      );
    });

    test('computes directed broadcasts for standard LAN masks', () {
      expect(
        LanNetworkUtils.directedBroadcast('192.168.2.13', 24),
        '192.168.2.255',
      );
      expect(LanNetworkUtils.directedBroadcast('10.4.5.6', 16), '10.4.255.255');
      expect(LanNetworkUtils.directedBroadcast('10.4.5.6', 31), isNull);
      expect(LanNetworkUtils.directedBroadcast('10.4.5.6', 32), isNull);
    });
  });
}
