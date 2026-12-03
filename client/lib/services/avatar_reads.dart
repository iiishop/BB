import 'dart:async';
import 'dart:typed_data';

import '../models/auth_models.dart';
import 'auth_session.dart';
import 'avatar_cache.dart';
import 'client_identity.dart';
import 'profile_api_client.dart';

typedef AvatarChanged = void Function(Uint8List? bytes);

/// The caller owns the observation until it changes target or leaves the UI.
class AvatarObservation {
  AvatarObservation(this.settled, this.cancel);

  final Future<void> settled;
  final void Function() cancel;

  factory AvatarObservation.fromFuture(
    Future<Uint8List> Function() load,
    AvatarChanged changed,
  ) {
    bool cancelled = false;
    final settled = Future<void>.microtask(() async {
      if (cancelled) return;
      final bytes = await load();
      if (!cancelled) changed(bytes.isEmpty ? null : bytes);
    });
    return AvatarObservation(settled, () => cancelled = true);
  }
}

/// One cache/ETag path for avatar reads. Observers receive scoped cached bytes
/// while strong callers await the same conditional request and its commit.
class AvatarReads {
  AvatarReads(this.session, this.cache);

  final AuthSession session;
  final AvatarCacheStore cache;

  String? _generation;
  int _ticket = 0;
  final _latest = <(String, bool), int>{};
  final _invalidated = <String, int>{};
  final _withdrawn = <String, int>{};
  final _observers = <(String, bool), Set<void Function(CachedAvatar?)>>{};

  void _requireCurrent(AuthIdentity identity) {
    if (!session.isCurrent(identity)) throw staleIdentity;
    if (_generation != identity.authGeneration) {
      _generation = identity.authGeneration;
      _latest.clear();
      _invalidated.clear();
      _withdrawn.clear();
    }
  }

  void _emit(String key, bool thumb, CachedAvatar? image) {
    final listeners = _observers[(key, thumb)];
    if (listeners == null) return;
    for (final changed in listeners.toList()) {
      changed(image);
    }
  }

  Future<void> invalidate(String key, {bool withdraw = false}) {
    final identity = session.identity;
    if (identity == null) return Future<void>.value();
    _requireCurrent(identity);
    final ticket = ++_ticket;
    _invalidated[key] = ticket;
    if (withdraw) _withdrawn[key] = ticket;
    // Admit the deletion before notifying listeners that might start a read.
    final purge = cache.invalidate(key);
    if (withdraw) {
      _emit(key, false, null);
      _emit(key, true, null);
    }
    return purge;
  }

  Future<CachedAvatar> load({
    required String key,
    required bool thumb,
    required AuthIdentity identity,
    required Future<AvatarFetch> Function(String? version) fetch,
    bool Function()? allowed,
    void Function(CachedAvatar)? onCached,
  }) async {
    void requireAccess() {
      _requireCurrent(identity);
      if (allowed?.call() == false) {
        throw const AuthFailure(
          status: 403,
          code: 'forbidden',
          message: '无权访问该头像',
        );
      }
    }

    requireAccess();
    final request = ++_ticket;
    final withdrawn = _withdrawn[key];
    void requireUnrevoked() {
      requireAccess();
      if (_withdrawn[key] != withdrawn) throw staleIdentity;
    }

    final slot = (key, thumb);
    for (int attempt = 0; attempt < 2; attempt++) {
      final epoch = _invalidated[key];
      final cached = await cache.read(key, thumb: thumb);
      requireUnrevoked();
      if (_invalidated[key] != epoch) continue;
      if (cached != null && request >= (_latest[slot] ?? 0)) {
        onCached?.call(cached);
      }
      AvatarFetch fetched;
      try {
        fetched = await fetch(cached?.version);
        requireUnrevoked();
        if (fetched.notModified && cached == null) {
          fetched = await fetch(null);
          requireUnrevoked();
        }
      } on AuthFailure catch (failure) {
        if (failure.deniesAccess &&
            session.isCurrent(identity) &&
            allowed?.call() != false &&
            _withdrawn[key] == withdrawn) {
          await invalidate(key, withdraw: true);
        }
        rethrow;
      }
      if (_invalidated[key] != epoch) continue;
      if (request < (_latest[slot] ?? 0)) {
        final latest = await cache.read(key, thumb: thumb);
        requireUnrevoked();
        if (_invalidated[key] != epoch) continue;
        if (latest != null) return latest;
      } else if (fetched.notModified && cached != null) {
        _latest[slot] = request;
        return cached;
      } else {
        if (fetched.bytes.isEmpty || fetched.version.isEmpty) {
          throw upstreamMalformed;
        }
        _latest[slot] = request;
        await cache.write(key, fetched.bytes, fetched.version, thumb: thumb);
        requireUnrevoked();
        if (_invalidated[key] != epoch) continue;
        if (_latest[slot] == request) {
          final image = CachedAvatar(
            bytes: fetched.bytes,
            version: fetched.version,
          );
          _emit(key, thumb, image);
          return image;
        }
        final latest = await cache.read(key, thumb: thumb);
        requireUnrevoked();
        if (_invalidated[key] == epoch && latest != null) return latest;
      }
    }
    throw staleIdentity;
  }

  AvatarObservation observe({
    required String key,
    required bool thumb,
    required AuthIdentity identity,
    required Future<AvatarFetch> Function(String? version) fetch,
    required AvatarChanged changed,
    bool Function()? allowed,
    void Function(void Function())? addAccessListener,
    void Function(void Function())? removeAccessListener,
  }) {
    final slot = (key, thumb);
    bool cancelled = false;
    bool delivered = false;
    String? shownVersion;
    void deliver(CachedAvatar? image) {
      if (cancelled) return;
      final visible = session.isCurrent(identity) && allowed?.call() != false
          ? image
          : null;
      if (delivered && shownVersion == visible?.version) return;
      shownVersion = visible?.version;
      delivered = true;
      changed(visible?.bytes);
    }

    void accessChanged() {
      if (!session.isCurrent(identity) || allowed?.call() == false) {
        deliver(null);
      }
    }

    _observers.putIfAbsent(slot, () => {}).add(deliver);
    session.addIdentityListener(accessChanged);
    addAccessListener?.call(accessChanged);
    final settled = Future<void>.microtask(() async {
      if (cancelled) return;
      try {
        deliver(
          await load(
            key: key,
            thumb: thumb,
            identity: identity,
            fetch: fetch,
            allowed: allowed,
            onCached: deliver,
          ),
        );
      } on AuthFailure catch (failure) {
        if (failure.deniesAccess) deliver(null);
        rethrow;
      }
    });
    return AvatarObservation(settled, () {
      if (cancelled) return;
      cancelled = true;
      session.removeIdentityListener(accessChanged);
      removeAccessListener?.call(accessChanged);
      final listeners = _observers[slot];
      listeners?.remove(deliver);
      if (listeners?.isEmpty == true) _observers.remove(slot);
    });
  }
}
