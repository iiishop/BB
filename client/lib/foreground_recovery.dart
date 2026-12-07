import 'dart:async';

import 'package:flutter/widgets.dart';

/// Bridges Flutter's real application lifecycle to the existing client
/// recovery path.
///
/// The shared `EventFeed` also serves the standalone Dart entry, so it keeps no
/// widget binding and no invented lifecycle. Only the GUI host installs this
/// observer; on a real foreground resume it re-arms the same catch-up used by
/// login/restore instead of waiting for the next paused timer tick.
class ForegroundRecovery {
  ForegroundRecovery({
    required this.onResumed,
    this.onResumeStarting,
    this.networkAddresses,
    this.onNetworkChanged,
    this.networkPollInterval = const Duration(seconds: 5),
    WidgetsBinding? binding,
  }) : _binding = binding ?? WidgetsBinding.instance;

  /// The host action to run on resume. Exceptions are swallowed because a
  /// failed catch-up is already retained by the service as its last failure.
  final Future<void> Function() onResumed;
  final void Function()? onResumeStarting;
  final Future<Set<String>> Function()? networkAddresses;
  final void Function()? onNetworkChanged;
  final Duration networkPollInterval;

  final WidgetsBinding _binding;
  bool _attached = false;
  int _attachment = 0;
  Timer? _networkTimer;
  Future<bool>? _sampling;
  Future<void>? _recovering;
  Set<String>? _addresses;

  late final _ForegroundObserver _observer = _ForegroundObserver(this);

  void attach() {
    if (_attached) return;
    _attached = true;
    _binding.addObserver(_observer);
    if (networkAddresses != null) {
      unawaited(_sampleNetwork());
      _networkTimer = Timer.periodic(networkPollInterval, (_) async {
        if (_binding.lifecycleState != AppLifecycleState.resumed) return;
        if (await _sampleNetwork()) await _recover();
      });
    }
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    _attachment++;
    _networkTimer?.cancel();
    _sampling = null;
    _recovering = null;
    _addresses = null;
    _binding.removeObserver(_observer);
  }

  Future<bool> _sampleNetwork() {
    final sample = networkAddresses;
    if (!_attached || sample == null) return Future<bool>.value(false);
    final attachment = _attachment;
    return _sampling ??=
        (() async {
          try {
            final current = await sample();
            if (!_attached || attachment != _attachment) return false;
            final previous = _addresses;
            _addresses = current;
            if (previous == null ||
                current.isEmpty ||
                (current.length == previous.length &&
                    current.containsAll(previous))) {
              return false;
            }
            onNetworkChanged?.call();
            return true;
          } catch (_) {
            return false;
          }
        })().whenComplete(() {
          if (attachment == _attachment) _sampling = null;
        });
  }

  Future<void> _recover() {
    if (!_attached) return Future<void>.value();
    final attachment = _attachment;
    return _recovering ??= Future<void>.sync(onResumed)
        .onError<Object>((_, _) {})
        .whenComplete(() {
          if (attachment == _attachment) _recovering = null;
        });
  }

  Future<void> _resume() async {
    onResumeStarting?.call();
    if (networkAddresses != null) await _sampleNetwork();
    await _recover();
  }
}

class _ForegroundObserver with WidgetsBindingObserver {
  _ForegroundObserver(this._owner);

  final ForegroundRecovery _owner;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    unawaited(_owner._resume());
  }
}
