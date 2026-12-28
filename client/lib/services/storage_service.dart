import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/app_models.dart';

class StorageService {
  static const _kSession = 'anysend_session_v1';
  static const _kMessages = 'anysend_messages_v1';
  static const _kDirectory = 'anysend_directory_v1';
  static const _kCustomNtfyUrl = 'anysend_custom_ntfy_url';
  static const _kCustomNtfyTopic = 'anysend_custom_ntfy_topic';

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
      List<DirectoryUser> users, List<GroupInfo> groups) async {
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
}
