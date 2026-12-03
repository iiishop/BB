import 'dart:io';

import '../models/auth_models.dart';
import 'auth_api_client.dart';
import 'auth_session.dart';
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

  /// Server-side logout followed by the local credential clear.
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
    final LoginResult result = await api.login(
      account: account.trim(),
      password: password,
    );
    final previousAccount =
        session.identity?.account ?? await _previousAccount();
    session.establish(token: result.token, user: result.user);
    final AuthIdentity established = session.identity!;
    try {
      await _persist(result.user, result.token, assignGeneration: true);
      final SessionStore? store = this.store;
      if (store != null) {
        session.adoptCredentialGeneration(store.currentGeneration);
      }
    } on SessionStorageException {
      // Login succeeded at the server, but the restart capability did not. Do
      // not report success. Only drop this login; a newer login that committed
      // while the failed write was queued owns the session now.
      if (session.isCurrent(established)) {
        session.clear();
      }
      throw sessionStorageUnavailable;
    }
    if (previousAccount != null &&
        previousAccount != session.identity?.account) {
      await _purgePrivateCaches(previousAccount);
    }
    return result.user;
  }

  @override
  Future<AuthUser?> restoreSession() async {
    final SessionStore? store = this.store;
    if (store == null) {
      return null;
    }
    final PersistedSession? stored;
    try {
      stored = await store.read();
    } on SessionStorageException {
      session.clear();
      throw sessionStorageUnavailable;
    }
    if (stored == null) {
      return null;
    }
    try {
      final AuthUser user = await api.fetchSession(stored.token);
      final int generation = stored.generation > 0
          ? stored.generation
          : (store.nextGeneration());
      session.establish(
        token: stored.token,
        user: user,
        generation: generation,
      );
      if (user.account != stored.account || user.username != stored.username) {
        await _persist(user, stored.token, generation: session.generation);
        if (user.account != stored.account) {
          await _purgePrivateCaches(stored.account);
        }
      }
      return user;
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        // Only invalidate the token this restore was validating. A login that
        // completed while the request/file operation was in flight wins.
        try {
          await signOut(expectedToken: stored.token);
        } on AuthFailure catch (clearFailure) {
          if (clearFailure.code == sessionStorageUnavailable.code) {
            rethrow;
          }
          if (session.tokenForRequest == stored.token) {
            session.clear();
          }
        }
      }
      rethrow;
    } on SessionStorageException {
      if (session.tokenForRequest == stored.token) {
        session.clear();
      }
      throw sessionStorageUnavailable;
    }
  }

  @override
  Future<void> signOut({String? expectedToken}) async {
    await _signOut(expectedToken: expectedToken);
  }

  Future<AuthFailure?> _signOut({
    String? expectedToken,
    AuthIdentity? owner,
  }) async {
    if (owner != null && !session.isCurrent(owner)) return null;
    final String? currentToken = session.tokenForRequest;
    // A token-aware invalidation may target a stored credential that was never
    // established in memory (restoreSession's 401 path).
    final String? oldToken = expectedToken ?? currentToken;
    if (oldToken == null) {
      return null;
    }
    // The token-aware caller must not clear a login that replaced this one
    // before sign-out began.
    if (expectedToken != null &&
        currentToken != null &&
        currentToken != expectedToken) {
      return null;
    }
    // Two commits share this method, and they order the two halves of a
    // credential differently:
    //
    // * a server-side invalidation (`expectedToken`) revokes the in-memory
    //   session first and erases the file second. Another process can only
    //   observe the file, so the session must already be dead by the time it
    //   disappears — otherwise a status probe lands in the window and still
    //   answers "authenticated" (CI, 2026-11-17).
    // * a user-directed sign-out erases first and revokes second, so a failed
    //   deletion leaves a usable session instead of a half-signed-out UI.
    final account = await _previousAccount(expectedToken: oldToken);
    if (owner != null && !session.isCurrent(owner)) return null;
    final bool revokeFirst = expectedToken != null;
    if (revokeFirst && session.tokenForRequest == oldToken) {
      session.clear();
    }
    final SessionStore? store = this.store;
    try {
      if (store != null) {
        await store.clear();
      }
    } on SessionStorageException {
      await _repersistNewLogin(oldToken);
      throw sessionStorageUnavailable;
    }
    // A new login may have completed while the deletion was in flight. Its file
    // can have been removed by that deletion; restore the on-disk copy.
    await _repersistNewLogin(oldToken);
    // Clear only the credential this user-directed sign-out owned. A new login
    // that committed during the await must survive in memory too.
    if (!revokeFirst && session.tokenForRequest == oldToken) {
      session.clear();
    }
    if (account != null && session.identity?.account == account) return null;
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

  /// A login completed while the old credential's deletion was awaited. Its
  /// file may have been removed by that deletion; rewrite the current session
  /// so memory and disk agree. Never touches a newer/absent session.
  Future<void> _repersistNewLogin(String oldToken) async {
    // The repair write itself is asynchronous. A later login may complete
    // while it is in flight; after every write, verify that the token on disk
    // is still the current one and rewrite the latest login if not. Bounded
    // so a continuous login stream cannot spin forever; the final best-effort
    // write still gives the current credential the last word.
    for (int attempt = 0; attempt < 4; attempt++) {
      final String? token = session.tokenForRequest;
      final AuthUser? user = session.user;
      if (token == null || token == oldToken || user == null) {
        return;
      }
      try {
        await _persist(user, token, generation: session.generation);
      } on SessionStorageException {
        // The in-memory login is valid; a later persist/restart retries the
        // disk copy rather than clearing it.
        return;
      }
      if (session.tokenForRequest == token) {
        return;
      }
    }
    final String? latestToken = session.tokenForRequest;
    final AuthUser? latestUser = session.user;
    if (latestToken == null || latestToken == oldToken || latestUser == null) {
      return;
    }
    try {
      await _persist(latestUser, latestToken, generation: session.generation);
    } on SessionStorageException {
      // Keep the in-memory login; disk can be repaired by the next login.
    }
  }

  /// Updates the cached identity after a successful profile edit.
  ///
  /// Best effort on disk: the server change already happened, so a storage
  /// fault must not turn a successful nickname update into an error.
  Future<void> rememberUser(AuthUser user) async {
    session.updateUser(user);
    final String? token = session.tokenForRequest;
    if (token == null) {
      return;
    }
    try {
      await _persist(user, token, generation: session.generation);
    } on SessionStorageException {
      // The in-memory identity is correct; a restart re-reads the server.
    }
  }

  @override
  Future<LogoutResult> logout() async {
    final AuthIdentity? owner = session.identity;
    final String? token = owner?.token;
    bool serverNotified = false;
    AuthFailure? warning;
    if (token != null) {
      try {
        await api.logout(token);
        serverNotified = true;
      } on AuthFailure catch (failure) {
        if (failure.status == 401) {
          // The session was already invalid; local cleanup is still correct.
          serverNotified = true;
        } else {
          // Network/timeout: keep the credential only if the local clear fails.
          warning = failure;
        }
      }
    }
    final cleanupWarning = token == null
        ? await _purgePrivateCaches(null)
        : await _signOut(owner: owner);
    return LogoutResult(
      serverNotified: serverNotified,
      warning: cleanupWarning ?? warning,
    );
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
