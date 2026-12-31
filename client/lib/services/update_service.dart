import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../version.dart';
import 'storage_service.dart';
import 'system_proxy.dart';

/// GitHub Releases 仓库（更新产物只放 GitHub，不放 VPS）
const String kUpdateRepo = 'ammon666/anysend';

enum UpdateStatus {
  idle,
  checking,
  available,
  upToDate,
  downloading,
  downloaded,
  installing,
  failed,
}

/// 一次检查得到的可用更新
class UpdateInfo {
  const UpdateInfo({
    required this.version,
    required this.build,
    required this.fileName,
    required this.downloadUrl,
    required this.releaseUrl,
    required this.size,
    this.sha256,
    this.notes = '',
  });

  final String version;
  final int build;
  final String fileName;
  final String downloadUrl;
  final String releaseUrl;
  final int size;
  final String? sha256;
  final String notes;

  String get label => '$version+$build';

  /// 语义化版本 + build 比较：>0 表示 this 更新
  static int compareVersion(String a, String b) {
    final la = a.split('.');
    final lb = b.split('.');
    for (var i = 0; i < 3; i++) {
      final na = int.tryParse(i < la.length ? la[i] : '0') ?? 0;
      final nb = int.tryParse(i < lb.length ? lb[i] : '0') ?? 0;
      if (na != nb) return na.compareTo(nb);
    }
    return 0;
  }

  bool isNewerThan(String version, int build) {
    final c = compareVersion(this.version, version);
    if (c != 0) return c > 0;
    return this.build > build;
  }
}

/// 双端自动更新：读 GitHub Releases → 下载产物（可加镜像前缀）→ 校验 → 安装
class UpdateService extends ChangeNotifier {
  UpdateService({http.Client? client, StorageService? storage})
    : _injectedClient = client,
      _storage = storage ?? StorageService();

  final http.Client? _injectedClient;
  final StorageService _storage;

  http.Client? _client;
  String _proxySignature = '';

  /// 每次网络操作前刷新系统代理：Windows 上用户可能刚打开/关闭代理，
  /// 而 Dart HttpClient 默认不会走 Windows 系统代理（仅认环境变量）。
  /// 配置未变化时复用同一个 client，保持连接复用。
  http.Client _resolveClient() {
    final injected = _injectedClient;
    if (injected != null) return injected;
    final proxy = SystemProxyConfig.read();
    final signature = proxy.signature;
    if (_client == null || signature != _proxySignature) {
      _client?.close();
      final io = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      if (proxy.enabled) {
        io.findProxy = proxy.findProxy;
      } else {
        io.findProxy = HttpClient.findProxyFromEnvironment;
      }
      _client = IOClient(io);
      _proxySignature = signature;
    }
    return _client!;
  }

  static const Duration _startupGap = Duration(hours: 12);

  UpdateStatus status = UpdateStatus.idle;
  UpdateInfo? latest;
  String? error;
  double progress = 0;
  int received = 0;
  int totalBytes = 0;
  String? localPath;
  bool shaVerified = false;

  String mirrorPrefix = '';
  String skippedVersion = '';

  bool _loaded = false;
  bool _downloading = false;

  bool get busy =>
      status == UpdateStatus.checking ||
      status == UpdateStatus.downloading ||
      status == UpdateStatus.installing;

  /// 安卓能否直接唤起安装器（未授权时装完会跳设置页）
  bool _installPermissionKnown = false;
  bool _canInstallPackages = false;
  bool get canInstallPackages => _canInstallPackages;
  bool get needsInstallPermission =>
      Platform.isAndroid && _installPermissionKnown && !_canInstallPackages;

  Future<void> loadPrefs() async {
    if (_loaded) return;
    _loaded = true;
    final v = await _storage.loadUpdatePrefs();
    mirrorPrefix = v.mirrorPrefix;
    skippedVersion = v.skippedVersion;
    if (Platform.isAndroid) {
      try {
        _canInstallPackages =
            await _channel.invokeMethod<bool>('canInstallPackages') ?? false;
        _installPermissionKnown = true;
      } catch (_) {
        _installPermissionKnown = false;
      }
    }
    notifyListeners();
  }

  static const MethodChannel _channel = MethodChannel('anysend/updater');

  /// 镜像前缀直接拼在 GitHub 直链前面（ghproxy 类加速站的标准用法）
  String applyMirror(String url) {
    final prefix = mirrorPrefix.trim();
    if (prefix.isEmpty) return url;
    return prefix.endsWith('/') ? '$prefix$url' : '$prefix/$url';
  }

  Uri get _latestReleaseUri =>
      Uri.parse('https://api.github.com/repos/$kUpdateRepo/releases/latest');

  Map<String, String> get _apiHeaders => const {
    'Accept': 'application/vnd.github+json',
    'User-Agent': 'anysend-client',
  };

  /// 检查更新。silent=true 时失败不改变可见状态（用于启动自动检查）
  Future<UpdateInfo?> checkUpdate({bool silent = false}) async {
    await loadPrefs();
    if (!silent) {
      status = UpdateStatus.checking;
      error = null;
      notifyListeners();
    }
    try {
      final client = _resolveClient();
      final resp = await client
          .get(_latestReleaseUri, headers: _apiHeaders)
          .timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) {
        throw Exception('GitHub 返回 ${resp.statusCode}');
      }
      final j = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
      final info = _parseRelease(j);
      await _storage.setLastUpdateCheck(DateTime.now().millisecondsSinceEpoch);
      if (info == null) {
        if (!silent) {
          status = UpdateStatus.upToDate;
          notifyListeners();
        }
        return null;
      }
      latest = info;
      if (!silent) {
        status = UpdateStatus.available;
        notifyListeners();
      }
      return info;
    } catch (e) {
      if (!silent) {
        status = UpdateStatus.failed;
        error = e.toString();
        notifyListeners();
      }
      return null;
    }
  }

  /// 启动时的静默检查：受 skippedVersion 与 12h 间隔约束
  Future<UpdateInfo?> checkOnStartup() async {
    await loadPrefs();
    final last = await _storage.lastUpdateCheck();
    if (last > 0 &&
        DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(last)) <
            _startupGap) {
      return null;
    }
    final info = await checkUpdate(silent: true);
    if (info == null) return null;
    if (info.label == skippedVersion) return null;
    return info;
  }

  UpdateInfo? _parseRelease(Map<String, dynamic> j) {
    final tag = (j['tag_name'] as String? ?? '').trim();
    final htmlUrl = j['html_url'] as String? ?? '';
    final assetsRaw = j['assets'];
    final assets = <Map<String, dynamic>>[];
    if (assetsRaw is List) {
      for (final a in assetsRaw.whereType<Map<String, dynamic>>()) {
        assets.add(a);
      }
    }
    final prefix = Platform.isAndroid
        ? 'anysend-android-'
        : (Platform.isWindows ? 'anysend-setup-' : '');
    if (prefix.isEmpty) return null;

    Map<String, dynamic>? picked;
    for (final a in assets) {
      final name = a['name'] as String? ?? '';
      if (!name.startsWith(prefix)) continue;
      if (Platform.isAndroid && !name.endsWith('.apk')) continue;
      if (Platform.isWindows && !name.endsWith('.exe')) continue;
      picked = a;
      break;
    }
    if (picked == null) return null;

    final name = picked['name'] as String;
    final mm =
        RegExp(r'-(\d+\.\d+\.\d+)\+(\d+)').firstMatch(name) ??
        RegExp(r'(\d+\.\d+\.\d+)').firstMatch(tag);
    if (mm == null) return null;
    final version = mm.group(1)!;
    final build = int.tryParse(mm.group(2) ?? '') ?? 0;
    final c = UpdateInfo.compareVersion(version, kAppVersion);
    if (c < 0) return null;
    if (c == 0 && build <= kAppBuild) return null;

    final info = UpdateInfo(
      version: version,
      build: build,
      fileName: name,
      downloadUrl: picked['browser_download_url'] as String? ?? '',
      releaseUrl: htmlUrl,
      size: (picked['size'] as num?)?.toInt() ?? 0,
      notes: (j['body'] as String? ?? '').trim(),
    );
    return info;
  }

  /// 下载（可选校验 sha256）。返回本地文件路径
  Future<String> download(UpdateInfo info) async {
    await loadPrefs();
    _downloading = true;
    status = UpdateStatus.downloading;
    error = null;
    progress = 0;
    received = 0;
    totalBytes = info.size;
    notifyListeners();
    try {
      final client = _resolveClient();
      final dir = await _downloadDir();
      final finalPath = p.join(dir.path, info.fileName);
      final partPath = '$finalPath.part';
      final expected =
          info.sha256 ?? await _fetchExpectedSha(client, info.fileName);
      final file = File(partPath);
      if (await file.exists()) await file.delete();
      final sink = file.openWrite();
      try {
        final req = http.Request(
          'GET',
          Uri.parse(applyMirror(info.downloadUrl)),
        );
        req.headers['User-Agent'] = 'anysend-client';
        final stream = await client
            .send(req)
            .timeout(const Duration(seconds: 30));
        if (stream.statusCode != 200) {
          throw Exception('下载失败 (${stream.statusCode})');
        }
        final len = stream.contentLength;
        if (len != null && len > 0) totalBytes = len;
        await for (final chunk in stream.stream) {
          sink.add(chunk);
          received += chunk.length;
          if (totalBytes > 0) progress = received / totalBytes;
          notifyListeners();
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
      if (expected != null) {
        shaVerified = await _verifySha(partPath, expected);
        if (!shaVerified) {
          await File(partPath).delete();
          throw Exception('校验失败：SHA-256 与发布清单不一致');
        }
      }
      await file.rename(finalPath);
      localPath = finalPath;
      status = UpdateStatus.downloaded;
      notifyListeners();
      return finalPath;
    } catch (e) {
      status = UpdateStatus.failed;
      error = e.toString();
      notifyListeners();
      rethrow;
    } finally {
      _downloading = false;
    }
  }

  Future<String?> _fetchExpectedSha(http.Client client, String fileName) async {
    final assetName = Platform.isAndroid
        ? 'android-checksums.json'
        : 'windows-checksums.json';
    try {
      final resp = await client
          .get(
            Uri.parse(
              'https://api.github.com/repos/$kUpdateRepo/releases/latest',
            ),
            headers: _apiHeaders,
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return null;
      final j = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
      final list = (j['assets'] as List?) ?? const [];
      for (final a in list.whereType<Map<String, dynamic>>()) {
        if ((a['name'] as String? ?? '') != assetName) continue;
        final raw = a['browser_download_url'] as String?;
        if (raw == null) return null;
        final f = await client
            .get(Uri.parse(applyMirror(raw)), headers: _apiHeaders)
            .timeout(const Duration(seconds: 15));
        if (f.statusCode != 200) return null;
        final map = jsonDecode(utf8.decode(f.bodyBytes));
        if (map is Map && map[fileName] is String) {
          return (map[fileName] as String).toLowerCase();
        }
      }
    } catch (_) {
      // 没有校验文件时跳过校验
    }
    return null;
  }

  Future<bool> _verifySha(String path, String expected) async {
    final bytes = await File(path).readAsBytes();
    final hash = await Sha256().hash(bytes);
    final hex = hash.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return hex == expected;
  }

  Future<Directory> _downloadDir() async {
    Directory base;
    if (Platform.isAndroid) {
      base =
          await getExternalStorageDirectory() ??
          await getApplicationDocumentsDirectory();
    } else {
      base = await getTemporaryDirectory();
    }
    final dir = Directory(p.join(base.path, 'updates'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 触发安装：Android 唤起系统安装器；Windows 静默安装后重启
  Future<String> install(UpdateInfo info) async {
    final path = localPath;
    if (path == null) return '尚未下载安装包';
    status = UpdateStatus.installing;
    notifyListeners();
    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod<bool>('installApk', {'path': path});
        return '已打开系统安装器，请按提示完成安装';
      }
      if (Platform.isWindows) {
        final bat = File(p.join(p.dirname(path), 'anysend-update.bat'));
        bat.writeAsStringSync(
          '@echo off\r\n'
          'timeout /t 3 /nobreak >nul\r\n'
          'start "" "$path" /SILENT /NORESTART\r\n'
          'del "%~f0"\r\n',
        );
        await Process.start('cmd.exe', [
          '/c',
          bat.path,
        ], mode: ProcessStartMode.detached);
        return '安装程序已启动，稍后会自动升级到新版本并重启';
      }
      return '当前平台不支持自动安装';
    } catch (e) {
      status = UpdateStatus.failed;
      error = e.toString();
      notifyListeners();
      return '唤起安装失败：$e';
    }
  }

  /// Android：跳转「安装未知应用」授权页
  Future<void> openInstallPermissionSettings() async {
    try {
      await _channel.invokeMethod<bool>('openInstallPermissionSettings');
    } catch (_) {
      // 忽略：由界面提示用户手动授权
    }
  }

  Future<void> refreshInstallPermission() async {
    if (!Platform.isAndroid) return;
    try {
      _canInstallPackages =
          await _channel.invokeMethod<bool>('canInstallPackages') ?? false;
      _installPermissionKnown = true;
      notifyListeners();
    } catch (_) {
      _installPermissionKnown = false;
    }
  }

  Future<void> setMirrorPrefix(String prefix) async {
    mirrorPrefix = prefix.trim();
    await _storage.setUpdateMirrorPrefix(mirrorPrefix);
    notifyListeners();
  }

  Future<void> skipThisVersion(UpdateInfo info) async {
    skippedVersion = info.label;
    await _storage.setSkippedUpdateVersion(skippedVersion);
    notifyListeners();
  }

  Future<void> clearSkipped() async {
    skippedVersion = '';
    await _storage.setSkippedUpdateVersion('');
  }

  String humanSize(int bytes) {
    if (bytes <= 0) return '未知大小';
    const kb = 1024;
    const mb = kb * 1024;
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(0)} KB';
    return '$bytes B';
  }

  @override
  void dispose() {
    if (!_downloading) {
      _client?.close();
      _injectedClient?.close();
    }
    super.dispose();
  }
}
