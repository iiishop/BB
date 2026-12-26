import 'dart:convert';

import 'dart:typed_data';

import '../models/chat_models.dart';
import '../models/auth_models.dart';
import '../models/profile_models.dart';
import '../validation/profile_rules.dart';
import 'auth_service.dart';
import 'auth_session.dart';
import 'install_safety_gate.dart';
import 'avatar_cache.dart';
import 'avatar_reads.dart';
import 'avatar_source.dart';
import 'client_identity.dart';
import 'profile_api_client.dart';

/// The Profile surface shared by the Flutter UI and the local control API.
///
/// One implementation means the MCP tools and the panels exercise the same
/// validation, cache revalidation and server calls.
abstract class ProfileGateway {
  Future<Profile> loadProfile({String? account, AuthIdentity? captured});

  Future<Profile> loadDirectoryProfile(ChatUser user);
  Future<CoverImage> loadDirectoryCover(ChatUser user);

  /// Always revalidates with the server. Cached bytes are reused only on 304.
  /// `thumb: true` asks for the small derivative (lists, bubbles, rail).
  /// Profile detail keeps the original so the avatar is sharp at full size.
  Future<AvatarImage> loadAvatar({
    String? account,
    AuthIdentity? captured,
    bool thumb = false,
  });

  /// Always revalidates the display cover with the server. Cached bytes are
  /// reused on 304; the packaged default is returned by the server for accounts
  /// without an uploaded cover.
  Future<CoverImage> loadCover({String? account, AuthIdentity? captured});

  Future<CoverInfo> updateCoverFromPath(String path, {AuthIdentity? captured});

  Future<CoverInfo> updateCoverFromBytes(
    Uint8List bytes, {
    AuthIdentity? captured,
  });

  Future<CoverInfo> updateCoverFromUrl(String url, {AuthIdentity? captured});

  Future<CoverInfo> updateCoverFromBase64(
    String payload, {
    AuthIdentity? captured,
  });

  Future<AvatarInfo> updateAvatarFromPath(
    String path, {
    AuthIdentity? captured,
  });

  /// Uploads image bytes the platform already handed back, e.g. Android's
  /// document picker copy of a content URI that has no usable path. Validation
  /// and upload are the same chain as [updateAvatarFromPath].
  Future<AvatarInfo> updateAvatarFromBytes(
    Uint8List bytes, {
    AuthIdentity? captured,
  });

  Future<AvatarInfo> updateAvatarFromUrl(String url, {AuthIdentity? captured});

  Future<AvatarInfo> updateAvatarFromBase64(
    String payload, {
    AuthIdentity? captured,
  });

  Future<AvatarInfo> removeAvatar({AuthIdentity? captured});

  Future<Profile> saveProfile(ProfilePatch patch, {AuthIdentity? captured});

  Future<String> viewNickname({String? account, AuthIdentity? captured});

  Future<String?> viewSignature({String? account, AuthIdentity? captured});

  Future<String> updateNickname(String value, {AuthIdentity? captured});

  Future<String?> updateSignature(String? value, {AuthIdentity? captured});

  Future<void> logout();

  Future<void> heartbeat();
}

/// Default gateway: server HTTP + authenticated session + avatar cache.
class ProfileService implements ProfileGateway {
  ProfileService({
    required this.api,
    required this.auth,
    AvatarCacheStore? cache,
    AvatarCacheStore? coverCache,
    AvatarSourceReader? sources,
  }) : cache = cache ?? AvatarCache(),
       coverCache = coverCache ?? AvatarCache(),
       sources = sources ?? DefaultAvatarSourceReader();

  final ProfileApiClient api;
  final AuthService auth;
  final AvatarCacheStore cache;

  /// Separate store: the cover and the avatar are different bytes with their
  /// own versions, so they must never share a cache key.
  final AvatarCacheStore coverCache;
  final AvatarSourceReader sources;

  /// Last successful cover metadata per account. A 304 reuses the cached bytes,
  /// but the mime type and default flag are not part of the byte cache, so the
  /// gateway remembers them for the process (and refetches if it cannot).
  final Map<String, ({String mimeType, bool isDefault})> _coverMeta =
      <String, ({String mimeType, bool isDefault})>{};

  /// The request-scoped credential. When [captured] is supplied the caller's
  /// immutable identity/token is used, never the mutable current session.
  String _token(AuthIdentity? captured) {
    if (captured != null) {
      _ensureCurrent(captured);
      return captured.token;
    }
    final String? token = auth.session.tokenForRequest;
    if (token == null) {
      throw unauthenticated;
    }
    return token;
  }

  String _account(String? account, AuthIdentity? captured) {
    final String? normalized = normalizeAccount(account);
    if (normalized != null) {
      return normalized;
    }
    if (captured != null) {
      _ensureCurrent(captured);
      return captured.account;
    }
    final AuthUser? user = auth.session.user;
    if (user == null || !auth.session.hasToken) {
      throw unauthenticated;
    }
    return user.account;
  }

  void _ensureCurrent(AuthIdentity? captured) {
    if (captured != null && !auth.session.isCurrent(captured)) {
      throw staleIdentity;
    }
  }

  @override
  Future<Profile> loadProfile({String? account, AuthIdentity? captured}) async {
    final String token = _token(captured);
    final Profile profile = await api.fetchProfile(
      token: token,
      account: _account(account, captured),
    );
    _ensureCurrent(captured);
    if (profile.account == auth.session.user?.account &&
        profile.username != auth.session.user?.username) {
      await auth.rememberUser(
        AuthUser(account: profile.account, username: profile.username),
      );
    }
    return profile;
  }

  @override
  Future<Profile> loadDirectoryProfile(ChatUser user) async {
    final AuthIdentity? identity = auth.session.identity;
    if (identity == null) throw unauthenticated;
    return loadProjectedProfile(user.userId!, identity);
  }

  Future<Profile> loadProjectedProfile(
    String userId,
    AuthIdentity identity,
  ) async {
    final Profile profile = await api.fetchDirectoryProfile(
      token: identity.token,
      userId: userId,
    );
    _ensureCurrent(identity);
    return profile;
  }

  late final _avatarReads = AvatarReads(auth.session, cache);

  String _directoryAvatarKey(ChatUser user) =>
      'directory-${base64Url.encode(utf8.encode(user.identityKey))}';

  Future<AvatarFetch> Function(String?) _avatarFetch(
    AuthIdentity identity,
    String account,
    bool thumb, {
    String? avatarUrl,
  }) =>
      (version) => api.fetchAvatar(
        token: identity.token,
        account: account,
        thumb: thumb,
        avatarUrl: avatarUrl,
        ifNoneMatch: version,
      );

  Future<Uint8List> loadDirectoryAvatar(ChatUser user) async {
    final identity = auth.session.identity;
    if (identity == null) throw unauthenticated;
    if (user.avatarUrl.isEmpty) return Uint8List(0);
    final image = await _avatarReads.load(
      key: _directoryAvatarKey(user),
      thumb: true,
      identity: identity,
      fetch: _avatarFetch(
        identity,
        user.account,
        true,
        avatarUrl: user.avatarUrl,
      ),
    );
    return image.bytes;
  }

  /// UI callers can paint a cached image while the conditional read runs.
  AvatarObservation observeAvatar({
    String? account,
    ChatUser? directoryUser,
    bool thumb = false,
    required AvatarChanged changed,
  }) {
    final identity = auth.session.identity;
    if (identity == null) {
      return AvatarObservation.fromFuture(
        () async => throw unauthenticated,
        changed,
      );
    }
    if (directoryUser?.avatarUrl.isEmpty == true) {
      return AvatarObservation.fromFuture(() async => Uint8List(0), changed);
    }
    final user = directoryUser;
    final target = _account(user?.account ?? account, identity);
    final small = user != null || thumb;
    return _avatarReads.observe(
      key: user == null ? target : _directoryAvatarKey(user),
      thumb: small,
      identity: identity,
      fetch: _avatarFetch(identity, target, small, avatarUrl: user?.avatarUrl),
      changed: changed,
    );
  }

  @override
  Future<AvatarImage> loadAvatar({
    String? account,
    AuthIdentity? captured,
    bool thumb = false,
  }) async {
    final identity = captured ?? auth.session.identity;
    if (identity == null) throw unauthenticated;
    final target = _account(account, identity);
    final image = await _avatarReads.load(
      key: target,
      thumb: thumb,
      identity: identity,
      fetch: _avatarFetch(identity, target, thumb),
    );
    return AvatarImage(
      account: target,
      bytes: image.bytes,
      version: image.version,
    );
  }

  static String projectedAvatarUrl(String userId) =>
      '/chat/app/users/${Uri.encodeComponent(userId)}/avatar';

  Future<AvatarImage> loadProjectedAvatar(
    String userId,
    String account,
    AuthIdentity identity,
  ) async {
    final image = await _avatarReads.load(
      key: 'directory-${base64Url.encode(utf8.encode(userId))}',
      thumb: false,
      identity: identity,
      fetch: _avatarFetch(
        identity,
        account,
        false,
        avatarUrl: projectedAvatarUrl(userId),
      ),
    );
    _ensureCurrent(identity);
    return AvatarImage(
      account: account,
      bytes: image.bytes,
      version: image.version,
    );
  }

  @override
  Future<CoverImage> loadCover({String? account, AuthIdentity? captured}) =>
      _loadCover(account: account, captured: captured);

  @override
  Future<CoverImage> loadDirectoryCover(ChatUser user) {
    final AuthIdentity? identity = auth.session.identity;
    if (identity == null) throw unauthenticated;
    return loadProjectedCover(user.userId!, user.account, identity);
  }

  Future<CoverImage> loadProjectedCover(
    String userId,
    String account,
    AuthIdentity identity,
  ) => _loadCover(account: account, captured: identity, userId: userId);

  Future<CoverImage> _loadCover({
    String? account,
    AuthIdentity? captured,
    String? userId,
  }) async {
    final String target = _account(account, captured);
    final String token = _token(captured);
    final String key = userId == null
        ? target
        : 'directory-${base64Url.encode(utf8.encode(userId))}';
    Future<CoverFetch> fetch(String? version) => userId == null
        ? api.fetchCover(token: token, account: target, ifNoneMatch: version)
        : api.fetchDirectoryCover(
            token: token,
            userId: userId,
            ifNoneMatch: version,
          );
    final CachedAvatar? cached = await coverCache.read(key);
    _ensureCurrent(captured);
    CoverFetch fetched = await fetch(cached?.version);
    _ensureCurrent(captured);
    if (fetched.notModified) {
      final ({String mimeType, bool isDefault})? meta = _coverMeta[key];
      if (cached == null || meta == null) {
        // A 304 without the bytes or without the response metadata cannot be
        // materialized correctly; ask once for the full response.
        fetched = await fetch(null);
        _ensureCurrent(captured);
      } else {
        return CoverImage(
          account: target,
          bytes: cached.bytes,
          version: cached.version,
          mimeType: meta.mimeType,
          isDefault: meta.isDefault,
        );
      }
    }
    if (fetched.bytes.isEmpty) {
      throw upstreamMalformed;
    }
    _ensureCurrent(captured);
    _coverMeta[key] = (
      mimeType: fetched.mimeType,
      isDefault: fetched.isDefault,
    );
    await coverCache.write(key, fetched.bytes, fetched.version);
    return CoverImage(
      account: target,
      bytes: fetched.bytes,
      version: fetched.version,
      mimeType: fetched.mimeType,
      isDefault: fetched.isDefault,
    );
  }

  @override
  Future<CoverInfo> updateCoverFromPath(
    String path, {
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(
    () => _updateCoverFromPath(path, captured: captured),
  );

  Future<CoverInfo> _updateCoverFromPath(
    String path, {
    AuthIdentity? captured,
  }) async {
    final Uint8List bytes = await sources.readPath(
      path,
      maxBytes: ProfileApiClient.maxCoverUploadBytes,
    );
    return _uploadCover(bytes, captured);
  }

  @override
  Future<CoverInfo> updateCoverFromBytes(
    Uint8List bytes, {
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(() => _uploadCover(bytes, captured));

  @override
  Future<CoverInfo> updateCoverFromUrl(String url, {AuthIdentity? captured}) =>
      InstallSafetyGate.instance.protect(
        () => _updateCoverFromUrl(url, captured: captured),
      );

  Future<CoverInfo> _updateCoverFromUrl(
    String url, {
    AuthIdentity? captured,
  }) async {
    final Uint8List bytes = await sources.readUrl(
      url,
      maxBytes: ProfileApiClient.maxCoverUploadBytes,
    );
    return _uploadCover(bytes, captured);
  }

  @override
  Future<CoverInfo> updateCoverFromBase64(
    String payload, {
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(
    () => _updateCoverFromBase64(payload, captured: captured),
  );

  Future<CoverInfo> _updateCoverFromBase64(
    String payload, {
    AuthIdentity? captured,
  }) async {
    final Uint8List bytes = await sources.readBase64(
      payload,
      maxBytes: ProfileApiClient.maxCoverUploadBytes,
    );
    return _uploadCover(bytes, captured);
  }

  Future<CoverInfo> _uploadCover(
    Uint8List bytes,
    AuthIdentity? captured,
  ) async {
    final String account = _account(null, captured);
    _validateCoverBytes(bytes);
    final CoverInfo info = await api.uploadCover(
      token: _token(captured),
      bytes: bytes,
    );
    _ensureCurrent(captured);
    // The server renders the display image; never keep the uploaded source.
    await coverCache.invalidate(account);
    _coverMeta.remove(account);
    return info;
  }

  void _validateCoverBytes(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: '封面内容为空',
      );
    }
    if (bytes.length > ProfileApiClient.maxCoverUploadBytes) {
      throw const AuthFailure(
        status: 413,
        code: 'payload_too_large',
        message: '封面超过 8 MB 上限',
      );
    }
    if (detectImageMime(bytes) == null) {
      throw const AuthFailure(
        status: 415,
        code: 'unsupported_media_type',
        message: '仅支持 PNG、JPEG 或 WebP 图片',
      );
    }
  }

  @override
  Future<AvatarInfo> updateAvatarFromPath(
    String path, {
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(
    () => _updateAvatarFromPath(path, captured: captured),
  );

  Future<AvatarInfo> _updateAvatarFromPath(
    String path, {
    AuthIdentity? captured,
  }) async {
    final Uint8List bytes = await sources.readPath(path);
    return _upload(bytes, captured);
  }

  @override
  Future<AvatarInfo> updateAvatarFromBytes(
    Uint8List bytes, {
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(() => _upload(bytes, captured));

  @override
  Future<AvatarInfo> updateAvatarFromUrl(
    String url, {
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(
    () => _updateAvatarFromUrl(url, captured: captured),
  );

  Future<AvatarInfo> _updateAvatarFromUrl(
    String url, {
    AuthIdentity? captured,
  }) async {
    final Uint8List bytes = await sources.readUrl(url);
    return _upload(bytes, captured);
  }

  @override
  Future<AvatarInfo> updateAvatarFromBase64(
    String payload, {
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(
    () => _updateAvatarFromBase64(payload, captured: captured),
  );

  Future<AvatarInfo> _updateAvatarFromBase64(
    String payload, {
    AuthIdentity? captured,
  }) async {
    final Uint8List bytes = await sources.readBase64(payload);
    return _upload(bytes, captured);
  }

  @override
  Future<AvatarInfo> removeAvatar({AuthIdentity? captured}) async {
    captured ??= auth.session.identity;
    final String account = _account(null, captured);
    final AvatarInfo info = await api.deleteAvatar(token: _token(captured));
    _ensureCurrent(captured);
    await _avatarReads.invalidate(account);
    return info;
  }

  Future<AvatarInfo> _upload(Uint8List bytes, AuthIdentity? captured) async {
    captured ??= auth.session.identity;
    final String account = _account(null, captured);
    validateAvatarBytes(bytes, sourceField: 'body');
    final AvatarInfo info = await api.uploadAvatar(
      token: _token(captured),
      bytes: bytes,
    );
    _ensureCurrent(captured);
    // The server re-encodes the upload; never keep the pre-normalized bytes.
    await _avatarReads.invalidate(account);
    return info;
  }

  @override
  Future<Profile> saveProfile(ProfilePatch patch, {AuthIdentity? captured}) =>
      InstallSafetyGate.instance.protect(
        () => _saveProfile(patch, captured: captured),
      );

  Future<Profile> _saveProfile(
    ProfilePatch patch, {
    AuthIdentity? captured,
  }) async {
    captured ??= auth.session.identity;
    final ProfilePatch normalized = ProfilePatch(
      setUsername: patch.setUsername,
      username: patch.setUsername ? normalizeUsername(patch.username) : null,
      setSignature: patch.setSignature,
      signature: patch.setSignature
          ? normalizeSignature(patch.signature)
          : null,
    );
    final Profile profile = await api.patchProfile(
      token: _token(captured),
      patch: normalized,
    );
    _ensureCurrent(captured);
    if (profile.account == auth.session.user?.account &&
        (captured == null || auth.session.isCurrent(captured))) {
      await auth.rememberUser(
        AuthUser(account: profile.account, username: profile.username),
      );
    }
    return profile;
  }

  @override
  Future<String> viewNickname({String? account, AuthIdentity? captured}) async {
    return (await loadProfile(account: account, captured: captured)).username;
  }

  @override
  Future<String?> viewSignature({
    String? account,
    AuthIdentity? captured,
  }) async {
    return (await loadProfile(account: account, captured: captured)).signature;
  }

  @override
  Future<String> updateNickname(String value, {AuthIdentity? captured}) async {
    final Profile profile = await saveProfile(
      ProfilePatch(setUsername: true, username: value),
      captured: captured,
    );
    return profile.username;
  }

  @override
  Future<String?> updateSignature(
    String? value, {
    AuthIdentity? captured,
  }) async {
    final Profile profile = await saveProfile(
      ProfilePatch(setSignature: true, signature: value),
      captured: captured,
    );
    return profile.signature;
  }

  @override
  Future<void> logout() async {
    await auth.logout();
  }

  @override
  Future<void> heartbeat() async {
    await auth.api.heartbeat(_token(null));
  }
}

/// Keeps alternate Profile gateways usable by widgets and injected tests.
extension ProfileAvatarObservation on ProfileGateway {
  AvatarObservation watchAvatar({
    String? account,
    ChatUser? directoryUser,
    bool thumb = false,
    required AvatarChanged changed,
  }) {
    final gateway = this;
    if (gateway is ProfileService) {
      return gateway.observeAvatar(
        account: account,
        directoryUser: directoryUser,
        thumb: thumb,
        changed: changed,
      );
    }
    return AvatarObservation.fromFuture(() async {
      final image = await loadAvatar(
        account: directoryUser?.account ?? account,
        thumb: thumb,
      );
      return image.bytes;
    }, changed);
  }
}
