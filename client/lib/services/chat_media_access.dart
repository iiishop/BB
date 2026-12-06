part of 'chat_service.dart';

/// One visible media occurrence, fenced to the auth and membership that
/// supplied its parent message. Shared by the transcript and photo viewer.
class ChatMediaAccess {
  ChatMediaAccess({
    required this.chat,
    required this.mediaId,
    this.conversation,
    this.messageId,
    MediaDiskCache? disk,
    ConversationAccessController? access,
    this.expectedAccount,
  }) : _identity = chat.session.identity,
       _disk = disk ?? chat.mediaDisk,
       _access =
           access ??
           (conversation?.isGroup == true
               ? chat.sharedConversations.access
               : null) {
    final viewer = _identity?.account;
    final id = conversation?.id;
    if (viewer != null && id != null) {
      _epoch = _access?.epochFor(viewer, id) ?? 0;
      _access?.registerMedia(viewer, id, mediaId);
    }
  }

  final ChatService chat;
  final String mediaId;
  final ConversationRef? conversation;
  final String? messageId;
  final AuthIdentity? _identity;
  final String? expectedAccount;
  final MediaDiskCache? _disk;
  final ConversationAccessController? _access;
  int _epoch = 0;
  bool _denied = false;
  (String?, int, String) get _denialScope =>
      (conversation?.id, _epoch, mediaId);

  bool get invalidated {
    final identity = _identity;
    final viewer = identity?.account;
    final id = conversation?.id;
    return _denied ||
        (expectedAccount != null &&
            expectedAccount!.isNotEmpty &&
            viewer != expectedAccount) ||
        (identity != null && !chat.session.isCurrent(identity)) ||
        chat._mediaDenied(identity, _denialScope) ||
        (id != null && chat._deletedMediaMessages.contains((id, messageId))) ||
        (viewer != null &&
            id != null &&
            (_access?.isStale(viewer, id, _epoch) ?? false));
  }

  MediaCacheKey? get diskKey {
    final viewer = _identity?.account;
    if (expectedAccount != null && expectedAccount != viewer) return null;
    final scope = PrivateCacheScope.of(chat.api.baseUri, viewer);
    final id = conversation?.id;
    if (scope == null || id == null || id.isEmpty) return null;
    return scope.key(chatOriginalCategory(id), mediaId);
  }

  void addListener(void Function() listener) {
    chat.session.addIdentityListener(listener);
    _access?.addListener(listener);
    chat._mediaDenialListeners.add(listener);
  }

  void removeListener(void Function() listener) {
    chat.session.removeIdentityListener(listener);
    _access?.removeListener(listener);
    chat._mediaDenialListeners.remove(listener);
  }

  void requireAccess() {
    if (invalidated) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '无权访问该媒体',
      );
    }
  }

  Future<T> read<T>(Future<T> Function() operation) async {
    requireAccess();
    try {
      final value = await operation();
      requireAccess();
      return value;
    } on AuthFailure catch (failure) {
      if (failure.deniesAccess && !invalidated) {
        _denied = true;
        final identity = _identity;
        if (identity != null) chat._denyMedia(identity, _denialScope);
        final key = diskKey;
        if (key != null && identity != null) {
          await Future.wait([
            if (_disk != null) _disk.delete(key),
            chat.downloads.clearConversationDownloads(
              key.scope,
              identity.account,
              conversation!.id,
              {mediaId},
              onlyMedia: true,
            ),
            chat.clearOpenedAttachments(
              identity.account,
              conversationId: conversation?.id,
              mediaId: mediaId,
            ),
          ]);
        }
      }
      rethrow;
    }
  }

  String? get _memoryKey {
    final key = diskKey;
    final identity = _identity;
    if (key == null || identity == null) return null;
    return chat._mediaCacheKey(
      identity.account,
      mediaId,
      'original',
      conversation!.id,
    );
  }

  Future<Directory?> stagingDirectory() {
    requireAccess();
    if (diskKey == null) return Future.value();
    return chat._attachmentDirectory(
      _identity?.account,
      conversationId: conversation?.id,
      mediaId: mediaId,
    );
  }

  Attachment? get cachedMetadata {
    final identity = _identity;
    if (identity == null || invalidated) return null;
    return chat._mediaMetadata[chat._mediaCacheKey(
      identity.account,
      mediaId,
      'metadata',
    )];
  }

  Future<Uint8List?> readCachedOriginal() async {
    if (invalidated) return null;
    final memory = chat._mediaCache[_memoryKey];
    if (memory != null && memory.isNotEmpty) return memory;
    final key = diskKey;
    if (key == null) return null;
    final bytes = await _disk?.read(key);
    return invalidated || bytes == null || bytes.isEmpty ? null : bytes;
  }

  /// Checks the scoped stores used by explicit reads and exports. The
  /// transcript preview keeps its own bounded memory/disk lookup.
  Future<Uint8List?> readLocalOriginal() async {
    final cached = await readCachedOriginal();
    if (invalidated) return null;
    if (cached != null) return cached;
    final identity = _identity;
    final ref = conversation;
    if (identity == null || ref == null || diskKey == null) return null;
    final original = await chat.downloads.readOriginalDownload(
      identity,
      ref,
      mediaId,
    );
    return invalidated ? null : original;
  }

  Future<Uint8List> loadOriginal({
    void Function(int received, int? total)? onProgress,
  }) => read(() async {
    final cached = await readLocalOriginal();
    requireAccess();
    if (cached != null) return cached;
    final media = await chat.fetchOriginalMedia(
      mediaId,
      onProgress: onProgress == null
          ? null
          : (received, total) {
              if (!invalidated) onProgress(received, total);
            },
    );
    requireAccess();
    if (media.bytes.isEmpty) throw upstreamMalformed;
    final key = diskKey;
    if (key != null) await _disk?.write(key, media.bytes);
    requireAccess();
    final memoryKey = _memoryKey;
    if (memoryKey != null) {
      ChatService._rememberMedia(
        chat._mediaCache,
        memoryKey,
        media.bytes,
        ChatService._maxCachedMediaEntries,
        ChatService._maxCachedMediaBytes,
      );
    }
    return media.bytes;
  });

  Future<Uint8List> loadListPreview({bool thumbnailOnly = false}) =>
      read(() async {
        final cached = await readCachedOriginal();
        requireAccess();
        if (cached != null) return cached;
        if (thumbnailOnly) {
          final preview = await chat.loadMediaPreview(
            mediaId,
            thumbnail: true,
            conversationId: conversation?.id,
          );
          return preview.bytes;
        }
        return chat.loadListPreview(mediaId, conversationId: conversation?.id);
      });
}
