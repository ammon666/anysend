import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/update_service.dart';
import '../utils/toast.dart';
import '../version.dart';

/// 统一的更新入口：检查结果提示 + 下载进度 + 一键安装
class UpdateDialog extends StatefulWidget {
  const UpdateDialog({super.key, required this.updates});

  final UpdateService updates;

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

Future<void> showUpdateDialog(BuildContext context, UpdateService u) {
  return showDialog<void>(
    context: context,
    builder: (_) => UpdateDialog(updates: u),
  );
}

/// 设置页「检查更新」：先查，再决定弹更新框还是轻提示
Future<void> checkUpdateFromSettings(
  BuildContext context,
  UpdateService u,
) async {
  final info = await u.checkUpdate();
  if (!context.mounted) return;
  if (info == null) {
    if (u.status == UpdateStatus.failed) {
      showAnysendToast(context, '检查更新失败，可稍后重试或到发布页手动下载');
    } else {
      showAnysendToast(context, '已是最新版本 v$kAppVersionLabel');
    }
    return;
  }
  await showUpdateDialog(context, u);
}

class _UpdateDialogState extends State<UpdateDialog> {
  @override
  void initState() {
    super.initState();
    widget.updates.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.updates.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _downloadAndInstall() async {
    final u = widget.updates;
    final info = u.latest;
    if (info == null) return;
    try {
      await u.download(info);
    } catch (_) {
      if (!mounted) return;
      showAnysendToast(context, '下载失败，可复制直链用浏览器/迅雷下载');
      return;
    }
    if (!mounted) return;
    final msg = await u.install(info);
    if (!mounted) return;
    showAnysendToast(context, msg);
    if (Platform.isWindows) {
      // 安装器已接管：主程序退出释放被占用的 exe，装完由安装器自动重启新版本
      await Future<void>.delayed(const Duration(milliseconds: 900));
      exit(0);
    }
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _copyUrl() async {
    final info = widget.updates.latest;
    if (info == null) return;
    await Clipboard.setData(
      ClipboardData(text: widget.updates.applyMirror(info.downloadUrl)),
    );
    if (!mounted) return;
    showAnysendToast(context, '已复制下载地址');
  }

  Future<void> _openReleasePage() async {
    final info = widget.updates.latest;
    final url = info?.releaseUrl ?? '';
    if (url.isEmpty) return;
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  Future<void> _showMirrorEditor() async {
    final controller = TextEditingController(text: widget.updates.mirrorPrefix);
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('下载加速前缀'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '默认直连 GitHub。国内网络不畅时可填通用加速前缀（会自动拼在下载地址前面），'
              '例如 https://ghproxy.net/ ；留空表示直连。',
              style: TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              decoration: const InputDecoration(hintText: '留空 = 直连 GitHub'),
              autocorrect: false,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (saved == true) {
      await widget.updates.setMirrorPrefix(controller.text);
    }
    controller.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final u = widget.updates;
    final info = u.latest;
    final downloading = u.status == UpdateStatus.downloading;
    final done = u.status == UpdateStatus.downloaded;

    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.system_update_alt),
          const SizedBox(width: 8),
          Expanded(child: Text(info == null ? '检查更新' : '发现新版本 v${info.label}')),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('当前版本：v$kAppVersionLabel'),
            if (info != null) ...[
              const SizedBox(height: 6),
              SelectableText('新版本：v${info.label}（${u.humanSize(info.size)}）'),
              if (info.sha256 != null || u.shaVerified)
                SelectableText(
                  'SHA-256：${info.sha256 == null || info.sha256!.isEmpty ? '已校验' : info.sha256}',
                ),
              if (info.notes.isNotEmpty) ...[
                const SizedBox(height: 8),
                SelectableText(
                  info.notes.length > 600
                      ? '${info.notes.substring(0, 600)}…'
                      : info.notes,
                ),
              ],
              if (downloading || done) ...[
                const SizedBox(height: 12),
                LinearProgressIndicator(
                  value: downloading
                      ? u.progress.clamp(0.0, 1.0).toDouble()
                      : 1.0,
                  minHeight: 6,
                ),
                const SizedBox(height: 6),
                Text(
                  '${u.humanSize(u.received)} / ${u.humanSize(u.totalBytes)}'
                  '${u.shaVerified ? ' · 校验通过' : ''}',
                ),
              ],
              if (u.error != null && !downloading) ...[
                const SizedBox(height: 10),
                Text('上次失败：${u.error}', style: const TextStyle(fontSize: 12)),
              ],
              if (Platform.isAndroid && u.needsInstallPermission) ...[
                const SizedBox(height: 10),
                const Text(
                  '安卓需要先允许「安装未知应用」，否则下载完无法自动唤起安装。',
                  style: TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 6),
                OutlinedButton(
                  onPressed: () async {
                    await u.openInstallPermissionSettings();
                    await u.refreshInstallPermission();
                  },
                  child: const Text('去授权'),
                ),
              ],
            ] else if (u.status == UpdateStatus.checking) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(minHeight: 4),
            ] else if (u.status == UpdateStatus.failed) ...[
              const SizedBox(height: 10),
              SelectableText('检查失败：${u.error ?? "未知错误"}'),
              const SizedBox(height: 6),
              const Text('可能是 GitHub 访问受限，可点下方「打开发布页」手动下载。'),
            ] else ...[
              const SizedBox(height: 10),
              const Text('已是最新版本。'),
            ],
          ],
        ),
      ),
      actionsOverflowButtonSpacing: 4,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        if (info == null)
          TextButton(
            onPressed: () => u.checkUpdate(),
            child: const Text('重新检查'),
          ),
        if (info != null) ...[
          TextButton(onPressed: _showMirrorEditor, child: const Text('加速前缀')),
          TextButton(onPressed: _copyUrl, child: const Text('复制直链')),
          TextButton(onPressed: _openReleasePage, child: const Text('发布页')),
          TextButton(
            onPressed: () async {
              await u.skipThisVersion(info);
              if (context.mounted) Navigator.pop(context);
            },
            child: const Text('跳过此版本'),
          ),
          FilledButton.icon(
            onPressed: (downloading || u.status == UpdateStatus.installing)
                ? null
                : _downloadAndInstall,
            icon: const Icon(Icons.download_rounded),
            label: Text(done ? '重新安装' : (downloading ? '下载中…' : '下载并安装')),
          ),
        ],
      ],
    );
  }
}
