import 'package:flutter/material.dart';

/// 微信式左滑容器：横向拖拽露出右侧按钮，松手吸附；同一列表只允许一行展开。
///
/// 布局约束（改动前请先读）：前景必须是**非 positioned** 子节点。
/// Flutter 的 `RenderStack._computeSize` 只在「存在非 positioned 子节点」时按内容
/// 计算尺寸，否则直接取 `constraints.biggest`。会话行放在 ListView 里，交叉轴高度
/// 是无限的，若整栈只有 Positioned.fill，行高就会变成 infinity：内容被裁到看不见、
/// 后续行也再也布局不出来（1.1.5 会话列表只剩一个头像的事故根源，见
/// test/swipe_actions_row_test.dart）。背景按钮层用 Positioned.fill 贴合前景尺寸。
class SwipeActionsRow extends StatefulWidget {
  const SwipeActionsRow({
    super.key,
    required this.actions,
    required this.child,
    required this.background,
    required this.open,
    required this.onOpenChanged,
    this.enabled = true,
  });

  /// 桌面端置为 false：鼠标滚轮横向滚动/误拖会永久展开按钮组挡住内容，
  /// 桌面改用右键/长按菜单代替左滑。
  final bool enabled;

  final List<Widget> actions;
  final Widget child;
  final Color background;
  final bool open;
  final ValueChanged<bool> onOpenChanged;

  /// 单个操作按钮宽度，与 `_SwipeAction` 保持一致
  static const double actionWidth = 68;

  @override
  State<SwipeActionsRow> createState() => _SwipeActionsRowState();
}

class _SwipeActionsRowState extends State<SwipeActionsRow> {
  double _dx = 0;
  double _base = 0;
  bool _dragging = false;

  double get _maxDx => widget.actions.length * SwipeActionsRow.actionWidth;

  @override
  void initState() {
    super.initState();
    _dx = widget.open ? _maxDx : 0;
  }

  @override
  void didUpdateWidget(covariant SwipeActionsRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.open != widget.open) {
      setState(() => _dx = widget.open ? _maxDx : 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    final shift = _dx < 0 ? 0.0 : (_dx > _maxDx ? _maxDx : _dx);
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: (d) {
        setState(() {
          _dragging = true;
          _base = _dx;
        });
      },
      onHorizontalDragUpdate: (d) {
        setState(() {
          var next = _base - d.delta.dx;
          if (next < 0) next = next * 0.25; // 右滑过界做一点阻尼回弹感
          if (next > _maxDx) next = _maxDx;
          _dx = next;
        });
      },
      onHorizontalDragEnd: (_) {
        final open = _dx > _maxDx * 0.34;
        setState(() {
          _dragging = false;
          _dx = open ? _maxDx : 0;
        });
        widget.onOpenChanged(open);
      },
      onHorizontalDragCancel: () => setState(() {
        _dragging = false;
        _dx = widget.open ? _maxDx : 0;
      }),
      child: ClipRect(
        child: Stack(
          children: [
            // 背景按钮层：贴在右侧，尺寸由前景决定
            Positioned.fill(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: widget.actions,
              ),
            ),
            // 前景整行不透明，滑动时盖住右侧露出的按钮；Stack 靠它取尺寸
            AnimatedContainer(
              duration: _dragging
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOut,
              transform: Matrix4.translationValues(-shift, 0, 0),
              color: widget.background,
              child: widget.child,
            ),
          ],
        ),
      ),
    );
  }
}
