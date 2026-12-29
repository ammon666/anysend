/// 聊天时间格式化工具：会话页时间条与会话列表预览共用同一口径，
/// 避免「列表显示 12/30、点进去时间条显示 12/31」这类不一致。
library;

/// epoch 秒 → 北京时间（固定 UTC+8，不依赖设备时区）
DateTime toBeijing(int epochSec) {
  final t = DateTime.fromMillisecondsSinceEpoch(
    epochSec * 1000,
    isUtc: true,
  );
  return t.add(const Duration(hours: 8));
}

DateTime get nowBeijing => toBeijing(
  DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000,
);

String _two(int v) => v.toString().padLeft(2, '0');

String _hm(DateTime bj) => '${_two(bj.hour)}:${_two(bj.minute)}';

const List<String> _week = ['星期一', '星期二', '星期三', '星期四', '星期五', '星期六', '星期日'];

int _dayDiff(DateTime bj, DateTime nowBj) =>
    DateTime(nowBj.year, nowBj.month, nowBj.day).difference(
      DateTime(bj.year, bj.month, bj.day),
    ).inDays;

/// 会话页时间条：今天 HH:mm / 昨天 HH:mm / 星期X HH:mm / yyyy/M/d HH:mm
String formatChatTimeLabel(DateTime bj, {DateTime? nowBj}) {
  final n = nowBj ?? nowBeijing;
  final diff = _dayDiff(bj, n);
  if (diff == 0) return _hm(bj);
  if (diff == 1) return '昨天 ${_hm(bj)}';
  if (diff >= 2 && diff < 7) return '${_week[bj.weekday - 1]} ${_hm(bj)}';
  return '${bj.year}/${bj.month}/${bj.day} ${_hm(bj)}';
}

/// 会话列表右侧时间（微信口径）：今天只给时分，昨天给「昨天」，
/// 一周内给星期，更早给日期。
String formatListTimeLabel(DateTime bj, {DateTime? nowBj}) {
  final n = nowBj ?? nowBeijing;
  final diff = _dayDiff(bj, n);
  if (diff == 0) return _hm(bj);
  if (diff == 1) return '昨天';
  if (diff >= 2 && diff < 7) return _week[bj.weekday - 1];
  return '${bj.year}/${bj.month}/${bj.day}';
}
