import 'dart:async';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/group_models.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/group_api_client.dart';
import 'package:bb_client/services/group_service.dart';
import 'package:bb_client/ui/notifications/pending_notice_count.dart';
import 'package:flutter_test/flutter_test.dart';

class _PendingApi extends GroupApiClient {
  _PendingApi() : super(baseUri: Uri.parse('http://127.0.0.1:1'));

  final reads = <({String token, Completer<NoticePage> response})>[];

  @override
  Future<NoticePage> listNotices({
    required String token,
    NoticeFilter filter = NoticeFilter.all,
    String? cursor,
    int limit = 50,
  }) {
    expect(filter, NoticeFilter.pending);
    expect(limit, 1);
    expect(cursor, isNull);
    final response = Completer<NoticePage>();
    reads.add((token: token, response: response));
    return response.future;
  }
}

NoticePage _page(int total) => NoticePage(
  items: const [],
  unreadCount: 25,
  pendingCount: total,
  nextCursor: total > 1 ? 'next-page' : null,
);

void main() {
  late AuthSession session;
  late _PendingApi api;
  late GroupService groups;
  late PendingNoticeCount count;

  setUp(() {
    session = AuthSession()
      ..establish(
        token: 'alice-token',
        user: const AuthUser(account: '10000001', username: 'Alice'),
      );
    api = _PendingApi();
    groups = GroupService(api: api, session: session);
    count = PendingNoticeCount(groups);
  });

  tearDown(() => count.dispose());

  test(
    'uses account totals and retries without erasing the last value',
    () async {
      expect(count.value, isNull);
      for (final total in [0, 1, 99, 100]) {
        final read = count.refresh();
        expect(api.reads.last.token, 'alice-token');
        api.reads.last.response.complete(_page(total));
        await read;
        expect(count.value, total);
      }
      expect(api.reads, hasLength(4));

      final failed = count.refresh();
      api.reads.last.response.completeError(StateError('temporarily offline'));
      await failed;
      expect(count.value, 100);
      final retry = count.retry();
      api.reads.last.response.complete(_page(0));
      await retry;
      expect(count.value, 0);
    },
  );

  test('an invalidation during a request discards that snapshot', () async {
    final observed = <int?>[];
    count.addListener(() => observed.add(count.value));
    final read = count.refresh();
    await count.refresh();
    await count.refresh();
    expect(api.reads, hasLength(1));
    api.reads.single.response.complete(_page(1));
    await Future<void>.delayed(Duration.zero);
    expect(api.reads, hasLength(2));
    expect(observed, isEmpty);
    api.reads.last.response.complete(_page(0));
    await read;
    expect(observed, [0]);
  });

  test('a late response from another auth generation stays hidden', () async {
    final oldRead = count.refresh();
    session.establish(
      token: 'bob-token',
      user: const AuthUser(account: '10000002', username: 'Bob'),
    );
    final newCount = PendingNoticeCount(groups);
    addTearDown(newCount.dispose);
    final newRead = newCount.refresh();
    expect(api.reads.last.token, 'bob-token');
    api.reads.last.response.complete(_page(0));
    await newRead;
    api.reads.first.response.complete(_page(99));
    await oldRead;
    expect(count.value, isNull);
    expect(newCount.value, 0);
  });
}
