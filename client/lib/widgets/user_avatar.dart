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

  /// 冷启动预热的条目上限与时间预算：预热在 loading 页内完成，
  /// 超预算就放行首帧（未命中的头像退化为淡入补拉，不会白屏）。
  static const int warmMaxEntries = 24;
  static const Duration warmBudget = Duration(milliseconds: 1200);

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

  /// 冷启动预热：把本地已持久化的头像一次性读进内存并预解码进 ImageCache，
  /// 让首帧直接命中自定义头像，消除「默认生成图 → 自定义图」的跳变。
  static Future<void> warmUp(
    Iterable<String> urls, {
    int limit = warmMaxEntries,
    Duration budget = warmBudget,
  }) async {
    final p = persist;
    if (p == null) return;
    final targets = <String>[];
    for (final u in urls) {
      if (u.isEmpty || memory.containsKey(u) || targets.contains(u)) continue;
      targets.add(u);
      if (targets.length >= limit) break;
    }
    if (targets.isEmpty) return;
    try {
      await Future.wait(targets.map(_warmOne)).timeout(budget);
    } catch (_) {
      // 超时 / 本地读异常：已完成的条目照样可用，其余交给首帧后的异步补拉
    }
  }

  static Future<void> _warmOne(String fullUrl) async {
    final p = persist;
    if (p == null) return;
    try {
      final cached = await p.readAvatar(fullUrl);
      if (cached == null || cached.isEmpty) return;
      final bytes = base64Decode(cached);
      if (bytes.isEmpty) return;
      memory[fullUrl] = bytes;
      _touch(fullUrl);
      await _primeDecode(bytes);
    } catch (_) {
      // 单条损坏不影响其它头像
    }
  }

  /// 刚上传/刚拿到的头像直接塞进缓存，避免为已知字节再跑一趟网络
  static void prime(String fullUrl, Uint8List bytes) {
    if (fullUrl.isEmpty || bytes.isEmpty) return;
    memory[fullUrl] = bytes;
    _touch(fullUrl);
    unawaited(_primeDecode(bytes));
    final p = persist;
    if (p != null && bytes.lengthInBytes <= persistMaxBytes) {
      unawaited(p.writeAvatar(fullUrl, base64Encode(bytes)));
    }
  }

  /// 预解码：`Image.memory` 首帧即可命中 ImageCache，不会出现解码空帧
  static Future<void> _primeDecode(Uint8List bytes) async {
    final provider = MemoryImage(bytes);
    final stream = provider.resolve(ImageConfiguration.empty);
    final completer = Completer<void>();
    late ImageStreamListener listener;
    void done() {
      if (!completer.isCompleted) completer.complete();
    }

    listener = ImageStreamListener(
      (_, __) => done(),
      onError: (_, __) => done(),
    );
    stream.addListener(listener);
    try {
      await completer.future.timeout(const Duration(milliseconds: 600));
    } catch (_) {
      // 解码超时不阻塞启动
    } finally {
      stream.removeListener(listener);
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
          await _primeDecode(bytes);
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
        unawaited(_primeDecode(resp.bodyBytes));
        if (p != null && resp.bodyBytes.lengthInBytes <= persistMaxBytes) {
          unawaited(p.writeAvatar(fullUrl, base64Encode(resp.bodyBytes)));
        }
        return resp.bodyBytes;
      }
    } catch (_) {
      // 离线或服务器不可达：返回 null，由组件保持占位/默认头像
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

/// 用户头像组件：自定义头像（带两级缓存 + 启动预热）+ 默认生成头像 + 可选在线状态点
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

  /// 自定义头像仍在途中：用中性占位而不是默认字母图，避免可见跳变
  bool _waiting = false;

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
    if (oldWidget.userId != widget.userId) {
      // 换人必须清空，绝不能闪现上一位用户的头像
      _bytes = null;
      _waiting = false;
    }
    if (oldWidget.userId != widget.userId ||
        oldWidget.avatarVersion != widget.avatarVersion ||
        oldWidget.baseUrl != widget.baseUrl) {
      _scheduleLoad();
    }
  }

  /// 同步查缓存 → 命中则首帧就是自定义图；未命中才走异步补拉（淡入）。
  /// 该方法只在 initState / didUpdateWidget（本帧会重建）里调用，不主动 setState。
  void _scheduleLoad() {
    final url = _url;
    if (url == null) {
      _loadedUrl = null;
      _bytes = null;
      _waiting = false;
      return;
    }
    if (_loadedUrl == url) return;
    _loadedUrl = url;
    final cached = AvatarCache.memory[url];
    if (cached != null) {
      _bytes = cached;
      _waiting = false;
      return;
    }
    // 未命中：保留旧版本头像（若有）作为过渡，不回到默认字母图
    _waiting = true;
    AvatarCache.fetch(url).then((bytes) {
      if (!mounted) return;
      if (_loadedUrl != url) return;
      setState(() {
        if (bytes != null) _bytes = bytes;
        _waiting = false;
      });
    });
  }

  Widget _core() {
    final bytes = _bytes;
    if (bytes != null) {
      return ClipOval(
        key: const ValueKey<String>('avatar-image'),
        child: Image.memory(
          bytes,
          width: widget.size,
          height: widget.size,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) =>
              GeneratedAvatar(username: widget.username, size: widget.size),
        ),
      );
    }
    if (_waiting) {
      return Container(
        key: const ValueKey<String>('avatar-waiting'),
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Color.lerp(
            DefaultAvatar.colorFor(widget.username),
            Theme.of(context).colorScheme.surface,
            0.82,
          ),
        ),
      );
    }
    return GeneratedAvatar(
      key: const ValueKey<String>('avatar-generated'),
      username: widget.username,
      size: widget.size,
    );
  }

  @override
  Widget build(BuildContext context) {
    final border = widget.borderColor;
    final avatar = Container(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: border == null ? null : Border.all(color: border, width: 1.2),
      ),
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 180),
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        child: _core(),
      ),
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
