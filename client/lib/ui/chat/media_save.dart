/// Platform-specific storage for chat media and attachments.
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../models/auth_models.dart';
import '../../models/chat_media.dart';
import '../../models/chat_models.dart';
import '../../services/chat_service.dart';
import '../../services/conversation_access.dart';
import '../../services/media_source.dart';
import 'media_actions.dart';

/// Location reported by the platform after a successful gallery insert.
class GallerySaveOutcome {
  const GallerySaveOutcome({required this.location});

  /// Human-readable album path, e.g. `Pictures/BB/bb_20261114_101500_photo.jpg`.
  final String location;
}

/// A platform gallery (Android MediaStore, iOS Photos).
abstract interface class GallerySaver {
  bool get isSupported;

  Future<GallerySaveOutcome> save({
    required String path,
    required String filename,
    required String mimeType,
    required bool isVideo,
  });
}

/// Method-channel implementation. Native code owns permissions, MediaStore
/// insertion, naming and rollback; Dart never writes to a gallery path.
class PlatformGallerySaver implements GallerySaver {
  const PlatformGallerySaver();

  static const MethodChannel channel = MethodChannel('bb/media_gallery');

  @override
  bool get isSupported => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  @override
  Future<GallerySaveOutcome> save({
    required String path,
    required String filename,
    required String mimeType,
    required bool isVideo,
  }) async {
    final String method = Platform.isIOS ? 'saveToPhotos' : 'saveToGallery';
    try {
      final String? location = await channel.invokeMethod<String>(method, {
        'path': path,
        'filename': filename,
        'mime_type': mimeType,
        'is_video': isVideo,
      });
      if (location == null || location.trim().isEmpty) {
        throw PlatformException(code: 'save_failed', message: '相册没有返回保存位置');
      }
      return GallerySaveOutcome(location: location);
    } on MissingPluginException {
      throw PlatformException(code: 'unsupported', message: '当前构建未包含相册保存');
    }
  }
}

enum MediaSaveStatus { saved, cancelled, failed }

class MediaSaveResult {
  const MediaSaveResult({
    required this.status,
    this.message = '',
    this.contentUri,
  });

  final MediaSaveStatus status;
  final String message;
  final Uri? contentUri;
}

typedef SaveLocationPicker = Future<String?> Function(String suggestedName);

/// Bytes already written to a private staging file plus its cleanup handle.
class GalleryStagedFile {
  const GalleryStagedFile({required this.path, required this.cleanup});

  final String path;
  final Future<void> Function() cleanup;
}

typedef GalleryFileStager = Future<GalleryStagedFile> Function(
  Uint8List bytes,
  String filename,
);

/// Chooses gallery versus save-dialog and reports where the file landed.
class MediaSaveService {
  MediaSaveService({
    required this.chat,
    this.gallery = const PlatformGallerySaver(),
    SaveLocationPicker? pickSaveLocation,
    GalleryFileStager? stageGalleryFile,
    bool? useAndroidAttachmentStorage,
  }) : _pickSaveLocation = pickSaveLocation ?? MediaActions.pickSaveLocation,
       _stageGalleryFile = stageGalleryFile ?? _stageInSystemTemp,
       usesAndroidAttachmentStorage =
           useAndroidAttachmentStorage ?? (!kIsWeb && Platform.isAndroid);

  final ChatService chat;
  final GallerySaver gallery;
  final bool usesAndroidAttachmentStorage;
  final SaveLocationPicker _pickSaveLocation;
  final GalleryFileStager _stageGalleryFile;

  Future<MediaSaveResult> saveAndroidAttachment(
    Attachment attachment, {
    required bool chooseLocation,
    ChatMediaAccess? access,
  }) async {
    try {
      final String filename = sanitizeFilename(attachment.filename);
      final original =
          access ?? ChatMediaAccess(chat: chat, mediaId: attachment.mediaId);
      final bytes = await original.loadOriginal();
      final GalleryStagedFile staged = await _stageGalleryFile(bytes, filename);
      try {
        original.requireAccess();
        final Map<String, String>? saved = await PlatformGallerySaver.channel
            .invokeMapMethod<String, String>(
              chooseLocation ? 'saveAttachmentAs' : 'downloadAttachment',
              <String, Object>{
                'path': staged.path,
                'filename': filename,
                'mime_type': attachment.mimeType,
                'kind': attachment.kind.wire,
              },
            );
        if (chooseLocation && saved == null) {
          return const MediaSaveResult(status: MediaSaveStatus.cancelled);
        }
        final String? location = saved?['location'];
        final String? uri = saved?['uri'];
        final Uri? contentUri = uri == null ? null : Uri.tryParse(uri);
        if (location == null ||
            location.isEmpty ||
            (!chooseLocation && contentUri?.scheme != 'content')) {
          throw PlatformException(code: 'save_failed');
        }
        return MediaSaveResult(
          status: MediaSaveStatus.saved,
          message: chooseLocation ? '已保存到所选位置：$location' : '已保存到 $location',
          contentUri: chooseLocation ? null : contentUri,
        );
      } finally {
        await staged.cleanup();
      }
    } on AuthFailure catch (failure) {
      return MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: failure.message,
      );
    } on PlatformException catch (error) {
      return MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: switch (error.code) {
          'permission_denied' => '保存失败：没有目标位置的写入权限',
          'file_missing' => '保存失败：下载文件已不存在',
          'storage_full' => '保存失败：目标存储空间不足',
          'path_not_writable' => '保存失败：无法写入目标位置',
          'picker_unavailable' => '保存失败：系统保存选择器不可用',
          'busy' => '有一个保存操作正在进行，请先完成或取消',
          'save_failed' => '保存失败：系统未返回保存结果',
          _ => '保存失败，请重试',
        },
      );
    } on MissingPluginException {
      return const MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: '保存失败：系统保存功能不可用',
      );
    } on FileSystemException catch (error) {
      return MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: switch (error.osError?.errorCode) {
          28 || 122 => '保存失败：本机存储空间不足，无法暂存附件',
          1 || 13 => '保存失败：没有本机附件暂存权限',
          _ => '保存失败：无法暂存附件',
        },
      );
    } catch (_) {
      return const MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: '保存失败，请重试',
      );
    }
  }

  Future<String?> openAndroidAttachment(Uri uri, String mimeType) async {
    try {
      await PlatformGallerySaver.channel.invokeMethod<void>(
        'openAttachment',
        <String, String>{'uri': uri.toString(), 'mime_type': mimeType},
      );
      return null;
    } on PlatformException catch (error) {
      return error.code == 'no_viewer' ? '没有可打开此文件的应用' : '无法打开已保存的文件';
    } on MissingPluginException {
      return '无法打开已保存的文件';
    }
  }

  Future<MediaSaveResult> save(
    ChatMediaItem item, {
    ConversationRef? conversation,
    ConversationAccessController? accessController,
    void Function(int received, int? total)? onProgress,
  }) async {
    try {
      final access = ChatMediaAccess(
        chat: chat,
        mediaId: item.mediaId,
        messageId: item.message.id,
        conversation:
            conversation ?? item.conversation ?? item.message.conversation,
        access: accessController,
      );
      final _ResolvedSaveMedia resolved = await _resolve(item, access);
      if (gallery.isSupported) {
        return await _saveToGallery(access, resolved, onProgress);
      }
      final String? target = await _pickSaveLocation(resolved.filename);
      if (target == null || target.trim().isEmpty) {
        return const MediaSaveResult(status: MediaSaveStatus.cancelled);
      }
      final String saved = await chat.saveAs(
        mediaId: item.mediaId,
        targetPath: target,
        access: access,
      );
      return MediaSaveResult(
        status: MediaSaveStatus.saved,
        message: '已保存到 $saved',
      );
    } on AuthFailure catch (failure) {
      return MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: failure.message,
      );
    } on PlatformException catch (error) {
      if (error.code == 'cancelled') {
        return const MediaSaveResult(status: MediaSaveStatus.cancelled);
      }
      return MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: _platformMessage(error),
      );
    } on FileSystemException {
      return const MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: '保存失败：无法写入目标位置',
      );
    } catch (_) {
      return const MediaSaveResult(
        status: MediaSaveStatus.failed,
        message: '保存失败，请重试',
      );
    }
  }

  Future<MediaSaveResult> _saveToGallery(
    ChatMediaAccess access,
    _ResolvedSaveMedia resolved,
    void Function(int received, int? total)? onProgress,
  ) async {
    final bytes = await access.loadOriginal(onProgress: onProgress);
    final GalleryStagedFile staged = await _stageGalleryFile(
      bytes,
      resolved.filename,
    );
    try {
      access.requireAccess();
      final GallerySaveOutcome outcome = await gallery.save(
        path: staged.path,
        filename: resolved.filename,
        mimeType: resolved.mimeType,
        isVideo: resolved.isVideo,
      );
      return MediaSaveResult(
        status: MediaSaveStatus.saved,
        message: '已保存到相册 ${outcome.location}',
      );
    } finally {
      await staged.cleanup();
    }
  }

  /// A private temp file outside the media caches.
  static Future<GalleryStagedFile> _stageInSystemTemp(
    Uint8List bytes,
    String filename,
  ) async {
    final Directory directory = await Directory.systemTemp.createTemp(
      'bb-gallery-',
    );
    final File staged = File(
      '${directory.path}${Platform.pathSeparator}'
      '${sanitizeFilename(filename)}',
    );
    Future<void> cleanup() async {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // Best effort in the system temp directory.
      }
    }

    try {
      await staged.writeAsBytes(bytes, flush: true);
    } on FileSystemException {
      await cleanup();
      rethrow;
    }
    return GalleryStagedFile(path: staged.path, cleanup: cleanup);
  }

  Future<_ResolvedSaveMedia> _resolve(
    ChatMediaItem item,
    ChatMediaAccess access,
  ) async {
    String? filename = item.filename;
    String? mimeType = item.mimeType;
    access.requireAccess();
    if (filename == null || mimeType == null) {
      final cachedMetadata = access.cachedMetadata;
      filename ??= cachedMetadata?.filename;
      mimeType ??= cachedMetadata?.mimeType;
    }
    if (filename == null || mimeType == null) {
      final bytes = await access.readCachedOriginal();
      if (bytes != null) {
        filename ??= item.mediaId;
        mimeType ??= sniffMime(bytes);
      } else {
        final metadata = await access.read(
          () => chat.loadMediaMetadata(item.mediaId),
        );
        filename ??= metadata.filename;
        mimeType ??= metadata.mimeType;
      }
    }
    access.requireAccess();
    final bool isVideo = item.isVideo;
    final String resolvedMime = mimeType;
    final String resolvedFilename = filename;
    final String safe = sanitizeFilename(resolvedFilename);
    final String withExtension = safe.contains('.')
        ? safe
        : '$safe.${_extensionForMime(resolvedMime)}';
    return _ResolvedSaveMedia(
      filename: withExtension,
      mimeType: resolvedMime,
      isVideo: isVideo,
    );
  }

  static String _platformMessage(PlatformException error) {
    return switch (error.code) {
      'permission_denied' => '保存失败：没有相册写入权限',
      'cancelled' => '已取消保存',
      'unsupported' => '当前平台暂不支持保存到相册',
      'file_missing' => '保存失败：下载文件已不存在',
      'storage_full' => '保存失败：目标存储空间不足',
      'path_not_writable' => '保存失败：无法写入目标位置',
      _ => '保存失败，请重试',
    };
  }
}

class _ResolvedSaveMedia {
  const _ResolvedSaveMedia({
    required this.filename,
    required this.mimeType,
    required this.isVideo,
  });

  final String filename;
  final String mimeType;
  final bool isVideo;
}

String _extensionForMime(String mime) {
  return switch (mime) {
    'image/png' => 'png',
    'image/jpeg' => 'jpg',
    'image/webp' => 'webp',
    'image/gif' => 'gif',
    'video/mp4' => 'mp4',
    'video/webm' => 'webm',
    _ => 'bin',
  };
}
