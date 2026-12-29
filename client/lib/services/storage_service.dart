import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_models.dart';
import '../widgets/user_avatar.dart';

class StorageService implements AvatarPersist {
  static const _kSession = 'anysend_session_v1';
  static const _kMessages = 'anysend_messages_v1';
  static const _kDirectory = 'anysend_directory_v1';
  static const _kCustomNtfyUrl = 'anysend_custom_ntfy_url';
  static const _kCustomNtfyTopic = 'anysend_custom_ntfy_topic';
  static const _kUpdateMirror = 'anysend_update_mirror';
  static const _kSkipUpdateVersion = 'anysend_skip_update_version';
  static const _kLastUpdateCheck = 'anysend_last_update_check';
  static const _kAvatarPrefix = 'anysend_avatar_v1|';
  static const _kThemeMode = 'anysend_theme_mode';
  static const _kConvPrefsPrefix = 'anysend_conv_prefs_v1|';

  Future<ClientSession?> loadSession() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kSession);
    if (raw == null || raw.isEmpty) return null;
    try {
      return ClientSession.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> saveSession(ClientSession session) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSession, jsonEncode(session.toJson()));
  }

  Future<void> clearSession() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kSession);
  }

  Future<List<ChatMessage>> loadMessages() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kMessages);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .map((e) => ChatMessage.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// 强制登出/重新绑定时清空本地消息历史（新绑定视为全新设备）
  Future<void> clearMessages() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kMessages);
  }

  Future<void> saveMessages(List<ChatMessage> messages) async {
    final prefs = await SharedPreferences.getInstance();
    // 仅保留最近 500 条防止 SharedPreferences 过大（后续可迁移至 SQLite/Drift）
    final sliced = messages.length > 500
        ? messages.sublist(messages.length - 500)
        : messages;
    await prefs.setString(
      _kMessages,
      jsonEncode(sliced.map((m) => m.toJson()).toList()),
    );
  }

  /// 联系人目录本地缓存：启动时先展示，后台静默刷新
  Future<({List<DirectoryUser> users, List<GroupInfo> groups})?>
  loadDirectoryCache() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kDirectory);
    if (raw == null || raw.isEmpty) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return (
        users: (j['users'] as List<dynamic>? ?? const [])
            .map((e) => DirectoryUser.fromJson(e as Map<String, dynamic>))
            .toList(),
        groups: (j['groups'] as List<dynamic>? ?? const [])
            .map((e) => GroupInfo.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> saveDirectoryCache(
    List<DirectoryUser> users,
    List<GroupInfo> groups,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kDirectory,
      jsonEncode({
        'users': users.map((u) => u.toJson()).toList(),
        'groups': groups.map((g) => g.toJson()).toList(),
      }),
    );
  }

  Future<void> clearDirectoryCache() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kDirectory);
  }

  Future<({String url, String topic})> loadNtfyOverride() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      url: prefs.getString(_kCustomNtfyUrl) ?? '',
      topic: prefs.getString(_kCustomNtfyTopic) ?? '',
    );
  }

  Future<void> saveNtfyOverride(String url, String topic) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCustomNtfyUrl, url.trim());
    await prefs.setString(_kCustomNtfyTopic, topic.trim());
  }

  // ---- 自动更新偏好 ----
  Future<({String mirrorPrefix, String skippedVersion})>
  loadUpdatePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      mirrorPrefix: prefs.getString(_kUpdateMirror) ?? '',
      skippedVersion: prefs.getString(_kSkipUpdateVersion) ?? '',
    );
  }

  Future<void> setUpdateMirrorPrefix(String prefix) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefix.isEmpty) {
      await prefs.remove(_kUpdateMirror);
    } else {
      await prefs.setString(_kUpdateMirror, prefix.trim());
    }
  }

  Future<void> setSkippedUpdateVersion(String version) async {
    final prefs = await SharedPreferences.getInstance();
    if (version.isEmpty) {
      await prefs.remove(_kSkipUpdateVersion);
    } else {
      await prefs.setString(_kSkipUpdateVersion, version);
    }
  }

  Future<int> lastUpdateCheck() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_kLastUpdateCheck) ?? 0;
  }

  Future<void> setLastUpdateCheck(int millis) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kLastUpdateCheck, millis);
  }

  // ---------- 主题模式（system / light / dark） ----------
  Future<String> loadThemeMode() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getString(_kThemeMode);
    return (v == 'light' || v == 'dark') ? v! : 'system';
  }

  Future<void> saveThemeMode(String mode) async {
    final prefs = await SharedPreferences.getInstance();
    if (mode == 'system') {
      await prefs.remove(_kThemeMode);
    } else {
      await prefs.setString(_kThemeMode, mode);
    }
  }

  // ---------- 会话本地偏好（置顶 / 免打扰 / 已读水位 / 草稿） ----------
  // 存储层只负责按账号存取一段 JSON 字符串，编解码在 ConversationPrefs 里做，
  // 避免两个 service 互相 import。
  Future<String?> readConvPrefs(String ownerId) async {
    if (ownerId.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('$_kConvPrefsPrefix$ownerId');
  }

  Future<void> writeConvPrefs(String ownerId, String encoded) async {
    if (ownerId.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_kConvPrefsPrefix$ownerId', encoded);
  }

  Future<void> removeConvPrefs(String ownerId) async {
    if (ownerId.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_kConvPrefsPrefix$ownerId');
  }

  // ---------- 头像本地缓存（键含版本号：版本不变就不会再发请求） ----------
  @override
  Future<String?> readAvatar(String key) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('$_kAvatarPrefix$key');
  }

  @override
  Future<void> writeAvatar(String key, String base64Value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_kAvatarPrefix$key', base64Value);
  }

  @override
  Future<void> removeAvatar(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_kAvatarPrefix$key');
  }
}
