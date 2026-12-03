part of 'chat_service.dart';

/// One visible media occurrence, fenced to the auth and membership that
/// supplied its parent message. Shared by the transcript and photo viewer.
class ChatMediaAccess {
  ChatMediaAccess({
    required this.chat,
    required this.mediaId,
    this.conversation,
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
        (identity != null && !chat.session.isCurrent(identity)) ||
        chat._mediaDenied(identity, _denialScope) ||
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

  void _requireAccess() {
    if (invalidated) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '无权访问该媒体',
      );
    }
  }

  Future<T> read<T>(Future<T> Function() operation) async {
    _requireAccess();
    try {
      final value = await operation();
      _requireAccess();
      return value;
    } on AuthFailure catch (failure) {
      if (failure.deniesAccess && !invalidated) {
        _denied = true;
        final identity = _identity;
        if (identity != null) chat._denyMedia(identity, _denialScope);
        final key = diskKey;
        if (key != null) await _disk?.delete(key);
      }
      rethrow;
    }
  }

  Future<Uint8List?> readCachedOriginal() async {
    if (invalidated) return null;
    final key = diskKey;
    if (key == null) return null;
    final bytes = await _disk?.read(key);
    return invalidated ? null : bytes;
  }

  Future<void> storeOriginal(Uint8List bytes) async {
    _requireAccess();
    final key = diskKey;
    if (key != null) await _disk?.write(key, bytes);
    _requireAccess();
  }

  Future<Uint8List> loadListPreview() => read(
    () async =>
        await readCachedOriginal() ?? await chat.loadListPreview(mediaId),
  );
}
