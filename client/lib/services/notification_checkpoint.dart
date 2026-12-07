import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../models/conversation_models.dart';
import '../models/os_notification.dart';
import 'auth_session.dart';
import 'client_identity.dart';
import 'session_store.dart';

/// Minimal durable delivery state scoped to a credential lineage. A later
/// process can resolve an opaque system activation after restoring that same
/// credential. A different login can never read these targets.
class NotificationCheckpoint {
  NotificationCheckpoint(Directory directory, Uri server, AuthIdentity owner)
    : _file = File(
        '${directory.path}/notification-checkpoint-${sha256.convert(utf8.encode('$server/${owner.account}'))}.json',
      ),
      _lineage = sha256.convert(utf8.encode(owner.token)).toString();

  final File _file;
  final String _lineage;
  final _targets = <String, NotificationTarget>{};
  int? _cursor;
  Future<void> _writes = Future.value();
  bool _retired = false;

  Future<int?> load() async {
    try {
      final data = jsonDecode(await _file.readAsString());
      if (data is! Map<String, dynamic> ||
          data['lineage'] != _lineage ||
          _retired) {
        return null;
      }
      final cursor = data['cursor'];
      if (cursor is int && cursor >= 0) _cursor = cursor;
      final saved = data['targets'];
      if (saved is Map<String, dynamic>) {
        for (final entry in saved.entries.take(64)) {
          if (entry.value is! Map<String, dynamic>) continue;
          final target = entry.value as Map<String, dynamic>;
          final kind = NotifyCategory.values
              .where((kind) => kind.name == target['category'])
              .firstOrNull;
          final time = DateTime.tryParse(target['time'] as String? ?? '');
          if (kind == null ||
              time == null ||
              DateTime.now().difference(time) > const Duration(days: 1)) {
            continue;
          }
          _targets[entry.key] = (
            event: NotifyEvent(
              category: kind,
              entityId: target['entity'] as String,
              revision: target['revision'] as int,
              occurredAt: time,
              conversation: target['conversation'] == null
                  ? null
                  : ConversationRef.parseId(target['conversation'] as String),
              targetId: target['target'] as String?,
              spacePostKey: target['space_post'] as String?,
              spaceCommentKey: target['space_comment'] as String?,
              expiresAt: DateTime.tryParse(target['expires'] as String? ?? ''),
            ),
            mayShowDetails: target['may_show_details'] != false,
          );
        }
      }
    } on Exception {
      // A missing, invalid or unreadable checkpoint falls back to a snapshot.
    } on TypeError {
      _targets.clear();
      _cursor = null;
    }
    return _cursor;
  }

  Map<String, NotificationTarget> get targets => Map.unmodifiable(_targets);

  NotifyEvent? lookup(String id) => _retired ? null : _targets[id]?.event;

  Future<void> advance(int cursor) {
    if (_retired || _cursor == cursor) return Future.value();
    _cursor = cursor;
    return _write();
  }

  Future<void> remember(String id, NotificationTarget target) {
    if (_retired) return Future.value();
    if (!_targets.containsKey(id) && _targets.length >= 64) {
      _targets.remove(_targets.keys.first);
    }
    _targets[id] = target;
    return _write();
  }

  Future<void> forget(String id) {
    if (_targets.remove(id) != null && !_retired) return _write();
    return Future.value();
  }

  Future<void> retire() {
    _retired = true;
    final ids = _targets.keys.toList();
    _targets.clear();
    if (ids.isEmpty && _cursor == null) return _writes;
    return _writes = _writes.then((_) async {
      try {
        if (await _file.exists()) {
          final data = jsonDecode(await _file.readAsString());
          if (data is Map && data['lineage'] == _lineage) await _file.delete();
        }
      } on Exception {
        // The lineage also fences an old checkpoint when storage is offline.
      }
    });
  }

  Future<void> _write() => _writes = _writes.then((_) async {
    if (_retired) return;
    try {
      await _file.parent.create(recursive: true);
      final temp = File('${_file.path}.${newAuthGeneration()}.tmp');
      try {
        await temp.writeAsString(
          jsonEncode({
            'lineage': _lineage,
            'cursor': _cursor,
            'targets': {
              for (final MapEntry(key: id, value: target) in _targets.entries)
                id: {
                  'category': target.event.category.name,
                  'entity': target.event.entityId,
                  'revision': target.event.revision,
                  'time': target.event.occurredAt.toIso8601String(),
                  'conversation': target.event.conversation?.id,
                  'target': target.event.targetId,
                  'space_post': target.event.spacePostKey,
                  'space_comment': target.event.spaceCommentKey,
                  'expires': target.event.expiresAt?.toIso8601String(),
                  'may_show_details': target.mayShowDetails,
                },
            },
          }),
          flush: true,
        );
        if (!_retired) await SessionStore.replaceFile(temp, _file);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    } on Exception {
      // OS delivery continues when the checkpoint cannot be saved.
    }
  });
}
