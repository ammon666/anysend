import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/app_models.dart';

class StorageService {
  static const _kSession = 'anysend_session_v1';
  static const _kMessages = 'anysend_messages_v1';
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
