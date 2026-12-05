import 'dart:async';
import 'dart:io';

import '../models/auth_models.dart';
import 'auth_api_client.dart';
import 'auth_session.dart';
import 'client_identity.dart';
import 'session_store.dart';

/// The client-side auth surface shared by the Flutter UI and the local control
/// API. One implementation, one set of DTOs, one error model, one session store.
abstract class AuthGateway {
  /// Registers an account and returns the server-assigned identity.
  Future<AuthUser> register({
    required String username,
    required String password,
  });

  /// Logs in with the assigned account, stores the token in the client session
  /// (and on disk) and returns the identity only.
  Future<AuthUser> login({required String account, required String password});

  /// Restores a persisted credential and verifies it with `GET /auth/session`.
  ///
  /// Returns null when nothing is stored. A 401 clears the stored credential;
  /// a network/timeout failure keeps it and rethrows so the caller can show
  /// "暂时无法验证" instead of pretending the session is valid.
  Future<AuthUser?> restoreSession();

  /// Drops the in-memory session and the stored credential.
  Future<void> signOut();

  /// Clears the local credential and requests server-side logout independently.
  ///
  /// Default keeps STEP-1 gateways working (local-only logout); [AuthService]
  /// overrides it to call `POST /auth/logout`.
  Future<LogoutResult> logout() async {
    await signOut();
    return const LogoutResult(serverNotified: false);
  }
}

/// Default gateway: talks to the FastAPI service, owns the session and its
/// on-disk copy.
class AuthService implements AuthGateway {
  AuthService({
    required this.api,
    required this.session,
    this.store,
    this.clearPrivateCaches,
  });

  final AuthApiClient api;
  final AuthSession session;
  final SessionStore? store;
  final Future<void> Function(String? account)? clearPrivateCaches;

  Future<void> _localTail = Future<void>.value();
  int _authAttempt = 0;
  bool _retired = false;
  Future<LogoutResult>? _logoutInFlight;

  // Serialize only local commits and cache purges. Network replies must
  // recheck ownership before joining this queue.
  Future<T> _commitLocally<T>(Future<T> Function() commit) {
    final completion = Completer<void>();
    final previous = _localTail;
    _localTail = completion.future;
    return previous.then((_) async {
      try {
        return await commit();
      } finally {
        completion.complete();
      }
    });
  }

  void _requireAttempt(int attempt) {
    if (_retired || _authAttempt != attempt) throw staleIdentity;
  }

  @override
  Future<AuthUser> register({
    required String username,
    required String password,
  }) {
    return api.register(username: username.trim(), password: password);
  }

  @override
  Future<AuthUser> login({
    required String account,
    required String password,
  }) async {
    final int attempt = ++_authAttempt;
    _requireAttempt(attempt);
    final LoginResult result = await api.login(
      account: account.trim(),
      password: password,
    );
    return _commitLocally(() async {
      _requireAttempt(attempt);
      final previousAccount = await _previousAccount();
      _requireAttempt(attempt);
      if (previousAccount != null && previousAccount != result.user.account) {
        // Fence old readers before deleting the retiring account's files.
        session.clear();
        await _purgePrivateCaches(previousAccount);
        _requireAttempt(attempt);
      }
      final identity = session.identity;
      try {
        await _persist(result.user, result.token, assignGeneration: true);
      } on SessionStorageException {
        if (session.isCurrent(identity)) session.clear();
        throw sessionStorageUnavailable;
      }
      // A queued logout or server switch owns any superseded disk commit.
      _requireAttempt(attempt);
      session.establish(
        token: result.token,
        user: result.user,
        generation: store?.currentGeneration,
      );
      return result.user;
    });
  }

  @override
  Future<AuthUser?> restoreSession() async {
    final SessionStore? store = this.store;
    if (store == null) return null;
    final int attempt = ++_authAttempt;
    final int generation = session.generation;
    void requireCurrentRestore() {
      _requireAttempt(attempt);
      if (session.generation != generation) throw staleIdentity;
    }

    requireCurrentRestore();
    final PersistedSession? stored;
    try {
      stored = await _commitLocally(store.read);
    } on SessionStorageException {
      requireCurrentRestore();
      session.clear();
      throw sessionStorageUnavailable;
    }
    requireCurrentRestore();
    final credential = stored;
    if (credential == null) return null;
    final AuthUser user;
    try {
      user = await api.fetchSession(credential.token);
    } on AuthFailure catch (failure) {
      await _commitLocally(() async {
        requireCurrentRestore();
        if (failure.status == 401) {
          await _clearCredential(
            expectedToken: credential.token,
            account: credential.account,
            revokeFirst: true,
          );
        }
      });
      rethrow;
    }
    return _commitLocally(() async {
      requireCurrentRestore();
      if (user.account != credential.account) {
        session.clear();
        await _purgePrivateCaches(credential.account);
        _requireAttempt(attempt);
      }
      if (user.account != credential.account ||
          user.username != credential.username) {
        try {
          await _persist(
            user,
            credential.token,
            generation: credential.generation,
          );
        } on SessionStorageException {
          if (session.tokenForRequest == credential.token) session.clear();
          throw sessionStorageUnavailable;
        }
      }
      _requireAttempt(attempt);
      session.establish(
        token: credential.token,
        user: user,
        generation: credential.generation,
      );
      return user;
    });
  }

  @override
  Future<void> signOut({String? expectedToken}) async {
    if (_retired) return;
    final owner = session.identity;
    if (expectedToken != null && owner?.token != expectedToken) return;
    // An expiry owns the authenticated token. It cannot supersede a login
    // that is still fetching or committing its replacement credential.
    if (expectedToken == null) ++_authAttempt;
    await _commitLocally(() async {
      if (_retired ||
          (expectedToken != null && !session.isCurrent(owner)) ||
          (owner != null && session.hasToken && !session.isCurrent(owner))) {
        return;
      }
      await _clearCredential(
        expectedToken: expectedToken,
        account: await _previousAccount(expectedToken: expectedToken),
        revokeFirst: expectedToken != null,
      );
    });
  }

  /// Permanently fences this gateway before another server reuses the store.
  Future<void> retire() async {
    _retired = true;
    ++_authAttempt;
    try {
      await _commitLocally(() async {
        final account = await _previousAccount();
        await _clearCredential(account: account, revokeFirst: true);
      });
    } catch (_) {
      _retired = false;
      rethrow;
    }
  }

  Future<AuthFailure?> _clearCredential({
    required String? account,
    String? expectedToken,
    bool revokeFirst = false,
  }) async {
    if (expectedToken != null &&
        session.tokenForRequest != null &&
        session.tokenForRequest != expectedToken) {
      return null;
    }
    // Expiry must already be visible to other entry points when the file goes
    // away. A user logout keeps the session usable if storage deletion fails.
    if (revokeFirst) session.clear();
    try {
      await store?.clear();
    } on SessionStorageException {
      throw sessionStorageUnavailable;
    }
    if (!revokeFirst) session.clear();
    return _purgePrivateCaches(account);
  }

  Future<String?> _previousAccount({String? expectedToken}) async {
    if (clearPrivateCaches == null) return null;
    final identity = session.identity;
    if (identity != null &&
        (expectedToken == null || expectedToken == identity.token)) {
      return identity.account;
    }
    try {
      final stored = await store?.read();
      if (expectedToken == null || expectedToken == stored?.token) {
        return stored?.account;
      }
    } on SessionStorageException {
      // The existing credential commit path owns storage error handling.
    }
    return null;
  }

  Future<AuthFailure?> _purgePrivateCaches(String? account) async {
    try {
      await clearPrivateCaches?.call(account);
      return null;
    } on Exception catch (error) {
      stderr.writeln('[private-cache] 删除失败：${error.runtimeType}');
      return const AuthFailure(
        status: 0,
        code: 'private_cache_cleanup_failed',
        message: '部分本地缓存未能删除',
      );
    }
  }

  /// Updates the cached identity after a successful profile edit.
  Future<void> rememberUser(AuthUser user) {
    final identity = session.identity;
    return _commitLocally(() async {
      if (_retired ||
          identity == null ||
          identity.account != user.account ||
          !session.isCurrent(identity)) {
        return;
      }
      session.updateUser(user);
      try {
        await _persist(user, identity.token, generation: session.generation);
      } on SessionStorageException {
        // The server edit succeeded; a restart re-reads the identity.
      }
    });
  }

  @override
  Future<LogoutResult> logout() {
    if (_retired) {
      return Future.value(const LogoutResult(serverNotified: false));
    }
    return _logoutInFlight ??= _logoutLocal().whenComplete(() {
      _logoutInFlight = null;
    });
  }

  Future<LogoutResult> _logoutLocal() {
    final owner = session.identity;
    final user = session.user;
    final attempt = ++_authAttempt;
    return _commitLocally(() async {
      if (owner != null && session.hasToken && !session.isCurrent(owner)) {
        return const LogoutResult(serverNotified: false);
      }
      final AuthFailure? warning;
      try {
        warning = await _clearCredential(
          account: owner?.account ?? await _previousAccount(),
          revokeFirst: true,
        );
      } on AuthFailure {
        if (!_retired &&
            _authAttempt == attempt &&
            owner != null &&
            user != null) {
          session.establish(token: owner.token, user: user);
        }
        rethrow;
      }
      if (owner != null) unawaited(_revokeRemotely(owner.token));
      return LogoutResult(serverNotified: false, warning: warning);
    });
  }

  Future<void> _revokeRemotely(String token) async {
    try {
      await api.logout(token).timeout(api.timeout);
    } on AuthFailure catch (failure) {
      if (failure.status != 401) {
        stderr.writeln('[auth] 远端注销未确认（HTTP ${failure.status}）');
      }
    } on Exception catch (error) {
      stderr.writeln('[auth] 远端注销未确认（${error.runtimeType}）');
    }
  }

  Future<void> _persist(
    AuthUser user,
    String token, {
    int? generation,
    bool assignGeneration = false,
  }) async {
    final SessionStore? store = this.store;
    if (store == null) {
      return;
    }
    await store.write(
      PersistedSession(
        account: user.account,
        username: user.username,
        token: token,
        generation: generation ?? session.generation,
        assignGeneration: assignGeneration,
      ),
    );
  }
}
