import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../models/chat_models.dart';
import '../../services/profile_service.dart';
import '../../services/avatar_reads.dart';

/// Avatar bytes for one open conversation, shared by the AppBar and every
/// message bubble.
///
/// One chat visit asks [ProfileGateway.loadAvatar] at most once per account.
/// Both accounts are requested up front so scrolling, polling and rebuilding
/// bubbles never start another request. A failed avatar stays a placeholder for
/// this visit instead of retrying on every frame; the next visit constructs a
/// new controller, which revalidates through the existing `If-None-Match`
/// cache path and can pick up a changed image.
class ChatAvatarController extends ChangeNotifier {
  ChatAvatarController({
    required this.profile,
    required Iterable<String> accounts,
  }) {
    for (final String account in accounts.toSet()) {
      unawaited(ensureLoaded(account));
    }
  }

  final ProfileGateway profile;

  final Map<String, Uint8List> _bytes = <String, Uint8List>{};
  final Map<String, bool> _loading = <String, bool>{};
  final Set<String> _failed = <String>{};
  final Map<String, Future<void>> _requests = <String, Future<void>>{};
  final _observations = <AvatarObservation>[];
  bool _disposed = false;

  Uint8List? bytesFor(String account) => _bytes[account];

  bool isLoading(String account) => _loading[account] ?? false;

  bool hasFailed(String account) => _failed.contains(account);

  /// Requests [account] once. Later calls reuse the same future and never hit
  /// the server again during this visit.
  Future<void> ensureLoaded(String account) {
    if (account.isEmpty) {
      return Future<void>.value();
    }
    return _requests[account] ??= _request(account);
  }

  /// Ensures all [accounts] (for example, newly seen group senders) are
  /// queued for at most one avatar fetch during this chat visit.
  void ensureAccounts(Iterable<String> accounts) {
    for (final String account in accounts) {
      if (account.isNotEmpty && !_requests.containsKey(account)) {
        unawaited(ensureLoaded(account));
      }
    }
  }

  Future<void> ensureContact(ChatUser user) {
    final ProfileGateway gateway = profile;
    if (user.userId == null || gateway is! ProfileService) {
      return ensureLoaded(user.account);
    }
    final String key = user.identityKey;
    return _requests[key] ??= _request(key, directoryUser: user);
  }

  Future<void> _request(String account, {ChatUser? directoryUser}) async {
    _loading[account] = true;
    _notify();
    final observation = profile.watchAvatar(
      account: account,
      directoryUser: directoryUser,
      thumb: true,
      changed: (bytes) {
        if (_disposed) return;
        final wasLoading = _loading[account] == true;
        final previous = _bytes[account];
        if (bytes == null) {
          _bytes.remove(account);
          _failed.add(account);
        } else {
          _bytes[account] = bytes;
          _failed.remove(account);
        }
        _loading[account] = false;
        if (wasLoading || !identical(previous, bytes)) _notify();
      },
    );
    _observations.add(observation);
    try {
      await observation.settled;
    } catch (_) {
      if (!_disposed && _loading[account] == true) {
        _loading[account] = false;
        _failed.add(account);
        _notify();
      }
    }
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final observation in _observations) {
      observation.cancel();
    }
    super.dispose();
  }
}
