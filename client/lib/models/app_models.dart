enum TransportMode {
  p2p,
  lan,
  onlineHub,
  offlineQueued,
  webhook,
}

extension TransportModeLabel on TransportMode {
  String get label {
    switch (this) {
      case TransportMode.p2p:
        return 'P2P直连';
      case TransportMode.lan:
        return '局域网';
      case TransportMode.onlineHub:
        return '在线直转';
      case TransportMode.offlineQueued:
        return '离线暂存';
      case TransportMode.webhook:
        return 'Webhook';
    }
  }
}

class ClientSession {
  final String serverUrl;
  final String userId;
  final String username;
  final String displayName;
  final String role;
  final String deviceId;
  final String deviceName;
  final String platform;
  final String deviceToken;
  final String publicKey;
  final String privateKeySeed;
  final String relayUrl;
  final String ntfyPublicUrl;
  final String ntfyTopic;

  const ClientSession({
    required this.serverUrl,
    required this.userId,
    required this.username,
    required this.displayName,
    required this.role,
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.deviceToken,
    required this.publicKey,
    required this.privateKeySeed,
    required this.relayUrl,
    required this.ntfyPublicUrl,
    required this.ntfyTopic,
  });

  Map<String, dynamic> toJson() => {
        'serverUrl': serverUrl,
        'userId': userId,
        'username': username,
        'displayName': displayName,
        'role': role,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform,
        'deviceToken': deviceToken,
        'publicKey': publicKey,
        'privateKeySeed': privateKeySeed,
        'relayUrl': relayUrl,
        'ntfyPublicUrl': ntfyPublicUrl,
        'ntfyTopic': ntfyTopic,
      };

  factory ClientSession.fromJson(Map<String, dynamic> j) => ClientSession(
        serverUrl: j['serverUrl'] as String,
        userId: j['userId'] as String,
        username: j['username'] as String,
        displayName: j['displayName'] as String,
        role: j['role'] as String? ?? 'member',
        deviceId: j['deviceId'] as String,
        deviceName: j['deviceName'] as String,
        platform: j['platform'] as String,
        deviceToken: j['deviceToken'] as String,
        publicKey: j['publicKey'] as String,
        privateKeySeed: j['privateKeySeed'] as String,
        relayUrl: j['relayUrl'] as String? ?? '',
        ntfyPublicUrl: j['ntfyPublicUrl'] as String? ?? '',
        ntfyTopic: j['ntfyTopic'] as String? ?? '',
      );
}

class DeviceInfo {
  final String deviceId;
  final String userId;
  final String deviceName;
  final String platform;
  final String publicKey;
  final String? irohEndpointId;
  final int lastSeenAt;
  final bool online;

  const DeviceInfo({
    required this.deviceId,
    required this.userId,
    required this.deviceName,
    required this.platform,
    required this.publicKey,
    this.irohEndpointId,
    required this.lastSeenAt,
    required this.online,
  });

  factory DeviceInfo.fromJson(Map<String, dynamic> j) => DeviceInfo(
        deviceId: j['device_id'] as String,
        userId: j['user_id'] as String,
        deviceName: j['device_name'] as String,
        platform: j['platform'] as String? ?? 'unknown',
        publicKey: j['public_key'] as String? ?? '',
        irohEndpointId: (j['iroh_endpoint_id'] as String?)?.trim().isEmpty ?? true
            ? null
            : (j['iroh_endpoint_id'] as String).trim(),
        lastSeenAt: (j['last_seen_at'] as num?)?.toInt() ?? 0,
        online: j['online'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
        'device_id': deviceId,
        'user_id': userId,
        'device_name': deviceName,
        'platform': platform,
        'public_key': publicKey,
        'iroh_endpoint_id': irohEndpointId,
        'last_seen_at': lastSeenAt,
        'online': online,
      };
}

class DirectoryUser {
  final String userId;
  final String username;
  final String displayName;
  final String role;
  final bool online;
  final int avatarVersion;
  final List<DeviceInfo> devices;

  const DirectoryUser({
    required this.userId,
    required this.username,
    required this.displayName,
    required this.role,
    required this.online,
    this.avatarVersion = 0,
    required this.devices,
  });

  factory DirectoryUser.fromJson(Map<String, dynamic> j) => DirectoryUser(
        userId: j['user_id'] as String,
        username: j['username'] as String,
        displayName: j['display_name'] as String,
        role: j['role'] as String? ?? 'member',
        online: j['online'] as bool? ?? false,
        avatarVersion: (j['avatar_version'] as num?)?.toInt() ?? 0,
        devices: (j['devices'] as List<dynamic>? ?? const [])
            .map((e) => DeviceInfo.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Map<String, dynamic> toJson() => {
        'user_id': userId,
        'username': username,
        'display_name': displayName,
        'role': role,
        'online': online,
        'avatar_version': avatarVersion,
        'devices': devices.map((d) => d.toJson()).toList(),
      };
}

class GroupInfo {
  final String groupId;
  final String name;
  final String createdBy;
  final List<String> memberUserIds;

  const GroupInfo({
    required this.groupId,
    required this.name,
    required this.createdBy,
    required this.memberUserIds,
  });

  factory GroupInfo.fromJson(Map<String, dynamic> j) => GroupInfo(
        groupId: j['group_id'] as String,
        name: j['name'] as String,
        createdBy: j['created_by'] as String? ?? '',
        memberUserIds: (j['member_user_ids'] as List<dynamic>? ?? const [])
            .map((e) => e as String)
            .toList(),
      );

  Map<String, dynamic> toJson() => {
        'group_id': groupId,
        'name': name,
        'created_by': createdBy,
        'member_user_ids': memberUserIds,
      };
}

class LanPeer {
  final String deviceId;
  final String userId;
  final String deviceName;
  final String ip;
  final int httpPort;
  final String publicKey;
  final DateTime lastSeen;

  const LanPeer({
    required this.deviceId,
    required this.userId,
    required this.deviceName,
    required this.ip,
    required this.httpPort,
    required this.publicKey,
    required this.lastSeen,
  });

  bool get isFresh => DateTime.now().difference(lastSeen).inSeconds < 15;
}

class FileOffer {
  final String fileName;
  final int fileSize;
  final String sha256;
  /// 若为 offline 则从 Hub 下载 blobId 并用 fileKey 解密
  final String? blobId;
  final String? fileKeyBase64;
  /// 若为 lan 则已在局域网直接写入本地路径
  final String? localPath;

  const FileOffer({
    required this.fileName,
    required this.fileSize,
    required this.sha256,
    this.blobId,
    this.fileKeyBase64,
    this.localPath,
  });

  Map<String, dynamic> toJson() => {
        'file_name': fileName,
        'file_size': fileSize,
        'sha256': sha256,
        if (blobId != null) 'blob_id': blobId,
        if (fileKeyBase64 != null) 'file_key': fileKeyBase64,
        if (localPath != null) 'local_path': localPath,
      };

  factory FileOffer.fromJson(Map<String, dynamic> j) => FileOffer(
        fileName: j['file_name'] as String? ?? 'file',
        fileSize: (j['file_size'] as num?)?.toInt() ?? 0,
        sha256: j['sha256'] as String? ?? '',
        blobId: j['blob_id'] as String?,
        fileKeyBase64: j['file_key'] as String?,
        localPath: j['local_path'] as String?,
      );
}

class ChatMessage {
  final String msgId;
  final String conversationId; // userId / groupId / "webhook"
  final String fromUserId;
  final String fromDeviceId;
  final String fromDisplayName;
  /// 发送方设备名（同账号多设备区分来源；旧消息可能为空，按设备 id 反查）
  final String fromDeviceName;
  final bool isMine;
  final String msgType; // "text" | "file_offer" | "webhook"
  final String text;
  final FileOffer? fileOffer;
  final TransportMode mode;
  final String status; // "sending" | "sent" | "queued_offline" | "failed" | "received"
  final int createdAt; // unix seconds

  const ChatMessage({
    required this.msgId,
    required this.conversationId,
    required this.fromUserId,
    required this.fromDeviceId,
    required this.fromDisplayName,
    this.fromDeviceName = '',
    required this.isMine,
    required this.msgType,
    required this.text,
    this.fileOffer,
    required this.mode,
    required this.status,
    required this.createdAt,
  });

  ChatMessage copyWith({
    TransportMode? mode,
    String? status,
    FileOffer? fileOffer,
  }) =>
      ChatMessage(
        msgId: msgId,
        conversationId: conversationId,
        fromUserId: fromUserId,
        fromDeviceId: fromDeviceId,
        fromDisplayName: fromDisplayName,
        fromDeviceName: fromDeviceName,
        isMine: isMine,
        msgType: msgType,
        text: text,
        fileOffer: fileOffer ?? this.fileOffer,
        mode: mode ?? this.mode,
        status: status ?? this.status,
        createdAt: createdAt,
      );

  Map<String, dynamic> toJson() => {
        'msgId': msgId,
        'conversationId': conversationId,
        'fromUserId': fromUserId,
        'fromDeviceId': fromDeviceId,
        'fromDisplayName': fromDisplayName,
        'fromDeviceName': fromDeviceName,
        'isMine': isMine,
        'msgType': msgType,
        'text': text,
        if (fileOffer != null) 'fileOffer': fileOffer!.toJson(),
        'mode': mode.name,
        'status': status,
        'createdAt': createdAt,
      };

  factory ChatMessage.fromJson(Map<String, dynamic> j) => ChatMessage(
        msgId: j['msgId'] as String,
        conversationId: j['conversationId'] as String,
        fromUserId: j['fromUserId'] as String,
        fromDeviceId: j['fromDeviceId'] as String,
        fromDisplayName: j['fromDisplayName'] as String? ?? '',
        fromDeviceName: j['fromDeviceName'] as String? ?? '',
        isMine: j['isMine'] as bool? ?? false,
        msgType: j['msgType'] as String? ?? 'text',
        text: j['text'] as String? ?? '',
        fileOffer: j['fileOffer'] != null
            ? FileOffer.fromJson(j['fileOffer'] as Map<String, dynamic>)
            : null,
        mode: TransportMode.values.firstWhere(
          (e) => e.name == j['mode'],
          orElse: () => TransportMode.onlineHub,
        ),
        status: j['status'] as String? ?? 'received',
        createdAt: (j['createdAt'] as num?)?.toInt() ?? 0,
      );
}

class WebhookEndpoint {
  final String webhookId;
  final String name;
  final String secret;
  final String targetType;
  final String targetId;
  final String invokeUrl;

  const WebhookEndpoint({
    required this.webhookId,
    required this.name,
    required this.secret,
    required this.targetType,
    required this.targetId,
    required this.invokeUrl,
  });

  factory WebhookEndpoint.fromJson(Map<String, dynamic> j) => WebhookEndpoint(
        webhookId: j['webhook_id'] as String,
        name: j['name'] as String,
        secret: j['secret'] as String,
        targetType: j['target_type'] as String,
        targetId: j['target_id'] as String? ?? '',
        invokeUrl: j['invoke_url'] as String? ?? '',
      );
}

// ------------------------- 消息搜索（Phase 2） -------------------------

/// 大小写不敏感的消息搜索：匹配正文、发送人、文件名。
bool matchesMessageQuery(ChatMessage m, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  if (m.text.toLowerCase().contains(q)) return true;
  if (m.fromDisplayName.toLowerCase().contains(q)) return true;
  final fname = m.fileOffer?.fileName;
  if (fname != null && fname.toLowerCase().contains(q)) return true;
  return false;
}

/// 过滤消息列表，保留原始顺序。
List<ChatMessage> filterMessages(List<ChatMessage> messages, String query) {
  if (query.trim().isEmpty) return messages;
  return messages.where((m) => matchesMessageQuery(m, query)).toList();
}
