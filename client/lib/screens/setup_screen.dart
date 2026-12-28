import 'dart:io';
import 'package:flutter/material.dart';
import '../services/anysend_controller.dart';

/// 入网唯一通道：从 /user 页生成并复制绑定 Token，粘贴到这里完成设备绑定。
/// Token（JWT payload）内含服务地址，无需手填服务器地址；
/// 注册新用户请到 /register（需管理员生成的邀请码）。
class SetupScreen extends StatefulWidget {
  final AnysendController controller;
  const SetupScreen({super.key, required this.controller});

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  final _tokenCtrl = TextEditingController();
  final _deviceCtrl = TextEditingController(
    text: Platform.isAndroid
        ? 'Android 手机'
        : Platform.isWindows
            ? 'Windows 电脑'
            : Platform.localHostname,
  );
  bool _submitting = false;
  String? _error;
  String? _serverUrl;

  @override
  void initState() {
    super.initState();
    _tokenCtrl.addListener(_onTokenChanged);
  }

  void _onTokenChanged() {
    final server =
        widget.controller.api.parseServerFromBindingToken(_tokenCtrl.text);
    if (server != _serverUrl) {
      setState(() => _serverUrl = server);
    }
  }

  Future<void> _submit() async {
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.controller.bindWithToken(
        bindingToken: _tokenCtrl.text,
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
    _tokenCtrl.removeListener(_onTokenChanged);
    _tokenCtrl.dispose();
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
                      controller: _tokenCtrl,
                      maxLines: 3,
                      decoration: const InputDecoration(
                        labelText: '绑定 Token',
                        hintText: '粘贴 /user 页生成的绑定 Token',
                        prefixIcon: Icon(Icons.vpn_key_outlined),
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (_serverUrl != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Row(
                          children: [
                            Icon(Icons.dns_outlined,
                                size: 16, color: cs.onSurfaceVariant),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '服务地址：$_serverUrl',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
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
                      label: Text(_submitting ? '正在绑定设备...' : '绑定设备并进入'),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '没有账号？在浏览器打开 /register 用邀请码注册，'
                      '再登录 /user 生成绑定 Token。',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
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
