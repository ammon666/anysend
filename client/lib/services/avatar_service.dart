import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// 头像预处理异常（message 直接展示给用户）
class AvatarImageException implements Exception {
  AvatarImageException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 头像统一规格：居中裁正方形 → 缩放 256×256 → 编码 PNG。
/// 与网页端 user.html 的 canvas 处理保持一致（方形存储，渲染时切圆）。
class AvatarImage {
  static const int side = 256;
  /// 解码前的大小门槛（防止超大原图 OOM），不是上传体积限制
  static const int maxSourceBytes = 16 * 1024 * 1024;
  /// 最终上传产物（256px 方形 PNG）的体积上限，服务端同样校验
  static const int maxPayloadBytes = 2 * 1024 * 1024;

  static Future<Uint8List> prepare(Uint8List source) async {
    if (source.isEmpty) {
      throw AvatarImageException('图片内容为空，请重新选择');
    }
    if (source.lengthInBytes > maxSourceBytes) {
      throw AvatarImageException('原图超过 16MB，请先裁剪或换一张');
    }
    final ui.Codec codec;
    try {
      codec = await ui.instantiateImageCodec(source);
    } catch (_) {
      throw AvatarImageException('无法解析这张图片，请换一张试试');
    }
    final ui.Image image;
    try {
      final frame = await codec.getNextFrame();
      image = frame.image;
    } catch (_) {
      codec.dispose();
      throw AvatarImageException('无法读取这张图片，请换一张试试');
    }
    final crop = math.min(image.width, image.height);
    if (crop <= 0) {
      image.dispose();
      codec.dispose();
      throw AvatarImageException('图片尺寸异常，请换一张');
    }
    final left = ((image.width - crop) / 2).roundToDouble();
    final top = ((image.height - crop) / 2).roundToDouble();
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.high;
    canvas.drawImageRect(
      image,
      ui.Rect.fromLTWH(left, top, crop.toDouble(), crop.toDouble()),
      ui.Rect.fromLTWH(0, 0, side.toDouble(), side.toDouble()),
      paint,
    );
    image.dispose();
    codec.dispose();
    final picture = recorder.endRecording();
    final scaled = await picture.toImage(side, side);
    final data = await scaled.toByteData(format: ui.ImageByteFormat.png);
    scaled.dispose();
    picture.dispose();
    if (data == null) {
      throw AvatarImageException('图片压缩失败，请换一张');
    }
    final bytes = data.buffer.asUint8List();
    if (bytes.isEmpty) {
      throw AvatarImageException('图片压缩失败，请换一张');
    }
    if (bytes.lengthInBytes > maxPayloadBytes) {
      throw AvatarImageException('头像过大（超过 2MB），请换一张简单一点的图');
    }
    return bytes;
  }
}
