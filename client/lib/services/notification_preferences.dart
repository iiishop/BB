import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart';

import '../models/auth_models.dart';
import '../models/conversation_models.dart';
import '../models/os_notification.dart';
import 'auth_session.dart';
import 'client_identity.dart';
import 'notification_event_bus.dart';
import 'session_store.dart';

typedef MutePreference = ({bool muted, int revision});

abstract interface class NotificationPreferenceRemote {
  Future<MutePreference> read(
    AuthIdentity identity,
    ConversationRef conversation,
  );
  Future<MutePreference> write(
    AuthIdentity identity,
    ConversationRef conversation,
    MutePreference desired,
    String operationId,
  );
}

class NotificationPreferences extends ChangeNotifier {
  NotificationPreferences({
    required this.session,
    required this.server,
    required this.remote,
    required this.directory,
  }) {
    session.addIdentityListener(_identityChanged);
    _identityChanged();
  }

  final AuthSession session;
  final Uri server;
  final NotificationPreferenceRemote remote;
  final Directory directory;
  final _confirmed = <ConversationRef, MutePreference>{};
  final _pending = <ConversationRef, bool>{};
  final _loading = <ConversationRef>{};
  final _errors = <ConversationRef, String>{};
  final _access = <ConversationRef, int>{};
  int _snapshotThrough = -1;
  bool _disposed = false;
  NotificationSettings? _settings;
  String? settingsError;
  bool savingSettings = false;

  NotificationSettings get settings =>
      _settings ?? const NotificationSettings(enabled: false);
  bool get settingsLoaded => _settings != null;
  bool muted(ConversationRef ref) =>
      _pending[ref] ?? _confirmed[ref]?.muted ?? false;
  bool mutedForDelivery(ConversationRef ref) =>
      _pending[ref] == true || _confirmed[ref]?.muted == true;
  bool loading(ConversationRef ref) =>
      _loading.contains(ref) || _pending.containsKey(ref);
  bool loaded(ConversationRef ref) => _confirmed.containsKey(ref);
  String? error(ConversationRef ref) => _errors[ref];

  File _file(AuthIdentity owner) {
    final hash = sha256.convert(utf8.encode('$server/${owner.account}'));
    return File('${directory.path}/notification-settings-$hash.json');
  }

  void _identityChanged() {
    _confirmed.clear();
    _snapshotThrough = -1;
    _pending.clear();
    _loading.clear();
    _errors.clear();
    _access.clear();
    _settings = null;
    settingsError = null;
    savingSettings = false;
    unawaited(loadSettings());
    notifyListeners();
  }

  Future<void> loadSettings() async {
    final identity = session.identity;
    if (identity == null) return;
    try {
      final file = _file(identity);
      final value = await file.exists()
          ? NotificationSettings.fromJson(
              jsonDecode(await file.readAsString()) as Map<String, dynamic>,
            )
          : const NotificationSettings();
      if (!_owns(identity) || _settings != null) return;
      _settings = value;
      settingsError = null;
    } on Object {
      if (!_owns(identity)) return;
      settingsError = '无法读取通知设置';
    }
    notifyListeners();
  }

  Future<void> saveSettings(NotificationSettings updated) async {
    final owner = session.identity;
    if (owner == null || savingSettings) return;
    final previous = _settings;
    _settings = updated;
    savingSettings = true;
    settingsError = null;
    notifyListeners();
    try {
      final file = _file(owner);
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.${newAuthGeneration()}.tmp');
      try {
        await temporary.writeAsString(
          jsonEncode(updated.toJson()),
          flush: true,
        );
        if (_owns(owner)) await SessionStore.replaceFile(temporary, file);
      } finally {
        if (await temporary.exists()) await temporary.delete();
      }
    } on Exception {
      if (_owns(owner)) {
        _settings = previous;
        settingsError = '保存失败，已恢复原设置';
      }
    } finally {
      if (_owns(owner)) {
        savingSettings = false;
        notifyListeners();
      }
    }
  }

  Future<void> load(ConversationRef ref, {bool refresh = false}) async {
    final owner = session.identity;
    if (owner == null || (!refresh && loaded(ref)) || loading(ref)) return;
    final access = _access[ref];
    _loading.add(ref);
    _errors.remove(ref);
    notifyListeners();
    try {
      final value = await remote.read(owner, ref);
      if (_owns(owner) && _access[ref] == access) _merge(ref, value);
    } on Exception catch (failure) {
      if (_owns(owner) && _access[ref] == access) {
        _errors[ref] = _loadError(failure);
      }
    } finally {
      if (_owns(owner) && _access[ref] == access) {
        _loading.remove(ref);
        notifyListeners();
      }
    }
  }

  Future<void> setMuted(ConversationRef ref, bool value) async {
    final owner = session.identity;
    final previous = _confirmed[ref];
    if (owner == null ||
        previous == null ||
        loading(ref) ||
        previous.muted == value) {
      return;
    }
    final access = _access[ref];
    _pending[ref] = value;
    _errors.remove(ref);
    notifyListeners();
    try {
      final operation = newAuthGeneration();
      final desired = (muted: value, revision: previous.revision);
      MutePreference result;
      try {
        result = await remote.write(owner, ref, desired, operation);
      } on AuthFailure catch (failure) {
        if (!_owns(owner) ||
            _access[ref] != access ||
            (failure.code != upstreamUnavailable.code &&
                failure.code != upstreamTimeout.code)) {
          rethrow;
        }
        result = await remote.write(owner, ref, desired, operation);
      }
      if (_owns(owner) && _access[ref] == access) _merge(ref, result);
    } on Exception catch (failure) {
      if (!_owns(owner) || _access[ref] != access) return;
      if (failure is NotificationRevisionConflict) {
        _merge(ref, failure.current);
        _errors[ref] = '其他设备已修改设置，已同步最新状态';
      } else {
        _errors[ref] = '保存失败，已恢复原设置';
      }
    } finally {
      if (_owns(owner) && _access[ref] == access) {
        _pending.remove(ref);
        notifyListeners();
      }
    }
  }

  int get snapshotThrough => _snapshotThrough;

  Future<void> refreshAccess(
    AuthIdentity owner,
    ConversationRef ref,
    bool active,
  ) async {
    final access = (_access[ref] ?? 0) + 1;
    _access[ref] = access;
    _confirmed.remove(ref);
    _pending.remove(ref);
    _loading.remove(ref);
    _errors.remove(ref);
    if (active) {
      try {
        final value = await remote.read(owner, ref);
        if (_owns(owner) && _access[ref] == access) _merge(ref, value);
      } on AuthFailure catch (failure) {
        // A later leave can make an older join inaccessible at replay time.
        if (failure.status != 404) rethrow;
      }
    }
    if (_owns(owner) && _access[ref] == access) notifyListeners();
  }

  int replaceSnapshot(Map<String, dynamic> data) {
    final through = data['event_id'];
    final items = data['items'];
    if (through is! int || through < 0 || items is! List) {
      throw upstreamMalformed;
    }
    final snapshot = <ConversationRef, MutePreference>{};
    for (final item in items) {
      if (item is! Map<String, dynamic>) throw upstreamMalformed;
      final ref = ConversationRef.fromJson(item['conversation']);
      if (snapshot.containsKey(ref)) throw upstreamMalformed;
      snapshot[ref] = decodeMutePreference(item);
    }
    _confirmed
      ..clear()
      ..addAll(snapshot);
    _snapshotThrough = through;
    notifyListeners();
    return through;
  }

  void apply(NotificationFact fact) {
    if (fact.type != 'conversation.notification_preference_changed' ||
        fact.eventId <= _snapshotThrough) {
      return;
    }
    final ref = ConversationRef.fromJson(fact.data['conversation']);
    _merge(ref, decodeMutePreference(fact.data));
    notifyListeners();
  }

  void _merge(ConversationRef ref, MutePreference value) {
    if ((_confirmed[ref]?.revision ?? -1) < value.revision) {
      _confirmed[ref] = value;
    }
  }

  bool _owns(AuthIdentity owner) => !_disposed && session.isCurrent(owner);

  String _loadError(Exception failure) => switch (failure) {
    AuthFailure(status: 404) => '当前服务器或会话无法提供免打扰设置',
    _ => '无法读取免打扰设置',
  };

  @override
  void dispose() {
    _disposed = true;
    session.removeIdentityListener(_identityChanged);
    super.dispose();
  }
}

class NotificationRevisionConflict implements Exception {
  const NotificationRevisionConflict(this.current);
  final MutePreference current;
}

MutePreference decodeMutePreference(Map<String, dynamic> data) {
  final muted = data['muted'];
  final revision = data['revision'];
  if (muted is! bool || revision is! int || revision < 0) {
    throw upstreamMalformed;
  }
  return (muted: muted, revision: revision);
}
