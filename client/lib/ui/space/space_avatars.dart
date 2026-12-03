import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../services/avatar_reads.dart';
import '../../services/profile_service.dart';

/// Avatar bytes for one Space page, loaded through the existing authorized
/// Profile entry (`GET /avatars/{account}.png` + ETag cache).
///
/// The server advertises every Space author through `avatar_url`
/// (`/avatars/{account}.png`); accounts without an uploaded image still get a
/// deterministic identicon, so initials are only a placeholder while the bytes
/// are in flight or after a failed fetch. Space keeps no second avatar
/// transport and no separate persistent cache: [ProfileGateway.loadAvatar]
/// revalidates and reuses the shared [AvatarCache] entry.
///
/// One visit asks at most once per account. A failed avatar stays a
/// placeholder for this page visit instead of retrying on every rebuild; the
/// next Space page (new account/server scope) revalidates again.
class SpaceAvatarStore extends ChangeNotifier {
  SpaceAvatarStore({required this.profile});

  final ProfileGateway profile;

  final Map<String, Uint8List> _bytes = <String, Uint8List>{};
  final Set<String> _failed = <String>{};
  final Map<String, Future<void>> _requests = <String, Future<void>>{};
  final _observations = <String, AvatarObservation>{};
  int _generation = 0;
  bool _disposed = false;

  Uint8List? bytesFor(String account) => _bytes[account];

  bool hasFailed(String account) => _failed.contains(account);

  /// Requests [account] once. Later calls reuse the same future and never hit
  /// the server again during this visit.
  ///
  /// The request starts in a microtask so a widget may call this from
  /// `initState`/`didChangeDependencies` without notifying listeners mid-build.
  Future<void> ensureLoaded(String account) {
    if (account.isEmpty) {
      return Future<void>.value();
    }
    final generation = _generation;
    return _requests[account] ??= Future<void>.microtask(() async {
      if (_disposed || _generation != generation) return;
      await _request(account, generation);
    });
  }

  /// Drops every per-visit result so the next build revalidates each author
  /// against the server.
  ///
  /// This store asks at most once per account per visit, which is right for a
  /// rebuild storm but wrong for an explicit refresh: an author may have
  /// changed their avatar while this page stayed open. Revalidation is cheap —
  /// [ProfileGateway.loadAvatar] sends `If-None-Match`, so an unchanged avatar
  /// costs a 304 and keeps the cached bytes.
  void reset({bool keepVisible = false}) {
    if (_bytes.isEmpty && _failed.isEmpty && _requests.isEmpty) {
      return;
    }
    if (keepVisible) {
      _generation++;
    } else {
      _cancelObservations();
      _bytes.clear();
    }
    _failed.clear();
    _requests.clear();
    if (!_disposed) notifyListeners();
  }

  void _cancelObservations() {
    _generation++;
    for (final observation in _observations.values) {
      observation.cancel();
    }
    _observations.clear();
  }

  Future<void> _request(String account, int generation) async {
    _observations[account]?.cancel();
    final observation = profile.watchAvatar(
      account: account,
      thumb: true,
      changed: (bytes) {
        if (_disposed) return;
        final previous = _bytes[account];
        final wasFailed = _failed.contains(account);
        if (bytes == null) {
          _bytes.remove(account);
          _failed.add(account);
        } else {
          _bytes[account] = bytes;
          _failed.remove(account);
        }
        if (!identical(previous, bytes) || wasFailed != (bytes == null)) {
          notifyListeners();
        }
      },
    );
    _observations[account] = observation;
    try {
      await observation.settled;
    } catch (_) {
      if (!_disposed &&
          generation == _generation &&
          !_bytes.containsKey(account) &&
          _failed.add(account)) {
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelObservations();
    super.dispose();
  }
}

/// Makes one [SpaceAvatarStore] available to every Space card, comment row and
/// people sheet without threading a loader through each constructor.
class SpaceAvatarScope extends InheritedNotifier<SpaceAvatarStore> {
  const SpaceAvatarScope({
    super.key,
    required SpaceAvatarStore store,
    required super.child,
  }) : super(notifier: store);

  static SpaceAvatarStore? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<SpaceAvatarScope>()
        ?.notifier;
  }

  /// Non-dependent lookup for event handlers that must hand the store to a
  /// route or bottom sheet built outside this subtree.
  static SpaceAvatarStore? read(BuildContext context) {
    return context.getInheritedWidgetOfExactType<SpaceAvatarScope>()?.notifier;
  }
}
