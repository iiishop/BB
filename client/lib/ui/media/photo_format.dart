/// Byte-size formatting shared by the media surfaces.
///
/// Lives here rather than in `chat/chat_format.dart` so the shared photo viewer
/// and the Space viewer can use it without importing the chat feature;
/// `chat_format.dart` re-exports it, so existing call sites keep working.
library;

import 'dart:typed_data';

/// Same output as the original chat-only helper: bytes, then KB, then MB, each
/// with one decimal and no unit above MB.
String formatBytes(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

double imageAspectRatioOf(Uint8List bytes) {
  // PNG: IHDR width/height are big-endian uint32 at offsets 16 and 20.
  if (bytes.length > 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    final int width = _u32(bytes, 16);
    final int height = _u32(bytes, 20);
    if (width > 0 && height > 0) {
      return width / height;
    }
  }
  // GIF: little-endian uint16 at 6 and 8.
  if (bytes.length > 10 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46) {
    final int width = bytes[6] | (bytes[7] << 8);
    final int height = bytes[8] | (bytes[9] << 8);
    if (width > 0 && height > 0) {
      return width / height;
    }
  }
  // JPEG: walk the marker segments to the first SOF (C0..CF, except C4/C8/CC).
  if (bytes.length > 4 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
    int offset = 2;
    while (offset + 9 < bytes.length) {
      if (bytes[offset] != 0xFF) {
        offset += 1;
        continue;
      }
      final int marker = bytes[offset + 1];
      if (marker == 0xD8 ||
          marker == 0x01 ||
          (marker >= 0xD0 && marker <= 0xD7)) {
        offset += 2;
        continue;
      }
      final int length = (bytes[offset + 2] << 8) | bytes[offset + 3];
      final bool isSof =
          marker >= 0xC0 &&
          marker <= 0xCF &&
          marker != 0xC4 &&
          marker != 0xC8 &&
          marker != 0xCC;
      if (isSof) {
        final int height = (bytes[offset + 5] << 8) | bytes[offset + 6];
        final int width = (bytes[offset + 7] << 8) | bytes[offset + 8];
        if (width > 0 && height > 0) {
          return width / height;
        }
      }
      offset += 2 + length;
    }
  }
  return 4 / 3;
}

int _u32(Uint8List bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];
