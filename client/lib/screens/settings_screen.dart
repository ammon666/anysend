import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/anysend_controller.dart';
import '../services/platform_shell_service.dart';
import '../services/windows_integration_service.dart';

class SettingsScreen extends StatefulWidget {
  final AnysendController controller;
  const SettingsScreen({super.key, required this.controller});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _winContextRegistered = false;

  @override
  void initState() {
    super.initState();
    widget.controller.refreshWebhooks();
    _loadWinStatus();
  }

  Future<void> _loadWinStatus() async {
    if (!Platform.isWindows) return;
    final ok = await WindowsIntegrationService.isRegistered();
    if (mounted) setState(() => _winContextRegistered = ok);
  }

  Future<void> _copy(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已复制 $label')),
    );
  }

  Future<void> _createInvite() async {
    final c = widget.controller;
    if (c.session == null) return;
    try {
      final code = await c.api.createInviteCode(c.session!, maxUses: 5);
      await _copy(code, '邀请码: $code');
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$e')),
      );
    }
  }

  Future<void> _createWebhook() async {
    final c = widget.controller;
    if (c.session == null) return;
    final nameCtrl = TextEditingController();
    String targetType = 'user';
    String targetId = c.session!.userId;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => AlertDialog(
          title: const Text('创建 Webhook 接收地址'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(
                  labelText: '名称 (如 NAS告警 / GitHub)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: targetType,
                decoration: const InputDecoration(
                  labelText: '投递目标',
                  border: OutlineInputBorder(),
                ),
                items: const [
                  DropdownMenuItem(value: 'user', child: Text('我自己的所有设备')),
                  DropdownMenuItem(value: 'broadcast', child: Text('全体成员广播')),
                ],
                onChanged: (v) {
                  setState(() {
                    targetType = v ?? 'user';
                    targetId = targetType == 'user' ? c.session!.userId : '';
                  });
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                if (nameCtrl.text.trim().isEmpty) return;
                try {
                  await c.api.createWebhook(
                    c.session!,
                    name: nameCtrl.text.trim(),
                    targetType: targetType,
                    targetId: targetId,
                  );
                  await c.refreshWebhooks();
                  if (ctx.mounted) Navigator.pop(ctx);
                } catch (e) {
                  if (mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text('$e')));
                  }
                }
              },
              child: const Text('创建'),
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
    final isAdmin = s.role == 'admin';
    final shell = PlatformShellService.instance;

    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('设置与推送 / Webhook')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('当前设备信息',
                        style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 8),
                    SelectableText('用户：${s.displayName} (@${s.username}) [${s.role}]'),
                    SelectableText('设备：${s.deviceName} (${s.platform})'),
                    SelectableText('Device ID：${s.deviceId}'),
                    SelectableText('Hub 地址：${s.serverUrl}'),
                    if (s.relayUrl.isNotEmpty)
                      SelectableText('iroh-relay：${s.relayUrl}'),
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
                    Text('无 GMS 推送网关（自建 ntfy）',
                        style: Theme.of(context).textTheme.titleMedium),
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
                        Text('Webhook 接收地址',
                            style: Theme.of(context).textTheme.titleMedium),
                        if (isAdmin)
                          TextButton.icon(
                            onPressed: _createWebhook,
                            icon: const Icon(Icons.add),
                            label: const Text('新建'),
                          ),
                      ],
                    ),
                    if (c.webhooks.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 8),
                        child: Text('暂无可用 Webhook（管理员可点击新建）'),
                      )
                    else
                      ...c.webhooks.map(
                        (w) => ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('${w.name} (${w.targetType})'),
                          subtitle: SelectableText(
                            'URL: ${w.invokeUrl}\nBearer: ${w.secret}',
                          ),
                          trailing: IconButton(
                            icon: const Icon(Icons.copy),
                            onPressed: () => _copy(
                              'curl -X POST "${w.invokeUrl}" '
                              '-H "Authorization: Bearer ${w.secret}" '
                              '-H "Content-Type: application/json" '
                              '-d \'{"title":"测试","message":"Hello Anysend"}\'',
                              'curl 测试命令',
                            ),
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
                      Text('系统集成',
                          style: Theme.of(context).textTheme.titleMedium),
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
                          title: const Text('开机自启'),
                          subtitle: const Text(
                              '登录 Windows 后自动启动 Anysend（写入当前用户注册表 Run 项）'),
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
                    ],
                  ),
                ),
              ),
            ],            if (Platform.isWindows) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Windows 右键菜单集成',
                          style: Theme.of(context).textTheme.titleMedium),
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
                              await WindowsIntegrationService
                                  .registerContextMenu();
                              await _loadWinStatus();
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                      content: Text('已添加 Windows 右键菜单')),
                                );
                              }
                            },
                            icon: const Icon(Icons.add_to_queue_rounded),
                            label: Text(_winContextRegistered ? '重新写入右键菜单' : '启用右键发送到'),
                          ),
                          const SizedBox(width: 8),
                          if (_winContextRegistered)
                            OutlinedButton(
                              onPressed: () async {
                                await WindowsIntegrationService
                                    .unregisterContextMenu();
                                await _loadWinStatus();
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                        content: Text('已移除 Windows 右键菜单')),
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
            if (isAdmin) ...[
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: _createInvite,
                icon: const Icon(Icons.vpn_key_outlined),
                label: const Text('生成新邀请码（可用 5 次 / 7 天有效）'),
              ),
            ],
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: () async {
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
