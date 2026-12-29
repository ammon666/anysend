import 'package:flutter/material.dart';

/// 统一的浮层提示：3 秒自动消失。
/// 有 BuildContext 时用版本 A；异步回调里请先把 ScaffoldMessenger 取出来，
/// 再用版本 B，避免跨 await 使用 BuildContext。
void showAnysendToast(BuildContext context, String message) {
  showAnysendToastOn(ScaffoldMessenger.of(context), message);
}

void showAnysendToastOn(ScaffoldMessengerState messenger, String message) {
  final bad = message.contains('\u5931\u8d25') ||
      message.contains('\u9519\u8bef') ||
      message.startsWith('\u65e0\u6cd5');
  messenger
    ..clearSnackBars()
    ..showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(24, 0, 24, 26),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        backgroundColor: bad
            ? const Color(0xEE7F1D1D)
            : const Color(0xEE111827),
        duration: const Duration(seconds: 3),
        content: Row(
          children: [
            Icon(
              bad ? Icons.error_outline : Icons.check_circle_outline,
              color: Colors.white,
              size: 18,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                message,
                style: const TextStyle(fontSize: 13, color: Colors.white),
              ),
            ),
          ],
        ),
      ),
    );
}
