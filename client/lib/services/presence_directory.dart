import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/auth_models.dart';
import 'auth_session.dart';
import '../models/chat_models.dart';
import 'chat_service.dart';

typedef PresenceObservation = ({
  int ticket,
  AuthIdentity? identity,
  Duration started,
});

/// The one source an open conversation and the user list read peer presence
/// from.
///
/// Presence is not pushed: `GET /users` reports `online` only while a session
/// heartbeated within the server's 90s freshness window. This directory keeps
/// the last confirmed value per account, refreshes only the accounts that are
/// currently on screen on one shared interval, and lets the list adopt its own
/// fresher page so both surfaces cannot disagree.
///
/// Reads can complete out of order: a targeted read held by a slow response
/// may return after a newer list page already confirmed a different value.
/// Every read therefore reserves a ticket with [beginObservation] when it
/// starts, and only the ticket newer than the last applied one for that account
/// may write. Request ownership is per account, not one global lock: a newly
/// watched peer starts its first read immediately even while another account's
/// read is still pending. Leaving a conversation invalidates its in-flight
/// reads, so a response captured for the closed page cannot overwrite the
/// reopened one, and a reopened conversation starts a fresh read at once.
///
/// A failed refresh keeps the last confirmed value — an unreachable server
/// never turns a peer offline — and a response that arrives after [dispose] is
/// dropped instead of notifying a destroyed page.
class PresenceDirectory extends ChangeNotifier {
  PresenceDirectory({
    required this.chat,
    this.refreshInterval = const Duration(seconds: 30),
    Duration Function()? elapsed,
  }) : _elapsed =
           elapsed ??
           (() {
             final clock = Stopwatch()..start();
             return () => clock.elapsed;
           })() {
    chat.session.addIdentityListener(_identityChanged);
  }

  final ChatService chat;

  /// Matches the user list's silent refresh so the visible update bound is one
  /// interval; it is a poll, not a push.
  final Duration refreshInterval;

  final Duration Function() _elapsed;
  final _values = <String, ({Presence presence, Duration expires})>{};
  Timer? _expiryTimer;

  /// Highest observation ticket applied per account. Tickets increase when a
  /// read starts, so a response that started earlier can never win later.
  final Map<String, int> _lastObservation = <String, int>{};

  /// Ticket of the read currently in flight per account. One read per account
  /// at a time; different accounts are independent so a slow/abandoned read
  /// never blocks a new subscription. Cleared on [unwatch] so reopening the
  /// same peer starts its own read instead of waiting for the stale one.
  final Map<String, int> _inFlight = <String, int>{};
  final _watched = <String, ChatUser?>{};
  Timer? _timer;
  bool _disposed = false;
  int _observationSeq = 0;

  /// Last confirmed presence; null means "not known yet", which is not the
  /// same as offline.
  Presence? valueFor(String account) {
    final value = _values[account];
    return value != null && _elapsed() < value.expires ? value.presence : null;
  }

  PresenceObservation beginObservation() => (
    ticket: ++_observationSeq,
    identity: chat.session.identity,
    started: _elapsed(),
  );

  bool _isCurrent(PresenceObservation observation) =>
      !_disposed &&
      (observation.identity?.sameAs(chat.session.identity) ??
          (chat.session.identity == null));

  void seed(Iterable<ChatUser> users, {PresenceObservation? observation}) {
    final read = observation ?? beginObservation();
    if (!_isCurrent(read)) return;
    var changed = false;
    for (final user in users) {
      changed =
          _apply(
            user.identityKey,
            user.observablePresence,
            user.presenceTtlSeconds,
            read,
          ) ||
          changed;
    }
    _scheduleExpiry();
    if (changed) notifyListeners();
  }

  bool _apply(
    String key,
    Presence presence,
    int? ttl,
    PresenceObservation read,
  ) {
    if (!_accept(key, read.ticket)) return false;
    final existing = _values[key]?.presence;
    final lifetime = presence == Presence.online && ttl != null
        ? Duration(seconds: ttl.clamp(0, 90))
        : refreshInterval;
    final expires = read.started + lifetime;
    if (presence == Presence.unknown || expires <= _elapsed()) {
      _values.remove(key);
    } else {
      _values[key] = (presence: presence, expires: expires);
    }
    return existing != _values[key]?.presence;
  }

  void _scheduleExpiry() {
    _expiryTimer?.cancel();
    if (!hasListeners) return;
    final now = _elapsed();
    if (_values.isEmpty) return;
    final next = _values.values
        .map((value) => value.expires)
        .reduce((a, b) => a < b ? a : b);
    _expiryTimer = Timer(next > now ? next - now : Duration.zero, () {
      final now = _elapsed();
      _values.removeWhere((_, entry) => entry.expires <= now);
      _scheduleExpiry();
      notifyListeners();
    });
  }

  @override
  void addListener(VoidCallback listener) {
    final alreadyObserved = hasListeners;
    super.addListener(listener);
    if (!alreadyObserved) _scheduleExpiry();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) _expiryTimer?.cancel();
  }

  void _identityChanged() {
    _values.clear();
    _lastObservation.clear();
    _inFlight.clear();
    _expiryTimer?.cancel();
    notifyListeners();
  }

  /// Records [ticket] as the newest observation for [account] when it wins.
  /// Equal or older tickets are stale and must not write.
  bool _accept(String account, int ticket) {
    if (ticket <= (_lastObservation[account] ?? 0)) {
      return false;
    }
    _lastObservation[account] = ticket;
    return true;
  }

  /// Starts refreshing [account] on the shared timer. The first read happens
  /// immediately so a just-opened conversation does not wait a full interval.
  void watch(String account, {ChatUser? peer}) {
    if (_disposed) {
      return;
    }
    final added = !_watched.containsKey(account);
    _watched[account] = peer;
    _timer ??= Timer.periodic(refreshInterval, (_) => unawaited(refresh()));
    if (added) {
      // Immediate first read for this subscription; it does not wait behind
      // another account's in-flight request.
      unawaited(_refreshAccount(account));
    }
  }

  /// Stops refreshing [account]; the timer only runs while something watches.
  ///
  /// A read that started before the page left is invalidated here: its ticket
  /// is below the new one, so releasing it later cannot overwrite the value a
  /// reopened conversation may already be showing.
  void unwatch(String account) {
    if (_disposed) {
      return;
    }
    _watched.remove(account);
    _lastObservation[account] = ++_observationSeq;
    // Drop ownership so a reopened conversation reads now; the abandoned
    // read's late response is fenced by the ticket above.
    _inFlight.remove(account);
    if (_watched.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }

  /// Refreshes every watched account. Accounts are read independently; one
  /// already in flight is skipped for this tick instead of serialising the
  /// whole directory behind it.
  Future<void> refresh() async {
    if (_disposed) {
      return;
    }
    await Future.wait(<Future<void>>[
      for (final String account in _watched.keys.toList())
        _refreshAccount(account),
    ]);
  }

  Future<void> _refreshAccount(String account) async {
    if (_disposed || !_watched.containsKey(account)) {
      return;
    }
    if (_inFlight.containsKey(account)) {
      return;
    }
    final read = beginObservation();
    _inFlight[account] = read.ticket;
    try {
      final peer = _watched[account];
      final entry = chat.api.application && peer != null
          ? await chat.applicationPresenceOf(peer)
          : null;
      final presence = chat.api.application && peer != null
          ? entry?.observablePresence
          : await chat.presenceOf(account);
      if (!_isCurrent(read) || presence == null) return;
      final changed = _apply(
        account,
        presence,
        entry?.presenceTtlSeconds,
        read,
      );
      _scheduleExpiry();
      if (changed) notifyListeners();
    } on AuthFailure {
      // Session owners handle 401/identity changes; presence keeps the last
      // confirmed value instead of inventing offline.
    } catch (_) {
      // Network/timeout: keep the last confirmed value and retry next tick.
    } finally {
      if (_inFlight[account] == read.ticket) {
        _inFlight.remove(account);
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    chat.session.removeIdentityListener(_identityChanged);
    _expiryTimer?.cancel();
    _timer?.cancel();
    _timer = null;
    _watched.clear();
    _inFlight.clear();
    _values.clear();
    super.dispose();
  }
}
