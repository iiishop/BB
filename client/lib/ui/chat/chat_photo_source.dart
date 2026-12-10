/// Adapts chat media to the shared photo contract.
///
/// Handles:
/// * the DEA-471 rule — an image over 100 KiB shows a bounded thumbnail until a
///   human asks for the original;
/// * disk originals scoped to the authenticated viewer and conversation;
/// * immediate invalidation and disk eviction when group membership is revoked,
///   a group is dissolved, or the server rejects media access (403/404).
library;

import 'package:flutter/foundation.dart';

import '../../config/media_policy.dart';
import '../../models/chat_media.dart';
import '../../models/chat_models.dart';
import '../../services/chat_service.dart';
import '../../services/conversation_access.dart';
import '../../services/media_disk_cache.dart';
import '../../services/private_cache_scope.dart';
import '../media/photo_source.dart';
import '../media/photo_transition.dart';

class ChatPhotoSource implements PhotoSource {
  ChatPhotoSource({
    required this.item,
    required this.chat,
    this.heldBytes,
    this._openingThumbnail,
    MediaDiskCache? disk,
    String? account,
    ConversationRef? conversation,
    ConversationAccessController? access,
  }) : _scope = ChatMediaAccess(
         chat: chat,
         mediaId: item.mediaId,
         conversation:
             conversation ?? item.conversation ?? item.message.conversation,
         messageId: item.message.id,
         disk: disk,
         expectedAccount: account,
         access: access,
       ),
       _size = item.byteSize {
    _scope.addListener(_handleAccessChanged);
  }

  final ChatMediaItem item;
  final ChatService chat;
  final Uint8List? heldBytes;
  final PhotoThumbnail? _openingThumbnail;

  PhotoThumbnail? get openingThumbnail =>
      invalidated ? null : _openingThumbnail;
  final ChatMediaAccess _scope;
  final _SourceNotifier _changes = _SourceNotifier();
  int? _size;

  void _handleAccessChanged() {
    if (invalidated) _changes.notify();
  }

  void dispose() {
    _scope.removeListener(_handleAccessChanged);
    _changes.dispose();
  }

  @override
  int? get byteSize => _size;

  @override
  Uint8List? get heldOriginal => invalidated ? null : heldBytes;

  @override
  Listenable get changes => _changes;

  MediaCacheKey? get diskKey => _scope.diskKey;

  @override
  bool get invalidated => _scope.invalidated;

  @override
  Future<Uint8List?> readCachedOriginal() => _scope.readCachedOriginal();

  @override
  Future<PhotoPreview> loadPreview() => _scope.read(() async {
    final size = _size ??= (await chat.loadMediaMetadata(item.mediaId))
        .byteSize;
    _scope.requireAccess();
    final MediaPreview preview = await chat.loadMediaPreview(
      item.mediaId,
      thumbnail: mediaNeedsExplicitOriginal(size),
      conversationId: _scope.conversation?.id,
    );
    return PhotoPreview(
      bytes: preview.bytes,
      isDerivative: preview.isDerivative,
    );
  });

  @override
  Future<Uint8List> loadOriginal({PhotoProgress? onProgress}) async {
    final bytes = await _scope.loadOriginal(onProgress: onProgress);
    _size = bytes.length;
    return bytes;
  }
}

class _SourceNotifier extends ChangeNotifier {
  void notify() => notifyListeners();
}
