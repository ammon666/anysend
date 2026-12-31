import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/app_models.dart';
import 'api_service.dart';
import 'conversation_prefs.dart';
import 'crypto_service.dart';
import 'lan_service.dart';
import 'p2p_service.dart';
import 'platform_shell_service.dart';
import 'storage_service.dart';
import 'update_service.dart';
import '../widgets/user_avatar.dart';
import 'windows_integration_service.dart';
import 'ws_service.dart';

class AnysendController extends ChangeNotifier {
  final StorageService storage = StorageService();
  final ApiService api = ApiService();
  final CryptoService crypto = CryptoService();
  final WsService ws = WsService();
  final LanService lan = LanService();
  final WindowsIntegrationService winIpc = WindowsIntegrationService();
  final P2pService p2p = P2pService();
  final PlatformShellService shell = PlatformShellService.instance;

  /// 自动更新（GitHub Releases 清单 → 下载 → 一键安装）
  final UpdateService updates = UpdateService();
  final Uuid _uuid = const Uuid();

  /// 待回执的 P2P 文本发送（key = msgId|peerEndpointId）。
  final Map<String, _OutboundEnvelope> _p2pAttempts = {};

  /// 仍在等进行中的 P2P 回执的文本消息聚合状态。
  final Map<String, _TextSendState> _textStates = {};

  ClientSession? session;
  bool loading = true;

  /// 会话本地偏好（置顶 / 免打扰 / 已读水位 / 草稿），仅存本机
  late final ConversationPrefs convs = ConversationPrefs(storage);

  /// 主题模式：system / light / dark
  String themeMode = 'system';

  Future<void> setThemeMode(String mode) async {
    if (mode != 'system' && mode != 'light' && mode != 'dark') return;
    if (mode == themeMode) return;
    themeMode = mode;
    notifyListeners();
    await storage.saveThemeMode(mode);
  }

  /// 联系人/群组目录是否已加载（用于分享唤起时等待目录就绪）
  bool directoryLoaded = false;
  bool loadingDirectory = false;
  String? directoryError;
  Timer? _dirRetryTimer;
  bool wsConnected = false;
  List<DirectoryUser> directory = [];

  /// 自己账号的头像版本（0 = 默认生成头像），从目录响应按 userId 匹配得到
  int myAvatarVersion = 0;
  List<GroupInfo> groups = [];
  List<ChatMessage> messages = [];
  final Set<String> _msgIds = {};
  List<WebhookEndpoint> webhooks = [];
  final List<String> pendingExternalFiles = [];
  String pendingExternalText = '';

  /// 外部分享的发送模式：self = 直接发给自己账号下的其它设备，pick = 弹选择框
  String pendingExternalMode = 'pick';
  String? lastBannerNotice;

  Future<void> init({
    List<String> initialFilePaths = const [],
    String initialSendMode = 'pick',
  }) async {
    if (initialFilePaths.isNotEmpty) {
      pendingExternalFiles.addAll(initialFilePaths);
      pendingExternalMode = initialSendMode;
    }
    AvatarCache.persist = storage;
    themeMode = await storage.loadThemeMode();
    session = await storage.loadSession();
    messages = await storage.loadMessages();
    _msgIds
      ..clear()
      ..addAll(messages.map((m) => m.msgId));
    // 上次会话卡在「发送中」的消息（息屏被冻结/进程被杀）：恢复为可重发状态
    recoverStuckMessages();
    // 先用本地缓存的联系人目录渲染，后台再静默刷新
    if (session != null) {
      await convs.load(session!.userId);
      final cached = await storage.loadDirectoryCache();
      if (cached != null) {
        directory = cached.users;
        groups = cached.groups;
        directoryLoaded = true;
        // 本地目录缓存里已有头像版本号，先同步一次，
        // 不用等网络刷新才知道「自己有自定义头像」
        _syncSelfAvatar();
      }
      await _warmAvatars();
    }
    loading = false;
    notifyListeners();

    if (Platform.isWindows) {
      await winIpc.startIpcServer((paths, mode) {
        enqueueExternalFiles(paths, mode: mode);
      });
    }

    shell.onIncomingFiles = enqueueExternalFiles;
    shell.onIncomingText = enqueueExternalText;
    shell.onNotificationTap = (conversationId) =>
        onOpenConversationById?.call(conversationId);
    try {
      await shell.init();
      // 启动时按本地真实未读总数刷新一次托盘角标，避免显示旧状态
      _syncUnreadBadge();
    } catch (e) {
      debugPrint('shell init failed: $e');
    }

    if (session != null) {
      await _startServices();
    }
  }

  void enqueueExternalFiles(List<String> paths, {String mode = 'pick'}) {
    final valid = paths.where((p) => File(p).existsSync()).toList();
    if (valid.isEmpty) return;
    final wasEmpty = pendingExternalFiles.isEmpty;
    if (wasEmpty) pendingExternalMode = mode;
    if (mode == 'self') pendingExternalMode = 'self';
    pendingExternalFiles.addAll(valid);
    notifyListeners();
    // 右键「发送到 Anysend」时窗口常在托盘或后台：主动唤到前台，
    // 否则用户要手动切回软件才看得到发送窗口。
    unawaited(raiseForIncomingShare());
  }

  /// 进入某个会话 = 已读，清掉该会话残留的系统通知
  void clearConversationNotifications(String conversationId) {
    if (conversationId.isEmpty) return;
    unawaited(shell.cancelConversationNotifications(conversationId));
  }

  // ---------------------------------------------------------------------------
  // 微信化的会话状态：未读 / 置顶 / 免打扰 / 草稿（全部设备本地）
  // ---------------------------------------------------------------------------

  /// 某会话的未读数：对方发来、且晚于已读水位的历史消息条数
  int unreadFor(String conversationId) {
    final since = convs.lastReadAt(conversationId);
    var n = 0;
    for (final m in messages) {
      if (m.conversationId != conversationId) continue;
      if (m.isMine) continue;
      if (m.createdAt <= since) continue;
      n++;
    }
    return n;
  }

  /// 会话最后活动时间（epoch 秒，无消息返回 0），用于列表排序
  int lastActivityAt(String conversationId) {
    var t = 0;
    for (final m in messages) {
      if (m.conversationId == conversationId && m.createdAt > t) {
        t = m.createdAt;
      }
    }
    return t;
  }

  /// 角标总数：免打扰会话仍计列表未读，但不进 App 图标角标（与微信一致）
  int get totalUnread {
    final ids = <String>{};
    for (final m in messages) {
      if (!m.isMine) ids.add(m.conversationId);
    }
    var total = 0;
    for (final id in ids) {
      if (convs.isMuted(id)) continue;
      total += unreadFor(id);
    }
    return total;
  }

  bool isPinned(String conversationId) => convs.isPinned(conversationId);

  bool isMuted(String conversationId) => convs.isMuted(conversationId);

  String draftFor(String conversationId) => convs.draftOf(conversationId);

  /// 打开会话：推进已读水位 + 清该系统会话的通知，角标随之递减
  void openConversation(String conversationId) {
    if (conversationId.isEmpty) return;
    activeConversationId = conversationId;
    clearConversationNotifications(conversationId);
    final mark = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final newest = lastActivityAt(conversationId);
    final changed = convs.markRead(
      conversationId,
      newest > mark ? newest : mark,
    );
    // 无论水位是否推进都同步一次角标，避免异步更新残留旧数字
    _syncUnreadBadge();
    if (changed) _notifySoon();
  }

  bool togglePin(String conversationId) {
    final changed = convs.togglePinned(conversationId);
    if (changed) _notifySoon();
    return changed;
  }

  bool toggleMute(String conversationId) {
    final changed = convs.toggleMuted(conversationId);
    if (changed) {
      _syncUnreadBadge();
      _notifySoon();
    }
    return changed;
  }

  /// 输入框内容保存为草稿（会话列表据此显示「[草稿] …」）。
  /// 草稿退出聊天页时也会写一次，那时正处在 unmount 阶段，
  /// 所以刷新统一排到帧尾，避免「build 期间 setState」。
  void saveDraft(String conversationId, String text) {
    if (conversationId.isEmpty) return;
    if (convs.setDraft(conversationId, text)) _notifySoon();
  }

  /// build / unmount 阶段（persistentCallbacks）里直接 notifyListeners 会让
  /// 祖先组件 setState 崩掉，这些时机改用微任务推到帧尾统一刷新。
  void _notifySoon() {
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      scheduleMicrotask(notifyListeners);
    } else {
      notifyListeners();
    }
  }

  void clearDraft(String conversationId) {
    if (conversationId.isEmpty) return;
    if (convs.clearDraft(conversationId)) notifyListeners();
  }

  /// 把未读总数同步给系统（Windows 托盘角标 / Android 图标角标）
  void _syncUnreadBadge() {
    shell.syncUnreadBadge(totalUnread);
  }

  /// 解绑后角标归零
  Future<void> _syncBadgeOnReset() async {
    shell.syncUnreadBadge(0);
  }

  /// 把主窗口唤到前台（Windows）
  Future<void> raiseForIncomingShare() async {
    try {
      await shell.raiseForIncomingShare();
    } catch (_) {}
  }

  List<String> takePendingExternalFiles() {
    final copy = List<String>.from(pendingExternalFiles);
    pendingExternalFiles.clear();
    return copy;
  }

  String takePendingExternalMode() {
    final m = pendingExternalMode;
    pendingExternalMode = 'pick';
    return m;
  }

  void enqueueExternalText(String text) {
    final t = text.trim();
    if (t.isEmpty) return;
    pendingExternalText = t;
    notifyListeners();
  }

  String? takePendingExternalText() {
    final t = pendingExternalText;
    if (t.isEmpty) return null;
    pendingExternalText = '';
    return t;
  }

  /// 唯一入网通道：粘贴绑定 Token（内含服务地址）→ 解析 → 调绑定 API → 建立 session
  Future<void> bindWithToken({required String bindingToken}) async {
    final serverUrl = api.parseServerFromBindingToken(bindingToken);
    if (serverUrl == null) {
      throw Exception('Token 无效：无法解析服务地址，请复制完整的绑定 Token');
    }
    final identity = await crypto.generateIdentity();
    final platform = Platform.isAndroid
        ? 'android'
        : Platform.isWindows
        ? 'windows'
        : Platform.operatingSystem;

    final res = await api.bindDevice(
      serverUrl: serverUrl,
      bindingToken: bindingToken,
      platform: platform,
      publicKey: identity.publicKeyBase64,
    );

    final userJson = res['user'] as Map<String, dynamic>;
    final devJson = res['device'] as Map<String, dynamic>;
    final username = userJson['username'] as String;

    session = ClientSession(
      serverUrl: serverUrl,
      userId: userJson['user_id'] as String,
      username: username,
      displayName: userJson['display_name'] as String? ?? username,
      role: userJson['role'] as String? ?? 'member',
      deviceId: devJson['device_id'] as String,
      deviceName: devJson['device_name'] as String,
      platform: devJson['platform'] as String,
      deviceToken: res['device_token'] as String,
      publicKey: identity.publicKeyBase64,
      privateKeySeed: identity.privateKeySeedBase64,
      relayUrl: res['relay_url'] as String? ?? '',
      ntfyPublicUrl: res['ntfy_public_url'] as String? ?? '',
      ntfyTopic: res['ntfy_topic'] as String? ?? '',
    );

    await storage.saveSession(session!);
    // 换账号绑定后按新账号加载本地会话偏好
    await convs.load(session!.userId);
    await _startServices();
    notifyListeners();
  }

  /// 服务端吊销（网页解绑/管理页删除或禁用设备/Token 失效）后的强制登出：
  /// 清空本地会话与消息库，客户端回到绑定 Token 页。
  Future<void> forcedLogout(String reason) async {
    if (session == null) return;
    debugPrint('forcedLogout: $reason');
    forcedLogoutReason = reason;
    await logout();
    notifyListeners();
  }

  bool _isAuthError(Object e) {
    final m = e.toString();
    return m.contains('(401)') || m.contains('401');
  }

  Future<void> logout() async {
    ws.dispose();
    unawaited(shell.stopNtfyPush());
    await lan.stop();
    await p2p.stop();
    _p2pAttempts.clear();
    _textStates.clear();
    await storage.clearSession();
    // 本地消息与缓存一并清空：换账号/重新绑定视为全新设备，不继承旧消息
    messages = [];
    _msgIds.clear();
    _previewCache.clear();
    _thumbCache.clear();
    _previewInFlight.clear();
    _thumbInFlight.clear();
    await storage.clearMessages();
    convs.forgetAll();
    session = null;
    unawaited(_syncBadgeOnReset());
    directory = [];
    groups = [];
    myAvatarVersion = 0;
    AvatarCache.clearAll();
    unawaited(storage.clearDirectoryCache());
    webhooks = [];
    wsConnected = false;
    directoryLoaded = false;
    notifyListeners();
  }

  Future<void> _startServices() async {
    final s = session;
    if (s == null) return;

    ws.onStatusChanged = (connected) {
      wsConnected = connected;
      if (connected) {
        syncPendingMessages();
        refreshDirectory();
      }
      notifyListeners();
    };
    ws.onEvent = (event) {
      final ev = event['event'] as String?;
      if (ev == 'message' && event['payload'] is Map<String, dynamic>) {
        _handleIncomingEnvelope(
          event['payload'] as Map<String, dynamic>,
          mode: TransportMode.onlineHub,
          shouldAck: true,
        );
      } else if (ev == 'profile') {
        // 头像版本变更：自己的先本地生效（立刻重绘），再刷一次目录同步他人
        final uid = event['user_id'] as String?;
        final version = (event['avatar_version'] as num?)?.toInt() ?? 0;
        if (uid != null && uid == session?.userId) {
          applySelfAvatar(version);
        }
        refreshDirectory();
      } else if (ev == 'presence') {
        refreshDirectory();
      } else if (ev == 'welcome') {
        syncPendingMessages();
        refreshDirectory();
      } else if (ev == 'device_revoked') {
        // 本设备已在服务端被解绑/删除/禁用：清本地库并回到绑定页
        unawaited(forcedLogout('设备已被解绑或移除，请重新绑定'));
      }
    };
    ws.connect(s);

    // 窗口从后台回到前台：当前正打开的会话立即计为已读（角标兜底清零）
    shell.onWindowFocused = () {
      if (activeConversationId.isNotEmpty) {
        openConversation(activeConversationId);
      }
    };

    // 安卓：启动息屏推送前台服务（ntfy 订阅），息屏/被冻结后仍能收通知
    unawaited(shell.startNtfyPush(serverUrl: s.ntfyPublicUrl, topic: s.ntfyTopic));

    // Windows：修复开始菜单/桌面上指向旧安装位置的 Anysend 快捷方式
    // （指向已删除的旧 exe 时，任务栏按钮图标解析断链显示白块）
    unawaited(WindowsIntegrationService.fixStaleShortcuts());
    // Windows：旧版右键菜单缺少 ExtendedSubCommandsKey 值，父键仍在时自动修复
    unawaited(WindowsIntegrationService.repairContextMenuIfNeeded());

    lan.onPeersChanged = () => notifyListeners();
    lan.onDirectMessage = (data) {
      _handleIncomingEnvelope(data, mode: TransportMode.lan, shouldAck: false);
    };
    lan.onDirectFileReceived = (fileName, savedPath, meta) {
      final msgId = meta['x-anysend-msgid'] ?? _uuid.v4();
      final fromUserId = meta['x-anysend-from-user'] ?? '';
      final fromDeviceId = meta['x-anysend-from-device'] ?? '';
      final fromName = meta['x-anysend-from-name'] ?? '局域网设备';
      final fromDeviceName = meta['x-anysend-from-device-name'] ?? '';
      final groupId = meta['x-anysend-group-id'];
      final size = File(savedPath).lengthSync();
      final convId = (groupId != null && groupId.isNotEmpty)
          ? groupId
          : fromUserId;
      _appendMessageIfNew(
        ChatMessage(
          msgId: msgId,
          conversationId: convId,
          fromUserId: fromUserId,
          fromDeviceId: fromDeviceId,
          fromDisplayName: fromName,
          fromDeviceName: fromDeviceName,
          isMine: false,
          msgType: 'file_offer',
          text: fileName,
          fileOffer: FileOffer(
            fileName: fileName,
            fileSize: size,
            sha256: meta['x-anysend-sha256'] ?? '',
            localPath: savedPath,
          ),
          mode: TransportMode.lan,
          status: 'received',
          createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ),
      );
    };
    await lan.start(s);

    p2p.onEnvelope = (env) {
      _handleIncomingEnvelope(env, mode: TransportMode.p2p, shouldAck: false);
    };
    p2p.onSendResult = _handleP2pSendResult;
    await _startP2p(s);

    await refreshDirectory();
    await syncPendingMessages();
    await refreshWebhooks();
  }

  // ------------------------- Phase 2：P2P（iroh）与群聊管理 -------------------------

  /// 启动 iroh endpoint 并把本机 endpoint id 上报给 Hub（供好友 P2P 寻址）。
  /// 没有 anysend_iroh 动态库时静默降级，发送链继续走 Hub。
  Future<void> _startP2p(ClientSession s) async {
    if (p2p.started) return;
    try {
      final ok = await p2p.start(relayUrl: s.relayUrl);
      if (!ok) {
        notifyListeners();
        return;
      }
      var id = p2p.endpointId;
      for (var i = 0; i < 25 && (id == null || id.isEmpty); i++) {
        await Future.delayed(const Duration(milliseconds: 200));
        id = p2p.endpointId;
      }
      if (id != null && id.isNotEmpty) {
        await api.updateMyEndpoint(s, id);
      } else {
        p2p.lastError ??= 'iroh endpoint 未就绪（未拿到 endpoint id）';
      }
    } catch (e) {
      p2p.lastError = '$e';
    }
    notifyListeners();
  }

  String _p2pKey(String msgId, String endpointId) => '$msgId|$endpointId';

  /// 原生层回传发送结果：ok=false 时回退 Hub（在线直转或离线信箱）。
  void _handleP2pSendResult(String peerEndpointId, bool ok) {
    final keys = _p2pAttempts.entries
        .where((e) => e.value.peerEndpointId == peerEndpointId)
        .map((e) => e.key)
        .toList();
    for (final key in keys) {
      final env = _p2pAttempts.remove(key);
      if (env != null) _resolveP2pAttempt(env, ok);
    }
  }

  void _handleP2pTimeout(String key) {
    final env = _p2pAttempts.remove(key);
    if (env != null) _resolveP2pAttempt(env, false);
  }

  void _resolveP2pAttempt(_OutboundEnvelope env, bool ok) {
    final state = _textStates[env.msgId];
    if (state == null) return;
    if (state.pendingP2p > 0) state.pendingP2p--;
    if (ok) {
      state.anyP2p = true;
      _finalizeTextSend(env.msgId);
      return;
    }
    final s = session;
    if (s == null) {
      state.anyFailed = true;
      _finalizeTextSend(env.msgId);
      return;
    }
    // P2P 失败 / 超时：回退 Hub
    unawaited(
      _deliverViaHub(state, s, env).then((_) => _finalizeTextSend(env.msgId)),
    );
  }

  Future<void> _deliverViaHub(
    _TextSendState state,
    ClientSession s,
    _OutboundEnvelope env,
  ) async {
    try {
      final res = await api.sendEnvelope(
        s,
        msgId: env.msgId,
        toDeviceId: env.toDeviceId,
        toUserId: env.toUserId,
        groupId: env.groupId,
        msgType: env.msgType,
        senderPubkey: env.senderPubkey,
        wrappedKey: env.wrappedKey,
        nonce: env.nonce,
        ciphertext: env.ciphertext,
      );
      if (res['delivered_ws'] == true) {
        state.anyOnlineHub = true;
      } else {
        state.anyOffline = true;
      }
    } catch (_) {
      state.anyFailed = true;
    }
  }

  /// 状态优先级：LAN > P2P > Hub在线 > 离线信箱 > 失败。
  void _finalizeTextSend(String msgId) {
    final state = _textStates[msgId];
    if (state == null || state.pendingP2p > 0) return;
    _textStates.remove(msgId);
    if (state.anyLan) {
      _updateMessageStatus(msgId, status: 'sent', mode: TransportMode.lan);
    } else if (state.anyP2p) {
      _updateMessageStatus(msgId, status: 'sent', mode: TransportMode.p2p);
    } else if (state.anyOnlineHub) {
      _updateMessageStatus(
        msgId,
        status: 'sent',
        mode: TransportMode.onlineHub,
      );
    } else if (state.anyOffline) {
      _updateMessageStatus(
        msgId,
        status: 'queued_offline',
        mode: TransportMode.offlineQueued,
      );
    } else if (state.anyFailed) {
      lastSendBlockReason = '发送失败：所有通道都不可达，请检查网络或服务器连接';
      notifyListeners();
      _updateMessageStatus(msgId, status: 'failed');
    }
  }

  /// 新建群聊（创建者自动成为群主）。
  Future<void> createGroup(String name, List<String> memberUserIds) async {
    final s = session;
    if (s == null) return;
    await api.createGroup(s, name: name, memberUserIds: memberUserIds);
    unawaited(refreshDirectory());
  }

  /// 群主改名。
  Future<void> renameGroup(String groupId, String name) async {
    final s = session;
    if (s == null) return;
    await api.updateGroup(s, groupId: groupId, name: name);
    unawaited(refreshDirectory());
  }

  /// 群主拉人进群。
  Future<void> addGroupMember(String groupId, String userId) async {
    final s = session;
    if (s == null) return;
    await api.addGroupMember(s, groupId: groupId, userId: userId);
    unawaited(refreshDirectory());
  }

  /// 群主移除成员（不能移出群主）。
  Future<void> removeGroupMember(String groupId, String userId) async {
    final s = session;
    if (s == null) return;
    await api.removeGroupMember(s, groupId: groupId, userId: userId);
    unawaited(refreshDirectory());
  }

  /// 群主解散群聊。
  Future<void> deleteGroup(String groupId) async {
    final s = session;
    if (s == null) return;
    await api.deleteGroup(s, groupId);
    unawaited(refreshDirectory());
  }

  /// 普通成员退群（群主需先解散）。
  Future<void> leaveGroup(String groupId) async {
    final s = session;
    if (s == null) return;
    await api.leaveGroup(s, groupId);
    unawaited(refreshDirectory());
  }

  Future<void> refreshDirectory() async {
    final s = session;
    if (s == null) return;
    if (loadingDirectory) return;
    loadingDirectory = true;
    notifyListeners();
    try {
      directory = await api.fetchDirectory(s);
      groups = await api.fetchGroups(s);
      _syncSelfAvatar();
      directoryLoaded = true;
      directoryError = null;
      unawaited(storage.saveDirectoryCache(directory, groups));
    } catch (e) {
      if (_isAuthError(e)) {
        unawaited(forcedLogout('登录状态已失效，请重新绑定设备'));
        return;
      }
      directoryError = '联系人目录加载失败';
    } finally {
      loadingDirectory = false;
      notifyListeners();
    }
    _scheduleDirectoryRetry();
  }

  /// 冷启动预热头像：首帧之前把本地已有缓存的自定义头像读进内存（含预解码），
  /// 消除「默认生成图 → 自定义图」的可见跳变。预热在 loading 页内完成且有
  /// 时间预算，超时即放行，不会拖慢启动。Android / Windows 同一套逻辑。
  Future<void> _warmAvatars() async {
    final s = session;
    if (s == null) return;
    final urls = <String>[];
    if (myAvatarVersion > 0) {
      urls.add(AvatarCache.url(s.serverUrl, s.userId, myAvatarVersion));
    }
    for (final u in directory) {
      if (u.avatarVersion > 0) {
        urls.add(AvatarCache.url(s.serverUrl, u.userId, u.avatarVersion));
      }
    }
    await AvatarCache.warmUp(urls);
  }

  void _syncSelfAvatar() {
    final meId = session?.userId;
    if (meId == null) return;
    for (final u in directory) {
      if (u.userId == meId) {
        myAvatarVersion = u.avatarVersion;
        return;
      }
    }
  }

  /// 上传 / 移除头像后本地立即生效（URL 含版本号，新版本会自动重新拉一次）
  void applySelfAvatar(int version) {
    final safe = version < 0 ? 0 : version;
    final meId = session?.userId;
    myAvatarVersion = safe;
    directory = directory
        .map(
          (DirectoryUser u) => u.userId == meId
              ? DirectoryUser(
                  userId: u.userId,
                  username: u.username,
                  displayName: u.displayName,
                  role: u.role,
                  online: u.online,
                  avatarVersion: safe,
                  devices: u.devices,
                )
              : u,
        )
        .toList();
    unawaited(storage.saveDirectoryCache(directory, groups));
    notifyListeners();
  }

  /// 发消息终端显示名：目录优先（用户名），没有就用消息自带的名字
  String displayNameFor(String userId, String fallback) {
    if (userId.isNotEmpty && userId == session?.userId) {
      return session!.displayName;
    }
    for (final u in directory) {
      if (u.userId == userId) return u.username;
    }
    return fallback.isNotEmpty ? fallback : userId;
  }

  /// 发送设备名：消息自带的优先，旧消息（字段为空）按设备 id 从目录/本地会话反查
  String deviceNameFor(String deviceId, String fallback) {
    if (fallback.isNotEmpty) return fallback;
    if (deviceId.isEmpty) return '';
    if (deviceId == session?.deviceId) return session!.deviceName;
    for (final u in directory) {
      for (final d in u.devices) {
        if (d.deviceId == deviceId) return d.deviceName;
      }
    }
    return '';
  }

  /// 头像版本：自己的走本地最新值，他人从目录缓存取，查不到按 0（默认生成）
  int avatarVersionFor(String userId) {
    if (userId.isNotEmpty && userId == session?.userId) return myAvatarVersion;
    for (final u in directory) {
      if (u.userId == userId) return u.avatarVersion;
    }
    return 0;
  }

  /// 头像静态读取所用的服务地址
  String? get avatarBaseUrl => session?.serverUrl;

  /// 上传自定义头像（png 已由 AvatarImage 裁成正方形 256px）
  Future<void> uploadAvatar(Uint8List png) async {
    final s = session;
    if (s == null) throw Exception('请先绑定设备');
    final res = await api.putAvatar(s, png);
    final version =
        (res['avatar_version'] as num?)?.toInt() ?? myAvatarVersion + 1;
    // 刚上传的字节手上就有，直接种进缓存：新版本头像立刻显示，无需再拉一次
    AvatarCache.prime(AvatarCache.url(s.serverUrl, s.userId, version), png);
    applySelfAvatar(version);
    unawaited(refreshDirectory());
  }

  /// 移除自定义头像，回到按用户名生成的默认头像
  Future<void> removeOwnAvatar() async {
    final s = session;
    if (s == null) throw Exception('请先绑定设备');
    await api.deleteAvatar(s);
    applySelfAvatar(0);
    unawaited(refreshDirectory());
  }

  /// 目录未就绪或上次刷新失败时，定时静默重试直到成功
  void _scheduleDirectoryRetry() {
    if (session == null) return;
    if (directoryLoaded && directoryError == null) return;
    _dirRetryTimer?.cancel();
    _dirRetryTimer = Timer(const Duration(seconds: 8), () {
      if (session != null && (!directoryLoaded || directoryError != null)) {
        refreshDirectory();
      }
    });
  }

  /// 测试某个 Webhook 接收地址是否真的能收到消息。
  /// 返回 null 表示成功，否则为可直接展示的失败原因。
  Future<String?> testWebhook(WebhookEndpoint w) async {
    final code = await api.invokeWebhook(
      w,
      message: '来自 ${Platform.localHostname} 的连通性测试',
    );
    if (code >= 200 && code < 300) {
      await syncPendingMessages();
      unawaited(refreshWebhooks());
      return null;
    }
    if (code == -1) return '接收地址无效';
    if (code == 0) return '请求失败：检查网络或服务端是否可达';
    if (code == 401) return '鉴权失败：Secret 不匹配或已被重置';
    if (code == 403) return '该 Webhook 已在服务端禁用';
    if (code == 404) return '该 Webhook 已被删除';
    return '服务端返回 $code';
  }

  Future<void> refreshWebhooks() async {
    final s = session;
    if (s == null) return;
    try {
      webhooks = await api.fetchMyWebhooks(s);
      notifyListeners();
    } catch (_) {}
  }

  Future<void> syncPendingMessages() async {
    final s = session;
    if (s == null) return;
    try {
      final list = await api.fetchPendingMessages(s);
      final ackIds = <String>[];
      for (final env in list) {
        await _handleIncomingEnvelope(
          env,
          mode: TransportMode.offlineQueued,
          shouldAck: false,
        );
        final id = env['msg_id'] as String?;
        if (id != null) ackIds.add(id);
      }
      if (ackIds.isNotEmpty) {
        await api.ackMessages(s, ackIds);
      }
    } catch (e) {
      if (_isAuthError(e)) {
        unawaited(forcedLogout('登录状态已失效，请重新绑定设备'));
      }
    }
  }

  Future<void> _handleIncomingEnvelope(
    Map<String, dynamic> env, {
    required TransportMode mode,
    required bool shouldAck,
  }) async {
    final s = session;
    if (s == null) return;

    final msgId = env['msg_id'] as String? ?? _uuid.v4();
    if (_msgIds.contains(msgId)) {
      if (shouldAck) {
        unawaited(api.ackMessages(s, [msgId]));
      }
      return;
    }

    final envelopeMode = env['envelope_mode'] as String? ?? 'e2ee';
    final msgType = env['msg_type'] as String? ?? 'text';
    final fromUserId = env['from_user_id'] as String? ?? '';
    final fromDeviceId = env['from_device_id'] as String? ?? '';
    final fromDisplayName = env['from_display_name'] as String? ?? 'Unknown';
    final fromDeviceName = env['from_device_name'] as String? ?? '';
    final groupId = env['group_id'] as String?;
    final createdAt =
        (env['created_at'] as num?)?.toInt() ??
        (DateTime.now().millisecondsSinceEpoch ~/ 1000);

    String plaintext;
    if (envelopeMode == 'plaintext_system' || msgType == 'webhook') {
      plaintext = env['ciphertext'] as String? ?? '';
    } else {
      try {
        plaintext = await crypto.decryptFromSender(
          recipientPrivateKeySeedBase64: s.privateKeySeed,
          senderPublicKeyBase64: env['sender_pubkey'] as String,
          wrappedKeyBase64: env['wrapped_key'] as String,
          nonceBase64: env['nonce'] as String,
          ciphertextWithMacBase64: env['ciphertext'] as String,
        );
      } catch (e) {
        plaintext = '[解密失败: $e]';
      }
    }

    FileOffer? fileOffer;
    String displayText = plaintext;
    TransportMode finalMode = mode;

    if (msgType == 'file_offer') {
      try {
        final j = jsonDecode(plaintext) as Map<String, dynamic>;
        fileOffer = FileOffer.fromJson(j);
        displayText = fileOffer.fileName;
      } catch (_) {}
    } else if (msgType == 'webhook') {
      finalMode = TransportMode.webhook;
      try {
        final j = jsonDecode(plaintext) as Map<String, dynamic>;
        final title = j['title'] as String? ?? 'Webhook';
        final msg = j['message'] as String? ?? '';
        displayText = '[$title]\n$msg';
      } catch (_) {}
    }

    final convId = msgType == 'webhook'
        ? (groupId != null && groupId.isNotEmpty ? groupId : 'webhook')
        : (groupId != null && groupId.isNotEmpty ? groupId : fromUserId);

    _appendMessageIfNew(
      ChatMessage(
        msgId: msgId,
        conversationId: convId,
        fromUserId: fromUserId,
        fromDeviceId: fromDeviceId,
        fromDisplayName: fromDisplayName,
        fromDeviceName: fromDeviceName,
        isMine: false,
        msgType: msgType,
        text: displayText,
        fileOffer: fileOffer,
        mode: finalMode,
        status: 'received',
        createdAt: createdAt,
      ),
    );

    if (shouldAck) {
      unawaited(api.ackMessages(s, [msgId]));
    }
  }

  void _appendMessageIfNew(ChatMessage msg) {
    if (_msgIds.contains(msg.msgId)) return;
    _msgIds.add(msg.msgId);
    messages.add(msg);
    // 会话正打开且用户在看（桌面=窗口有焦点，手机=App 在前台）：
    // 新消息立刻推进已读水位并撤通知，托盘角标不再挂残留数字
    if (activeConversationId == msg.conversationId && shell.autoMarkRead) {
      final nowSec = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
      final mark = msg.createdAt > nowSec ? msg.createdAt : nowSec;
      if (convs.markRead(msg.conversationId, mark)) {
        clearConversationNotifications(msg.conversationId);
        _syncUnreadBadge();
        _notifySoon();
      }
    }
    messages.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    storage.saveMessages(messages);
    if (!msg.isMine) {
      lastBannerNotice = '${msg.fromDisplayName}: ${msg.text}';
      // 免打扰会话：不弹通知、不响铃、不闪任务栏，但仍计未读
      if (!convs.isMuted(msg.conversationId)) {
        unawaited(
          shell.showIncomingNotification(
            title: msg.fromDisplayName,
            body: msg.text,
            conversationId: msg.conversationId,
          ),
        );
        // Windows：任务栏闪烁（前台时不打扰）。
        if (msg.msgType == 'text' || msg.msgType == 'file_offer') {
          shell.notifyIncomingUnread();
        }
      }
      // 图片不再自动写入下载目录：只预热一份临时预览缓存，用户点保存时才落盘。
      if (msg.msgType == 'file_offer' &&
          msg.fileOffer != null &&
          !kIsWeb &&
          isImageName(msg.fileOffer!.fileName)) {
        unawaited(ensureCachedMedia(msg));
      }
    }
    _syncUnreadBadge();
    notifyListeners();
  }

  void _updateMessageStatus(
    String msgId, {
    required String status,
    TransportMode? mode,
  }) {
    final idx = messages.indexWhere((m) => m.msgId == msgId);
    if (idx < 0) return;
    messages[idx] = messages[idx].copyWith(status: status, mode: mode);
    storage.saveMessages(messages);
    notifyListeners();
  }

  List<ChatMessage> messagesFor(String conversationId) =>
      messages.where((m) => m.conversationId == conversationId).toList();

  /// 离开会话页：取消「打开即已读」状态，回列表后新消息重新计未读。
  /// 桌面切会话时旧页面 dispose 晚于新页面 initState，必须按会话 id 校验，
  /// 否则会把新打开的会话状态清掉，导致正在看的会话仍挂未读角标。
  void leaveConversation(String conversationId) {
    if (activeConversationId == conversationId) {
      activeConversationId = '';
    }
  }

  bool hasFreshLanPeerForUser(String userId) {
    return lan.peers.values.any((p) => p.userId == userId && p.isFresh);
  }

  /// 最近一次发送被阻断的原因（供界面弹出提示，读后由界面清除）
  String? lastSendBlockReason;

  /// 当前正打开的会话（空串 = 不在任何会话内）。
  /// 会话打开且用户正在看 App 时，新消息立即计为已读，
  /// 修复「消息全读完了托盘还挂着蓝色 1」的角标残留。
  String activeConversationId = '';

  /// 发送文本消息：自动按 局域网 -> Hub在线 -> 离线信箱 顺序降级
  Future<void> sendTextMessage({
    required String conversationId,
    required String text,
    String? targetUserId,
    String? groupId,
  }) async {
    final s = session;
    if (s == null || text.trim().isEmpty) return;
    final trimmed = text.trim();
    final msgId = _uuid.v4();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    _appendMessageIfNew(
      ChatMessage(
        msgId: msgId,
        conversationId: conversationId,
        fromUserId: s.userId,
        fromDeviceId: s.deviceId,
        fromDisplayName: s.displayName,
        isMine: true,
        msgType: 'text',
        text: trimmed,
        mode: TransportMode.onlineHub,
        status: 'sending',
        createdAt: now,
      ),
    );

    _startTextDelivery(
      msgId: msgId,
      text: trimmed,
      createdAt: now,
      targetUserId: targetUserId,
      groupId: groupId,
    );
  }

  /// R2：重发失败的文本消息。复用原 msgId，重新加密投递；文件消息待流式化改造后支持。
  Future<void> resendFailedMessage(String msgId) async {
    final s = session;
    if (s == null) return;
    final m = messages.where((x) => x.msgId == msgId).firstOrNull;
    if (m == null || !m.isMine || m.status != 'failed') {
      return;
    }
    final cid = m.conversationId;
    final isGroup = groups.any((g) => g.groupId == cid);

    // 文件消息：从原消息直接重投（复用同一 msgId，不产生重复气泡）
    if (m.msgType == 'file_offer') {
      final offer = m.fileOffer;
      final path = offer?.localPath;
      if (offer == null || path == null || path.isEmpty) return;
      final f = File(path);
      if (!f.existsSync()) {
        lastSendBlockReason = '原文件已被移动或删除，无法重发';
        notifyListeners();
        return;
      }
      _updateMessageStatus(msgId, status: 'sending');
      try {
        final plainBytes = await f.readAsBytes();
        await _startFileDelivery(
          msgId: msgId,
          targetUserId: isGroup ? null : cid,
          groupId: isGroup ? cid : null,
          plainBytes: plainBytes,
          fileName: offer.fileName,
          sha256Hex: offer.sha256,
        );
      } catch (_) {
        _updateMessageStatus(msgId, status: 'failed');
      }
      return;
    }

    if (m.msgType != 'text') {
      return;
    }
    _updateMessageStatus(msgId, status: 'sending');
    await _startTextDelivery(
      msgId: msgId,
      text: m.text,
      createdAt: m.createdAt,
      targetUserId: isGroup ? null : cid,
      groupId: isGroup ? cid : null,
    );
  }

  /// 文本消息投递主流程（新消息与重发共用）：解析目标设备 → LAN/P2P/Hub 三级投递。
  Future<void> _startTextDelivery({
    required String msgId,
    required String text,
    required int createdAt,
    String? targetUserId,
    String? groupId,
  }) async {
    final s = session;
    if (s == null) return;
    final trimmed = text.trim();

    final targetDevices = _resolveTargetDevices(
      targetUserId: targetUserId,
      groupId: groupId,
    );
    if (targetDevices.isEmpty) {
      lastSendBlockReason = '对方没有可接收消息的设备（对方还没绑定设备，或只有你当前这台）';
      notifyListeners();
      _updateMessageStatus(msgId, status: 'failed');
      return;
    }

    final state = _TextSendState();
    for (final dev in targetDevices) {
      try {
        final enc = await crypto.encryptForRecipient(
          plaintext: trimmed,
          senderPrivateKeySeedBase64: s.privateKeySeed,
          senderPublicKeyBase64: s.publicKey,
          recipientPublicKeyBase64: dev.publicKey,
        );

        final envelopeMap = {
          'msg_id': msgId,
          'from_user_id': s.userId,
          'from_device_id': s.deviceId,
          'from_display_name': s.displayName,
          'from_device_name': s.deviceName,
          'to_user_id': ?targetUserId,
          'group_id': ?groupId,
          'envelope_mode': 'e2ee',
          'msg_type': 'text',
          'sender_pubkey': enc.senderPubkey,
          'wrapped_key': enc.wrappedKey,
          'nonce': enc.nonce,
          'ciphertext': enc.ciphertext,
          'created_at': createdAt,
        };

        // 1. 优先尝试局域网直连
        final lanPeer = lan.findFreshPeerByDeviceId(dev.deviceId);
        if (lanPeer != null) {
          final ok = await lan.sendDirectMessage(lanPeer, envelopeMap);
          if (ok) {
            state.anyLan = true;
            continue;
          }
        }

        // 2. 其次尝试 iroh P2P（打洞失败由自建 relay 中转；整体失败由回调触发回退 Hub）
        final endpointId = dev.irohEndpointId;
        if (p2p.started && endpointId != null && endpointId.isNotEmpty) {
          final queued = await p2p.sendEnvelope(endpointId, envelopeMap);
          if (queued) {
            final key = _p2pKey(msgId, endpointId);
            _p2pAttempts[key] = _OutboundEnvelope(
              msgId: msgId,
              toDeviceId: dev.deviceId,
              toUserId: targetUserId,
              groupId: groupId,
              msgType: 'text',
              senderPubkey: enc.senderPubkey,
              wrappedKey: enc.wrappedKey,
              nonce: enc.nonce,
              ciphertext: enc.ciphertext,
              peerEndpointId: endpointId,
            );
            state.pendingP2p++;
            // 兜底超时：底层迟迟不给结果时按失败处理并回退 Hub
            Timer(const Duration(seconds: 20), () => _handleP2pTimeout(key));
            continue;
          }
        }

        // 3. 走 Hub（在线实时转发；对方不在线则服务端自动存入离线信箱 + 触发 ntfy）
        await _deliverViaHub(
          state,
          s,
          _OutboundEnvelope(
            msgId: msgId,
            toDeviceId: dev.deviceId,
            toUserId: targetUserId,
            groupId: groupId,
            msgType: 'text',
            senderPubkey: enc.senderPubkey,
            wrappedKey: enc.wrappedKey,
            nonce: enc.nonce,
            ciphertext: enc.ciphertext,
          ),
        );
      } catch (_) {
        state.anyFailed = true;
      }
    }

    _textStates[msgId] = state;
    if (state.pendingP2p == 0) {
      _finalizeTextSend(msgId);
      return;
    }
    if (!state.anyLan) {
      _updateMessageStatus(msgId, status: 'sending', mode: TransportMode.p2p);
    }
  }

  /// 发送文件：同局域网直传，离线/跨网自动端到端加密分块上传 Hub 缓存
  Future<void> sendFile({
    required String conversationId,
    required String filePath,
    required String fileName,
    String? targetUserId,
    String? groupId,
  }) async {
    final s = session;
    if (s == null) return;
    final file = File(filePath);
    if (!file.existsSync()) return;

    final plainBytes = await file.readAsBytes();
    final sha256Hex = await crypto.sha256Hex(plainBytes);
    final msgId = _uuid.v4();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    _appendMessageIfNew(
      ChatMessage(
        msgId: msgId,
        conversationId: conversationId,
        fromUserId: s.userId,
        fromDeviceId: s.deviceId,
        fromDisplayName: s.displayName,
        isMine: true,
        msgType: 'file_offer',
        text: fileName,
        fileOffer: FileOffer(
          fileName: fileName,
          fileSize: plainBytes.length,
          sha256: sha256Hex,
          localPath: filePath,
        ),
        mode: TransportMode.onlineHub,
        status: 'sending',
        createdAt: now,
      ),
    );

    await _startFileDelivery(
      msgId: msgId,
      targetUserId: targetUserId,
      groupId: groupId,
      plainBytes: plainBytes,
      fileName: fileName,
      sha256Hex: sha256Hex,
    );
  }

  /// 文件投递主流程（新发与失败重发共用）：
  /// LAN 直传 → Hub 加密分块上传（带进度）→ 下发 file_offer。
  Future<void> _startFileDelivery({
    required String msgId,
    required String? targetUserId,
    required String? groupId,
    required Uint8List plainBytes,
    required String fileName,
    required String sha256Hex,
  }) async {
    final s = session;
    if (s == null) return;
    _inFlightSends.add(msgId);
    try {
    final targetDevices = _resolveTargetDevices(
      targetUserId: targetUserId,
      groupId: groupId,
    );
    if (targetDevices.isEmpty) {
      lastSendBlockReason = '对方没有可接收消息的设备（对方还没绑定设备，或只有你当前这台）';
      notifyListeners();
      _updateMessageStatus(msgId, status: 'failed');
      return;
    }

    // 分离局域网可达设备与需要走 Hub 离线/跨网的设备
    final hubTargets = <DeviceInfo>[];
    var anyLan = false;

    for (final dev in targetDevices) {
      final lanPeer = lan.findFreshPeerByDeviceId(dev.deviceId);
      if (lanPeer != null) {
        final ok = await lan.sendDirectFile(
          lanPeer,
          fileName: fileName,
          bytes: plainBytes,
          metaHeaders: {
            'x-anysend-msgid': Uri.encodeComponent(msgId),
            'x-anysend-from-user': Uri.encodeComponent(s.userId),
            'x-anysend-from-device': Uri.encodeComponent(s.deviceId),
            'x-anysend-from-name': Uri.encodeComponent(s.displayName),
            'x-anysend-from-device-name': Uri.encodeComponent(s.deviceName),
            if (groupId != null)
              'x-anysend-group-id': Uri.encodeComponent(groupId),
            'x-anysend-sha256': sha256Hex,
          },
        );
        if (ok) {
          anyLan = true;
          continue;
        }
      }
      hubTargets.add(dev);
    }

    var anyOnlineHub = false;
    var anyOffline = false;

    if (hubTargets.isNotEmpty) {
      try {
        // 只需加密并上传 1 份密文到 Hub（引用计数 = hubTargets.length）
        final fileKey = crypto.generateFileKeyBase64();
        final encryptedBytes = await crypto.encryptFileBytes(
          plainBytes,
          fileKey,
        );
        _setSendProgress(msgId, 0);
        final blobId = await api.uploadEncryptedBlob(
          s,
          encryptedBytes: encryptedBytes,
          sha256Hex: sha256Hex,
          targetDeviceIds: hubTargets.map((d) => d.deviceId).toList(),
          onProgress: (v) => _setSendProgress(msgId, (v * 100).round()),
        );

        // 缩略图：图片消息额外生成 320px 小图，用同一文件密钥单独加密上传。
        // 接收端列表先拉缩略图秒显，点开大图才下载原图。失败不影响原图发送。
        String? thumbBlobId;
        if (isImageFileName(fileName)) {
          try {
            final t = await generateThumbnailBytes(plainBytes);
            if (t != null) {
              final tEnc = await crypto.encryptFileBytes(t, fileKey);
              thumbBlobId = await api.uploadEncryptedBlob(
                s,
                encryptedBytes: tEnc,
                sha256Hex: await crypto.sha256Hex(t),
                targetDeviceIds: hubTargets.map((d) => d.deviceId).toList(),
              );
            }
          } catch (_) {
            thumbBlobId = null;
          }
        }

        final offerJson = jsonEncode(
          FileOffer(
            fileName: fileName,
            fileSize: plainBytes.length,
            sha256: sha256Hex,
            blobId: blobId,
            thumbBlobId: thumbBlobId,
            fileKeyBase64: fileKey,
          ).toJson(),
        );

        for (final dev in hubTargets) {
          final enc = await crypto.encryptForRecipient(
            plaintext: offerJson,
            senderPrivateKeySeedBase64: s.privateKeySeed,
            senderPublicKeyBase64: s.publicKey,
            recipientPublicKeyBase64: dev.publicKey,
          );
          final res = await api.sendEnvelope(
            s,
            msgId: msgId,
            toDeviceId: dev.deviceId,
            toUserId: targetUserId,
            groupId: groupId,
            msgType: 'file_offer',
            senderPubkey: enc.senderPubkey,
            wrappedKey: enc.wrappedKey,
            nonce: enc.nonce,
            ciphertext: enc.ciphertext,
            notifyHint: '发来文件：$fileName',
          );
          if (res['delivered_ws'] == true) {
            anyOnlineHub = true;
          } else {
            anyOffline = true;
          }
        }
      } catch (_) {
        if (!anyLan) {
          _updateMessageStatus(msgId, status: 'failed');
          return;
        }
      }
    }

    if (anyLan && hubTargets.isEmpty) {
      _updateMessageStatus(msgId, status: 'sent', mode: TransportMode.lan);
    } else if (anyOnlineHub) {
      _updateMessageStatus(
        msgId,
        status: 'sent',
        mode: TransportMode.onlineHub,
      );
    } else if (anyOffline) {
      _updateMessageStatus(
        msgId,
        status: 'queued_offline',
        mode: TransportMode.offlineQueued,
      );
    } else {
      _updateMessageStatus(msgId, status: 'sent', mode: TransportMode.lan);
    }
    } finally {
      _inFlightSends.remove(msgId);
      _sendProgress.remove(msgId);
      notifyListeners();
    }
  }

  // ---- 发送进度与卡死恢复（问题 6） ----

  /// 在途发送集合：启动恢复时跳过这些消息，避免误判为卡死
  final Set<String> _inFlightSends = {};
  /// msgId → 上传进度百分比（0-100），气泡「发送中 45%」
  final Map<String, int> _sendProgress = {};

  void _setSendProgress(String msgId, int pct) {
    _sendProgress[msgId] = pct;
    notifyListeners();
  }

  /// 气泡显示的上传进度（无进度显示时返回 null）
  int? sendProgressFor(String msgId) => _sendProgress[msgId];

  /// 启动时恢复卡死的「发送中」消息：
  /// 上一次会话里息屏被冻结/进程被杀，上传永远停在发送中，没有任何兜底。
  /// 超过 2 分钟仍为 sending 的自己消息一律转「失败，点按重发」。
  void recoverStuckMessages() {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    var changed = false;
    for (final m in messages) {
      if (!m.isMine || m.status != 'sending') continue;
      if (_inFlightSends.contains(m.msgId)) continue;
      if (now - m.createdAt <= 120) continue;
      _updateMessageStatus(m.msgId, status: 'failed');
      changed = true;
    }
    if (changed) notifyListeners();
  }

  /// 下载并解密来自 Hub 的离线文件，成功后 ACK 让服务端清理引用计数
  Future<String> downloadAndDecryptOfflineFile(ChatMessage msg) async {
    final s = session;
    final offer = msg.fileOffer;
    if (s == null ||
        offer == null ||
        offer.blobId == null ||
        offer.fileKeyBase64 == null) {
      throw Exception('缺少离线文件下载信息');
    }

    final encBytes = await api.downloadEncryptedBlob(s, offer.blobId!);
    final plainBytes = await crypto.decryptFileBytes(
      encBytes,
      offer.fileKeyBase64!,
    );

    final Directory baseDir;
    if (!kIsWeb && Platform.isWindows) {
      final downloads = await getDownloadsDirectory();
      baseDir = Directory(
        downloads?.path ??
            p.join(
              Platform.environment['USERPROFILE'] ?? r'C:\Users\Public',
              'Downloads',
            ),
      );
    } else {
      baseDir = await getApplicationDocumentsDirectory();
    }
    final saveDir = Directory(p.join(baseDir.path, 'Anysend'));
    if (!saveDir.existsSync()) {
      saveDir.createSync(recursive: true);
    }
    final safeName = p.basename(offer.fileName);
    final savePath = p.join(
      saveDir.path,
      '${DateTime.now().millisecondsSinceEpoch}_$safeName',
    );
    await File(savePath).writeAsBytes(plainBytes);
    await api.ackBlob(s, offer.blobId!);

    final idx = messages.indexWhere((m) => m.msgId == msg.msgId);
    if (idx >= 0) {
      messages[idx] = messages[idx].copyWith(
        fileOffer: FileOffer(
          fileName: offer.fileName,
          fileSize: offer.fileSize,
          sha256: offer.sha256,
          blobId: offer.blobId,
          fileKeyBase64: offer.fileKeyBase64,
          localPath: savePath,
        ),
      );
      await storage.saveMessages(messages);
      notifyListeners();
    }
    return savePath;
  }

  static const List<String> _imageExts = [
    'jpg',
    'jpeg',
    'png',
    'gif',
    'webp',
    'bmp',
    'heic',
    'heif',
  ];

  bool isImageName(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0) return false;
    return _imageExts.contains(name.substring(dot + 1).toLowerCase());
  }

  /// 预览缓存：只解密到应用临时目录（不落用户下载目录），同一 blobId 只取一次。
  final Map<String, String> _previewCache = {};

  /// 缩略图缓存（key = 原图 blobId，value = 解密后的缩略图本地路径）
  final Map<String, String> _thumbCache = {};

  /// 并发下载去重：保存进行中的 Future 而非布尔标记，
  /// 否则后来者会拿到 null 快照并被 UI 永久缓存，导致图片一直打不开。
  final Map<String, Future<String?>> _thumbInFlight = {};
  final Map<String, Future<String?>> _previewInFlight = {};

  /// 强制登出原因（设备被解绑/禁用、Token 失效）。UI 层弹提示后置空。
  String? forcedLogoutReason;

  /// 通知点击/路由回调：由 HomeScreen 注册（conversationId -> 打开会话）
  void Function(String conversationId)? onOpenConversationById;

  static const int _thumbMaxEdge = 320;

  static bool isImageFileName(String name) {
    final ext = p.extension(name).toLowerCase();
    const imgs = [
      '.jpg',
      '.jpeg',
      '.png',
      '.webp',
      '.bmp',
      '.gif',
      '.heic',
      '.heif',
    ];
    return imgs.contains(ext);
  }

  /// 生成长边 <=320px 的 PNG 缩略图字节；图片本身已小于阈值或解码失败返回 null
  Future<Uint8List?> generateThumbnailBytes(Uint8List bytes) async {
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width;
      final h = descriptor.height;
      final scale = _thumbMaxEdge / (w > h ? w : h);
      if (scale >= 1) return null; // 本身就是小图，直接用原图
      final codec = await descriptor.instantiateCodec(
        targetWidth: (w * scale).round().clamp(1, w),
        targetHeight: (h * scale).round().clamp(1, h),
      );
      final frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      frame.image.dispose();
      codec.dispose();
      return data?.buffer.asUint8List();
    } catch (e) {
      debugPrint('thumbnail generate failed: $e');
      return null;
    }
  }

  /// 取（并缓存）消息缩略图的解密本地路径。没有缩略图 blob 时返回 null。
  Future<String?> ensureThumbnail(ChatMessage msg) async {
    final s = session;
    final offer = msg.fileOffer;
    if (s == null || offer == null) return null;
    final thumbBlobId = offer.thumbBlobId;
    if (thumbBlobId == null || thumbBlobId.isEmpty) return null;
    final fileKey = offer.fileKeyBase64;
    if (fileKey == null) return null;
    final cacheKey = offer.blobId ?? thumbBlobId;
    final cached = _thumbCache[cacheKey];
    if (cached != null && File(cached).existsSync()) return cached;
    final inFlight = _thumbInFlight[cacheKey];
    if (inFlight != null) return inFlight;
    final future = _downloadThumbnail(s, cacheKey, thumbBlobId, fileKey);
    _thumbInFlight[cacheKey] = future;
    try {
      return await future;
    } finally {
      _thumbInFlight.remove(cacheKey);
    }
  }

  Future<String?> _downloadThumbnail(
    ClientSession s,
    String cacheKey,
    String thumbBlobId,
    String fileKey,
  ) async {
    try {
      final enc = await api.downloadEncryptedBlob(s, thumbBlobId);
      final plain = await crypto.decryptFileBytes(enc, fileKey);
      final tmp = await getTemporaryDirectory();
      final dir = Directory(p.join(tmp.path, 'anysend_thumbs'));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final target = File(p.join(dir.path, '$thumbBlobId.png'));
      await target.writeAsBytes(plain, flush: true);
      _thumbCache[cacheKey] = target.path;
      return target.path;
    } catch (e) {
      debugPrint('thumb cache failed: $e');
      return null;
    }
  }

  /// 设置页展示的局域网直连状态摘要
  String lanStatusSummary() {
    if (session == null) return '未登录';
    final fresh = lan.peers.values.where((v) => v.isFresh).toList();
    if (fresh.isEmpty) {
      return '未发现局域网设备（消息走服务器中转）';
    }
    final names = fresh.map((v) => v.deviceName).toSet().toList();
    final ips = fresh.map((v) => v.ip).toSet().take(2).toList();
    return '局域网直连中：${names.join('、')}（${ips.join(', ')}）';
  }

  /// 设置页展示的局域网直连诊断信息（定位发现成功率问题用）
  String lanDiagnosticsSummary() {
    final d = lan.diagnostics();
    final err = (d['lastDirectError'] as String?) ?? '';
    return '已发声标 ${d['beaconsSent']} 轮（最近一轮 ${d['lastBeaconTargets']} 个目标）；'
        '收到广播 ${d['packetsReceived']} 包，最近来源 ${d['lastPacketSource']}；'
        '可见对端 ${d['peerCount']} 个；直连发送 成功 ${d['directOk']} / 失败 ${d['directFail']}'
        '${err.isEmpty ? '' : '，最近失败：$err'}';
  }

  Future<String?> ensureCachedMedia(ChatMessage msg) async {
    final s = session;
    final offer = msg.fileOffer;
    if (s == null || offer == null) return null;
    final blobId = offer.blobId;
    final fileKey = offer.fileKeyBase64;
    if (blobId == null || blobId.isEmpty || fileKey == null) return null;

    final local = offer.localPath;
    if (local != null && local.isNotEmpty && File(local).existsSync()) {
      return local;
    }
    final cached = _previewCache[blobId];
    if (cached != null && File(cached).existsSync()) return cached;
    final inFlight = _previewInFlight[blobId];
    if (inFlight != null) return inFlight;
    final future = _downloadCachedMedia(s, blobId, fileKey, offer.fileName);
    _previewInFlight[blobId] = future;
    try {
      return await future;
    } finally {
      _previewInFlight.remove(blobId);
    }
  }

  Future<String?> _downloadCachedMedia(
    ClientSession s,
    String blobId,
    String fileKey,
    String fileName,
  ) async {
    try {
      final enc = await api.downloadEncryptedBlob(s, blobId);
      final plain = await crypto.decryptFileBytes(enc, fileKey);
      final tmp = await getTemporaryDirectory();
      final dir = Directory(p.join(tmp.path, 'anysend_preview'));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final safe = p.basename(fileName).replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final target = File(p.join(dir.path, '${blobId}_$safe'));
      await target.writeAsBytes(plain, flush: true);
      _previewCache[blobId] = target.path;
      return target.path;
    } catch (e) {
      debugPrint('preview cache failed: $e');
      return null;
    }
  }

  List<DeviceInfo> _resolveTargetDevices({
    String? targetUserId,
    String? groupId,
  }) {
    final s = session;
    if (s == null) return [];
    if (groupId != null) {
      final grp = groups.where((g) => g.groupId == groupId).firstOrNull;
      if (grp == null) return [];
      final out = <DeviceInfo>[];
      for (final uid in grp.memberUserIds) {
        final u = directory.where((x) => x.userId == uid).firstOrNull;
        if (u == null) continue;
        for (final d in u.devices) {
          if (d.deviceId != s.deviceId) out.add(d);
        }
      }
      return out;
    }
    if (targetUserId != null) {
      final u = directory.where((x) => x.userId == targetUserId).firstOrNull;
      if (u == null) return [];
      return u.devices.where((d) => d.deviceId != s.deviceId).toList();
    }
    return [];
  }

  @override
  void dispose() {
    ws.dispose();
    lan.stop();
    unawaited(p2p.stop());
    winIpc.stop();
    unawaited(shell.dispose());
    super.dispose();
  }
}

/// 一条文本消息在多个目标设备上的发送汇总（等 P2P 回执期间用）。
class _TextSendState {
  bool anyLan = false;
  bool anyP2p = false;
  bool anyOnlineHub = false;
  bool anyOffline = false;
  bool anyFailed = false;
  int pendingP2p = 0;
}

/// 已加密信封的参数集，用于 P2P 发送与失败后回退 Hub 复用同一份密文。
class _OutboundEnvelope {
  final String msgId;
  final String toDeviceId;
  final String? toUserId;
  final String? groupId;
  final String msgType;
  final String senderPubkey;
  final String wrappedKey;
  final String nonce;
  final String ciphertext;
  final String peerEndpointId;

  const _OutboundEnvelope({
    required this.msgId,
    required this.toDeviceId,
    this.toUserId,
    this.groupId,
    required this.msgType,
    required this.senderPubkey,
    required this.wrappedKey,
    required this.nonce,
    required this.ciphertext,
    this.peerEndpointId = '',
  });
}
