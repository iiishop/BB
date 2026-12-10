import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../services/auth_session.dart';
import '../../services/group_service.dart';
import '../widgets/app_rolling_counter.dart';

/// Last confirmed count for this sign-in. A failed read keeps the last value.
class PendingNoticeCount extends ChangeNotifier
    implements ValueListenable<int?> {
  PendingNoticeCount(this.groups) : _identity = groups.session.identity {
    _noticeChanges = groups.noticeChanges.listen((_) {
      _revision++;
      _reading = null;
      _dirty = true;
      unawaited(retry());
    });
  }

  final GroupService groups;
  final AuthIdentity? _identity;
  late final StreamSubscription<void> _noticeChanges;
  int? _value;
  int _revision = 0;
  bool _dirty = true;
  Future<void>? _reading;
  bool _disposed = false;

  @override
  int? get value => groups.session.isCurrent(_identity) ? _value : null;

  Future<void> refresh() {
    groups.invalidateNotices();
    return retry();
  }

  Future<void> retry() {
    final identity = _identity;
    if (!_dirty ||
        _disposed ||
        identity == null ||
        !groups.session.isCurrent(identity)) {
      return Future.value();
    }
    return _reading ??= _read(identity, _revision);
  }

  Future<void> _read(AuthIdentity identity, int revision) async {
    try {
      final page = await groups.listNotices(
        limit: GroupService.noticeFeedPageSize,
        captured: identity,
      );
      if (!_disposed &&
          revision == _revision &&
          groups.session.isCurrent(identity)) {
        _dirty = false;
        if (_value != page.pendingCount) {
          _value = page.pendingCount;
          notifyListeners();
        }
      }
    } catch (_) {
      // A later foreground retry keeps the last confirmed count visible.
    } finally {
      if (revision == _revision) _reading = null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_noticeChanges.cancel());
    super.dispose();
  }
}

/// Visual representation of the confirmed pending total.
class PendingNoticeDigits extends StatelessWidget {
  const PendingNoticeDigits({super.key, required this.count, this.style});
  final int count;
  final TextStyle? style;

  static String _format(int count) => count > 99 ? '99+' : '$count';

  @override
  Widget build(BuildContext context) => AppRollingCounter(
    value: count,
    format: _format,
    reserve: '00+',
    style: style,
  );
}
