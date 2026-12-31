import 'dart:io';

/// Windows 系统代理（Internet 选项 → 连接 → 局域网设置）解析结果。
///
/// Dart 的 `HttpClient` 默认只连直连，不会自动读取 Windows 注册表里的系统代理，
/// 所以开代理的用户下载 GitHub 更新时会卡住/失败。这里读取注册表并转成
/// `HttpClient.findProxy` 需要的格式。
class SystemProxyConfig {
  const SystemProxyConfig({
    this.httpProxy,
    this.httpsProxy,
    this.override = '',
  });

  static const SystemProxyConfig disabled = SystemProxyConfig();

  final String? httpProxy;
  final String? httpsProxy;

  /// 绕过代理的地址规则（分号分隔，对应 ProxyOverride）
  final String override;

  bool get enabled => httpProxy != null || httpsProxy != null;

  /// 配置指纹：代理开关/地址变化时用于重建 HTTP 客户端
  String get signature =>
      enabled ? '${httpProxy ?? ''}|${httpsProxy ?? ''}|$override' : '';

  /// 给 `HttpClient.findProxy` 使用的同步回调。
  String findProxy(Uri uri) {
    if (!enabled) return 'DIRECT';
    final host = uri.host.toLowerCase();
    if (_matchesOverride(host)) return 'DIRECT';
    final proxy = uri.scheme == 'https'
        ? (httpsProxy ?? httpProxy)
        : (httpProxy ?? httpsProxy);
    if (proxy == null || proxy.isEmpty) return 'DIRECT';
    return 'PROXY $proxy';
  }

  bool _matchesOverride(String host) {
    for (final raw in override.split(';')) {
      var rule = raw.trim().toLowerCase();
      if (rule.isEmpty) continue;
      if (rule == '<local>') {
        if (!host.contains('.')) return true;
        continue;
      }
      // 规则里偶尔会带协议或端口，只匹配主机名部分
      rule = rule.replaceFirst(RegExp(r'^[a-z][a-z0-9+.-]*://'), '');
      final colon = rule.lastIndexOf(':');
      if (colon > 0 && !rule.substring(colon).contains('*')) {
        rule = rule.substring(0, colon);
      }
      if (rule.isEmpty) continue;
      if (rule.contains('*')) {
        final pattern = RegExp(
          '^${rule.split('*').map(RegExp.escape).join('.*')}\$',
        );
        if (pattern.hasMatch(host)) return true;
      } else if (host == rule || host.endsWith('.$rule')) {
        return true;
      }
    }
    return false;
  }

  /// 解析 `ProxyEnable` / `ProxyServer` / `ProxyOverride`。
  ///
  /// `ProxyServer` 可以是单个 `host:port`（对所有协议生效），也可以是
  /// `http=host:port;https=host:port;socks=host:port` 这种按协议列出的形式。
  /// Dart 的 HttpClient 只支持 HTTP 代理，socks 项会被忽略。
  static SystemProxyConfig parse({
    required bool enable,
    required String server,
    String override = '',
  }) {
    if (!enable) return disabled;
    final raw = server.trim();
    if (raw.isEmpty) return disabled;

    String? http;
    String? https;
    if (!raw.contains('=')) {
      final proxy = _normalizeProxy(raw);
      if (proxy == null) return disabled;
      http = proxy;
      https = proxy;
    } else {
      for (final part in raw.split(';')) {
        final idx = part.indexOf('=');
        if (idx <= 0) continue;
        final key = part.substring(0, idx).trim().toLowerCase();
        final value = _normalizeProxy(part.substring(idx + 1));
        if (value == null) continue;
        if (key == 'http') http = value;
        if (key == 'https') https = value;
      }
    }

    if (http == null && https == null) return disabled;
    return SystemProxyConfig(
      httpProxy: http,
      httpsProxy: https,
      override: override,
    );
  }

  static String? _normalizeProxy(String value) {
    var v = value.trim();
    if (v.isEmpty) return null;
    final lower = v.toLowerCase();
    // Dart HttpClient.findProxy 不支持 SOCKS 代理
    if (lower.startsWith('socks')) return null;
    if (lower.startsWith('http://')) {
      v = v.substring('http://'.length);
    } else if (lower.startsWith('https://')) {
      v = v.substring('https://'.length);
    }
    v = v.replaceAll(RegExp(r'/+$'), '');
    return v.isEmpty ? null : v;
  }

  /// 读取当前 Windows 用户系统代理；非 Windows 或读取失败返回 disabled。
  static SystemProxyConfig read() {
    if (!Platform.isWindows) return disabled;
    try {
      final result = Process.runSync('reg', [
        'query',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
      ]);
      if (result.exitCode != 0) return disabled;
      var enable = false;
      var server = '';
      var override = '';
      final re = RegExp(
        r'^\s*(ProxyEnable|ProxyServer|ProxyOverride)\s+(REG_\w+)\s+(.*)$',
      );
      for (final line in result.stdout.toString().split(RegExp(r'\r?\n'))) {
        final m = re.firstMatch(line);
        if (m == null) continue;
        final name = m.group(1);
        final value = m.group(3)!.trim();
        if (name == 'ProxyEnable') {
          enable = value == '0x1' || value == '1';
        } else if (name == 'ProxyServer') {
          server = value;
        } else if (name == 'ProxyOverride') {
          override = value;
        }
      }
      return parse(enable: enable, server: server, override: override);
    } catch (_) {
      return disabled;
    }
  }
}
