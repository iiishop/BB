/// Adapts chat media to the shared photo contract.
///
/// Handles:
/// * the DEA-471 rule — an image over 100 KiB shows a bounded thumbnail until a
///   human asks for the original;
/// * disk originals scoped to the authenticated viewer and conversation;
/// * immediate invalidation and disk eviction when group membership is revoked,
///   a group is dissolved, or the server rejects media access (403/404).
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../config/media_policy.dart';
import '../../models/auth_models.dart';
import '../../models/chat_media.dart';
import '../../models/chat_models.dart';
import '../../services/auth_session.dart';
import '../../services/chat_api_client.dart';
import '../../services/chat_service.dart';
import '../../services/client_identity.dart';
import '../../services/conversation_access.dart';
import '../../services/media_disk_cache.dart';
import '../../services/private_cache_scope.dart';
import '../media/photo_source.dart';

class ChatPhotoSource implements PhotoSource {
  ChatPhotoSource({
    required this.item,
    required this.chat,
    this.heldBytes,
    this.disk,
    this.account,
    ConversationRef? conversation,
    this.access,
    this.onAccessInvalidated,
  }) : conversation =
           conversation ?? item.conversation ?? item.message.conversation,
       _identity = chat.session.identity,
       _size = item.byteSize {
    final String? acct = _effectiveAccount;
    final ConversationRef? conv = this.conversation;
    if (access != null && acct != null && conv != null) {
      _capturedEpoch = access!.epochFor(acct, conv.id);
      access!.registerMedia(acct, conv.id, item.mediaId);
      _accessListener = _handleAccessChanged;
      access!.addListener(_accessListener!);
    }
  }

  final ChatMediaItem item;
  final ChatService chat;
  final AuthIdentity? _identity;

  /// Bytes this account already holds for a picture it just sent, which skip
  /// both the network and the preview step.
  final Uint8List? heldBytes;

  /// Shared disk cache. Null in widget tests (there is no platform cache
  /// directory there), which simply means every open re-downloads.
  final MediaDiskCache? disk;

  /// Optional account + conversation + access registry for group revocation.
  final String? account;
  final ConversationRef? conversation;
  final ConversationAccessController? access;
  final VoidCallback? onAccessInvalidated;

  final _SourceNotifier _changes = _SourceNotifier();
  int? _size;
  int _capturedEpoch = 0;
  bool _locallyInvalidated = false;
  void Function()? _accessListener;

  String? get _effectiveAccount {
    final viewer = _identity?.account;
    return account == null || account == viewer ? viewer : null;
  }

  MediaCacheKey? get diskKey {
    final scope = PrivateCacheScope.of(chat.api.baseUri, _effectiveAccount);
    final conv = conversation;
    if (scope == null || conv == null || conv.id.trim().isEmpty) return null;
    return scope.key(chatOriginalCategory(conv.id), item.mediaId);
  }

  void _handleAccessChanged() {
    if (invalidated) {
      unawaited(_purgeDiskQuietly());
      _changes.notify();
    }
  }

  Future<void> _purgeDisk() async {
    final MediaDiskCache? store = disk;
    final key = diskKey;
    if (store != null && key != null) {
      await store.delete(key);
    }
  }

  Future<void> _purgeDiskQuietly() async {
    try {
      await _purgeDisk();
    } catch (error) {
      debugPrint('[media-cache] 删除失败：${error.runtimeType}');
    }
  }

  void _invalidateLocally() {
    if (!_locallyInvalidated) {
      _locallyInvalidated = true;
      unawaited(_purgeDiskQuietly());
      onAccessInvalidated?.call();
      _changes.notify();
    }
  }

  void dispose() {
    final void Function()? listener = _accessListener;
    if (listener != null) {
      access?.removeListener(listener);
      _accessListener = null;
    }
    _changes.dispose();
  }

  @override
  int? get byteSize => _size;

  @override
  Uint8List? get heldOriginal => invalidated ? null : heldBytes;

  @override
  Listenable? get changes => _changes;

  @override
  bool get invalidated {
    if (_locallyInvalidated ||
        (_identity != null && !chat.session.isCurrent(_identity))) {
      return true;
    }
    final String? acct = _effectiveAccount;
    final ConversationRef? conv = conversation;
    if (access != null && acct != null && conv != null) {
      return access!.isStale(acct, conv.id, _capturedEpoch);
    }
    return false;
  }

  @override
  Future<Uint8List?> readCachedOriginal() async {
    if (invalidated) {
      return null;
    }
    final MediaDiskCache? store = disk;
    final key = diskKey;
    if (store == null || key == null) return null;
    final bytes = await store.read(key);
    return invalidated ? null : bytes;
  }

  @override
  Future<PhotoPreview> loadPreview() async {
    if (invalidated) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '无权访问该媒体',
      );
    }
    try {
      final int? size = await _resolveSize();
      final MediaPreview preview = await chat.loadMediaPreview(
        item.mediaId,
        thumbnail: size != null && mediaNeedsExplicitOriginal(size),
      );
      if (invalidated) {
        throw const AuthFailure(
          status: 403,
          code: 'forbidden',
          message: '无权访问该媒体',
        );
      }
      return PhotoPreview(
        bytes: preview.bytes,
        isDerivative: preview.isDerivative,
      );
    } on AuthFailure catch (failure) {
      if (failure.status == 403 || failure.status == 404) {
        _invalidateLocally();
      }
      rethrow;
    }
  }

  @override
  Future<Uint8List> loadOriginal({PhotoProgress? onProgress}) async {
    if (invalidated) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '无权访问该媒体',
      );
    }
    try {
      final MediaResponse media = await chat.fetchOriginalMedia(
        item.mediaId,
        onProgress: onProgress,
      );
      if (invalidated) {
        throw const AuthFailure(
          status: 403,
          code: 'forbidden',
          message: '无权访问该媒体',
        );
      }
      _size = media.bytes.length;
      final MediaDiskCache? store = disk;
      final key = diskKey;
      if (store != null && key != null) {
        await store.write(key, media.bytes);
        if (invalidated) throw staleIdentity;
      }
      return media.bytes;
    } on AuthFailure catch (failure) {
      if (failure.status == 403 || failure.status == 404) {
        _invalidateLocally();
      }
      rethrow;
    }
  }

  Future<int?> _resolveSize() async {
    final int? known = _size;
    if (known != null) {
      return known;
    }
    try {
      final Attachment metadata = await chat.loadMediaMetadata(item.mediaId);
      _size = metadata.byteSize;
      return _size;
    } on AuthFailure catch (failure) {
      if (failure.status == 403 || failure.status == 404) {
        _invalidateLocally();
        rethrow;
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}

class _SourceNotifier extends ChangeNotifier {
  void notify() => notifyListeners();
}
