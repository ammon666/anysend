import 'package:flutter_test/flutter_test.dart';

import 'package:anysend_client/services/system_proxy.dart';

void main() {
  group('SystemProxyConfig', () {
    test('single host:port applies to both http and https', () {
      final c = SystemProxyConfig.parse(enable: true, server: '127.0.0.1:7890');
      expect(c.enabled, isTrue);
      expect(
        c.findProxy(Uri.parse('https://api.github.com')),
        'PROXY 127.0.0.1:7890',
      );
      expect(
        c.findProxy(Uri.parse('http://example.com')),
        'PROXY 127.0.0.1:7890',
      );
    });

    test('parses per-protocol list and ignores socks-only entries', () {
      final c = SystemProxyConfig.parse(
        enable: true,
        server: 'http=127.0.0.1:8080;https=127.0.0.1:8443;socks=127.0.0.1:1080',
      );
      expect(
        c.findProxy(Uri.parse('http://example.com')),
        'PROXY 127.0.0.1:8080',
      );
      expect(
        c.findProxy(Uri.parse('https://api.github.com')),
        'PROXY 127.0.0.1:8443',
      );

      final socks = SystemProxyConfig.parse(
        enable: true,
        server: 'socks=127.0.0.1:1080',
      );
      expect(socks.enabled, isFalse);
      expect(socks.findProxy(Uri.parse('https://api.github.com')), 'DIRECT');
    });

    test('disabled when ProxyEnable is false or server empty', () {
      expect(
        SystemProxyConfig.parse(
          enable: false,
          server: '127.0.0.1:7890',
        ).enabled,
        isFalse,
      );
      expect(
        SystemProxyConfig.parse(enable: true, server: '  ').enabled,
        isFalse,
      );
    });

    test('strips protocol prefix and trailing slash', () {
      final c = SystemProxyConfig.parse(
        enable: true,
        server: 'http://127.0.0.1:7890/',
      );
      expect(
        c.findProxy(Uri.parse('https://api.github.com')),
        'PROXY 127.0.0.1:7890',
      );
    });

    test('honors ProxyOverride with local/wildcard/domain rules', () {
      final c = SystemProxyConfig.parse(
        enable: true,
        server: '127.0.0.1:7890',
        override: '<local>;*.local;example.org',
      );
      expect(c.findProxy(Uri.parse('http://localhost')), 'DIRECT');
      expect(c.findProxy(Uri.parse('http://printer.local')), 'DIRECT');
      expect(c.findProxy(Uri.parse('https://sub.example.org')), 'DIRECT');
      expect(
        c.findProxy(Uri.parse('https://api.github.com')),
        'PROXY 127.0.0.1:7890',
      );
    });
  });
}
