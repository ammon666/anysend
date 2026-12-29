import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:anysend_client/widgets/swipe_actions_row.dart';

/// 会话行 = ListView 里的一个子项，交叉轴（高度）约束是无限的。
/// 这里锁定两件事：行高必须有限（1.1.5 只剩头像的事故）、左滑能露出按钮。
Widget _host(List<Widget> rows) => MaterialApp(
  home: Scaffold(
    body: SizedBox(width: 360, height: 600, child: ListView(children: rows)),
  ),
);

Widget _row(String title) => SwipeActionsRow(
  background: const Color(0xFFFFFFFF),
  open: false,
  onOpenChanged: (_) {},
  actions: const [
    SizedBox(
      width: SwipeActionsRow.actionWidth,
      child: Center(child: Text('置顶', style: TextStyle(fontSize: 11))),
    ),
    SizedBox(
      width: SwipeActionsRow.actionWidth,
      child: Center(child: Text('免打扰', style: TextStyle(fontSize: 11))),
    ),
  ],
  child: Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    child: Row(
      children: [
        const CircleAvatar(radius: 22),
        const SizedBox(width: 12),
        Expanded(child: Text(title, style: const TextStyle(fontSize: 16))),
        const Text('20:53', style: TextStyle(fontSize: 12)),
      ],
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('无限高度约束下行高有限、内容可见、后续行照常渲染', (tester) async {
    await tester.pumpWidget(
      _host([_row('Webhook 通知'), _row('Ammon'), _row('NAS 群聊')]),
    );

    for (final title in ['Webhook 通知', 'Ammon', 'NAS 群聊']) {
      expect(find.text(title), findsOneWidget, reason: '$title 应当可见');
    }

    final size = tester.getSize(find.byType(SwipeActionsRow).first);
    expect(size.height.isFinite, isTrue, reason: '行高必须是有限的');
    expect(size.height, greaterThan(40));
    expect(size.height, lessThan(200));
    expect(size.width, closeTo(360, 0.5));
  });

  testWidgets('左滑露出操作按钮并回调 open=true', (tester) async {
    bool? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 600,
            child: ListView(
              children: [
                SwipeActionsRow(
                  background: const Color(0xFFFFFFFF),
                  open: false,
                  onOpenChanged: (v) => opened = v,
                  actions: const [
                    SizedBox(
                      width: SwipeActionsRow.actionWidth,
                      child: ColoredBox(
                        color: Colors.orange,
                        child: Center(child: Text('置顶')),
                      ),
                    ),
                  ],
                  child: const SizedBox(
                    height: 64,
                    child: Center(child: Text('Webhook 通知')),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    // 文本在前景里水平居中，直接断言前景容器（带平移 transform）的坐标：
    // 收起时贴左 dx=0，整行不透明宽度盖住右侧按钮
    final foreground = find.byType(AnimatedContainer);
    expect(tester.getTopLeft(foreground).dx, closeTo(0, 0.5));

    await tester.drag(find.text('Webhook 通知'), const Offset(-120, 0));
    await tester.pumpAndSettle();

    expect(opened, isTrue);
    // 前景左移一个按钮宽度，右侧留出按钮区域
    expect(
      tester.getTopLeft(foreground).dx,
      closeTo(-SwipeActionsRow.actionWidth, 0.5),
    );
    expect(
      tester.getSize(find.byType(SwipeActionsRow).first).height,
      closeTo(64, 0.5),
    );
  });
}
