import 'dart:async';
import 'dart:convert';

import 'storage_service.dart';

/// 单个会话的设备本地偏好。
///
/// 这些状态刻意**只存在本机**（SharedPreferences）：
/// - 草稿是尚未发送的明文，端到端加密的设计下不该上传 Hub；
/// - 置顶 / 免打扰 / 已读水位属于「这台设备怎么看会话」的 UI 偏好。
/// 因此服务端无需迁移，老账号不用重新注册或重新绑定。
class ConversationPref {
  const ConversationPref({
    this.pinned = false,
    this.muted = false,
    this.lastReadAt = 0,
    this.draft = '',
  });

  final bool pinned;
  final bool muted;

  /// 已读水位（epoch 秒）：`createdAt > lastReadAt` 的对方消息计为未读
  final int lastReadAt;

  /// 未发送的输入内容
  final String draft;

  ConversationPref copyWith({
    bool? pinned,
    bool? muted,
    int? lastReadAt,
    String? draft,
  }) => ConversationPref(
    pinned: pinned ?? this.pinned,
    muted: muted ?? this.muted,
    lastReadAt: lastReadAt ?? this.lastReadAt,
    draft: draft ?? this.draft,
  );

  Map<String, dynamic> toJson() => {
    'p': pinned,
    'm': muted,
    'r': lastReadAt,
    'd': draft,
  };

  factory ConversationPref.fromJson(Map<String, dynamic> j) =>
      ConversationPref(
        pinned: j['p'] == true,
        muted: j['m'] == true,
        lastReadAt: (j['r'] as num?)?.toInt() ?? 0,
        draft: j['d'] as String? ?? '',
      );
}

/// 会话偏好仓库：按账号隔离，读一次进内存，改完异步落盘。
class ConversationPrefs {
  ConversationPrefs(this._storage);

  final StorageService _storage;
  final Map<String, ConversationPref> _map = {};
  String _owner = '';

  Future<void> load(String ownerId) async {
    _owner = ownerId;
    _map.clear();
    final raw = await _storage.readConvPrefs(ownerId);
    if (raw == null || raw.isEmpty) return;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      j.forEach((k, v) {
        if (v is Map<String, dynamic>) {
          _map[k] = ConversationPref.fromJson(v);
        }
      });
    } catch (_) {
      // 本地偏好损坏时直接当没有处理，不影响消息收发
      _map.clear();
    }
  }

  void clear() {
    _map.clear();
  }

  void _persist() {
    if (_owner.isEmpty) return;
    unawaited(
      _storage.writeConvPrefs(
        _owner,
        jsonEncode(_map.map((k, v) => MapEntry(k, v.toJson()))),
      ),
    );
  }

  ConversationPref of(String conversationId) =>
      _map[conversationId] ?? const ConversationPref();

  bool isPinned(String conversationId) => of(conversationId).pinned;

  bool isMuted(String conversationId) => of(conversationId).muted;

  String draftOf(String conversationId) => of(conversationId).draft;

  int lastReadAt(String conversationId) => of(conversationId).lastReadAt;

  /// 返回是否发生变化，方便上层决定要不要 notifyListeners
  bool setPinned(String conversationId, bool value) {
    final cur = of(conversationId);
    if (cur.pinned == value) return false;
    _map[conversationId] = cur.copyWith(pinned: value);
    _persist();
    return true;
  }

  bool togglePinned(String conversationId) =>
      setPinned(conversationId, !isPinned(conversationId));

  bool setMuted(String conversationId, bool value) {
    final cur = of(conversationId);
    if (cur.muted == value) return false;
    _map[conversationId] = cur.copyWith(muted: value);
    _persist();
    return true;
  }

  bool toggleMuted(String conversationId) =>
      setMuted(conversationId, !isMuted(conversationId));

  bool setDraft(String conversationId, String text) {
    final cur = of(conversationId);
    if (cur.draft == text) return false;
    _map[conversationId] = cur.copyWith(draft: text);
    _persist();
    return true;
  }

  bool clearDraft(String conversationId) => setDraft(conversationId, '');

  /// 推进已读水位；水位只前进不后退，避免旧消息重新变成未读
  bool markRead(String conversationId, int atSec) {
    final cur = of(conversationId);
    if (atSec <= cur.lastReadAt) return false;
    _map[conversationId] = cur.copyWith(lastReadAt: atSec);
    _persist();
    return true;
  }

  /// 整个账号的本地偏好清空（解绑 / 退出登录时用）
  void forgetAll() {
    final owner = _owner;
    _map.clear();
    if (owner.isEmpty) return;
    unawaited(_storage.removeConvPrefs(owner));
  }

  /// 该会话的全部本地状态清空
  void forget(String conversationId) {
    if (!_map.containsKey(conversationId)) return;
    _map.remove(conversationId);
    _persist();
  }
}
