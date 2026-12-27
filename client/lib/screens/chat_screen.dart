import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../models/app_models.dart';
import '../services/anysend_controller.dart';

class ChatScreen extends StatefulWidget {
  final AnysendController controller;
  final String title;
  final String conversationId;
  final String? targetUserId;
  final String? groupId;
  final bool isWebhook;

  const ChatScreen({
    super.key,
    required this.controller,
    required this.title,
    required this.conversationId,
    this.targetUserId,
    this.groupId,
    this.isWebhook = false,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _inputCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  bool _sendingFile = false;

  Future<void> _sendText() async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    _inputCtrl.clear();
    await widget.controller.sendTextMessage(
      conversationId: widget.conversationId,
      text: text,
      targetUserId: widget.targetUserId,
      groupId: widget.groupId,
    );
    _scrollToBottom();
  }

  Future<void> _pickAndSendFile() async {
    final file = await FilePicker.pickFile();
    final path = file?.path;
    final name = file?.name;
    if (path == null || name == null) return;

    setState(() => _sendingFile = true);
    try {
      await widget.controller.sendFile(
        conversationId: widget.conversationId,
        filePath: path,
        fileName: name,
        targetUserId: widget.targetUserId,
        groupId: widget.groupId,
      );
      _scrollToBottom();
    } finally {
      if (mounted) setState(() => _sendingFile = false);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.animateTo(
          _scrollCtrl.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(2)} MB';
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasLan = widget.targetUserId != null &&
        widget.controller.hasFreshLanPeerForUser(widget.targetUserId!);

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final list = widget.controller.messagesFor(widget.conversationId);

        return Scaffold(
          appBar: AppBar(
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(widget.title),
                if (!widget.isWebhook)
                  Text(
                    hasLan
                        ? '已发现局域网直连 · 端到端加密'
                        : '跨网/离线自动端到端加密投递',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: hasLan ? Colors.teal : cs.onSurfaceVariant,
                        ),
                  ),
              ],
            ),
          ),
          body: Column(
            children: [
              Expanded(
                child: list.isEmpty
                    ? Center(
                        child: Text(
                          widget.isWebhook
                              ? '还没有收到 Webhook 通知'
                              : '发送消息或文件，支持局域网极速直传和离线发送',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                      )
                    : ListView.builder(
                        controller: _scrollCtrl,
                        padding: const EdgeInsets.all(12),
                        itemCount: list.length,
                        itemBuilder: (ctx, i) {
                          final m = list[i];
                          return _buildBubble(context, m);
                        },
                      ),
              ),
              if (!widget.isWebhook)
                SafeArea(
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerLow,
                      border: Border(
                        top: BorderSide(color: cs.outlineVariant, width: 0.5),
                      ),
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: '发送文件',
                          icon: _sendingFile
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2),
                                )
                              : const Icon(Icons.attach_file_rounded),
                          onPressed: _sendingFile ? null : _pickAndSendFile,
                        ),
                        Expanded(
                          child: TextField(
                            controller: _inputCtrl,
                            minLines: 1,
                            maxLines: 4,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => _sendText(),
                            decoration: const InputDecoration(
                              hintText: '输入消息（离线也可发送）',
                              border: OutlineInputBorder(),
                              isDense: true,
                              contentPadding: EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        FilledButton(
                          onPressed: _sendText,
                          child: const Icon(Icons.send_rounded, size: 18),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildBubble(BuildContext context, ChatMessage m) {
    final cs = Theme.of(context).colorScheme;
    final align = m.isMine ? CrossAxisAlignment.end : CrossAxisAlignment.start;
    final bubbleColor =
        m.isMine ? cs.primaryContainer : cs.surfaceContainerHigh;
    final textColor = m.isMine ? cs.onPrimaryContainer : cs.onSurface;

    final badgeColor = switch (m.mode) {
      TransportMode.lan => Colors.teal,
      TransportMode.onlineHub => Colors.green,
      TransportMode.offlineQueued => Colors.orange,
      TransportMode.webhook => Colors.deepPurple,
    };

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: align,
        children: [
          if (!m.isMine)
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 2),
              child: Text(
                m.fromDisplayName,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
              ),
            ),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: bubbleColor,
                borderRadius: BorderRadius.circular(12),
              ),
              child: m.msgType == 'file_offer' && m.fileOffer != null
                  ? _buildFileCard(context, m, textColor)
                  : SelectableText(
                      m.text,
                      style: TextStyle(color: textColor, fontSize: 15),
                    ),
            ),
          ),
          const SizedBox(height: 2),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                m.mode.label,
                style: TextStyle(fontSize: 10, color: badgeColor),
              ),
              const SizedBox(width: 6),
              Text(
                switch (m.status) {
                  'sending' => '发送中…',
                  'queued_offline' => '已暂存离线',
                  'failed' => '发送失败',
                  'sent' => '已送达',
                  _ => '',
                },
                style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildFileCard(BuildContext context, ChatMessage m, Color textColor) {
    final offer = m.fileOffer!;
    final downloaded = offer.localPath != null && offer.localPath!.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.insert_drive_file_outlined, color: textColor),
            const SizedBox(width: 8),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    offer.fileName,
                    style: TextStyle(
                      color: textColor,
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    _formatSize(offer.fileSize),
                    style: TextStyle(
                      color: textColor.withValues(alpha: 0.7),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (downloaded)
          SelectableText(
            '已保存: ${offer.localPath}',
            style: TextStyle(
              fontSize: 11,
              color: textColor.withValues(alpha: 0.8),
            ),
          )
        else if (offer.blobId != null)
          TextButton.icon(
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              try {
                final path =
                    await widget.controller.downloadAndDecryptOfflineFile(m);
                messenger.showSnackBar(
                  SnackBar(content: Text('文件已解密保存至: $path')),
                );
              } catch (e) {
                messenger.showSnackBar(
                  SnackBar(content: Text('下载失败: $e')),
                );
              }
            },
            icon: const Icon(Icons.download_rounded, size: 16),
            label: const Text('下载并解密'),
          ),
      ],
    );
  }
}
