import 'package:flutter/foundation.dart';

import '../../models/group_models.dart';
import '../../services/auth_session.dart';
import '../../services/group_service.dart';

/// Last confirmed count for this sign-in. A failed read keeps the last value.
class PendingNoticeCount extends ChangeNotifier
    implements ValueListenable<int?> {
  PendingNoticeCount(this.groups) : _identity = groups.session.identity;

  final GroupService groups;
  final AuthIdentity? _identity;
  int? _value;
  bool _dirty = true;
  bool _reading = false;
  bool _disposed = false;

  @override
  int? get value => groups.session.isCurrent(_identity) ? _value : null;

  Future<void> refresh() {
    _dirty = true;
    return retry();
  }

  Future<void> retry() async {
    final AuthIdentity? identity = _identity;
    if (!_dirty ||
        _reading ||
        _disposed ||
        identity == null ||
        !groups.session.isCurrent(identity)) {
      return;
    }
    _reading = true;
    try {
      while (_dirty && !_disposed && groups.session.isCurrent(identity)) {
        _dirty = false;
        final NoticePage page = await groups.listNotices(
          filter: NoticeFilter.pending,
          limit: 1,
          captured: identity,
        );
        // An event or action committed during this read. Use the next snapshot.
        if (!_dirty && !_disposed && _value != page.pendingCount) {
          _value = page.pendingCount;
          notifyListeners();
        }
      }
    } catch (_) {
      _dirty = true;
    } finally {
      _reading = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
