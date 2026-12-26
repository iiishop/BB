import 'dart:async';
import 'dart:collection';

import '../models/conversation_models.dart';
import '../models/os_notification.dart';

typedef NotificationFact = ({
  String account,
  int eventId,
  String type,
  DateTime occurredAt,
  Map<String, dynamic> data,
});

typedef SourceAdapter = NotifyEvent? Function(NotificationFact);
typedef NotificationActivation = FutureOr<void> Function(NotifyEvent event);

abstract interface class PlatformNotificationSink {
  Stream<String> get activations;
  Future<void> show(PresentedNotification notification);
  Future<void> cancel(String id);
}

class NotificationPolicy {
  const NotificationPolicy();

  String? present(
    NotifyEvent event, {
    required DateTime now,
    required NotificationSettings settings,
    required bool watching,
    required bool muted,
  }) {
    if (event.cancel ||
        (event.expiresAt != null && !event.expiresAt!.isAfter(now)) ||
        !settings.enabled ||
        settings.disabled.contains(event.category) ||
        (event.category.isSpace && !settings.spaceEnabled) ||
        watching ||
        (muted &&
            !(event.category == NotifyCategory.group && event.mentionsMe))) {
      return null;
    }
    return settings.hideDetails
        ? event.category.summary
        : event.detail ?? event.category.summary;
  }
}

class NotificationEventBus {
  NotificationEventBus({
    required this.sink,
    required this.settings,
    required this.watching,
    required this.muted,
    required this.activate,
    required this.activationAllowed,
    this.admitUrgent,
    this.remember,
    this.forget,
    this.pendingInitialActivation,
    Iterable<SourceAdapter> adapters = const [],
    DateTime Function()? clock,
  }) : _adapters = adapters.toList(),
       _now = clock ?? DateTime.now {
    _activations = sink.activations.listen((id) => unawaited(open(id)));
  }

  final PlatformNotificationSink sink;
  final NotificationSettings Function() settings;
  final bool Function(ConversationRef) watching;
  final bool Function(ConversationRef) muted;
  final NotificationActivation activate;
  final bool Function()? admitUrgent;
  final Future<void> Function(String, NotificationTarget)? remember;
  final Future<void> Function(String)? forget;
  final String? Function()? pendingInitialActivation;
  final Future<bool> Function(NotifyEvent) activationAllowed;
  final DateTime Function() _now;
  final List<SourceAdapter> _adapters;
  final _versions = <NotificationKey, ({int revision, bool terminal})>{};
  final _visible =
      <
        NotificationKey,
        ({String id, NotifyEvent event, Timer? expiry, bool mayShowDetails})
      >{};
  final _retiredThrough = <String, int>{};
  final _shownAt = Queue<DateTime>();
  final _recentConversations = <ConversationRef, (NotificationKey, DateTime)>{};
  static const _rateWindow = Duration(seconds: 20);
  late final StreamSubscription<String> _activations;
  Future<void> _serial = Future.value();
  NotificationAccount? _account;
  String? _generation;
  String? _openingInitialId;
  ({String id, NotificationKey key, NotifyEvent event})? _withdrawnInitial;
  int _nextId = 0;

  void register(SourceAdapter adapter) => _adapters.add(adapter);

  Future<void> setIdentity(NotificationAccount? account, String? generation) {
    if (_account == account && _generation == generation) return _serial;
    _account = account;
    _generation = generation;
    _openingInitialId = null;
    _withdrawnInitial = null;
    return _enqueue(() async {
      for (final key in _visible.keys.toList()) {
        await _cancel(key);
      }
      _versions.clear();
      _retiredThrough.clear();
      _shownAt.clear();
      _recentConversations.clear();
    });
  }

  Future<void> restore(
    Map<String, NotificationTarget> targets,
    String generation,
  ) => _enqueue(() async {
    final account = _account;
    if (account == null || generation != _generation) return;
    for (final entry in targets.entries) {
      if (generation != _generation) return;
      final target = entry.value;
      final event = target.event;
      final key = event.key(account);
      _versions[key] = (revision: event.revision, terminal: false);
      _visible[key] = (
        id: entry.key,
        event: event,
        expiry: _expiry(key, entry.key, event.expiresAt),
        mayShowDetails: target.mayShowDetails,
      );
      if (event.expiresAt?.isAfter(_now()) == false) await _cancel(key);
    }
  });

  Future<void> dispatch(
    Iterable<NotificationFact> facts,
    String generation,
  ) => _enqueue(() async {
    final account = _account;
    if (account == null || generation != _generation) return;
    final latest = <String, (NotificationKey, NotifyEvent, bool)>{};
    final now = _now();
    _recentConversations.removeWhere(
      (_, item) => now.difference(item.$2) >= _rateWindow,
    );
    for (final fact in facts) {
      if (generation != _generation) return;
      for (final adapter in _adapters) {
        final NotifyEvent? event;
        try {
          event = adapter(fact);
        } on FormatException {
          continue;
        } on TypeError {
          continue;
        }
        if (event == null) continue;
        final key = event.key(account);
        final previous = _versions[key];
        final conversation = event.conversation;
        if (event.cancelConversation && conversation != null) {
          _retiredThrough[conversation.id] = fact.eventId;
          if (_withdrawnInitial?.event.conversation == conversation) {
            await _discardWithdrawnInitial();
          }
          for (final shown in _visible.entries.toList()) {
            if (shown.value.event.conversation == conversation) {
              await _cancel(shown.key);
            }
          }
          latest.removeWhere((_, item) => item.$2.conversation == conversation);
          continue;
        }
        if (previous != null && !event.cancel && _isMessage(event)) continue;
        if (previous != null &&
            (previous.revision > event.revision ||
                (previous.revision == event.revision &&
                    (previous.terminal || !event.cancel)) ||
                (previous.terminal &&
                    (event.urgent ||
                        event.category == NotifyCategory.direct ||
                        event.category == NotifyCategory.group)))) {
          continue;
        }
        _versions.remove(key);
        _versions[key] = (revision: event.revision, terminal: event.cancel);
        if (_versions.length > 4096) _versions.remove(_versions.keys.first);
        if (event.cancel) {
          await _cancel(key);
          latest.removeWhere((_, item) => item.$1 == key);
          continue;
        }
        final ref = event.conversation;
        if (ref != null && (_retiredThrough[ref.id] ?? -1) >= fact.eventId) {
          continue;
        }
        if (!event.urgent &&
            (now.difference(event.occurredAt) > const Duration(minutes: 2) ||
                event.occurredAt.difference(now) >
                    const Duration(minutes: 1))) {
          continue;
        }
        if (event.urgent && admitUrgent?.call() == false) continue;
        if (_presentationBody(event, settings()) == null) continue;
        final bucket = switch (event.category) {
          NotifyCategory.direct ||
          NotifyCategory.group when ref != null => ref.id,
          _ => '${event.category.name}:${event.entityId}',
        };
        final updateOnly = event.silentUpdate && (latest[bucket]?.$3 ?? true);
        latest[bucket] = (key, event, updateOnly);
      }
    }
    for (final (key, event, updateOnly) in latest.values) {
      if (generation != _generation) return;
      if (event.urgent && admitUrgent?.call() == false) continue;
      final ref = event.conversation;
      var body = _presentationBody(event, settings());
      if (body == null) continue;
      while (_shownAt.isNotEmpty &&
          now.difference(_shownAt.first) >= _rateWindow) {
        _shownAt.removeFirst();
      }
      final recent = ref != null && _isMessage(event)
          ? _recentConversations[ref]
          : null;
      final existingKey = _visible.containsKey(key) ? key : recent?.$1;
      final existing = _visible[existingKey];
      if (existing == null && updateOnly) continue;
      if (!event.urgent && existing == null && _shownAt.length >= 4) continue;
      if (existing == null && _visible.length >= 64) {
        await _cancel(_visible.keys.first);
        if (generation != _generation) return;
      }
      final id = existing?.id ?? '$generation-${_nextId++}';
      // A platform may leave the old text in place on a silent update.
      final previouslyDetailed = existing?.mayShowDetails == true;
      var mayShowDetails = previouslyDetailed || body != event.category.summary;
      while (true) {
        await remember?.call(id, (
          event: event,
          mayShowDetails: mayShowDetails,
        ));
        body =
            generation == _generation &&
                (!event.urgent || admitUrgent?.call() != false)
            ? _presentationBody(event, settings())
            : null;
        if (body == null) break;
        final currentDetails =
            previouslyDetailed || body != event.category.summary;
        if (currentDetails == mayShowDetails) break;
        // Keep the saved privacy state aligned with the body before showing it.
        mayShowDetails = currentDetails;
      }
      if (body == null) {
        if (existing != null) {
          await _cancel(existingKey!);
        } else {
          await forget?.call(id);
        }
        continue;
      }
      if (existing != null && existingKey != key) _visible.remove(existingKey);
      if (ref != null && _isMessage(event)) {
        _recentConversations[ref] = (
          key,
          existing == null ? now : recent?.$2 ?? now,
        );
      }
      if (!event.urgent && existing == null) _shownAt.add(now);
      existing?.expiry?.cancel();
      final expiresAt = event.expiresAt;
      _visible[key] = (
        id: id,
        event: event,
        expiry: _expiry(key, id, expiresAt),
        mayShowDetails: mayShowDetails,
      );
      await sink.show((
        id: id,
        body: body,
        urgent: event.urgent,
        silent: existing != null,
        expiresAt: expiresAt,
      ));
    }
  });

  String? _presentationBody(
    NotifyEvent event,
    NotificationSettings preferences, {
    bool checkViewport = true,
  }) {
    final ref = event.conversation;
    return const NotificationPolicy().present(
      event,
      now: _now(),
      settings: preferences,
      watching: checkViewport && ref != null && watching(ref),
      muted: ref != null && muted(ref),
    );
  }

  bool _isMessage(NotifyEvent event) =>
      event.category == NotifyCategory.direct ||
      event.category == NotifyCategory.group;

  Timer? _expiry(NotificationKey key, String id, DateTime? until) {
    if (until == null) return null;
    return Timer(until.difference(_now()), () {
      unawaited(
        _enqueue(() async {
          if (_visible[key]?.id == id) await _cancel(key);
        }),
      );
    });
  }

  Future<void> cancelCalls() => _enqueue(() async {
    if (_withdrawnInitial?.event.category == NotifyCategory.call) {
      await _discardWithdrawnInitial();
    }
    for (final key
        in _visible.keys
            .where((key) => key.category == NotifyCategory.call)
            .toList()) {
      await _cancel(key);
    }
  });

  Future<void> refreshPolicy() {
    final generation = _generation;
    return _enqueue(() async {
      if (generation != _generation) return;
      final withdrawn = _withdrawnInitial;
      if (withdrawn != null &&
          _presentationBody(
                withdrawn.event,
                settings(),
                checkViewport: false,
              ) ==
              null) {
        await _discardWithdrawnInitial();
      }
      for (final entry in _visible.entries.toList()) {
        if (generation != _generation) return;
        final preferences = settings();
        final notice = entry.value;
        final allowed =
            _presentationBody(
              notice.event,
              preferences,
              checkViewport: false,
            ) !=
            null;
        if (!allowed || (preferences.hideDetails && notice.mayShowDetails)) {
          await _cancel(entry.key, forPrivacy: allowed);
        }
      }
    });
  }

  Future<void> openInitial(String id) async {
    final generation = _generation;
    _openingInitialId = id;
    try {
      await _open(id, initial: true);
    } finally {
      if (generation == _generation && _openingInitialId == id) {
        _openingInitialId = null;
        await _discardWithdrawnInitial();
      }
    }
  }

  NotifyEvent? _activationEvent(String id, bool initial) {
    final withdrawn = _withdrawnInitial;
    if (withdrawn != null && withdrawn.id == id) {
      return initial ? withdrawn.event : null;
    }
    return _visible.values.where((item) => item.id == id).firstOrNull?.event;
  }

  Future<void> open(String id) => _open(id, initial: false);

  int _activationTicket = 0;

  Future<void> _open(String id, {required bool initial}) async {
    final generation = _generation;
    final event = _activationEvent(id, initial);
    if (generation == null || event == null || !_activationUnexpired(event)) {
      return;
    }
    final ticket = ++_activationTicket;
    try {
      final valid = await activationAllowed(event);
      if (valid &&
          ticket == _activationTicket &&
          generation == _generation &&
          _activationUnexpired(event) &&
          _activationEvent(id, initial) != null) {
        await activate(event);
      }
    } on Exception {
      // An offline or inaccessible target is never opened from cached authority.
    }
  }

  bool _activationUnexpired(NotifyEvent event) =>
      event.expiresAt?.isAfter(_now()) ?? true;

  Future<void> _discardWithdrawnInitial() async {
    final withdrawn = _withdrawnInitial;
    _withdrawnInitial = null;
    if (withdrawn != null) await forget?.call(withdrawn.id);
  }

  Future<void> _cancel(NotificationKey key, {bool forPrivacy = false}) async {
    final generation = _generation;
    if (_withdrawnInitial?.key == key) await _discardWithdrawnInitial();
    final previous = _visible.remove(key);
    if (previous == null) return;
    previous.expiry?.cancel();
    final retainInitial =
        forPrivacy &&
        generation == _generation &&
        (pendingInitialActivation?.call() == previous.id ||
            _openingInitialId == previous.id);
    if (retainInitial) {
      _withdrawnInitial = (id: previous.id, key: key, event: previous.event);
    }
    try {
      await sink.cancel(previous.id);
    } on Exception {
      // Other outstanding handles still need to be cancelled on logout.
    }
    if (!retainInitial) await forget?.call(previous.id);
  }

  Future<void> _enqueue(Future<void> Function() action) {
    _serial = _serial.then((_) => action()).onError<Exception>((_, _) {});
    return _serial;
  }

  Future<void> dispose() async {
    await _activations.cancel();
    await setIdentity(null, null);
  }
}
