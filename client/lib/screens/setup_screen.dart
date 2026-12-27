import 'dart:io';
import 'package:flutter/material.dart';
import '../services/anysend_controller.dart';

class SetupScreen extends StatefulWidget {
  final AnysendController controller;
  const SetupScreen({super.key, required this.controller});

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  final _serverCtrl = TextEditingController(text: 'https://hub.example.com');
  final _inviteCtrl = TextEditingController();
  final _usernameCtrl = TextEditingController();
  final _displayCtrl = TextEditingController();
  final _deviceCtrl = TextEditingController(
    text: Platform.isAndroid
        ? 'Android 手机'
        : Platform.isWindows
            ? 'Windows 电脑'
            : Platform.localHostname,
  );
  bool _submitting = false;
  String? _error;

  Future<void> _submit() async {
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.controller.registerAndLogin(
        serverUrl: _serverCtrl.text,
        inviteCode: _inviteCtrl.text,
        username: _usernameCtrl.text,
        displayName: _displayCtrl.text.isEmpty
            ? _usernameCtrl.text
            : _displayCtrl.text,
        deviceName: _deviceCtrl.text,
      );
    } catch (e) {
      setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  void dispose() {
    _serverCtrl.dispose();
    _inviteCtrl.dispose();
    _usernameCtrl.dispose();
    _displayCtrl.dispose();
    _deviceCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Card(
              elevation: 0,
              color: cs.surfaceContainerLow,
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(Icons.swap_horizontal_circle_rounded,
                        size: 56, color: cs.primary),
                    const SizedBox(height: 12),
                    Text(
                      'Anysend',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '局域网直传 · 跨网加密 · 离线消息与文件 · 无 GMS 推送',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                    ),
                    const SizedBox(height: 24),
                    TextField(
                      controller: _serverCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Hub 服务器地址',
                        hintText: 'https://hub.yourdomain.com',
                        prefixIcon: Icon(Icons.dns_outlined),
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _inviteCtrl,
                      decoration: const InputDecoration(
                        labelText: '邀请码 (或管理员 Token)',
                        hintText: 'ANY-XXXXXXXX',
                        prefixIcon: Icon(Icons.vpn_key_outlined),
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _usernameCtrl,
                      decoration: const InputDecoration(
                        labelText: '用户名 (英文字母/数字)',
                        hintText: 'zhangsan',
                        prefixIcon: Icon(Icons.person_outline),
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _displayCtrl,
                      decoration: const InputDecoration(
                        labelText: '显示昵称',
                        hintText: '张三',
                        prefixIcon: Icon(Icons.badge_outlined),
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _deviceCtrl,
                      decoration: const InputDecoration(
                        labelText: '当前设备名称',
                        prefixIcon: Icon(Icons.devices_outlined),
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        style: TextStyle(color: cs.error, fontSize: 13),
                      ),
                    ],
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: _submitting ? null : _submit,
                      icon: _submitting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.login_rounded),
                      label: Text(_submitting ? '正在连接并绑定设备...' : '绑定设备并进入'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
