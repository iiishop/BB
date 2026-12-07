import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/auth_models.dart';
import '../models/conversation_models.dart';
import '../models/os_notification.dart';
import 'auth_session.dart';
import 'chat_api_client.dart';
import 'chat_delivery_remote.dart';
import 'notification_event_bus.dart';
import 'notification_checkpoint.dart';
import 'notification_preferences.dart';
import 'notification_replay.dart';
import 'notification_sources.dart';
import 'os_notification_platform.dart';

class HttpNotificationPreferences implements NotificationPreferenceRemote {
  const HttpNotificationPreferences(this.api);
  final ChatApiClient api;

  @override
  Future<MutePreference> read(
    AuthIdentity identity,
    ConversationRef conversation,
  ) async => decodeMutePreference(
    await api.notificationPreference(
      token: identity.token,
      conversation: conversation,
    ),
  );

  @override
  Future<MutePreference> write(
    AuthIdentity identity,
    ConversationRef conversation,
    MutePreference desired,
    String operationId,
  ) async {
    final data = await api.notificationPreference(
      token: identity.token,
      conversation: conversation,
      update: {
        'muted': desired.muted,
        'expected_revision': desired.revision,
        'operation_id': operationId,
      },
    );
    if (data case {
      'error': {'code': 'revision_conflict'},
      'current': final Map<String, dynamic> current,
    }) {
      throw NotificationRevisionConflict(decodeMutePreference(current));
    }
    if (data.containsKey('error')) {
      throw upstreamMalformed;
    }
    return decodeMutePreference(data);
  }
}

/// Owns one GUI/Android event worker for the authenticated session. The native
/// Android lease keeps the same Flutter engine available in the background.
class NotificationRuntime {
  NotificationRuntime({
    required this.session,
    required this.api,
    required this.platform,
    required this.directory,
    required this.onCall,
    required this.recoverRinging,
    required this.isRinging,
    this.onAuthenticatedActivity,
  }) {
    preferences = NotificationPreferences(
      session: session,
      server: api.baseUri,
      remote: HttpNotificationPreferences(api),
      directory: directory,
    );
    _bus = NotificationEventBus(
      sink: platform,
      settings: () => preferences.settings,
      watching: (ref) =>
          platform.isViewing.value &&
          _viewports.values.any((provider) => provider() == ref),
      muted: preferences.mutedForDelivery,
      activationAllowed: _allowed,
      activate: (event) async {
        final owner = _owner;
        await platform.reveal();
        if (owner != null && _owns(owner)) _activation.add(event);
      },
      adapters: notificationSources,
      admitUrgent: () => !Platform.isAndroid || !platform.isViewing.value,
      remember: (id, target) async {
        await _checkpoint?.remember(id, target);
      },
      forget: (id) async {
        await _checkpoint?.forget(id);
      },
      pendingInitialActivation: () => platform.pendingInitialActivation,
    );
    preferences.addListener(_preferenceChanged);
    session.addIdentityListener(_identityChanged);
    platform.isViewing.addListener(_foregroundChanged);
    _identityChanged();
  }

  final Directory directory;
  final AuthSession session;
  final ChatApiClient api;
  final OsNotificationPlatform platform;
  final void Function(AuthIdentity, ServerEvent) onCall;
  final Future<void> Function(AuthIdentity) recoverRinging;
  final bool Function(String?) isRinging;
  final void Function(AuthIdentity)? onAuthenticatedActivity;
  late final NotificationPreferences preferences;
  late final NotificationEventBus _bus;
  late final _provider = HttpNotificationPushProvider(ChatDeliveryRemote(api));
  final _viewports = <Object, ConversationRef? Function()>{};
  final _events = StreamController<(AuthIdentity, ServerEvent)>.broadcast();
  final _activation = StreamController<NotifyEvent>.broadcast();
  Stream<(AuthIdentity, ServerEvent)> get events => _events.stream;
  Stream<NotifyEvent> get activations => _activation.stream;

  AuthIdentity? _owner;
  String? _stableUserId;
  NotificationCheckpoint? _checkpoint;
  Future<void> _retired = Future.value();
  bool _checkedPendingActivation = false;
  bool _snapshotted = false;
  NotificationReplay? _worker;
  Map<String, String>? _lease;
  Timer? _retry;
  bool _disposed = false;
  Future<void> _leaseChanges = Future.value();
  bool _authorized = false;
  bool _leaseActive = false;
  Map<String, bool>? permissionState;
  final permissionChanges = ValueNotifier<int>(0);
  bool guidanceDismissed = false;

  void viewport(Object id, ConversationRef? Function()? provider) {
    if (provider == null) {
      _viewports.remove(id);
    } else {
      _viewports[id] = provider;
    }
  }

  void _identityChanged() {
    _worker?.stop();
    _worker = null;
    _retry?.cancel();
    _authorized = false;
    _snapshotted = false;
    _checkedPendingActivation = false;
    platform.closeActivations();
    _owner = session.identity;
    _stableUserId = null;
    final previous = _checkpoint;
    _checkpoint = null;
    final clearing = _bus.setIdentity(null, null);
    _retired = _retired.then((_) async {
      await clearing;
      for (final id in previous?.targets.keys ?? <String>[]) {
        try {
          await platform.cancel(id);
        } on Exception {
          // Keep clearing the remaining OS handles.
        }
      }
      await previous?.retire();
    });
    _syncLease();
    final owner = _owner;
    if (!_disposed && owner != null) unawaited(_start(owner));
  }

  Future<void> _start(AuthIdentity owner) async {
    try {
      final user = await api.applicationUserId(token: owner.token);
      await _retired;
      if (!_owns(owner)) return;
      final checkpoint = _checkpoint = NotificationCheckpoint(
        directory,
        api.baseUri,
        owner,
      );
      final cursor = await checkpoint.load();
      if (!_owns(owner)) return;
      await _bus.setIdentity((
        homeServer: api.baseUri,
        stableUserId: user,
      ), owner.authGeneration);
      if (!_owns(owner)) return;
      await _bus.restore(checkpoint.targets, owner.authGeneration);
      if (!_owns(owner)) return;
      _stableUserId = user;
      _authorized = true;
      _syncLease();
      _worker = NotificationReplay(
        provider: _provider,
        owner: owner,
        onAuthenticatedActivity: onAuthenticatedActivity,
        commit: (facts) => _commit(owner, facts),
        onUnauthorized: _revoke,
        savedCursor: cursor,
        saveCursor: checkpoint.advance,
        afterSnapshot: () async {
          int? boundary;
          try {
            final snapshot = await api.notificationPreferenceSnapshot(
              token: owner.token,
            );
            if (_owns(owner)) boundary = preferences.replaceSnapshot(snapshot);
          } on AuthFailure catch (failure) {
            // Older servers have no preference or recipient event projection.
            if (failure.status != 404) rethrow;
          }
          if (!_owns(owner)) return null;
          await preferences.loadSettings();
          if (!_owns(owner)) return null;
          if (preferences.settingsLoaded) await _bus.refreshPolicy();
          if (!_owns(owner)) return null;
          await recoverRinging(owner);
          if (_owns(owner)) {
            _snapshotted = true;
            openPending();
          }
          return boundary;
        },
      )..start();
    } on AuthFailure catch (failure) {
      if (!_owns(owner)) return;
      if (failure.status == 401) {
        _revoke();
      } else {
        _retry = Timer(
          const Duration(seconds: 5),
          () => unawaited(_start(owner)),
        );
      }
    } on Exception {
      if (_owns(owner)) {
        _retry = Timer(
          const Duration(seconds: 5),
          () => unawaited(_start(owner)),
        );
      }
    }
  }

  void _revoke() {
    _authorized = false;
    _syncLease();
    unawaited(_bus.setIdentity(null, null));
  }

  Future<void> _commit(AuthIdentity owner, List<NotificationFact> facts) async {
    for (final fact in facts) {
      if (!_owns(owner)) return;
      try {
        if (fact.type == 'conversation.notification_preference_changed') {
          preferences.apply(fact);
          continue;
        }
        final event = ServerEvent.fromJson(fact.data);
        if (event.conversation case final conversation?
            when event.isAccessChanged &&
                fact.eventId > preferences.snapshotThrough) {
          await preferences.refreshAccess(owner, conversation, event.active!);
        }
        if (!_owns(owner)) return;
        if (event.call != null) {
          onCall(owner, event);
        } else {
          _events.add((owner, event));
        }
      } on FormatException {
        // Optional sources have their own projection and decoder.
      }
    }
    if (_owns(owner)) await _bus.dispatch(facts, owner.authGeneration);
  }

  bool _owns(AuthIdentity owner) => !_disposed && session.isCurrent(owner);

  Future<bool> _allowed(NotifyEvent event) async {
    final owner = _owner;
    if (!_authorized || owner == null || !_owns(owner)) return false;
    final ref = event.conversation;
    if (ref != null) {
      await api.conversationHistory(
        token: owner.token,
        conversation: ref,
        limit: 1,
      );
    } else if (event.category.isSpace ||
        event.category == NotifyCategory.enrollment) {
      final validator = validateNotice;
      if (validator == null ||
          !await _recipientNoticeStillActive(owner, event) ||
          !_owns(owner) ||
          !await validator(event)) {
        return false;
      }
    } else {
      return false;
    }
    return _authorized &&
        _owns(owner) &&
        (event.category != NotifyCategory.call || isRinging(event.targetId));
  }

  Future<bool> _recipientNoticeStillActive(
    AuthIdentity owner,
    NotifyEvent event,
  ) async {
    // The business stream retains the latest projection for the recipient.
    // Its revision is also the event position, even when a notice was updated.
    var after = event.revision - 1;
    while (_owns(owner)) {
      final page = await _provider.replay(owner, after);
      for (final fact in page.facts) {
        if (fact.data['notice_id'] == event.targetId) {
          return fact.data['action'] == 'show' ||
              fact.data['action'] == 'update';
        }
      }
      if (!page.more) return false;
      after = page.next;
    }
    return false;
  }

  Future<bool> Function(NotifyEvent)? validateNotice;

  void _preferenceChanged() {
    if (_snapshotted || preferences.settingsLoaded) {
      unawaited(_bus.refreshPolicy());
    }
    _syncLease();
  }

  void _foregroundChanged() {
    if (platform.isViewing.value) {
      _worker?.wake();
      if (Platform.isAndroid) {
        unawaited(_bus.cancelCalls());
        unawaited(refreshPermissions());
      }
    }
  }

  void openPending() {
    if (!_snapshotted ||
        _checkedPendingActivation ||
        !_activation.hasListener) {
      return;
    }
    _checkedPendingActivation = true;
    if (platform.takeInitialActivation() case final id?) {
      unawaited(_bus.openInitial(id));
    }
  }

  Future<void> cancelCalls() async {
    await platform.dismissLockscreen();
    await _bus.cancelCalls();
  }

  void networkChanged() => _worker?.wake(networkChanged: true);

  Future<void> refreshPermissions() async {
    if (_disposed || !Platform.isAndroid) return;
    try {
      permissionState = await platform.androidPermissions();
    } on Exception {
      permissionState = null;
    }
    if (_disposed) return;
    permissionChanges.value++;
    _syncLease();
  }

  void dismissGuidance() {
    guidanceDismissed = true;
    permissionChanges.value++;
  }

  void _syncLease() {
    if (!Platform.isAndroid) return;
    _leaseChanges = _leaseChanges.then((_) async {
      final owner = _owner;
      final canRetain =
          !_disposed &&
          _authorized &&
          owner != null &&
          preferences.settings.enabled &&
          permissionState?['notifications'] == true;
      if (_lease case final lease?
          when !canRetain || lease['authGeneration'] != owner.authGeneration) {
        _lease = null;
        _leaseActive = false;
        await platform.lease(
          lease,
          active: false,
          retire:
              _disposed ||
              !_authorized ||
              lease['authGeneration'] != owner?.authGeneration,
        );
      }
      if (canRetain &&
          !_leaseActive &&
          platform.isViewing.value &&
          _owns(owner)) {
        final request = {
          'server': api.baseUri.toString(),
          'user': _stableUserId!,
          'authGeneration': owner.authGeneration,
        };
        _lease = request;
        _leaseActive = await platform.lease(request, active: true);
      }
    });
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    session.removeIdentityListener(_identityChanged);
    platform.isViewing.removeListener(_foregroundChanged);
    preferences.removeListener(_preferenceChanged);
    _worker?.stop();
    _retry?.cancel();
    platform.closeActivations();
    _syncLease();
    await _bus.dispose();
    await _retired;
    await _leaseChanges;
    preferences.dispose();
    permissionChanges.dispose();
    await _events.close();
    await _activation.close();
  }
}
