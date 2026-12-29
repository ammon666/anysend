import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:anysend_client/widgets/user_avatar.dart';

const String _base = 'https://hub.example.test';

/// 1x1 透明 PNG，模拟「已缓存到本地的自定义头像」字节
final Uint8List _stubAvatar = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: child));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    AvatarCache.persist = null;
    AvatarCache.clearAll();
  });

  testWidgets('冷启动预热命中缓存时首帧即自定义头像，不闪默认生成图', (tester) async {
    AvatarCache.memory[AvatarCache.url(_base, 'u_self', 3)] = _stubAvatar;

    await tester.pumpWidget(
      _host(
        const UserAvatar(
          userId: 'u_self',
          username: 'ammon',
          avatarVersion: 3,
          baseUrl: _base,
        ),
      ),
    );

    expect(find.byType(GeneratedAvatar), findsNothing);
    expect(find.byKey(const ValueKey<String>('avatar-waiting')), findsNothing);
    expect(find.byType(ClipOval), findsOneWidget);
  });

  testWidgets('用户从未上传头像（version=0）才显示按用户名生成的默认图', (tester) async {
    await tester.pumpWidget(
      _host(
        const UserAvatar(
          userId: 'u_other',
          username: 'ammon',
          avatarVersion: 0,
          baseUrl: _base,
        ),
      ),
    );

    expect(find.byType(GeneratedAvatar), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('有自定义头像但本地未命中时先用占位圆，不画默认字母图', (tester) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(
        _host(
          const UserAvatar(
            userId: 'u_missing',
            username: 'ammon',
            avatarVersion: 2,
            baseUrl: _base,
          ),
        ),
      );

      expect(find.byType(GeneratedAvatar), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('avatar-waiting')),
        findsOneWidget,
      );
    });
  });

  test('warmUp 把本地持久缓存里的头像读进内存', () async {
    final url = AvatarCache.url(_base, 'u_warm', 5);
    AvatarCache.persist = _FakePersist(<String, String>{
      url: base64Encode(_stubAvatar),
    });

    await AvatarCache.warmUp(<String>[url]);

    expect(AvatarCache.memory[url], isNotNull);
    expect(AvatarCache.memory[url], _stubAvatar);
  });
}

class _FakePersist implements AvatarPersist {
  _FakePersist(this.store);

  final Map<String, String> store;

  @override
  Future<String?> readAvatar(String key) async => store[key];

  @override
  Future<void> writeAvatar(String key, String base64Value) async {
    store[key] = base64Value;
  }

  @override
  Future<void> removeAvatar(String key) async {
    store.remove(key);
  }
}
