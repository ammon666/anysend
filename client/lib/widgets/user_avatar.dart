import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

/// 头像持久缓存接口（由 StorageService 注入）：命中本地缓存就不再请求服务器
abstract class AvatarPersist {
  Future<String?> readAvatar(String key);
  Future<void> writeAvatar(String key, String base64Value);
  Future<void> removeAvatar(String key);
}

/// 头像缓存：URL 里带版本号（`<user_id>.v<n>.png`）。
/// 版本没变 → URL 不变 → 直接吃内存/本地缓存，绝不会重复拉取（「不改就不拉」）。
class AvatarCache {
  static AvatarPersist? persist;

  static final Map<String, Uint8List> memory = <String, Uint8List>{};
  static final List<String> _order = <String>[];
  static final Map<String, Future<Uint8List?>> _inflight =
      <String, Future<Uint8List?>>{};

  static const int maxEntries = 40;
  static const int persistMaxBytes = 512 * 1024;

  static String url(String baseUrl, String userId, int version) {
    final base =
        baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    return '$base/avatars/$userId.v$version.png';
  }

  static void _touch(String key) {
    _order.remove(key);
    _order.add(key);
    while (_order.length > maxEntries) {
      final old = _order.removeAt(0);
      memory.remove(old);
    }
  }

  /// 取头像字节：内存 → 本地持久缓存 → 网络（同一 URL 并发只发一次请求）
  static Future<Uint8List?> fetch(String fullUrl) {
    final hit = memory[fullUrl];
    if (hit != null) {
      _touch(fullUrl);
      return Future<Uint8List?>.value(hit);
    }
    final running = _inflight[fullUrl];
    if (running != null) return running;
    final task = _load(fullUrl);
    _inflight[fullUrl] = task;
    unawaited(task.whenComplete(() => _inflight.remove(fullUrl)));
    return task;
  }

  static Future<Uint8List?> _load(String fullUrl) async {
    final p = persist;
    if (p != null) {
      try {
        final cached = await p.readAvatar(fullUrl);
        if (cached != null && cached.isNotEmpty) {
          final bytes = base64Decode(cached);
          memory[fullUrl] = bytes;
          _touch(fullUrl);
          return bytes;
        }
      } catch (_) {
        // 本地缓存异常时忽略，回落到网络
      }
    }
    try {
      final resp = await http
          .get(Uri.parse(fullUrl))
          .timeout(const Duration(seconds: 12));
      if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
        memory[fullUrl] = resp.bodyBytes;
        _touch(fullUrl);
        if (p != null && resp.bodyBytes.lengthInBytes <= persistMaxBytes) {
          unawaited(p.writeAvatar(fullUrl, base64Encode(resp.bodyBytes)));
        }
        return resp.bodyBytes;
      }
    } catch (_) {
      // 离线或服务器不可达：返回 null，由组件回落到默认生成头像
    }
    return null;
  }

  static void clearAll() {
    memory.clear();
    _order.clear();
  }
}

/// 与网页端 user.html 完全一致的默认头像算法：
/// FNV-1a(32bit，按 UTF-16 code unit) 取色 + 用户名首字符大写
class DefaultAvatar {
  static const List<int> palette = <int>[
    0xFF4F7CFF, 0xFF12A394, 0xFF7A5AF8, 0xFFE8703A, //
    0xFF2E9E5B, 0xFFD6455D, 0xFF0091EA, 0xFFB87333, //
    0xFF5C6BC0, 0xFF00ACC1, 0xFFE0A500, 0xFFE0508F, //
  ];

  static int fnv1a32(String input) {
    var h = 0x811c9dc5;
    for (var i = 0; i < input.length; i++) {
      h = ((h ^ input.codeUnitAt(i)) * 16777619) & 0xFFFFFFFF;
    }
    return h;
  }

  static Color colorFor(String username) =>
      Color(palette[fnv1a32(username) % palette.length]);

  static String initial(String username) {
    final trimmed = username.trim();
    if (trimmed.isEmpty) return '?';
    return trimmed.substring(0, 1).toUpperCase();
  }
}

/// 按用户名即时生成的圆形头像（用户未设置自定义头像时使用）
class GeneratedAvatar extends StatelessWidget {
  const GeneratedAvatar({super.key, required this.username, this.size = 40});

  final String username;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: DefaultAvatar.colorFor(username),
        shape: BoxShape.circle,
      ),
      child: Text(
        DefaultAvatar.initial(username),
        style: TextStyle(
          color: Colors.white,
          fontSize: (size * 0.52).roundToDouble(),
          fontWeight: FontWeight.w600,
          height: 1.0,
        ),
      ),
    );
  }
}

/// 用户头像组件：自定义头像（带两级缓存）+ 默认生成头像 + 可选在线状态点
class UserAvatar extends StatefulWidget {
  const UserAvatar({
    super.key,
    required this.userId,
    required this.username,
    this.avatarVersion = 0,
    this.baseUrl,
    this.size = 40,
    this.online,
    this.showPresence = false,
    this.borderColor,
  });

  final String userId;
  final String username;
  final int avatarVersion;
  final String? baseUrl;
  final double size;
  final bool? online;
  final bool showPresence;
  final Color? borderColor;

  @override
  State<UserAvatar> createState() => _UserAvatarState();
}

class _UserAvatarState extends State<UserAvatar> {
  Uint8List? _bytes;
  String? _loadedUrl;

  String? get _url {
    final base = widget.baseUrl;
    if (base == null || base.isEmpty || widget.avatarVersion <= 0) return null;
    return AvatarCache.url(base, widget.userId, widget.avatarVersion);
  }

  @override
  void initState() {
    super.initState();
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(covariant UserAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.userId != widget.userId ||
        oldWidget.avatarVersion != widget.avatarVersion ||
        oldWidget.baseUrl != widget.baseUrl) {
      _scheduleLoad();
    }
  }

  void _scheduleLoad() {
    final url = _url;
    if (url == null) {
      _bytes = null;
      _loadedUrl = null;
      return;
    }
    if (_loadedUrl == url) return;
    _loadedUrl = url;
    final cached = AvatarCache.memory[url];
    if (cached != null) {
      _bytes = cached;
      return;
    }
    AvatarCache.fetch(url).then((bytes) {
      if (!mounted) return;
      if (_loadedUrl != url) return;
      setState(() => _bytes = bytes);
    });
  }

  Widget _core() {
    final bytes = _bytes;
    if (bytes != null) {
      return ClipOval(
        child: Image.memory(
          bytes,
          width: widget.size,
          height: widget.size,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) =>
              GeneratedAvatar(username: widget.username, size: widget.size),
        ),
      );
    }
    return GeneratedAvatar(username: widget.username, size: widget.size);
  }

  @override
  Widget build(BuildContext context) {
    final border = widget.borderColor;
    final avatar = Container(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: border == null ? null : Border.all(color: border, width: 1.2),
      ),
      child: _core(),
    );
    if (!widget.showPresence || widget.online == null) return avatar;
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          avatar,
          Positioned(
            right: -1,
            bottom: -1,
            child: Container(
              width: widget.size * 0.28,
              height: widget.size * 0.28,
              decoration: BoxDecoration(
                color: widget.online!
                    ? const Color(0xFF2E9E5B)
                    : const Color(0xFF99A0B0),
                shape: BoxShape.circle,
                border: Border.all(
                  color: Theme.of(context).colorScheme.surface,
                  width: 1.6,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
