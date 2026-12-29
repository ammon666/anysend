import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../models/app_models.dart';
import '../services/anysend_controller.dart';
import '../services/platform_shell_service.dart';
import '../utils/chat_time.dart';
import '../utils/toast.dart';
import '../widgets/user_avatar.dart';
import 'chat_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  final AnysendController controller;
  const HomeScreen({super.key, required this.controller});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

/// 宽屏右侧内嵌会话的目标
class _ConversationSel {
  final String title;
  final String conversationId;
  final String? targetUserId;
  final String? groupId;
  final bool isWebhook;
  const _ConversationSel({
    required this.title,
    required this.conversationId,
    this.targetUserId,
    this.groupId,
    this.isWebhook = false,
  });
}

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver {
  bool _pickerOpen = false;
  bool _shareWaitNotified = false;
  bool _dragging = false;
  bool _listCollapsed = false;
  _ConversationSel? _selected;

  /// 当前展开左滑操作的会话（同一时刻只允许一行露出按钮）
  String? _swipeId;

  static const double _splitBreakpoint = 900;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkPendingFiles());
    WidgetsBinding.instance.addObserver(this);
    // 打开 App（含从桌面图标进入）= 历史通知不再需要，直接清空
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed) {
      PlatformShellService.instance.handleAppResume();
    } else {
      PlatformShellService.instance.handleAppPause();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      PlatformShellService.instance.handleAppResume();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      PlatformShellService.instance.handleAppPause();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
    _checkPendingFiles();
  }

  Future<void> _checkPendingFiles() async {
    final c = widget.controller;
    if (!mounted || _pickerOpen) return;
    if (c.pendingExternalFiles.isEmpty &&
        c.pendingExternalText.trim().isEmpty) {
      return;
    }
    if (c.session == null) {
      // 未绑定账号：丢弃本次分享并提示
      c.takePendingExternalFiles();
      c.takePendingExternalMode();
      c.takePendingExternalText();
      showAnysendToast(context, '请先完成账号绑定，再使用「分享到 Anysend」');
      return;
    }
    // 等待联系人目录加载完成，避免分享唤起时选择列表为空
    if (c.loading || !c.directoryLoaded) {
      if (!_shareWaitNotified) {
        _shareWaitNotified = true;
        showAnysendToast(context, '正在加载联系人目录，加载完成后会自动弹出发送窗口…');
      }
      return;
    }
    _shareWaitNotified = false;
    _pickerOpen = true;
    final files = c.takePendingExternalFiles();
    final mode = c.takePendingExternalMode();
    final text = c.takePendingExternalText();
    try {
      if (mode == 'self') {
        // 右键「发送给自己」：不弹联系人窗，直接投递到自己账号下的其它设备
        await _sendToSelf(filePaths: files, text: text);
      } else {
        await _showSendTargetDialog(filePaths: files, text: text);
      }
    } finally {
      _pickerOpen = false;
    }
  }

  /// 自己账号下的其它设备（用于「发送给自己」与快捷入口展示）
  List<DeviceInfo> _otherSelfDevices() {
    final c = widget.controller;
    final s = c.session;
    if (s == null) return const [];
    final selfUser =
        c.directory.where((u) => u.userId == s.userId).firstOrNull;
    if (selfUser == null) return const [];
    return selfUser.devices.where((d) => d.deviceId != s.deviceId).toList();
  }

  Future<void> _sendToSelf({
    required List<String> filePaths,
    String? text,
  }) async {
    final c = widget.controller;
    final s = c.session;
    if (s == null) return;
    final others = _otherSelfDevices();
    if (others.isEmpty) {
      showAnysendToast(
        context,
        '当前账号只有这一台设备：请先在另一台设备用绑定 Token 登录同一账号',
      );
      return;
    }
    final report = await _sendShared(
      conversationId: s.userId,
      filePaths: filePaths,
      text: text,
      targetUserId: s.userId,
    );
    if (!mounted) return;
    _showShareResult(
      report,
      filePaths.isEmpty
          ? '已发送给自己的 ${others.length} 台设备'
          : '${filePaths.length} 个文件已发送给自己的 ${others.length} 台设备',
    );
    if (report.sent > 0) {
      setState(() {
        _selected = _ConversationSel(
          title: '我的其他设备',
          conversationId: s.userId,
          targetUserId: s.userId,
        );
      });
    }
  }

  Future<void> _showSendTargetDialog({
    required List<String> filePaths,
    String? text,
  }) async {
    final c = widget.controller;
    final hasText = text != null && text.trim().isNotEmpty;
    final names = filePaths.map((e) => p.basename(e)).join('、');
    final selfDevices = _otherSelfDevices();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('发送到 Anysend'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (filePaths.isNotEmpty)
                Text(
                  '待发送文件：$names',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              if (hasText) ...[
                const SizedBox(height: 8),
                const Text('待发送内容：'),
                Text(text, maxLines: 4, overflow: TextOverflow.ellipsis),
              ],
              const SizedBox(height: 12),
              const Text('选择接收联系人或群聊：'),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 300),
                child: (c.groups.isEmpty && c.directory.isEmpty)
                    ? const Padding(
                        padding: EdgeInsets.all(12),
                        child: Text('暂无可用联系人或群聊，可下拉刷新后重试'),
                      )
                    : ListView(
                        shrinkWrap: true,
                        children: [
                          if (selfDevices.isNotEmpty)
                            ListTile(
                              leading: const Icon(Icons.devices_rounded),
                              title: Text('自己的其它设备 (${selfDevices.length})'),
                              subtitle: Text(selfDevices
                                  .map((d) => d.deviceName)
                                  .join('、')),
                              onTap: () async {
                                Navigator.pop(ctx);
                                await _sendToSelf(
                                  filePaths: filePaths,
                                  text: text,
                                );
                              },
                            ),
                          ...c.groups.map(
                            (g) => ListTile(
                              leading: const Icon(Icons.groups_rounded),
                              title: Text(g.name),
                              subtitle: Text(
                                '群聊 · ${g.memberUserIds.length} 人',
                              ),
                              onTap: () async {
                                Navigator.pop(ctx);
                                final report = await _sendShared(
                                  conversationId: g.groupId,
                                  filePaths: filePaths,
                                  text: text,
                                  groupId: g.groupId,
                                );
                                _showShareResult(report, '已发送到群聊：${g.name}');
                              },
                            ),
                          ),
                          ...c.directory.map(
                            (u) => ListTile(
                              leading: UserAvatar(
                                userId: u.userId,
                                username: u.username,
                                avatarVersion: u.avatarVersion,
                                baseUrl: c.avatarBaseUrl,
                                size: 34,
                              ),
                              title: Text(
                                u.userId == c.session?.userId
                                    ? '${u.displayName} (我的其他设备)'
                                    : u.displayName,
                              ),
                              subtitle: Text(
                                c.hasFreshLanPeerForUser(u.userId)
                                    ? '局域网直连'
                                    : (u.online ? '在线' : '离线暂存'),
                              ),
                              onTap: () async {
                                Navigator.pop(ctx);
                                final report = await _sendShared(
                                  conversationId: u.userId,
                                  filePaths: filePaths,
                                  text: text,
                                  targetUserId: u.userId,
                                );
                                _showShareResult(report, '已发送给 ${u.displayName}');
                              },
                            ),
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
        ],
      ),
    );
  }

  /// 分享内容发送（逐个文件 + 可选文本），汇总成功/失败
  Future<_ShareSendReport> _sendShared({
    required String conversationId,
    required List<String> filePaths,
    String? text,
    String? targetUserId,
    String? groupId,
  }) async {
    final c = widget.controller;
    final report = _ShareSendReport();
    for (final fp in filePaths) {
      try {
        await c.sendFile(
          conversationId: conversationId,
          filePath: fp,
          fileName: p.basename(fp),
          targetUserId: targetUserId,
          groupId: groupId,
        );
        report.sent++;
      } catch (e) {
        report.errors.add('${p.basename(fp)}：$e');
      }
    }
    final t = text?.trim();
    if (t != null && t.isNotEmpty) {
      try {
        await c.sendTextMessage(
          conversationId: conversationId,
          text: t,
          targetUserId: targetUserId,
          groupId: groupId,
        );
      } catch (e) {
        report.errors.add('文本：$e');
      }
    }
    return report;
  }

  void _showShareResult(_ShareSendReport report, String successText) {
    if (!mounted) return;
    final msg = report.errors.isEmpty
        ? successText
        : (report.sent > 0
            ? '部分发送失败：${report.errors.join('；')}'
            : '发送失败：${report.errors.join('；')}');
    showAnysendToast(context, msg);
  }

  Future<void> _showCreateGroupDialog() async {
    final c = widget.controller;
    final nameCtrl = TextEditingController();
    final selected = <String>{};
    var creating = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => AlertDialog(
          title: const Text('新建群聊 (<50人)'),
          content: SizedBox(
            width: 340,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '群名称',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 240),
                  child: ListView(
                    shrinkWrap: true,
                    children: c.directory
                        .where((u) => u.userId != c.session?.userId)
                        .map(
                          (u) => CheckboxListTile(
                            secondary: UserAvatar(
                              userId: u.userId,
                              username: u.username,
                              avatarVersion: u.avatarVersion,
                              baseUrl: c.avatarBaseUrl,
                              size: 32,
                            ),
                            value: selected.contains(u.userId),
                            title: Text(u.displayName),
                            subtitle: Text('@${u.username}'),
                            onChanged: (v) {
                              setState(() {
                                if (v == true) {
                                  selected.add(u.userId);
                                } else {
                                  selected.remove(u.userId);
                                }
                              });
                            },
                          ),
                        )
                        .toList(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: creating
                  ? null
                  : () async {
                      if (nameCtrl.text.trim().isEmpty || c.session == null) {
                        return;
                      }
                      setState(() => creating = true);
                      try {
                        await c.createGroup(
                          nameCtrl.text.trim(),
                          selected.toList(),
                        );
                        if (ctx.mounted) Navigator.pop(ctx);
                      } catch (e) {
                        if (mounted) {
                          showAnysendToast(context, '建群失败: `$e');
                        }
                        setState(() => creating = false);
                      }
                    },
              child: creating
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('创建'),
            ),
          ],
        ),
      ),
    );
  }

  void _openChat({
    required String title,
    required String conversationId,
    String? targetUserId,
    String? groupId,
    bool isWebhook = false,
  }) {
    final wide = MediaQuery.sizeOf(context).width >= _splitBreakpoint;
    if (wide) {
      // 飞书式：右栏内嵌会话，左栏联系人保持可见
      setState(() {
        _selected = _ConversationSel(
          title: title,
          conversationId: conversationId,
          targetUserId: targetUserId,
          groupId: groupId,
          isWebhook: isWebhook,
        );
      });
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          controller: widget.controller,
          title: title,
          conversationId: conversationId,
          targetUserId: targetUserId,
          groupId: groupId,
          isWebhook: isWebhook,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.session!;
    final cs = Theme.of(context).colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= _splitBreakpoint;
    final sel = _selected;

    final listPane = _buildListPane(context, c, s);
    final chatPane = sel == null
        ? _buildPlaceholder(cs)
        : ChatScreen(
            key: ValueKey('${sel.conversationId}:${sel.groupId ?? ''}'),
            controller: c,
            title: sel.title,
            conversationId: sel.conversationId,
            targetUserId: sel.targetUserId,
            groupId: sel.groupId,
            isWebhook: sel.isWebhook,
          );

    Widget body;
    if (wide) {
      body = Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!_listCollapsed) ...[
            SizedBox(width: MediaQuery.sizeOf(context).width >= 1280 ? 360 : 300, child: listPane),
            const VerticalDivider(width: 1),
          ],
          Expanded(child: chatPane),
        ],
      );
    } else {
      body = listPane;
    }

    return Scaffold(
      appBar: AppBar(
        leadingWidth: 72,
        leading: Padding(
          padding: const EdgeInsets.only(left: 14),
          child: Tooltip(
            message: c.wsConnected ? '在线：Hub 连接正常' : '离线：正在重连 Hub',
            child: Icon(
              c.wsConnected ? Icons.wifi_rounded : Icons.wifi_off_rounded,
              color: c.wsConnected ? Colors.green : cs.error,
            ),
          ),
        ),
        title: Row(
          children: [
            if (wide && sel != null)
              IconButton(
                icon: Icon(
                  _listCollapsed
                      ? Icons.view_sidebar_rounded
                      : Icons.view_sidebar_outlined,
                ),
                tooltip: _listCollapsed ? '展开联系人列表' : '收起联系人列表',
                onPressed: () => setState(() => _listCollapsed = !_listCollapsed),
              ),
            Flexible(
              child: Text(
                wide && sel != null ? sel.title : s.displayName,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        actions: [
          if (wide)
            IconButton(
              tooltip: '新建群聊',
              icon: const Icon(Icons.group_add_outlined),
              onPressed: _showCreateGroupDialog,
            ),
          IconButton(
            tooltip: '刷新与同步离线消息',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () async {
              await c.refreshDirectory();
              await c.syncPendingMessages();
            },
          ),
          IconButton(
            tooltip: '设置 / ntfy / Webhook',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => SettingsScreen(controller: c),
                ),
              );
            },
          ),
        ],
      ),
      floatingActionButton: wide
          ? null
          : FloatingActionButton.extended(
              onPressed: _showCreateGroupDialog,
              icon: const Icon(Icons.group_add_outlined),
              label: const Text('新建群聊'),
            ),
      body: Column(
        children: [
          Expanded(
            child: DropTarget(
              enable: ModalRoute.of(context)?.isCurrent ?? true,
              onDragEntered: (_) => setState(() => _dragging = true),
              onDragExited: (_) => setState(() => _dragging = false),
              onDragDone: (details) {
                setState(() => _dragging = false);
                final paths = details.files
                    .map((f) => f.path)
                    .where((x) => x.isNotEmpty)
                    .toList();
                if (paths.isNotEmpty) {
                  widget.controller.enqueueExternalFiles(paths);
                }
              },
              child: Stack(
                children: [
                  body,
                  if (_dragging)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Container(
                          color: cs.primary.withValues(alpha: 0.12),
                          alignment: Alignment.center,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              color: cs.surface,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: cs.primary, width: 2),
                            ),
                            child: Text(
                              '松开鼠标，发送到 Anysend',
                              style: TextStyle(
                                color: cs.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlaceholder(ColorScheme cs) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.forum_outlined, size: 44, color: cs.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(
            '从左侧选择联系人或群聊开始收发',
            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
          ),
        ],
      ),
    );
  }

  // =========================================================================
  // 会话列表（微信化）：未读角标 / 置顶 / 免打扰 / 草稿预览 / 左滑快捷操作
  // =========================================================================

  List<_ConvEntry> _conversationEntries(
    BuildContext context,
    AnysendController c,
    ClientSession s,
  ) {
    final cs = Theme.of(context).colorScheme;
    final selId = _selected?.conversationId;
    final out = <_ConvEntry>[];

    void add({
      required String id,
      required String title,
      required Widget leading,
      required VoidCallback onTap,
      required String emptySubtitle,
      bool showSender = false,
    }) {
      final msgs = c.messagesFor(id);
      final last = msgs.isEmpty ? null : msgs.last;
      final draft = c.draftFor(id);
      final hasDraft = draft.trim().isNotEmpty;
      final plain = (last?.text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();

      String preview;
      if (hasDraft) {
        preview = '[草稿] ${draft.replaceAll(RegExp(r'\s+'), ' ').trim()}';
      } else if (last != null) {
        final who = showSender && !last.isMine
            ? '${last.fromDisplayName}: '
            : '';
        preview = plain.isEmpty ? '[消息]' : '$who$plain';
      } else {
        preview = emptySubtitle;
      }

      out.add(
        _ConvEntry(
          conversationId: id,
          title: title,
          preview: preview,
          isDraft: hasDraft,
          timeLabel: last == null
              ? ''
              : formatListTimeLabel(toBeijing(last.createdAt)),
          unread: c.unreadFor(id),
          pinned: c.isPinned(id),
          muted: c.isMuted(id),
          sortTime: last?.createdAt ?? 0,
          leading: leading,
          onTap: onTap,
          selected: selId == id,
        ),
      );
    }

    add(
      id: 'webhook',
      title: 'Webhook 通知',
      emptySubtitle: c.webhooks.isEmpty
          ? '还没有 Webhook 接入'
          : '${c.webhooks.length} 个接入端点',
      leading: CircleAvatar(
        backgroundColor: cs.tertiaryContainer,
        child: Icon(Icons.webhook_rounded, color: cs.onTertiaryContainer),
      ),
      onTap: () => _openChat(
        title: 'Webhook 通知',
        conversationId: 'webhook',
        isWebhook: true,
      ),
    );

    for (final g in c.groups) {
      add(
        id: g.groupId,
        title: g.name,
        emptySubtitle: '${g.memberUserIds.length} 名成员',
        showSender: true,
        leading: CircleAvatar(
          backgroundColor: cs.secondaryContainer,
          child: Icon(Icons.groups_rounded, color: cs.onSecondaryContainer),
        ),
        onTap: () => _openChat(
          title: g.name,
          conversationId: g.groupId,
          groupId: g.groupId,
        ),
      );
    }

    for (final u in c.directory) {
      final isSelf = u.userId == s.userId;
      final hasLan = c.hasFreshLanPeerForUser(u.userId);
      final statusColor = hasLan
          ? Colors.teal
          : u.online
          ? Colors.green
          : Colors.grey;
      add(
        id: u.userId,
        title: isSelf ? '我的其他设备' : u.username,
        emptySubtitle:
            '${u.devices.length} 台设备'
            '@${u.username}',
        showSender: true,
        leading: Stack(
          children: [
            UserAvatar(
              userId: u.userId,
              username: u.username,
              avatarVersion: u.avatarVersion,
              baseUrl: c.avatarBaseUrl,
              size: 44,
            ),
            Positioned(
              right: 0,
              bottom: 0,
              child: Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Theme.of(context).scaffoldBackgroundColor,
                    width: 2,
                  ),
                ),
              ),
            ),
          ],
        ),
        onTap: () => _openChat(
          title: isSelf ? '我的其他设备' : u.username,
          conversationId: u.userId,
          targetUserId: u.userId,
        ),
      );
    }

    // 置顶优先，其次按最后一条消息时间倒序，没有聊过的排最后
    out.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      if (a.sortTime != b.sortTime) return b.sortTime.compareTo(a.sortTime);
      return a.title.compareTo(b.title);
    });
    return out;
  }

  Widget _buildListPane(
    BuildContext context,
    AnysendController c,
    ClientSession s,
  ) {
    final cs = Theme.of(context).colorScheme;
    final entries = _conversationEntries(context, c, s);
    final devices = _otherSelfDevices();
    final unreadTotal = c.totalUnread;

    return RefreshIndicator(
      onRefresh: () async {
        await c.refreshDirectory();
        await c.syncPendingMessages();
      },
      child: ListView(
        padding: const EdgeInsets.only(bottom: 96),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Row(
              children: [
                Text(
                  '消息',
                  style: Theme.of(context).textTheme.labelLarge
                      ?.copyWith(color: cs.onSurface),
                ),
                const Spacer(),
                if (unreadTotal > 0)
                  Text(
                    '$unreadTotal 条未读',
                    style: Theme.of(context).textTheme.labelSmall
                        ?.copyWith(color: cs.error),
                  ),
              ],
            ),
          ),
          ...entries.map((e) => _buildConvRow(context, e)),

          if (entries.isEmpty)
            Padding(
              padding: const EdgeInsets.all(32),
              child: Center(
                child: Text('暂无会话，下拉刷新或点右下角新建群聊'),
              ),
            ),

          if (c.directory.isEmpty &&
              (c.loadingDirectory || c.directoryError != null))
            Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (c.loadingDirectory)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 12),
                      child: SizedBox(
                        width: 26,
                        height: 26,
                        child: CircularProgressIndicator(strokeWidth: 2.5),
                      ),
                    ),
                  Text(
                    c.directoryError ?? '正在加载联系人…',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant),
                  ),
                  TextButton(
                    onPressed: c.refreshDirectory,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),

          // 自己其它设备（快捷发给自己）
          if (devices.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 6),
              child: Text(
                '我的设备',
                style: Theme.of(context).textTheme.labelMedium
                    ?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
            ...devices.map(
              (d) => ListTile(
                dense: true,
                leading: Icon(
                  d.platform.contains('win')
                      ? Icons.desktop_windows_rounded
                      : d.platform.contains('android')
                      ? Icons.android_rounded
                      : Icons.devices_other_rounded,
                ),
                title: Text(d.deviceName),
                subtitle: Text(
                  d.deviceId == c.session?.deviceId ? '当前设备' : '发送给自己',
                ),
                trailing: d.deviceId == c.session?.deviceId
                    ? const Icon(Icons.check_circle_outline, size: 18)
                    : const Icon(Icons.send_rounded, size: 18),
                onTap: d.deviceId == c.session?.deviceId
                    ? null
                    : () => _openChat(
                        title: '我的其他设备',
                        conversationId: c.session!.userId,
                        targetUserId: c.session!.userId,
                      ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildConvRow(BuildContext context, _ConvEntry e) {
    final cs = Theme.of(context).colorScheme;
    final c = widget.controller;
    final bg = e.selected
        ? cs.primaryContainer.withValues(alpha: 0.35)
        : cs.surface;

    final row = InkWell(
      onTap: () {
        if (_swipeId != null) {
          setState(() => _swipeId = null);
          return;
        }
        e.onTap();
      },
      onLongPress: () => _showConvMenu(context, e),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: cs.outlineVariant.withValues(alpha: 0.4),
              width: 0.6,
            ),
          ),
        ),
        child: Row(
          children: [
            e.leading,
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          e.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (e.pinned) ...[
                        const SizedBox(width: 5),
                        Icon(
                          Icons.push_pin_rounded,
                          size: 14,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                      if (e.muted) ...[
                        const SizedBox(width: 5),
                        Icon(
                          Icons.notifications_off_outlined,
                          size: 14,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    e.preview,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: e.isDraft ? cs.error : cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  e.timeLabel,
                  style: TextStyle(
                    fontSize: 11,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                if (e.unread > 0)
                  _UnreadBadge(count: e.unread, muted: e.muted)
                else
                  const SizedBox(width: 18, height: 18),
              ],
            ),
          ],
        ),
      ),
    );

    return _SwipeActionsRow(
      key: ValueKey('swipe_${e.conversationId}'),
      background: bg,
      open: _swipeId == e.conversationId,
      onOpenChanged: (open) =>
          setState(() => _swipeId = open ? e.conversationId : null),
      actions: [
        _SwipeAction(
          label: e.pinned ? '取消置顶' : '置顶',
          icon: Icons.push_pin_rounded,
          tint: const Color(0xFFF09C3C),
          onTap: () {
            c.togglePin(e.conversationId);
            _closeSwipe();
          },
        ),
        _SwipeAction(
          label: e.muted ? '取消免打扰' : '免打扰',
          icon: Icons.notifications_off_outlined,
          tint: const Color(0xFF8A94A6),
          onTap: () {
            c.toggleMute(e.conversationId);
            _closeSwipe();
          },
        ),
        _SwipeAction(
          label: '已读',
          icon: Icons.done_all,
          tint: const Color(0xFF4C9A6A),
          onTap: () {
            c.openConversation(e.conversationId);
            _closeSwipe();
          },
        ),
      ],
      child: row,
    );
  }

  void _closeSwipe() {
    if (_swipeId != null) setState(() => _swipeId = null);
  }

  void _showConvMenu(BuildContext context, _ConvEntry e) {
    final c = widget.controller;
    _closeSwipe();
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              enabled: false,
              title: Text(
                e.title,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                e.unread > 0 ? '${e.unread} 条未读' : '无未读',
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: Icon(
                e.pinned ? Icons.mark_chat_unread : Icons.push_pin,
              ),
              title: Text(e.pinned ? '取消置顶' : '置顶会话'),
              onTap: () {
                Navigator.pop(sheetCtx);
                c.togglePin(e.conversationId);
              },
            ),
            ListTile(
              leading: Icon(
                e.muted
                    ? Icons.notifications_active_outlined
                    : Icons.notifications_off_outlined,
              ),
              title: Text(e.muted ? '取消免打扰' : '开启免打扰'),
              subtitle: const Text('不弹通知、不响铃，仍统计未读'),
              onTap: () {
                Navigator.pop(sheetCtx);
                c.toggleMute(e.conversationId);
              },
            ),
            ListTile(
              leading: const Icon(Icons.done_all),
              title: const Text('标记为已读'),
              enabled: e.unread > 0,
              onTap: () {
                Navigator.pop(sheetCtx);
                c.openConversation(e.conversationId);
              },
            ),
            if (e.isDraft)
              ListTile(
                leading: const Icon(Icons.delete_sweep_outlined),
                title: const Text('丢弃草稿'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  c.clearDraft(e.conversationId);
                },
              ),
          ],
        ),
      ),
    );
  }
}

/// 会话列表行数据（已从 controller 取好未读 / 置顶 / 草稿等状态）
class _ConvEntry {
  const _ConvEntry({
    required this.conversationId,
    required this.title,
    required this.preview,
    required this.isDraft,
    required this.timeLabel,
    required this.unread,
    required this.pinned,
    required this.muted,
    required this.sortTime,
    required this.leading,
    required this.onTap,
    required this.selected,
  });

  final String conversationId;
  final String title;
  final String preview;
  final bool isDraft;
  final String timeLabel;
  final int unread;
  final bool pinned;
  final bool muted;
  final int sortTime;
  final Widget leading;
  final VoidCallback onTap;
  final bool selected;
}

/// 未读角标：超过 99 显示 99+；免打扰会话用灰色，与微信一致
class _UnreadBadge extends StatelessWidget {
  const _UnreadBadge({required this.count, required this.muted});

  final int count;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final label = count > 99 ? '99+' : '$count';
    final bg = muted ? cs.onSurfaceVariant : const Color(0xFFFA5151);
    return Container(
      constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
      padding: EdgeInsets.symmetric(horizontal: label.length > 2 ? 5 : 0),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Text(
        label,
        textAlign: TextAlign.center,
        style: const TextStyle(
          fontSize: 11,
          color: Colors.white,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
      ),
    );
  }
}

/// 左滑快捷操作按钮
class _SwipeAction extends StatelessWidget {
  const _SwipeAction({
    required this.label,
    required this.icon,
    required this.tint,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final Color tint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        width: 68,
        color: tint,
        alignment: Alignment.center,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 20, color: Colors.white),
            const SizedBox(height: 3),
            Text(
              label,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 11, color: Colors.white),
            ),
          ],
        ),
      ),
    );
  }
}

/// 微信式左滑容器：横向拖拽露出右侧按钮，松手吸附；同一列表只允许一行展开。
class _SwipeActionsRow extends StatefulWidget {
  const _SwipeActionsRow({
    super.key,
    required this.actions,
    required this.child,
    required this.background,
    required this.open,
    required this.onOpenChanged,
  });

  final List<Widget> actions;
  final Widget child;
  final Color background;
  final bool open;
  final ValueChanged<bool> onOpenChanged;

  @override
  State<_SwipeActionsRow> createState() => _SwipeActionsRowState();
}

class _SwipeActionsRowState extends State<_SwipeActionsRow> {
  static const double _actionWidth = 68;
  double _dx = 0;
  double _base = 0;
  bool _dragging = false;

  double get _maxDx => widget.actions.length * _actionWidth;

  @override
  void initState() {
    super.initState();
    _dx = widget.open ? _maxDx : 0;
  }

  @override
  void didUpdateWidget(covariant _SwipeActionsRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.open != widget.open) {
      setState(() => _dx = widget.open ? _maxDx : 0);
    }
  }

  @override
  Widget build(BuildContext context) {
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
            Positioned.fill(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: widget.actions,
              ),
            ),
            // 前景整行不透明，滑动时盖住右侧露出的按钮
            Positioned.fill(
              child: AnimatedContainer(
                duration: _dragging
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                transform: Matrix4.translationValues(
                  -shift,
                  0,
                  0,
                ),
                color: widget.background,
                child: widget.child,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
/// 分享发送结果汇总
class _ShareSendReport {
  int sent = 0;
  final List<String> errors = [];
}
