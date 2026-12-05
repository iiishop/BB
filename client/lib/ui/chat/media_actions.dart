import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/chat_models.dart';
import '../../services/media_source.dart';

enum MediaPickKind { image, video, file }

typedef VideoCoverExtractorFn = Future<ResolvedMedia?> Function({
  String? path,
  required Uint8List bytes,
  required String filename,
});

Future<ResolvedMedia?> defaultVideoCoverExtractor({
  String? path,
  required Uint8List bytes,
  required String filename,
}) {
  return MediaActions.extractVideoCover(
    path: path,
    bytes: bytes,
    filename: filename,
  );
}

class PickedMedia {
  const PickedMedia({
    required this.bytes,
    required this.filename,
    required this.mimeType,
    this.path,
  });

  final Uint8List bytes;
  final String filename;
  final String mimeType;

  /// A real filesystem path when the platform picker or clipboard URI provides
  /// one. Bytes-only clipboard/file-URI reads leave this null and the cover
  /// extractor safely stages a temporary file.
  final String? path;
}

/// Platform file pickers, video covers and save locations.
class MediaActions {
  static const XTypeGroup _imageGroup = XTypeGroup(
    label: '图片',
    extensions: <String>['png', 'jpg', 'jpeg', 'webp'],
  );

  static const MethodChannel _videoCoverChannel = MethodChannel(
    'bb/video_cover',
  );
  static const MethodChannel _attachmentChannel = MethodChannel(
    'bb/chat_attachment',
  );
  static const String _noAttachmentHandler = 'no_attachment_handler';

  static Future<PickedMedia?> pick(MediaPickKind kind) async {
    final XTypeGroup? group = switch (kind) {
      MediaPickKind.image => _imageGroup,
      MediaPickKind.video => const XTypeGroup(
        label: '视频',
        extensions: <String>['mp4', 'webm'],
      ),
      MediaPickKind.file => null,
    };
    final XFile? file = await openFile(
      acceptedTypeGroups: group == null
          ? const <XTypeGroup>[]
          : <XTypeGroup>[group],
      confirmButtonText: '选择',
    );
    if (file == null) {
      return null;
    }
    final Uint8List bytes = await file.readAsBytes();
    if (bytes.isEmpty) {
      return null;
    }
    if (bytes.length > chatMaxUploadBytes) {
      throw const FormatException('文件超过 32 MiB 上限');
    }
    return PickedMedia(
      bytes: bytes,
      filename: file.name.isEmpty ? 'attachment' : file.name,
      mimeType: sniffMime(bytes, file.name),
      path: file.path.isEmpty ? null : file.path,
    );
  }

  static Future<String?> pickSaveLocation(String suggestedName) async {
    final FileSaveLocation? location = await getSaveLocation(
      suggestedName: sanitizeFilename(suggestedName),
      confirmButtonText: '保存',
    );
    return location?.path;
  }

  static Future<void> openAttachment(
    Attachment attachment,
    Uint8List bytes, {
    Directory? directory,
    void Function()? requireAccess,
  }) async {
    final Directory cache = await getApplicationCacheDirectory();
    final String separator = Platform.pathSeparator;
    final Directory root =
        directory ?? Directory('${cache.path}${separator}chat-attachments');
    final FileSystemEntityType rootType = await FileSystemEntity.type(
      root.path,
      followLinks: false,
    );
    if (rootType == FileSystemEntityType.notFound) {
      await root.create(recursive: true);
    } else if (rootType != FileSystemEntityType.directory) {
      throw FileSystemException('Invalid attachment cache', root.path);
    }
    await _pruneAttachmentCopies(root, 'open-');
    await _pruneAttachmentCopies(
      Directory('${cache.path}${separator}chat-pdf'),
      'pdf-',
    );
    requireAccess?.call();
    final Directory copy = await root.createTemp('open-');
    try {
      String filename = attachment.filename;
      if (attachment.isPdf && !filename.toLowerCase().endsWith('.pdf')) {
        filename = '$filename.pdf';
      }
      final String stagedName = _stagedAttachmentName(filename);
      final File file = File('${copy.path}$separator$stagedName');
      await file.writeAsBytes(bytes, flush: true);
      requireAccess?.call();
      if (defaultTargetPlatform == TargetPlatform.android) {
        await _attachmentChannel.invokeMethod<void>('openAttachment', {
          'path': file.path,
          'mimeType': attachment.mimeType,
        });
      } else {
        await openLocalPath(file.path);
      }
    } catch (_) {
      await _deleteAttachmentCopy(copy);
      rethrow;
    }
  }

  static String _stagedAttachmentName(String original) {
    String name = original.replaceAll(RegExp(r'[\x00-\x1F\x7F/\\]'), '_');
    if (Platform.isWindows) {
      name = name
          .replaceAll(RegExp(r'[<>:"|?*]'), '_')
          .replaceFirst(RegExp(r'[. ]+$'), '');
      if (RegExp(
        r'^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³]|CONIN\$|CONOUT\$)( *\.|$)',
        caseSensitive: false,
      ).hasMatch(name)) {
        name = '_$name';
      }
    }
    if (name.trim().isEmpty || name == '.' || name == '..') {
      return 'attachment';
    }
    // Keep the extension when trimming a filename to a filesystem component.
    if (utf8.encode(name).length <= 255) {
      return name;
    }
    final String extension =
        RegExp(r'\.[A-Za-z0-9_-]{1,32}$').stringMatch(name) ?? '';
    final StringBuffer stem = StringBuffer();
    int remainingBytes = 255 - extension.length;
    for (final int rune in name.runes) {
      final String character = String.fromCharCode(rune);
      remainingBytes -= utf8.encode(character).length;
      if (remainingBytes < 0) {
        break;
      }
      stem.write(character);
    }
    return '$stem$extension';
  }

  static Future<void> _pruneAttachmentCopies(
    Directory root,
    String prefix,
  ) async {
    // The reader can open the file after hand-off. Keep recent copies available
    // and remove expired copies on the next attachment open.
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    final DateTime cutoff = DateTime.now().subtract(const Duration(days: 1));
    final String pathPrefix = '${root.path}${Platform.pathSeparator}$prefix';
    await for (final FileSystemEntity entity in root.list(followLinks: false)) {
      if (entity is! Directory || !entity.path.startsWith(pathPrefix)) {
        continue;
      }
      try {
        FileSystemEntity staged = entity;
        await for (final entry in entity.list(followLinks: false)) {
          if (entry is File) {
            staged = entry;
            break;
          }
        }
        if ((await staged.stat()).modified.isBefore(cutoff)) {
          await _deleteAttachmentCopy(entity);
        }
      } on FileSystemException {
        // Another open may already have pruned this copy.
      }
    }
  }

  static Future<void> _deleteAttachmentCopy(Directory copy) async {
    try {
      await copy.delete(recursive: true);
    } on FileSystemException {
      // A reader can still hold the copy open. A later cleanup can retry.
    }
  }

  /// Extracts a real video frame. A path is used directly; bytes-only sources
  /// (clipboard, content URI, URL) are staged in a private temp file that is
  /// always removed. Null means no cover and the send must not proceed.
  static Future<ResolvedMedia?> extractVideoCover({
    String? path,
    required Uint8List bytes,
    required String filename,
  }) async {
    Directory? temporaryDirectory;
    String? source = path;
    try {
      if (source == null || source.isEmpty || !await File(source).exists()) {
        temporaryDirectory = await Directory.systemTemp.createTemp(
          'bb-video-cover-',
        );
        final File staged = File(
          '${temporaryDirectory.path}${Platform.pathSeparator}'
          'source.${extensionForMime(sniffMime(bytes, filename))}',
        );
        await staged.writeAsBytes(bytes, flush: true);
        source = staged.path;
      }
      if (!kIsWeb && Platform.isAndroid) {
        try {
          final Uint8List? thumbnail = await _videoCoverChannel
              .invokeMethod<Uint8List>('extractVideoCover', <String, Object?>{
                'path': source,
              });
          if (thumbnail == null || thumbnail.isEmpty) {
            return null;
          }
          return ResolvedMedia(
            bytes: thumbnail,
            filename: '${_stem(filename)}-cover.png',
            mimeType: 'image/png',
          );
        } on PlatformException {
          return null;
        } on MissingPluginException {
          return null;
        }
      }
      return await FfmpegVideoCoverExtractor().extract(
        path: source,
        filename: filename,
      );
    } finally {
      if (temporaryDirectory != null) {
        try {
          await temporaryDirectory.delete(recursive: true);
        } on FileSystemException {
          // Best-effort cleanup; the media bytes are never uploaded from here.
        }
      }
    }
  }

  static String _stem(String name) {
    final int dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  static String extensionForMime(String mime) {
    return switch (mime) {
      'image/png' => 'png',
      'image/jpeg' => 'jpg',
      'image/webp' => 'webp',
      'video/mp4' => 'mp4',
      'video/webm' => 'webm',
      _ => 'bin',
    };
  }

  static Future<void> openUrl(Uri uri) async {
    if (Platform.isWindows) {
      await Process.start('cmd', <String>['/c', 'start', '', uri.toString()]);
      return;
    }
    if (Platform.isMacOS) {
      await Process.start('open', <String>[uri.toString()]);
      return;
    }
    await Process.start('xdg-open', <String>[uri.toString()]);
  }

  static Future<void> openLocalPath(String path) async {
    if (Platform.isWindows) {
      // The Windows launcher passes the file URI directly to ShellExecuteW.
      if (!await launchUrl(
        File(path).uri,
        mode: LaunchMode.externalApplication,
      )) {
        throw PlatformException(code: _noAttachmentHandler);
      }
      return;
    }
    final Process launcher = await Process.start(
      Platform.isMacOS ? 'open' : 'xdg-open',
      <String>[path],
    );
    unawaited(launcher.stdout.drain<void>());
    unawaited(launcher.stderr.drain<void>());
    if (await launcher.exitCode != 0) {
      throw PlatformException(code: _noAttachmentHandler);
    }
  }
}
