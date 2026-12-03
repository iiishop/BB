import 'dart:typed_data';

import 'package:flutter/widgets.dart';

/// Decode to the thumbnail's physical bounds even when its bytes are the
/// original. Fit preserves the image's aspect ratio without upscaling.
ImageProvider thumbnailImage(
  BuildContext context,
  Uint8List bytes, {
  required double width,
  double? height,
}) {
  final scale = MediaQuery.devicePixelRatioOf(context);
  int pixels(double size) =>
      size.isFinite ? (size * scale).ceil().clamp(1, 2048) : 2048;
  return ResizeImage(
    MemoryImage(bytes),
    width: pixels(width),
    height: pixels(height ?? 2048),
    policy: ResizeImagePolicy.fit,
  );
}
