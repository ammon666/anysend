import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../models/app_models.dart';
import '../services/anysend_controller.dart';
import 'chat_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  final AnysendController controller;
  const HomeScreen({super.key, required this.controller});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _pickerOpen = false;
  bool _shareWaitNotified = false;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkPendingFiles());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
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
      c.takePendingExternalText();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先完成账号绑定，再使用「分享到 Anysend」')),
      );
      return;
    }
    // 等待联系人目录加载完成，避免分享唤起时选择列表为空
    if (c.loading || !c.directoryLoaded) {
      if (!_shareWaitNotified) {
        _shareWaitNotified = true;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('正在加载联系人目录，加载完成后会自动弹出发送窗口…'),
          ),
        );
      }
      return;
    }
    _shareWaitNotified = false;
    _pickerOpen = true;
    final files = c.takePendingExternalFiles();
    final text = c.takePendingExternalText();
    try {
      await _showSendTargetDialog(filePaths: files, text: text);
    } finally {
      _pickerOpen = false;
    }
  }

  Future<void> _showSendTargetDialog({
    required List<String> filePaths,
    String? text,
  }) async {
    final c = widget.controller;
    final hasText = text != null && text.trim().isNotEmpty;
    final names = filePaths.map((e) => p.basename(e)).join('、');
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
                constraints: const BoxConstraints(maxHeight: 280),
                child: (c.groups.isEmpty && c.directory.isEmpty)
                    ? const Padding(
                        padding: EdgeInsets.all(12),
                        child: Text('暂无可用联系人或群聊，可下拉刷新后重试'),
                      )
                    : ListView(
                        shrinkWrap: true,
                        children: [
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
                              leading: const Icon(Icons.person_outline),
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
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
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
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('建群失败: `$e')),
                          );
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
    final webhookCount = c.messagesFor('webhook').length;

    return Scaffold(
      appBar: AppBar(
        // 设备在线状态常驻左上角
        leading: Tooltip(
          message: c.wsConnected ? '在线：Hub 连接正常' : '离线：正在重连 Hub',
          child: Icon(
            c.wsConnected ? Icons.wifi_rounded : Icons.wifi_off_rounded,
            color: c.wsConnected ? Colors.green : cs.error,
          ),
        ),
        title: Text(s.displayName),
        actions: [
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
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showCreateGroupDialog,
        icon: const Icon(Icons.group_add_outlined),
        label: const Text('新建群聊'),
      ),
      body: DropTarget(
        enable: ModalRoute.of(context)?.isCurrent ?? true,
        onDragEntered: (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: (details) {
          setState(() => _dragging = false);
          final paths = details.files
              .map((f) => f.path)
              .where((p) => p.isNotEmpty)
              .toList();
          if (paths.isNotEmpty) widget.controller.enqueueExternalFiles(paths);
        },
        child: Stack(
          children: [
            RefreshIndicator(
              onRefresh: () async {
                await c.refreshDirectory();
                await c.syncPendingMessages();
              },
              child: ListView(
                padding: const EdgeInsets.only(bottom: 96),
                children: [
                  // Webhook 通知收件箱
                  ListTile(
                    leading: CircleAvatar(
                      backgroundColor: cs.tertiaryContainer,
                      child: Icon(
                        Icons.webhook_rounded,
                        color: cs.onTertiaryContainer,
                      ),
                    ),
                    title: const Text('Webhook 通知收件箱'),
                    subtitle: Text(
                      webhookCount == 0 ? '暂无外部告警或通知' : '共 $webhookCount 条记录',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _openChat(
                      title: 'Webhook 通知',
                      conversationId: 'webhook',
                      isWebhook: true,
                    ),
                  ),
                  const Divider(height: 1),

                  // 群聊列表
                  if (c.groups.isNotEmpty) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
                      child: Text(
                        '群聊 (${c.groups.length})',
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                    ...c.groups.map((g) {
                      final lastMsg = c.messagesFor(g.groupId).lastOrNull;
                      return ListTile(
                        leading: CircleAvatar(
                          backgroundColor: cs.secondaryContainer,
                          child: Icon(
                            Icons.groups_rounded,
                            color: cs.onSecondaryContainer,
                          ),
                        ),
                        title: Text(g.name),
                        subtitle: Text(
                          lastMsg != null
                              ? '${lastMsg.fromDisplayName}: ${lastMsg.text}'
                              : '${g.memberUserIds.length} 名成员',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _openChat(
                          title: g.name,
                          conversationId: g.groupId,
                          groupId: g.groupId,
                        ),
                      );
                    }),
                    const Divider(height: 1),
                  ],

                  // 用户与设备列表
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
                    child: Text(
                      '联系人与我的其他设备 (${c.directory.length})',
                      style: Theme.of(context).textTheme.labelMedium
                          ?.copyWith(color: cs.onSurfaceVariant),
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
                                child:
                                    CircularProgressIndicator(strokeWidth: 2.5),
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
                    )
                  else if (c.directory.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(32),
                      child: Center(child: Text('暂无联系人，下拉刷新')),
                    ),
                  ...c.directory.map((DirectoryUser u) {
                    final hasLan = c.hasFreshLanPeerForUser(u.userId);
                    final isSelf = u.userId == s.userId;
                    final statusText = hasLan
                        ? '局域网直连'
                        : u.online
                        ? '在线'
                        : '离线(支持离线发)';
                    final statusColor = hasLan
                        ? Colors.teal
                        : u.online
                        ? Colors.green
                        : Colors.grey;
                    final lastMsg = c.messagesFor(u.userId).lastOrNull;

                    return ListTile(
                      leading: Stack(
                        children: [
                          CircleAvatar(
                            child: Text(
                              u.displayName.isNotEmpty
                                  ? u.displayName.characters.first
                                  : '?',
                            ),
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
                                  color: Theme.of(context)
                                      .scaffoldBackgroundColor,
                                  width: 2,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      title: Row(
                        children: [
                          Flexible(
                            child: Text(
                              isSelf
                                  ? '${u.displayName} (我的多设备)'
                                  : u.displayName,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: statusColor.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              statusText,
                              style: TextStyle(
                                fontSize: 10,
                                color: statusColor,
                              ),
                            ),
                          ),
                        ],
                      ),
                      subtitle: Text(
                        lastMsg != null
                            ? lastMsg.text
                            : '${u.devices.length} 台设备 · @${u.username}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => _openChat(
                        title: isSelf ? '我的其他设备' : u.displayName,
                        conversationId: u.userId,
                        targetUserId: u.userId,
                      ),
                    );
                  }),
                ],
              ),
            ),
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
    );
  }
}



/// 分享发送结果汇总
class _ShareSendReport {
  int sent = 0;
  final List<String> errors = [];
}
