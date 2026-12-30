import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../models/app_models.dart';
import '../services/anysend_controller.dart';
import '../services/avatar_service.dart';
import '../utils/toast.dart';
import '../widgets/user_avatar.dart';
import '../services/platform_shell_service.dart';
import '../services/update_service.dart';
import '../services/windows_integration_service.dart';
import '../version.dart';
import '../widgets/update_dialog.dart';

class SettingsScreen extends StatefulWidget {
  final AnysendController controller;
  const SettingsScreen({super.key, required this.controller});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _winContextRegistered = false;
  bool? _fwOk; // Windows 防火墙放行状态（null = 查询中）
  bool _fwBusy = false;
  String? _webhookTestId;

  @override
  void initState() {
    super.initState();
    widget.controller.refreshWebhooks();
    _loadWinStatus();
    _loadFirewallStatus();
  }

  Future<void> _loadFirewallStatus() async {
    final ok = await WindowsIntegrationService.hasLanFirewallRule();
    if (mounted) setState(() => _fwOk = ok);
  }

  Future<void> _addFirewallRule() async {
    if (_fwBusy) return;
    setState(() => _fwBusy = true);
    final ok = await WindowsIntegrationService.addLanFirewallRule();
    if (!mounted) return;
    setState(() {
      _fwBusy = false;
      _fwOk = ok;
    });
    showAnysendToast(
      context,
      ok ? '已添加防火墙放行规则，局域网直连可用' : '未能添加防火墙规则：请在弹出的 UAC 窗口点「是」，或手动放行本程序',
    );
  }

  /// 用接收地址真推一条测试消息：通了就说明「服务端入库 + 通知下发」整条链路可用
  Future<void> _testWebhook(WebhookEndpoint w) async {
    if (_webhookTestId != null) return;
    setState(() => _webhookTestId = w.webhookId);
    final err = await widget.controller.testWebhook(w);
    if (!mounted) return;
    setState(() => _webhookTestId = null);
    showAnysendToast(
      context,
      err == null ? '已推送测试通知，请到「Webhook 通知」会话或系统通知确认' : 'Webhook 测试失败：$err',
    );
  }

  Future<void> _loadWinStatus() async {
    if (!Platform.isWindows) return;
    final ok = await WindowsIntegrationService.isRegistered();
    if (mounted) setState(() => _winContextRegistered = ok);
  }

  bool _avatarBusy = false;

  /// 选图：手机端相册 + 拍照，桌面端走系统文件对话框（都由 image_picker 提供）
  Future<Uint8List?> _pickAvatarBytes() async {
    final picker = ImagePicker();
    XFile? file;
    if (Platform.isAndroid || Platform.isIOS) {
      final source = await showModalBottomSheet<ImageSource>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: const Text('从相册选择'),
                onTap: () => Navigator.pop(ctx, ImageSource.gallery),
              ),
              ListTile(
                leading: const Icon(Icons.photo_camera_outlined),
                title: const Text('拍照'),
                onTap: () => Navigator.pop(ctx, ImageSource.camera),
              ),
            ],
          ),
        ),
      );
      if (source == null || !mounted) return null;
      // 手机端先按原生缩到 1024，降低解码内存；最终仍由 AvatarImage 统一处理
      file = await picker.pickImage(
        source: source,
        maxWidth: 1024,
        maxHeight: 1024,
        imageQuality: 92,
      );
    } else {
      // 桌面端 image_picker 走系统文件对话框（不支持 maxWidth，交给 AvatarImage）
      file = await picker.pickImage(source: ImageSource.gallery);
    }
    if (file == null) return null;
    return file.readAsBytes();
  }

  Future<void> _uploadAvatar() async {
    if (_avatarBusy) return;
    setState(() => _avatarBusy = true);
    try {
      final raw = await _pickAvatarBytes();
      if (raw == null) return;
      final png = await AvatarImage.prepare(raw);
      if (!mounted) return;
      await widget.controller.uploadAvatar(png);
      if (mounted) showAnysendToast(context, '头像已更新，所有设备同步');
    } on AvatarImageException catch (e) {
      if (mounted) showAnysendToast(context, e.message);
    } catch (e) {
      if (mounted) showAnysendToast(context, '头像上传失败：$e');
    } finally {
      if (mounted) setState(() => _avatarBusy = false);
    }
  }

  Future<void> _removeAvatar() async {
    if (_avatarBusy) return;
    setState(() => _avatarBusy = true);
    try {
      await widget.controller.removeOwnAvatar();
      if (mounted) showAnysendToast(context, '已恢复默认生成头像');
    } catch (e) {
      if (mounted) showAnysendToast(context, '移除失败：$e');
    } finally {
      if (mounted) setState(() => _avatarBusy = false);
    }
  }

  Widget _buildAvatarCard(BuildContext context, AnysendController c) {
    final cs = Theme.of(context).colorScheme;
    final s = c.session!;
    final hasCustom = c.myAvatarVersion > 0;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('头像', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 10),
            Row(
              children: [
                UserAvatar(
                  userId: s.userId,
                  username: s.username,
                  avatarVersion: c.myAvatarVersion,
                  baseUrl: s.serverUrl,
                  size: 56,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '@${s.username}',
                        style: const TextStyle(fontSize: 14),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        hasCustom
                            ? '自定义头像（版本 v${c.myAvatarVersion}）'
                            : '未设置：按用户名自动生成',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (_avatarBusy)
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _avatarBusy ? null : _uploadAvatar,
                  icon: const Icon(Icons.swap_horiz, size: 18),
                  label: Text(hasCustom ? '更换头像' : '上传头像'),
                ),
                if (hasCustom)
                  OutlinedButton.icon(
                    onPressed: _avatarBusy ? null : _removeAvatar,
                    icon: const Icon(Icons.replay, size: 18),
                    label: const Text('移除，回默认'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '正方形居中裁剪 · 最长边 256px · 输出 PNG · 上限 2MB\n'
              '一个账号一个头像，所有设备共享；对端只在版本变化时才重新下载。',
              style: TextStyle(
                fontSize: 11.5,
                color: cs.onSurfaceVariant,
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _copy(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    showAnysendToast(context, '已复制 $label');
  }

  /// 深色 / 浅色 / 跟随系统
  Widget _buildAppearanceCard(BuildContext context, AnysendController c) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('外观', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            const Text(
              '深色模式下聊天背景、气泡、链接配色都会自动切换，双端同步生效。',
              style: TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: SegmentedButton<String>(
                segments: const [
                  ButtonSegment(
                    value: 'system',
                    label: Text('跟随系统'),
                    icon: Icon(Icons.brightness_auto_outlined),
                  ),
                  ButtonSegment(
                    value: 'light',
                    label: Text('浅色'),
                    icon: Icon(Icons.light_mode_outlined),
                  ),
                  ButtonSegment(
                    value: 'dark',
                    label: Text('深色'),
                    icon: Icon(Icons.dark_mode_outlined),
                  ),
                ],
                selected: {c.themeMode},
                showSelectedIcon: false,
                onSelectionChanged: (sel) => c.setThemeMode(sel.first),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.session!;
    final shell = PlatformShellService.instance;

    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('设置与推送 / Webhook')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _buildAvatarCard(context, c),
            const SizedBox(height: 12),
            _buildAppearanceCard(context, c),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '当前设备信息',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    SelectableText('用户名：@${s.username}（${s.userId}）'),
                    SelectableText('设备名：${s.deviceName}（${s.deviceId}）'),
                    SelectableText('Hub 地址：${s.serverUrl}'),
                    SelectableText('局域网直连：${c.lanStatusSummary()}'),
                    SelectableText(
                      '直连诊断：${c.lanDiagnosticsSummary()}',
                      style: const TextStyle(fontSize: 12),
                    ),
                    if (Platform.isWindows) ...[
                      const SizedBox(height: 8),
                      if (_fwOk != false)
                        Text(
                          _fwOk == null
                              ? '防火墙状态检查中…'
                              : '防火墙：已放行 Anysend 入站（局域网直连正常）',
                          style: const TextStyle(fontSize: 12),
                        )
                      else
                        Row(
                          children: [
                            const Expanded(
                              child: Text(
                                '防火墙未放行本程序，局域网直连可能收不到广播',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                            FilledButton.tonalIcon(
                              onPressed: _fwBusy ? null : _addFirewallRule,
                              icon: _fwBusy
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.shield_outlined, size: 16),
                              label: const Text('放行（需管理员确认）'),
                            ),
                          ],
                        ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            _UpdateCard(controller: c),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '无 GMS 推送网关（自建 ntfy）',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '在安卓手机安装开源 ntfy App，填写下方服务器地址并订阅你的专属 Topic，'
                      '即可在中国大陆无 GMS 环境下接收离线消息和 Webhook 提醒。',
                      style: TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 10),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('ntfy 服务器地址'),
                      subtitle: SelectableText(
                        s.ntfyPublicUrl.isEmpty ? '未配置' : s.ntfyPublicUrl,
                      ),
                      trailing: IconButton(
                        icon: const Icon(Icons.copy),
                        onPressed: () => _copy(s.ntfyPublicUrl, 'ntfy 地址'),
                      ),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('我的专属 Topic'),
                      subtitle: SelectableText(s.ntfyTopic),
                      trailing: IconButton(
                        icon: const Icon(Icons.copy),
                        onPressed: () => _copy(s.ntfyTopic, 'ntfy Topic'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Webhook 接收地址',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ],
                    ),
                    if (c.webhooks.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          '暂无可用 Webhook：请管理员在 /admin 页创建并绑定到你，'
                          '回到本页下拉刷新即可看到接收地址',
                        ),
                      )
                    else
                      ...c.webhooks.map(
                        (w) => ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('${w.name} (${w.targetType})'),
                          subtitle: SelectableText(
                            'URL: ${w.invokeUrl}\nBearer: ${w.secret}',
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: _webhookTestId == w.webhookId
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(Icons.send_rounded),
                                tooltip: '发送测试通知',
                                onPressed: _webhookTestId == null
                                    ? () => _testWebhook(w)
                                    : null,
                              ),
                              IconButton(
                                icon: const Icon(Icons.copy),
                                tooltip: '复制 curl 命令',
                                onPressed: () => _copy(
                                  'curl -X POST "${w.invokeUrl}" '
                                      '-H "Authorization: Bearer ${w.secret}" '
                                      '-H "Content-Type: application/json" '
                                      '-d \'{"title":"测试","message":"Hello Anysend"}\'',
                                  'curl 测试命令',
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (Platform.isWindows || Platform.isAndroid) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '系统集成',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 4),
                      if (Platform.isWindows) ...[
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('关闭窗口时最小化到系统托盘'),
                          subtitle: const Text('点关闭按钮不再退出，从托盘图标可重新打开或退出'),
                          value: shell.minimizeToTray,
                          onChanged: (v) async {
                            await shell.setMinimizeToTray(v);
                            if (mounted) setState(() {});
                          },
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('桌面通知'),
                          subtitle: const Text('收到新消息时弹出 Windows 原生通知'),
                          value: shell.desktopToastEnabled,
                          onChanged: (v) async {
                            await shell.setDesktopToastEnabled(v);
                            if (mounted) setState(() {});
                          },
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('开机自启（静默进托盘）'),
                          subtitle: Text(
                            '登录 Windows 后自动启动，带 ${PlatformShellService.argSilent} 参数：'
                            '只挂托盘不弹主窗口（写当前用户注册表 Run 项，免管理员权限；'
                            '关闭开关或卸载时自动删除）',
                          ),
                          value: shell.autoStartEnabled,
                          onChanged: (v) async {
                            final ok = await shell.setAutoStartEnabled(v);
                            if (!context.mounted) return;
                            setState(() {});
                            if (!ok) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(v ? '开机自启设置失败' : '关闭开机自启失败'),
                                ),
                              );
                            }
                          },
                        ),
                      ],
                      if (Platform.isAndroid)
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('后台保活（前台服务）'),
                          subtitle: const Text('常驻通知栏保持后台在线，及时接收消息'),
                          value: shell.androidKeepAlive,
                          onChanged: (v) async {
                            final ok = await shell.setAndroidKeepAlive(v);
                            if (!context.mounted) return;
                            setState(() {});
                            if (!ok) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('保活服务开关失败，请检查通知权限'),
                                ),
                              );
                            }
                          },
                        ),
                      if (Platform.isAndroid)
                        FutureBuilder<bool>(
                          future: shell.isIgnoringBatteryOptimizations(),
                          builder: (ctx, snap) {
                            final ok = snap.data == true;
                            return ListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text('锁屏保持提醒（电池优化白名单）'),
                              subtitle: Text(
                                ok
                                    ? '已加入白名单，锁屏/省电时也能收到消息提醒'
                                    : '未加入白名单：锁屏省电时通知可能被系统延迟或丢弃',
                              ),
                              trailing: ok
                                  ? const Icon(
                                      Icons.check_circle_rounded,
                                      color: Colors.green,
                                    )
                                  : FilledButton.tonal(
                                      onPressed: () async {
                                        await shell
                                            .requestIgnoreBatteryOptimizations();
                                        if (ctx.mounted) setState(() {});
                                      },
                                      child: const Text('去设置'),
                                    ),
                            );
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ],
            if (Platform.isWindows) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Windows 右键菜单集成',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        '启用后，在资源管理器右键任意文件即可看到「使用 Anysend 发送」以及「发送到 → Anysend」（无需管理员权限）。',
                        style: TextStyle(fontSize: 13),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          FilledButton.icon(
                            onPressed: () async {
                              await WindowsIntegrationService.registerContextMenu();
                              await _loadWinStatus();
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('已添加 Windows 右键菜单'),
                                  ),
                                );
                              }
                            },
                            icon: const Icon(Icons.add_to_queue_rounded),
                            label: Text(
                              _winContextRegistered ? '重新写入右键菜单' : '启用右键发送到',
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (_winContextRegistered)
                            OutlinedButton(
                              onPressed: () async {
                                await WindowsIntegrationService.unregisterContextMenu();
                                await _loadWinStatus();
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('已移除 Windows 右键菜单'),
                                    ),
                                  );
                                }
                              },
                              child: const Text('移除'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('确认解绑这台设备？'),
                    content: Text(
                      '解绑后「${s.deviceName}」将立即下线，'
                      '本地保存的会话与消息会被清除，'
                      '需要重新在网页端生成绑定 Token 才能再次使用。',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('确认解绑'),
                      ),
                    ],
                  ),
                );
                if (ok != true) return;
                await c.logout();
                if (context.mounted) {
                  Navigator.of(context).popUntil((r) => r.isFirst);
                }
              },
              icon: const Icon(Icons.logout_rounded),
              label: const Text('解绑当前设备 / 退出登录'),
            ),
          ],
        ),
      ),
    );
  }
}

// 版本与更新卡片：检查 GitHub Releases、显示下载进度、一键安装
class _UpdateCard extends StatelessWidget {
  const _UpdateCard({required this.controller});

  final AnysendController controller;

  @override
  Widget build(BuildContext context) {
    final u = controller.updates;
    final info = u.latest;
    return ListenableBuilder(
      listenable: u,
      builder: (context, _) => Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('版本与更新', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                '当前版本：v$kAppVersionLabel'
                '${u.mirrorPrefix.isEmpty ? '' : ' · 已启用下载加速前缀'}',
                style: const TextStyle(fontSize: 13),
              ),
              if (info != null && u.status == UpdateStatus.available)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '发现新版本 v${info.label}',
                    style: const TextStyle(
                      fontSize: 13,
                      color: Color(0xFF16A34A),
                    ),
                  ),
                ),
              if (u.status == UpdateStatus.downloading)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LinearProgressIndicator(
                        value: u.progress.clamp(0.0, 1.0).toDouble(),
                        minHeight: 6,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${u.humanSize(u.received)} / ${u.humanSize(u.totalBytes)}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 10),
              Row(
                children: [
                  FilledButton.icon(
                    onPressed: u.busy
                        ? null
                        : () => checkUpdateFromSettings(context, u),
                    icon: const Icon(Icons.system_update_alt),
                    label: Text(
                      u.status == UpdateStatus.checking
                          ? '检查中…'
                          : (u.status == UpdateStatus.downloading
                                ? '下载中…'
                                : '检查更新'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (info != null)
                    OutlinedButton(
                      onPressed: () => showUpdateDialog(context, u),
                      child: const Text('查看 / 安装'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
