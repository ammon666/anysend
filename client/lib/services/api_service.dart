import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/app_models.dart';

class ApiService {
  final http.Client _client;

  ApiService({http.Client? client}) : _client = client ?? http.Client();

  String _normalize(String baseUrl) =>
      baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  Map<String, String> _authHeaders(String token) => {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
  };

  Future<Map<String, dynamic>> fetchServerInfo(String serverUrl) async {
    final resp = await _client
        .get(Uri.parse('${_normalize(serverUrl)}/api/v1/info'))
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('连接服务端失败 (${resp.statusCode}): ${resp.body}');
    }
    return jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
  }

  /// 上传头像（客户端已裁成正方形 256px 的 PNG 字节）
  Future<Map<String, dynamic>> putAvatar(
    ClientSession session,
    Uint8List pngBytes,
  ) async {
    final resp = await _client
        .put(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/avatar'),
          headers: {
            'Authorization': 'Bearer ${session.deviceToken}',
            'Content-Type': 'image/png',
          },
          body: pngBytes,
        )
        .timeout(const Duration(seconds: 25));
    final body = utf8.decode(resp.bodyBytes);
    if (resp.statusCode != 200) {
      throw Exception('上传头像失败 (${resp.statusCode}): $body');
    }
    return jsonDecode(body) as Map<String, dynamic>;
  }

  /// 移除自定义头像（回到按用户名即时生成的默认头像）
  Future<Map<String, dynamic>> deleteAvatar(ClientSession session) async {
    final resp = await _client
        .delete(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/avatar'),
          headers: {'Authorization': 'Bearer ${session.deviceToken}'},
        )
        .timeout(const Duration(seconds: 12));
    final body = utf8.decode(resp.bodyBytes);
    if (resp.statusCode != 200) {
      throw Exception('移除头像失败 (${resp.statusCode}): $body');
    }
    return body.isEmpty
        ? <String, dynamic>{}
        : (jsonDecode(body) as Map<String, dynamic>);
  }

  /// 从绑定 Token（HS256 JWT）payload 中解析服务地址；无效返回 null
  String? parseServerFromBindingToken(String token) {
    final parts = token.trim().split('.');
    if (parts.length != 3) return null;
    try {
      final payload = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      ) as Map<String, dynamic>;
      final server = payload['server'] as String?;
      if (server == null || server.isEmpty) return null;
      return server;
    } catch (_) {
      return null;
    }
  }

  /// 唯一入网通道：绑定 Token 核验 → 生成 device_id → 拉取配置
  Future<Map<String, dynamic>> bindDevice({
    required String serverUrl,
    required String bindingToken,
    required String platform,
    required String publicKey,
  }) async {
    final resp = await _client
        .post(
          Uri.parse('${_normalize(serverUrl)}/api/v1/auth/bind'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'binding_token': bindingToken.trim(),
            'platform': platform,
            'public_key': publicKey,
          }),
        )
        .timeout(const Duration(seconds: 12));
    final body = utf8.decode(resp.bodyBytes);
    if (resp.statusCode != 200) {
      throw Exception('绑定失败 (${resp.statusCode}): $body');
    }
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<List<DirectoryUser>> fetchDirectory(ClientSession session) async {
    final resp = await _client
        .get(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/directory'),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('获取通讯录失败 (${resp.statusCode})');
    }
    final list = jsonDecode(utf8.decode(resp.bodyBytes)) as List<dynamic>;
    return list
        .map((e) => DirectoryUser.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<List<GroupInfo>> fetchGroups(ClientSession session) async {
    final resp = await _client
        .get(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/groups'),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) return [];
    final list = jsonDecode(utf8.decode(resp.bodyBytes)) as List<dynamic>;
    return list
        .map((e) => GroupInfo.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<GroupInfo> createGroup(
    ClientSession session, {
    required String name,
    required List<String> memberUserIds,
  }) async {
    final resp = await _client
        .post(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/groups'),
          headers: _authHeaders(session.deviceToken),
          body: jsonEncode({'name': name, 'member_user_ids': memberUserIds}),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('创建群聊失败: ${utf8.decode(resp.bodyBytes)}');
    }
    return GroupInfo.fromJson(
      jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>,
    );
  }

  Future<Map<String, dynamic>> sendEnvelope(
    ClientSession session, {
    required String msgId,
    required String toDeviceId,
    String? toUserId,
    String? groupId,
    required String msgType,
    required String senderPubkey,
    required String wrappedKey,
    required String nonce,
    required String ciphertext,
    String? notifyHint,
  }) async {
    final resp = await _client
        .post(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/messages/send'),
          headers: _authHeaders(session.deviceToken),
          body: jsonEncode({
            'msg_id': msgId,
            'to_device_id': toDeviceId,
            'to_user_id': ?toUserId,
            'group_id': ?groupId,
            'envelope_mode': 'e2ee',
            'msg_type': msgType,
            'sender_pubkey': senderPubkey,
            'wrapped_key': wrappedKey,
            'nonce': nonce,
            'ciphertext': ciphertext,
            'notify_hint': ?notifyHint,
          }),
        )
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) {
      throw Exception(
        '发送失败 (${resp.statusCode}): ${utf8.decode(resp.bodyBytes)}',
      );
    }
    return jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
  }

  Future<List<Map<String, dynamic>>> fetchPendingMessages(
    ClientSession session,
  ) async {
    final resp = await _client
        .get(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/messages/pending'),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) return [];
    final list = jsonDecode(utf8.decode(resp.bodyBytes)) as List<dynamic>;
    return list.cast<Map<String, dynamic>>();
  }

  Future<void> ackMessages(ClientSession session, List<String> msgIds) async {
    if (msgIds.isEmpty) return;
    await _client
        .post(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/messages/ack'),
          headers: _authHeaders(session.deviceToken),
          body: jsonEncode({'msg_ids': msgIds}),
        )
        .timeout(const Duration(seconds: 8));
  }

  Future<String> uploadEncryptedBlob(
    ClientSession session, {
    required Uint8List encryptedBytes,
    required String sha256Hex,
    required List<String> targetDeviceIds,
    void Function(double progress)? onProgress,
  }) async {
    final initResp = await _client
        .post(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/blobs/init'),
          headers: _authHeaders(session.deviceToken),
          body: jsonEncode({
            'file_size': encryptedBytes.length,
            'sha256': sha256Hex,
            'target_device_ids': targetDeviceIds,
          }),
        )
        .timeout(const Duration(seconds: 12));
    if (initResp.statusCode != 200) {
      throw Exception('初始化离线文件失败: ${utf8.decode(initResp.bodyBytes)}');
    }
    final initJson =
        jsonDecode(utf8.decode(initResp.bodyBytes)) as Map<String, dynamic>;
    final blobId = initJson['blob_id'] as String;

    // 按 4MB 分块上传，支持大文件进度与断线续传扩展
    const chunkSize = 4 * 1024 * 1024;
    var offset = 0;
    while (offset < encryptedBytes.length) {
      final end = (offset + chunkSize > encryptedBytes.length)
          ? encryptedBytes.length
          : offset + chunkSize;
      final chunk = encryptedBytes.sublist(offset, end);
      final putResp = await _client
          .put(
            Uri.parse(
              '${_normalize(session.serverUrl)}/api/v1/blobs/$blobId?offset=$offset',
            ),
            headers: {
              'Authorization': 'Bearer ${session.deviceToken}',
              'Content-Type': 'application/octet-stream',
            },
            body: chunk,
          )
          .timeout(const Duration(minutes: 2));
      if (putResp.statusCode != 200) {
        throw Exception('分块上传失败 (${putResp.statusCode})');
      }
      offset = end;
      onProgress?.call(offset / encryptedBytes.length);
    }
    return blobId;
  }

  Future<Uint8List> downloadEncryptedBlob(
    ClientSession session,
    String blobId,
  ) async {
    final resp = await _client
        .get(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/blobs/$blobId'),
          headers: {'Authorization': 'Bearer ${session.deviceToken}'},
        )
        .timeout(const Duration(minutes: 3));
    if (resp.statusCode != 200) {
      throw Exception('下载离线文件失败 (${resp.statusCode})');
    }
    return resp.bodyBytes;
  }

  Future<void> ackBlob(ClientSession session, String blobId) async {
    await _client
        .post(
          Uri.parse(
            '${_normalize(session.serverUrl)}/api/v1/blobs/$blobId/ack',
          ),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 8));
  }

  Future<List<WebhookEndpoint>> fetchMyWebhooks(ClientSession session) async {
    final resp = await _client
        .get(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/webhooks/mine'),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) return [];
    final list = jsonDecode(utf8.decode(resp.bodyBytes)) as List<dynamic>;
    return list
        .map((e) => WebhookEndpoint.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// 直接 POST 到 Webhook 接收地址（Bearer Secret 鉴权，等价于 curl 用法）。
  /// 返回 HTTP 状态码；-1 = 地址非法，0 = 请求异常。
  Future<int> invokeWebhook(
    WebhookEndpoint w, {
    required String message,
  }) async {
    final uri = Uri.tryParse(w.invokeUrl.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return -1;
    try {
      final resp = await _client
          .post(
            uri,
            headers: {
              'Authorization': 'Bearer ${w.secret}',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'title': 'Anysend 测试',
              'message': message,
              'level': 'info',
            }),
          )
          .timeout(const Duration(seconds: 8));
      return resp.statusCode;
    } catch (_) {
      return 0;
    }
  }

  // ------------------------- Phase 2：群聊管理 / P2P 寻址上报 -------------------------

  Future<GroupInfo> updateGroup(
    ClientSession session, {
    required String groupId,
    String? name,
    List<String>? memberUserIds,
  }) async {
    final resp = await _client
        .patch(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/groups/$groupId'),
          headers: _authHeaders(session.deviceToken),
          body: jsonEncode({'name': ?name, 'member_user_ids': ?memberUserIds}),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('更新群聊失败: ${utf8.decode(resp.bodyBytes)}');
    }
    return GroupInfo.fromJson(
      jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>,
    );
  }

  Future<GroupInfo> addGroupMember(
    ClientSession session, {
    required String groupId,
    required String userId,
  }) async {
    final resp = await _client
        .post(
          Uri.parse(
            '${_normalize(session.serverUrl)}/api/v1/groups/$groupId/members/$userId',
          ),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('添加群成员失败: ${utf8.decode(resp.bodyBytes)}');
    }
    return GroupInfo.fromJson(
      jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>,
    );
  }

  Future<GroupInfo> removeGroupMember(
    ClientSession session, {
    required String groupId,
    required String userId,
  }) async {
    final resp = await _client
        .delete(
          Uri.parse(
            '${_normalize(session.serverUrl)}/api/v1/groups/$groupId/members/$userId',
          ),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('移除群成员失败: ${utf8.decode(resp.bodyBytes)}');
    }
    return GroupInfo.fromJson(
      jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>,
    );
  }

  Future<void> deleteGroup(ClientSession session, String groupId) async {
    final resp = await _client
        .delete(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/groups/$groupId'),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('解散群聊失败: ${utf8.decode(resp.bodyBytes)}');
    }
  }

  Future<void> leaveGroup(ClientSession session, String groupId) async {
    final resp = await _client
        .post(
          Uri.parse(
            '${_normalize(session.serverUrl)}/api/v1/groups/$groupId/leave',
          ),
          headers: _authHeaders(session.deviceToken),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('退出群聊失败: ${utf8.decode(resp.bodyBytes)}');
    }
  }

  /// 上报本设备的 iroh endpoint id（P2P 寻址）。
  Future<void> updateMyEndpoint(
    ClientSession session,
    String endpointId,
  ) async {
    final resp = await _client
        .put(
          Uri.parse('${_normalize(session.serverUrl)}/api/v1/me/endpoint'),
          headers: _authHeaders(session.deviceToken),
          body: jsonEncode({'iroh_endpoint_id': endpointId}),
        )
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) {
      throw Exception('上报 P2P 地址失败: ${utf8.decode(resp.bodyBytes)}');
    }
  }
}
