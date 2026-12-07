import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../models/auth_models.dart';
import 'auth_session.dart';
import 'chat_delivery_remote.dart';
import 'http_transport.dart';
import 'notification_event_bus.dart';

abstract interface class PushProvider {
  Future<int> head(AuthIdentity owner);
  Future<NotificationReplayPage> replay(AuthIdentity owner, int after);
  Future<Stream<void>> hints(AuthIdentity owner);
}

typedef NotificationReplayPage = ({
  int next,
  bool more,
  List<NotificationFact> facts,
});

class HttpNotificationPushProvider implements PushProvider {
  HttpNotificationPushProvider(this.remote);

  final ChatDeliveryRemote remote;

  static const _include = {
    'include_groups': 'true',
    'include_notice_changes': 'true',
    'include_calls': 'true',
    'include_federation': 'true',
    'include_notification_preferences': 'true',
  };

  @override
  Future<int> head(AuthIdentity owner) async {
    final page = await remote.request(
      owner.token,
      '/events/head',
      query: _include,
    );
    final id = page['event_id'];
    if (id is! int || id < 0) throw upstreamMalformed;
    return id;
  }

  @override
  Future<NotificationReplayPage> replay(AuthIdentity owner, int after) async {
    final page = await remote.request(
      owner.token,
      '/events',
      query: {..._include, 'after_event_id': '$after'},
    );
    final next = page['next_event_id'];
    final more = page['has_more'];
    if (next is! int ||
        more is! bool ||
        next < after ||
        (more && next == after)) {
      throw upstreamMalformed;
    }
    final facts = <NotificationFact>[];
    var last = after;
    for (final item in ChatDeliveryRemote.jsonItems(page)) {
      final id = item['event_id'];
      final type = item['type'];
      final timestamp = item['occurred_at'];
      final time = timestamp is String ? DateTime.tryParse(timestamp) : null;
      if (id is! int ||
          id <= last ||
          id > next ||
          type is! String ||
          time == null) {
        throw upstreamMalformed;
      }
      last = id;
      facts.add((
        account: owner.account,
        eventId: id,
        type: type,
        occurredAt: time.toUtc(),
        data: item,
      ));
    }
    return (next: next, more: more, facts: facts);
  }

  @override
  Future<Stream<void>> hints(AuthIdentity owner) async {
    final WebSocket socket = await remote.api.connectAllEvents(
      owner.token,
      includeNoticeChanges: true,
      includeFederation: true,
      includeCalls: true,
      includeNotificationPreferences: true,
    );
    // Cancellation closes the transport even when an old handshake completes
    // after an account change.
    return Stream<void>.multi((controller) {
      final subscription = socket.listen(
        (_) => controller.add(null),
        onDone: controller.close,
        onError: controller.addError,
      );
      controller.onCancel = () async {
        await subscription.cancel();
        unawaited(socket.close());
      };
    });
  }
}

class NotificationReplay {
  NotificationReplay({
    required this.provider,
    required this.owner,
    required this.commit,
    required this.onUnauthorized,
    this.afterSnapshot,
    this.savedCursor,
    this.saveCursor,
    this.interval = const Duration(seconds: 3),
    this.onAuthenticatedActivity,
  });

  final PushProvider provider;
  final AuthIdentity owner;
  final Future<void> Function(List<NotificationFact>) commit;
  final void Function() onUnauthorized;
  final Future<int?> Function()? afterSnapshot;
  final int? savedCursor;
  final Future<void> Function(int)? saveCursor;
  final Duration interval;
  final void Function(AuthIdentity)? onAuthenticatedActivity;
  final _cancel = RequestCancellation();
  final _jitter = Random();
  StreamSubscription<void>? _socket;
  Timer? _poll;
  Timer? _retry;
  bool _connecting = false;
  bool _pending = false;
  bool _running = false;
  int _failures = 0;
  DateTime? _nextRead;
  int? _cursor;

  void start() {
    _poll ??= Timer.periodic(interval, (_) {
      wake();
      unawaited(_connect());
    });
    wake();
    unawaited(_connect());
  }

  void wake({bool networkChanged = false}) {
    if (_cancel.isCancelled) return;
    if (networkChanged) _nextRead = null;
    if (_nextRead?.isAfter(DateTime.now()) ?? false) return;
    _pending = true;
    if (!_running) unawaited(_drain());
  }

  Future<void> _drain() async {
    _running = true;
    try {
      while (_pending && !_cancel.isCancelled) {
        _pending = false;
        if (_cursor == null) {
          final head = await _cancel.run(() => provider.head(owner));
          if (_cancel.isCancelled) return;
          final recover = afterSnapshot;
          final snapshot = recover == null ? null : await _cancel.run(recover);
          final boundary = snapshot ?? head;
          _cursor = (savedCursor != null && savedCursor! <= boundary)
              ? savedCursor
              : boundary;
        }
        final after = _cursor!;
        if (_cancel.isCancelled) return;
        final page = await _cancel.run(() => provider.replay(owner, after));
        if (_cancel.isCancelled) return;
        await commit(page.facts);
        if (_cancel.isCancelled) return;
        _cursor = page.next;
        await saveCursor?.call(page.next);
        if (!_cancel.isCancelled && page.facts.isNotEmpty) {
          onAuthenticatedActivity?.call(owner);
        }
        _pending = _pending || page.more;
        _failures = 0;
      }
    } on AuthFailure catch (failure) {
      if (_cancel.isCancelled) return;
      if (failure.status == 401) {
        stop();
        onUnauthorized();
      } else {
        _backOff();
      }
    } on Exception {
      if (!_cancel.isCancelled) _backOff();
    } finally {
      _running = false;
    }
  }

  void _backOff() {
    final seconds = min(30, 1 << min(_failures++, 5));
    _nextRead = DateTime.now().add(
      Duration(
        milliseconds: seconds * 500 + _jitter.nextInt(seconds * 500 + 1),
      ),
    );
  }

  Future<void> _connect() async {
    if (_cancel.isCancelled ||
        _connecting ||
        _socket != null ||
        _retry != null) {
      return;
    }
    _connecting = true;
    try {
      final stream = await provider.hints(owner);
      final subscription = stream.listen(
        (_) => wake(),
        onDone: _disconnected,
        onError: (_) => _disconnected(),
        cancelOnError: true,
      );
      if (_cancel.isCancelled) {
        await subscription.cancel();
      } else {
        _socket = subscription;
        onAuthenticatedActivity?.call(owner);
        wake();
      }
    } on Exception {
      _disconnected();
    } finally {
      _connecting = false;
    }
  }

  void _disconnected() {
    unawaited(_socket?.cancel());
    _socket = null;
    if (!_cancel.isCancelled) {
      _retry ??= Timer(Duration(seconds: 3 + _jitter.nextInt(5)), () {
        _retry = null;
        unawaited(_connect());
      });
    }
  }

  void stop() {
    _cancel.cancel();
    _poll?.cancel();
    _retry?.cancel();
    unawaited(_socket?.cancel());
  }
}
