import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:path/path.dart' as p;

import '../models/app_models.dart';
import '../services/anysend_controller.dart';
import '../utils/chat_time.dart';
import '../utils/toast.dart';
import '../widgets/user_avatar.dart';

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
  final _searchCtrl = TextEditingController();
  String _query = '';
  final Map<String, Uint8List?> _thumbCache = {};
  bool _sendingFile = false;
  bool _dragging = false;
  int _lastMsgCount = -1;
  bool _autoFollow = true;

  /// 缩略图/原图加载 Future 缓存（key = 前缀+msgId），避免重建时重复发起
  final Map<String, Future<String?>> _mediaFutureCache = {};

  /// 草稿自动保存：停止输入 400ms 后落盘，避免每次按键都写 SharedPreferences
  Timer? _draftTimer;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScrollChanged);
    _inputCtrl.addListener(_onInputChanged);
    // 恢复上次未发送的草稿（微信式：退出会话不丢输入）
    final draft = widget.controller.draftFor(widget.conversationId);
    if (draft.isNotEmpty) _inputCtrl.text = draft;
    // 打开会话 = 已读：推进未读水位并撤掉该会话残留通知
    widget.controller.openConversation(widget.conversationId);
  }

  void _onInputChanged() {
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 400), _flushDraft);
  }

  void _flushDraft() {
    _draftTimer?.cancel();
    if (!mounted) return;
    widget.controller.saveDraft(widget.conversationId, _inputCtrl.text);
  }

  void _onScrollChanged() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    _autoFollow = pos.maxScrollExtent - pos.pixels < 300;
  }

  Future<void> _sendText() async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    _draftTimer?.cancel();
    _inputCtrl.clear();
    widget.controller.clearDraft(widget.conversationId);
    await widget.controller.sendTextMessage(
      conversationId: widget.conversationId,
      text: text,
      targetUserId: widget.targetUserId,
      groupId: widget.groupId,
    );
    final reason = widget.controller.lastSendBlockReason;
    if (reason != null && mounted) {
      widget.controller.lastSendBlockReason = null;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(reason)));
    }
    _scrollToBottom();
  }

  Future<void> _pickAndSendFile() async {
    final files = await FilePicker.pickFiles();
    if (files.isEmpty) return;
    final paths = files
        .map((f) => f.path)
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .toList();
    await _sendFiles(paths);
  }

  Future<void> _sendFiles(List<String> paths) async {
    if (paths.isEmpty || _sendingFile || widget.isWebhook) return;
    setState(() => _sendingFile = true);
    try {
      for (final filePath in paths) {
        final f = File(filePath);
        if (!f.existsSync()) continue;
        await widget.controller.sendFile(
          conversationId: widget.conversationId,
          filePath: filePath,
          fileName: p.basename(filePath),
          targetUserId: widget.targetUserId,
          groupId: widget.groupId,
        );
        final reason = widget.controller.lastSendBlockReason;
        if (reason != null && mounted) {
          widget.controller.lastSendBlockReason = null;
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(reason)));
        }
      }
      _scrollToBottom();
    } finally {
      if (mounted) setState(() => _sendingFile = false);
    }
  }

  Future<bool> _tryPasteFileOrImage() async {
    if (!Platform.isWindows || widget.isWebhook || _sendingFile) return false;
    // 1. 先检查剪贴板文本是否为本地文件路径
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final rawText = clip?.text?.trim() ?? '';
    if (rawText.isNotEmpty) {
      final cleaned = rawText.replaceAll('"', '');
      if (!cleaned.contains('\n') && File(cleaned).existsSync()) {
        await _sendFiles([cleaned]);
        if (mounted) showAnysendToast(context, '已粘贴发送文件');
        return true;
      }
    }
    // 2. 通过 PowerShell 检查 Windows 剪贴板中的文件列表或截图
    try {
      final tmpDir = await getTemporaryDirectory();
      final outPng = p.join(
        tmpDir.path,
        'anysend_paste_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      final ps = '''
Add-Type -AssemblyName System.Windows.Forms
if ([System.Windows.Forms.Clipboard]::ContainsFileDropList()) {
  [System.Windows.Forms.Clipboard]::GetFileDropList() | ForEach-Object { Write-Output ("FILE:" + \$_) }
} elseif ([System.Windows.Forms.Clipboard]::ContainsImage()) {
  \$img = [System.Windows.Forms.Clipboard]::GetImage()
  \$img.Save('${outPng.replaceAll("'", "''")}', [System.Drawing.Imaging.ImageFormat]::Png)
  Write-Output ("IMG:${outPng.replaceAll("'", "''")}")
}
''';
      final res = await Process.run(
        'powershell',
        ['-NoProfile', '-STA', '-Command', ps],
      ).timeout(const Duration(seconds: 4));
      final lines = (res.stdout as String)
          .split(RegExp(r'\r?\n'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final files = <String>[];
      for (final line in lines) {
        if (line.startsWith('FILE:')) {
          files.add(line.substring(5));
        } else if (line.startsWith('IMG:')) {
          files.add(line.substring(4));
        }
      }
      if (files.isNotEmpty) {
        await _sendFiles(files);
        if (mounted) showAnysendToast(context, '已粘贴发送 ${files.length} 个项目');
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// [animate] = false 用于初次进会话：直接贴底不播动画，避免「打开先看到中间再滑到底」的跳动；
  /// 后续来新消息才用平滑滚动。
  void _scrollToBottom({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      final target = _scrollCtrl.position.maxScrollExtent;
      if (!animate) {
        // 列表项高度是估算值，长消息渲染后 maxScrollExtent 还会变大：
        // 下一帧再瞬时贴一次底，保证真的停在最后一条。
        _scrollCtrl.jumpTo(target);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scrollCtrl.hasClients) return;
          final pos = _scrollCtrl.position;
          if (pos.maxScrollExtent - pos.pixels > 1) {
            _scrollCtrl.jumpTo(pos.maxScrollExtent);
          }
        });
        return;
      }
      _scrollCtrl.animateTo(
        target,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(2)} MB';
  }

  // ------------------------- Phase 2：附件预览 / 打开 -------------------------

  bool _hasExt(String name, List<String> exts) =>
      exts.contains(p.extension(name).toLowerCase().replaceFirst('.', ''));

  bool _isImageName(String name) => _hasExt(
        name,
        const ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'heif'],
      );

  bool _isVideoName(String name) =>
      _hasExt(name, const ['mp4', 'mov', 'mkv', 'webm', 'm4v', 'avi', '3gp']);

  Future<void> _openLocal(String path) async {
    try {
      final res = await OpenFilex.open(path);
      if (res.type != ResultType.done && mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法打开文件: `${res.message}')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('无法打开文件: `$e')));
    }
  }

  Future<void> _revealInFolder(String path) async {
    try {
      if (Platform.isWindows) {
        await Process.start('explorer.exe', ['/select,', path]);
      } else {
        await OpenFilex.open(p.dirname(path));
      }
    } catch (_) {}
  }

  /// 缩略图/原图加载：失败（返回 null 或抛错）时立即清掉缓存，
  /// 保证再次点击能重新下载解密，而不是永远卡在旧的失败 Future 上。
  Future<String?> _loadMedia(
    String key,
    Future<String?> Function() loader,
  ) async {
    final existing = _mediaFutureCache[key];
    if (existing != null) return existing;
    final future = () async {
      try {
        final path = await loader();
        if (path == null || path.isEmpty) {
          _mediaFutureCache.remove(key);
        }
        return path;
      } catch (_) {
        _mediaFutureCache.remove(key);
        return null;
      }
    }();
    _mediaFutureCache[key] = future;
    return future;
  }

  Future<String?> _loadThumb(ChatMessage m) =>
      _loadMedia('t_${m.msgId}', () => widget.controller.ensureThumbnail(m));

  Future<String?> _loadFull(ChatMessage m) =>
      _loadMedia('f_${m.msgId}', () => widget.controller.ensureCachedMedia(m));

  /// 安卓端限制大图解码宽度，避免高像素照片解码 OOM 或长时间卡在加载中；
  /// 桌面端保留原尺寸解码。原图文件本身不受影响，保存时仍写出完整文件。
  int? _viewerCacheWidth(BuildContext ctx) {
    if (!Platform.isAndroid) return null;
    final mq = MediaQuery.maybeOf(ctx);
    final screenPx = mq == null
        ? 1080
        : (mq.size.shortestSide * mq.devicePixelRatio).round();
    return screenPx.clamp(1080, 2048);
  }

  /// 点击图片直接全屏预览。有缩略图时先显示缩略图，原图在后台下载解密后热替换。
  void _openImageViewer(BuildContext context, ChatMessage m, FileOffer offer) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      useSafeArea: false,
      barrierColor: Colors.black,
      builder: (ctx) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: StatefulBuilder(
          builder: (ctx, setDialogState) {
            void retry() {
              _mediaFutureCache.remove('t_${m.msgId}');
              _mediaFutureCache.remove('f_${m.msgId}');
              setDialogState(() {});
            }

            final thumbFuture = _loadThumb(m);
            final fullFuture = _loadFull(m);
            return _viewerFrame(
              ctx,
              m: m,
              offer: offer,
              thumbFuture: thumbFuture,
              fullFuture: fullFuture,
              onRetry: retry,
              onClose: () => Navigator.of(ctx).pop(),
            );
          },
        ),
      ),
    );
  }

  Widget _viewerFrame(
    BuildContext ctx, {
    required ChatMessage m,
    required FileOffer offer,
    required Future<String?> thumbFuture,
    required Future<String?> fullFuture,
    required VoidCallback onRetry,
    required VoidCallback onClose,
  }) {
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            // 点图片外的空白区域关闭；图片本体上的点击被内层吸收，
            // 避免安卓上加载中/缩放时误触立刻关闭查看器
            onTap: onClose,
            child: InteractiveViewer(
              maxScale: 5,
              child: Center(
                child: GestureDetector(
                  onTap: () {},
                  // 查看器内同样支持长按（手机）/右键（桌面）保存
                  onLongPress: () => _viewerSave(m, offer, fullFuture),
                  onSecondaryTapUp: (_) => _viewerSave(m, offer, fullFuture),
                  child: _viewerImage(
                    ctx,
                    thumbFuture: thumbFuture,
                    fullFuture: fullFuture,
                    onRetry: onRetry,
                  ),
                ),
              ),
            ),
          ),
        ),
        SafeArea(
          child: Align(
            alignment: Alignment.topRight,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  onPressed: () => _viewerSave(m, offer, fullFuture),
                  color: Colors.white,
                  icon: const Icon(Icons.save_alt_rounded),
                ),
                IconButton(
                  onPressed: onClose,
                  color: Colors.white,
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _viewerImage(
    BuildContext ctx, {
    required Future<String?> thumbFuture,
    required Future<String?> fullFuture,
    required VoidCallback onRetry,
  }) {
    final cacheWidth = _viewerCacheWidth(ctx);
    return FutureBuilder<String?>(
      future: fullFuture,
      builder: (ctx, fSnap) {
        final fp = fSnap.data;
        final fullReady = fSnap.connectionState == ConnectionState.done &&
            fp != null &&
            fp.isNotEmpty;
        // 原图就绪后只渲染原图，不再同时叠着缩略图，降低安卓内存峰值
        if (fullReady) {
          return Image.file(
            File(fp),
            fit: BoxFit.contain,
            cacheWidth: cacheWidth,
            errorBuilder: (_, _, _) => _viewerErrorWidget(onRetry: onRetry),
          );
        }
        return FutureBuilder<String?>(
          future: thumbFuture,
          builder: (ctx, tSnap) {
            final tp = tSnap.data;
            final thumbReady = tSnap.connectionState == ConnectionState.done &&
                tp != null &&
                tp.isNotEmpty;
            if (!thumbReady) {
              if (fSnap.connectionState == ConnectionState.done) {
                return _viewerErrorWidget(onRetry: onRetry);
              }
              return const CircularProgressIndicator(
                strokeWidth: 2.4,
                color: Colors.white70,
              );
            }
            final fullFailed = fSnap.connectionState == ConnectionState.done;
            return Stack(
              alignment: Alignment.center,
              children: [
                Image.file(
                  File(tp),
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.medium,
                  cacheWidth: cacheWidth,
                  errorBuilder: (_, _, _) =>
                      _viewerErrorWidget(onRetry: onRetry),
                ),
                if (fullFailed)
                  Positioned(
                    bottom: 48,
                    child: TextButton.icon(
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh, color: Colors.white70),
                      label: const Text(
                        '原图加载失败，点此重试',
                        style: TextStyle(color: Colors.white70),
                      ),
                    ),
                  )
                else
                  const Positioned(
                    bottom: 48,
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.2,
                        color: Colors.white70,
                      ),
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  /// 查看器内保存入口：等原图就绪后弹确认菜单，确认才写盘（平时只留在私有缓存）
  Future<void> _viewerSave(
    ChatMessage m,
    FileOffer offer,
    Future<String?> fullFuture,
  ) async {
    final fp = await fullFuture;
    if (fp == null || fp.isEmpty) {
      if (mounted) showAnysendToast(context, '原图尚未就绪，请稍后再试');
      return;
    }
    if (!mounted) return;
    await _showImageActions(m, offer, fp);
  }

  Widget _viewerErrorWidget({VoidCallback? onRetry}) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                '无法加载图片',
                style: TextStyle(color: Colors.white70),
              ),
            ),
            if (onRetry != null)
              TextButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh, color: Colors.white70),
                label: const Text(
                  '重试',
                  style: TextStyle(color: Colors.white70),
                ),
              ),
          ],
        ),
      );

  /// 图片气泡：点击放大预览，右键 / 长按弹出「保存 / 取消」，点保存才写盘。
  Widget _buildImageTile(ChatMessage m, FileOffer offer, String path) {
    return GestureDetector(
      onTap: () => _openImageViewer(context, m, offer),
      onLongPress: () => _showImageActions(m, offer, path),
      onSecondaryTapDown: (_) => _showImageActions(m, offer, path),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.file(
          File(path),
          width: 200,
          height: 140,
          cacheWidth: 200,
          fit: BoxFit.cover,
          errorBuilder: (context, error, stack) =>
              _buildThumbFallback(Icons.broken_image_outlined),
        ),
      ),
    );
  }

  /// 还没缓存到本地的图片：后台解密到临时目录，成功即显示缩略图。
  Widget _buildImagePending(ChatMessage m, FileOffer offer) {
    // 缩略图优先：先解密小图秒显列表，点开大图才拉原图
    final thumbFuture = _loadThumb(m);
    return FutureBuilder<String?>(
      future: thumbFuture,
      builder: (ctx, tSnap) {
        final thumbPath = tSnap.data;
        if (thumbPath != null && thumbPath.isNotEmpty) {
          return _buildImageTile(m, offer, thumbPath);
        }
        return _buildImagePendingFull(m, offer);
      },
    );
  }

  Widget _buildImagePendingFull(ChatMessage m, FileOffer offer) {
    final fullFuture = _loadFull(m);
    return FutureBuilder<String?>(
      future: fullFuture,
      builder: (ctx, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return Container(
            width: 200,
            height: 140,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.black12,
              borderRadius: BorderRadius.circular(8),
            ),
            child: const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2.2),
            ),
          );
        }
        final path = snap.data;
        if (path == null || path.isEmpty) {
          return _buildThumbFallback(Icons.image_outlined);
        }
        return _buildImageTile(m, offer, path);
      },
    );
  }

  /// 保存确认菜单：取消不做任何事，确认后才写入相册 / 下载目录。
  Future<void> _showImageActions(
    ChatMessage m,
    FileOffer offer,
    String path,
  ) async {
    final saveLabel = Platform.isWindows ? '保存到「下载 \\ Anysend」' : '保存到相册';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('图片'),
        content: Text('${offer.fileName}\n要保存这张图片吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.download_rounded, size: 18),
            label: Text(saveLabel),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _saveImageToGallery(m, offer, path);
    }
  }

  /// 视频首帧缩略图（带缓存，失败时降级为图标）。
  Future<Uint8List?> _videoThumb(String path) async {
    if (_thumbCache.containsKey(path)) return _thumbCache[path];
    Uint8List? bytes;
    try {
      bytes = await FcNativeVideoThumbnail().saveThumbnailToBytes(
        srcFile: path,
        width: 200,
        height: 200,
        format: 'jpeg',
        quality: 70,
      );
    } catch (_) {
      bytes = null;
    }
    _thumbCache[path] = bytes;
    return bytes;
  }

  Widget _buildThumbFallback(IconData icon) {
    return Container(
      width: 200,
      height: 140,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Colors.black12,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Icon(icon, size: 36),
    );
  }

  Widget _buildPreview(BuildContext context, ChatMessage m, FileOffer offer) {
    if (_isImageName(offer.fileName)) {
      // 收到的图片直接显示缩略预览：未落盘时只解密到临时目录，不写用户目录
      final local = offer.localPath;
      if (local != null && local.isNotEmpty && File(local).existsSync()) {
        return _buildImageTile(m, offer, local);
      }
      if (offer.blobId != null && offer.fileKeyBase64 != null) {
        return _buildImagePending(m, offer);
      }
      return _buildThumbFallback(Icons.image_outlined);
    }
    final localPath = offer.localPath;
    if (localPath == null || localPath.isEmpty) {
      return const SizedBox.shrink();
    }
    if (_isVideoName(offer.fileName)) {
      return GestureDetector(
        onTap: () => _openLocal(localPath),
        child: FutureBuilder<Uint8List?>(
          future: _videoThumb(localPath),
          builder: (ctx, snap) {
            final bytes = snap.data;
            if (bytes != null && bytes.isNotEmpty) {
              return ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Image.memory(
                      bytes,
                      width: 200,
                      height: 140,
                      fit: BoxFit.cover,
                    ),
                    const Icon(
                      Icons.play_circle_fill_rounded,
                      color: Colors.white,
                      size: 36,
                    ),
                  ],
                ),
              );
            }
            return _buildThumbFallback(Icons.video_file_outlined);
          },
        ),
      );
    }
    return const SizedBox.shrink();
  }

  // ------------------------- Phase 2：群管理 -------------------------

  String _nameOf(String userId) {
    final c = widget.controller;
    if (userId == c.session?.userId) {
      return '`${c.session!.displayName}（我）';
    }
    final hit = c.directory.where((u) => u.userId == userId).firstOrNull;
    return hit?.displayName ?? userId;
  }

  String _firstChar(String text) {
    final t = text.trim();
    return t.isEmpty ? '?' : t.characters.first;
  }

  Future<void> _runGroupAction(
    Future<void> Function() action, {
    required String okText,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await action();
      messenger.showSnackBar(SnackBar(content: Text(okText)));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('操作失败: `$e')));
    }
  }

  Future<void> _showGroupPanel() async {
    final c = widget.controller;
    final groupId = widget.groupId;
    if (groupId == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) => ListenableBuilder(
        listenable: c,
        builder: (ctx, _) {
          final group = c.groups.where((g) => g.groupId == groupId).firstOrNull;
          if (group == null) {
            return const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: Text('群聊已不存在')),
            );
          }
          final isOwner = group.createdBy == c.session?.userId;
          final members = group.memberUserIds;
          final candidates = c.directory
              .where((u) => !members.contains(u.userId))
              .toList();
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '`${group.name} · `${members.length} 人`${isOwner ? '（我是群主）' : ''}',
                          style: Theme.of(ctx).textTheme.titleMedium,
                        ),
                      ),
                      if (isOwner)
                        IconButton(
                          tooltip: '修改群名称',
                          icon: const Icon(Icons.edit_outlined),
                          onPressed: () => _renameGroupFlow(sheetCtx, group),
                        ),
                    ],
                  ),
                  if (isOwner && candidates.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          const Text('拉人进群：', style: TextStyle(fontSize: 12)),
                          ...candidates.map(
                            (u) => ActionChip(
                              avatar: const Icon(
                                Icons.person_add_alt_1,
                                size: 16,
                              ),
                              label: Text(u.displayName),
                              onPressed: () => _runGroupAction(
                                () => c.addGroupMember(group.groupId, u.userId),
                                okText: '已拉 `${u.displayName} 进群',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 280),
                    child: ListView(
                      shrinkWrap: true,
                      children: members
                          .map(
                            (uid) => ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: CircleAvatar(
                                radius: 16,
                                child: Text(_firstChar(_nameOf(uid))),
                              ),
                              title: Text(_nameOf(uid)),
                              subtitle: uid == group.createdBy
                                  ? const Text('群主')
                                  : null,
                              trailing: isOwner && uid != group.createdBy
                                  ? IconButton(
                                      tooltip: '移出群聊',
                                      icon: const Icon(
                                        Icons.person_remove_outlined,
                                      ),
                                      onPressed: () => _runGroupAction(
                                        () => c.removeGroupMember(
                                          group.groupId,
                                          uid,
                                        ),
                                        okText: '已移出 `${_nameOf(uid)}',
                                      ),
                                    )
                                  : null,
                            ),
                          )
                          .toList(),
                    ),
                  ),
                  const Divider(),
                  if (isOwner)
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.red,
                      ),
                      onPressed: () => _confirmDeleteGroup(sheetCtx, group),
                      icon: const Icon(Icons.delete_forever_outlined),
                      label: const Text('解散群聊'),
                    )
                  else
                    OutlinedButton.icon(
                      onPressed: () => _confirmLeaveGroup(sheetCtx, group),
                      icon: const Icon(Icons.logout_rounded),
                      label: const Text('退出群聊'),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _renameGroupFlow(BuildContext sheetCtx, GroupInfo group) async {
    final c = widget.controller;
    final nameCtrl = TextEditingController(text: group.name);
    final newName = await showDialog<String>(
      context: sheetCtx,
      builder: (ctx) => AlertDialog(
        title: const Text('修改群名称'),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          maxLength: 30,
          decoration: const InputDecoration(
            labelText: '群名称',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, nameCtrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (newName == null || newName.isEmpty || newName == group.name) return;
    await _runGroupAction(
      () => c.renameGroup(group.groupId, newName),
      okText: '群名称已更新',
    );
  }

  Future<void> _confirmDeleteGroup(
    BuildContext sheetCtx,
    GroupInfo group,
  ) async {
    final c = widget.controller;
    final ok = await showDialog<bool>(
      context: sheetCtx,
      builder: (ctx) => AlertDialog(
        title: const Text('解散群聊'),
        content: Text('确定解散「`${group.name}」？解散后所有成员将不能再在此群发言。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确定解散'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await c.deleteGroup(group.groupId);
      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('解散失败: `$e')));
      }
    }
  }

  Future<void> _confirmLeaveGroup(
    BuildContext sheetCtx,
    GroupInfo group,
  ) async {
    final c = widget.controller;
    final ok = await showDialog<bool>(
      context: sheetCtx,
      builder: (ctx) => AlertDialog(
        title: const Text('退出群聊'),
        content: Text('确定退出「`${group.name}」？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await c.leaveGroup(group.groupId);
      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('退群失败: `$e')));
      }
    }
  }

  @override
  void dispose() {
    _draftTimer?.cancel();
    // 离开会话时把当前输入落盘（含空内容 → 清掉旧草稿）
    final text = _inputCtrl.text;
    final cid = widget.conversationId;
    _inputCtrl.removeListener(_onInputChanged);
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    // 离开会话：取消「打开即已读」状态，回列表后新消息重新计未读
    widget.controller.leaveConversation(widget.conversationId);
    _searchCtrl.dispose();
    widget.controller.saveDraft(cid, text);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasLan =
        widget.targetUserId != null &&
        widget.controller.hasFreshLanPeerForUser(widget.targetUserId!);

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final all = widget.controller.messagesFor(widget.conversationId);
        final list = filterMessages(all, _query);

        final firstPlacement = _lastMsgCount == -1;
        if (list.length != _lastMsgCount) {
          _lastMsgCount = list.length;
          if (firstPlacement) {
            _scrollToBottom(animate: false);
          } else if (_autoFollow) {
            _scrollToBottom();
          }
        }
        // 停留在会话内时收到的新消息立刻算已读（否则列表角标会一直挂着）
        if (!firstPlacement &&
            widget.controller.unreadFor(widget.conversationId) > 0) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              widget.controller.openConversation(widget.conversationId);
            }
          });
        }

        return Scaffold(
          appBar: AppBar(
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(widget.title),
                if (!widget.isWebhook)
                  Text(
                    hasLan ? '已发现局域网直连 · 端到端加密' : '跨网/离线自动端到端加密投递',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: hasLan ? Colors.teal : cs.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            actions: [
              if (widget.groupId != null)
                IconButton(
                  tooltip: '群管理',
                  icon: const Icon(Icons.group_outlined),
                  onPressed: _showGroupPanel,
                ),
            ],
          ),
          body: DropTarget(
            onDragEntered: (_) {
              if (!widget.isWebhook) setState(() => _dragging = true);
            },
            onDragExited: (_) {
              if (_dragging) setState(() => _dragging = false);
            },
            onDragDone: (details) async {
              setState(() => _dragging = false);
              if (widget.isWebhook) return;
              final paths = details.files.map((f) => f.path).toList();
              await _sendFiles(paths);
            },
            child: Stack(
              children: [
                Column(
            children: [
              if (!widget.isWebhook)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (v) => setState(() => _query = v),
                    decoration: InputDecoration(
                      hintText: '搜索聊天记录（内容 / 发送人 / 文件名）',
                      prefixIcon: const Icon(Icons.search, size: 20),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清空搜索',
                              icon: const Icon(Icons.close, size: 18),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() => _query = '');
                              },
                            ),
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
              Expanded(
                child: list.isEmpty
                    ? Center(
                        child: Text(
                          _query.trim().isNotEmpty
                              ? '没有匹配「`${_query.trim()}」的消息'
                              : widget.isWebhook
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
                          // 方案 A（微信式）：间隔超过 5 分钟才插入时间条
                          final showTime =
                              i == 0 ||
                              m.createdAt - list[i - 1].createdAt > 300;
                          return Column(
                            // 铺满整行宽度，气泡才能按 isMine 真正贴左右两侧
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (showTime) _buildTimeBar(context, m.createdAt),
                              _buildBubble(context, m),
                            ],
                          );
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
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.attach_file_rounded),
                          onPressed: _sendingFile ? null : _pickAndSendFile,
                        ),
                        Expanded(
                          child: Focus(
                            onKeyEvent: (_, event) {
                              if (event is KeyDownEvent &&
                                  event.logicalKey == LogicalKeyboardKey.keyV &&
                                  HardwareKeyboard.instance.isControlPressed) {
                                unawaited(_tryPasteFileOrImage());
                              }
                              return KeyEventResult.ignored;
                            },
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
          if (_dragging)
            Positioned.fill(
              child: Container(
                color: cs.primary.withValues(alpha: 0.14),
                alignment: Alignment.center,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 14,
                  ),
                  decoration: BoxDecoration(
                    color: cs.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: cs.primary, width: 2),
                  ),
                  child: const Text(
                    '松手即发送文件到当前会话',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
        );
      },
    );
  }

  /// epoch 秒 → 北京时间（固定 UTC+8，不依赖设备时区）
  DateTime _beijing(int epochSec) => toBeijing(epochSec);

  String _formatChatTime(DateTime bj) => formatChatTimeLabel(bj);

  Widget _buildTimeBar(BuildContext context, int epochSec) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            _formatChatTime(_beijing(epochSec)),
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
        ),
      ),
    );
  }

  /// 长按消息：查看精确到秒的发送时间（北京时间）
  void _showMessageDetails(BuildContext context, ChatMessage m) {
    final bj = _beijing(m.createdAt);
    String two(int v) => v.toString().padLeft(2, '0');
    final precise =
        '${bj.year}-${two(bj.month)}-${two(bj.day)} '
        '${two(bj.hour)}:${two(bj.minute)}:${two(bj.second)}（北京时间）';
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('消息详情', style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              SelectableText('发送时间：$precise'),
              const SizedBox(height: 4),
              Text('传输方式：${m.mode.label} · 状态：${m.status}'),
              if (widget.controller
                  .deviceNameFor(m.fromDeviceId, m.fromDeviceName)
                  .isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  '发送设备：'
                  '${widget.controller.deviceNameFor(m.fromDeviceId, m.fromDeviceName)}',
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBubble(BuildContext context, ChatMessage m) {
    final cs = Theme.of(context).colorScheme;
    final mine = m.isMine;
    final align = mine ? CrossAxisAlignment.end : CrossAxisAlignment.start;
    // 微信式配色（双端同一套取值）：自己=主色深底，对方=白底细描边，
    // 与页面浅灰底明显拉开；暗色模式走主题容器色 + 描边。
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bubbleColor = mine
        ? cs.primary
        : (isDark ? cs.surfaceContainerHighest : Colors.white);
    final textColor = mine ? cs.onPrimary : cs.onSurface;
    // 链接取色跟着气泡底色亮度走：深底用浅青，浅底用深蓝，避免「链接糊在底色里」
    final linkColor = bubbleColor.computeLuminance() < 0.5
        ? const Color(0xFFAEE1FF)
        : const Color(0xFF1D5BD0);

    final ctl = widget.controller;
    final baseUrl = ctl.session?.serverUrl;
    final senderName = ctl.displayNameFor(m.fromUserId, m.fromDisplayName);
    // 同账号其它设备发来的消息：顶部小字带上发送设备名，方便区分是哪台发的
    final sameAccount = !mine && m.fromUserId == (ctl.session?.userId ?? '');
    final deviceName = sameAccount
        ? ctl.deviceNameFor(m.fromDeviceId, m.fromDeviceName)
        : '';
    final topLabel = deviceName.isEmpty
        ? senderName
        : '$senderName · $deviceName';
    // 头像镜像：对方在左、自己在右，双方都显示
    final avatarUserId = mine
        ? (ctl.session?.userId ?? m.fromUserId)
        : m.fromUserId;
    final avatarName = mine
        ? (ctl.session?.displayName ?? senderName)
        : senderName;
    final avatarVersion = mine
        ? ctl.myAvatarVersion
        : ctl.avatarVersionFor(m.fromUserId);
    final maxBubbleWidth = math.min(
      460.0,
      MediaQuery.sizeOf(context).width * 0.70,
    );

    // 只显示送达状态，不再显示「在线直转 / 局域网」等传输路径提示
    final uploadPct = (m.isMine && m.status == 'sending')
        ? ctl.sendProgressFor(m.msgId)
        : null;
    final statusLabel = switch (m.status) {
      'sending' =>
        (uploadPct == null || uploadPct <= 0 || uploadPct >= 100)
            ? '发送中…'
            : '发送中 $uploadPct%',
      'queued_offline' => '已暂存离线',
      'failed' => '发送失败，点按重发',
      'sent' => '已送达',
      _ => null,
    };

    return GestureDetector(
      onLongPress: () => _showMessageDetails(context, m),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          // 自己发的整行贴右，对方贴左（微信式）
          mainAxisAlignment: mine
              ? MainAxisAlignment.end
              : MainAxisAlignment.start,
          children: [
            if (!mine) ...[
              UserAvatar(
                userId: avatarUserId,
                username: avatarName,
                avatarVersion: avatarVersion,
                baseUrl: baseUrl,
                size: 36,
              ),
              const SizedBox(width: 8),
            ],
            Flexible(
              child: Column(
                crossAxisAlignment: align,
                children: [
                  if (!mine) ...[
                    Text(
                      topLabel,
                      style: Theme.of(context).textTheme.labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 3),
                  ],
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: bubbleColor,
                        border: mine
                            ? null
                            : Border.all(
                                color: cs.outlineVariant.withValues(
                                  alpha: 0.75,
                                ),
                                width: 0.6,
                              ),
                        borderRadius: mine
                            ? const BorderRadius.only(
                                topLeft: Radius.circular(12),
                                topRight: Radius.circular(12),
                                bottomLeft: Radius.circular(12),
                                bottomRight: Radius.circular(4),
                              )
                            : const BorderRadius.only(
                                topLeft: Radius.circular(12),
                                topRight: Radius.circular(12),
                                bottomLeft: Radius.circular(4),
                                bottomRight: Radius.circular(12),
                              ),
                      ),
                      child: m.msgType == 'file_offer' && m.fileOffer != null
                          ? _buildFileCard(context, m, textColor)
                          : _LinkifiedText(
                              m.text,
                              color: textColor,
                              linkColor: linkColor,
                            ),
                    ),
                  ),
                  if (statusLabel != null) ...[
                    const SizedBox(height: 2),
                    GestureDetector(
                      // R2：失败的消息点状态行直接重发（文本）
                      onTap: (m.isMine && m.status == 'failed')
                          ? () async {
                              try {
                                await widget.controller
                                    .resendFailedMessage(m.msgId);
                              } catch (_) {
                                if (context.mounted) {
                                  showAnysendToast(context, '重发失败，请稍后再试');
                                }
                              }
                            }
                          : null,
                      child: Text(
                        statusLabel,
                        style: TextStyle(
                          fontSize: 10,
                          color: (m.isMine && m.status == 'failed')
                              ? Theme.of(context).colorScheme.error
                              : cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (mine) ...[
              const SizedBox(width: 8),
              UserAvatar(
                userId: avatarUserId,
                username: avatarName,
                avatarVersion: avatarVersion,
                baseUrl: baseUrl,
                size: 36,
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 保存图片（仅在用户点「保存」后调用）：
  /// Android 写入系统相册，桌面端复制到 下载/Anysend。
  Future<void> _saveImageToGallery(
    ChatMessage m,
    FileOffer offer,
    String? cachedPath,
  ) async {
    try {
      var path = cachedPath;
      if (path == null || path.isEmpty || !File(path).existsSync()) {
        path = offer.localPath;
      }
      if (path == null || path.isEmpty || !File(path).existsSync()) {
        // 只有确认保存后才完整下载并解密
        path = await widget.controller.downloadAndDecryptOfflineFile(m);
      }
      if (Platform.isWindows) {
        final base =
            (await getDownloadsDirectory())?.path ??
            Platform.environment['USERPROFILE'] ??
            '.';
        final dir = Directory(p.join(base, 'Anysend'));
        if (!dir.existsSync()) {
          dir.createSync(recursive: true);
        }
        final target = p.join(dir.path, p.basename(path));
        if (p.canonicalize(target) != p.canonicalize(path)) {
          await File(path).copy(target);
        }
        if (mounted) showAnysendToast(context, '已保存到 ${dir.path}');
      } else {
        await Gal.putImage(path, album: 'Anysend');
        if (mounted) showAnysendToast(context, '已保存到系统相册（Anysend）');
      }
    } catch (e) {
      if (mounted) showAnysendToast(context, '保存失败: `$e');
    }
  }

  Widget _buildFileCard(BuildContext context, ChatMessage m, Color textColor) {
    final offer = m.fileOffer!;
    final downloaded = offer.localPath != null && offer.localPath!.isNotEmpty;
    final isImage = _isImageName(offer.fileName);
    final hasPreview =
        (isImage && (downloaded || offer.blobId != null)) ||
        (downloaded && _isVideoName(offer.fileName));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (hasPreview) ...[
          _buildPreview(context, m, offer),
          const SizedBox(height: 6),
        ],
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
        if (downloaded &&
            !_isImageName(offer.fileName) &&
            !_isVideoName(offer.fileName)) ...[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              FilledButton.tonalIcon(
                onPressed: () => _openLocal(offer.localPath!),
                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                label: const Text('打开'),
              ),
              if (Platform.isWindows) ...[
                const SizedBox(width: 6),
                IconButton.filledTonal(
                  tooltip: '打开所在文件夹',
                  onPressed: () => _revealInFolder(offer.localPath!),
                  icon: const Icon(Icons.folder_open_rounded, size: 18),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            '已保存: `${offer.localPath}',
            style: TextStyle(
              fontSize: 11,
              color: textColor.withValues(alpha: 0.8),
            ),
          ),
        ] else if (!downloaded && offer.blobId != null)
          TextButton.icon(
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              try {
                final path = await widget.controller
                    .downloadAndDecryptOfflineFile(m);
                messenger.clearSnackBars();
                showAnysendToastOn(messenger, '文件已解密保存至: `$path');
              } catch (e) {
                messenger.clearSnackBars();
                showAnysendToastOn(messenger, '下载失败: `$e');
              }
            },
            icon: const Icon(Icons.download_rounded, size: 16),
            label: const Text('下载并解密'),
          ),
      ],
    );
  }
}

/// 消息文本渲染：http/https 链接识别为可点击超链接，
/// 点击用系统默认浏览器打开（externalApplication，不进内嵌 webview）。
class _LinkifiedText extends StatelessWidget {
  const _LinkifiedText(this.text, {required this.color, this.linkColor});

  final String text;
  final Color color;
  final Color? linkColor;

  static final RegExp _urlRegExp = RegExp(
    r'https?://[^\s<>"\)\]\)\u3011\u300d]+',
    caseSensitive: false,
  );

  static final RegExp _tailPunct = RegExp(
    r'[.,;:!?\)\]\u3011\u300d\u3001\u3002\uff09\uff1b\uff0c]$',
  );

  String _trimTail(String u) {
    while (u.isNotEmpty && _tailPunct.hasMatch(u)) {
      u = u.substring(0, u.length - 1);
    }
    return u;
  }

  @override
  Widget build(BuildContext context) {
    final base = TextStyle(color: color, fontSize: 15);
    final spans = <InlineSpan>[];
    var start = 0;
    for (final m in _urlRegExp.allMatches(text)) {
      if (m.start < start) continue;
      final url = _trimTail(m.group(0)!);
      if (url.isEmpty) {
        start = m.end;
        continue;
      }
      if (m.start > start) {
        spans.add(TextSpan(text: text.substring(start, m.start)));
      }
      final link = linkColor ?? color;
      spans.add(
        TextSpan(
          text: url,
          style: TextStyle(
            color: link,
            fontWeight: FontWeight.w500,
            decoration: TextDecoration.underline,
            decorationColor: link,
          ),
          recognizer: TapGestureRecognizer()..onTap = () => _openUrl(url),
        ),
      );
      start = m.start + url.length;
    }
    if (spans.isEmpty) {
      return SelectableText(text, style: base);
    }
    if (start < text.length) {
      spans.add(TextSpan(text: text.substring(start)));
    }
    return SelectableText.rich(TextSpan(style: base, children: spans));
  }

  Future<void> _openUrl(String url) async {
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (_) {
      // 无法打开时静默忽略，链接文本仍保留。
    }
  }
}
