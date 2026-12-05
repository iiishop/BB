import 'dart:async';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/group_models.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/group_api_client.dart';
import 'package:bb_client/services/group_service.dart';
import 'package:bb_client/ui/notifications/pending_notice_count.dart';
import 'package:flutter_test/flutter_test.dart';

class _PendingApi extends GroupApiClient {
  _PendingApi() : super(baseUri: Uri.parse('http://127.0.0.1:1'));

  final reads = <({String token, Completer<NoticePage> response})>[];
  final actions = <(String, String, String)>[];
  Completer<void>? approvalReply;

  @override
  Future<Notice> executeNoticeAction({
    required String token,
    required String notificationId,
    required String actionId,
  }) async {
    actions.add((token, notificationId, actionId));
    await approvalReply?.future;
    return Notice(
      id: notificationId,
      type: 'group.join_request',
      title: '申请入群',
      text: '',
      createdAt: DateTime.utc(2026),
      read: true,
      state: NoticeState.processed,
      actions: const [],
    );
  }

  @override
  Future<NoticePage> listNotices({
    required String token,
    NoticeFilter filter = NoticeFilter.all,
    String? cursor,
    int limit = 50,
  }) {
    expect(filter, NoticeFilter.all);
    expect(limit, GroupService.noticeFeedPageSize);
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

  tearDown(() {
    count.dispose();
    groups.dispose();
  });

  test(
    'concurrent consumers share one notice request and its snapshot',
    () async {
      final first = groups.listNotices(limit: GroupService.noticeFeedPageSize);
      final second = groups.listNotices(limit: GroupService.noticeFeedPageSize);
      final requestCount = api.reads.length;
      for (final request in api.reads) {
        request.response.complete(_page(7));
      }
      expect((await first).pendingCount, 7);
      expect((await second).pendingCount, 7);
      expect(requestCount, 1);
      expect(
        (await groups.listNotices(limit: GroupService.noticeFeedPageSize))
            .pendingCount,
        7,
      );
      expect(api.reads, hasLength(1));
    },
  );

  test(
    'badge and feed share reloads after push, approval and manual refresh',
    () async {
      Future<void> checkReload(int requestCount, int pending) async {
        final feed = groups.listNotices(limit: GroupService.noticeFeedPageSize);
        expect(api.reads, hasLength(requestCount));
        api.reads.last.response.complete(_page(pending));
        expect((await feed).pendingCount, pending);
        await Future<void>.delayed(Duration.zero);
        expect(count.value, pending);
      }

      unawaited(count.retry());
      await checkReload(1, 1);
      final event = ServerEvent(
        eventId: 3,
        type: 'notification.changed',
        notificationId: 'request-1',
        occurredAt: DateTime.utc(2026),
      );
      groups.applyNoticeEvent(event);
      await checkReload(2, 2);
      groups.applyNoticeEvent(event);
      expect(
        (await groups.listNotices(limit: GroupService.noticeFeedPageSize))
            .pendingCount,
        2,
      );
      expect(api.reads, hasLength(2));

      await groups.executeNoticeAction(
        notificationId: 'request-1',
        actionId: 'approve',
      );
      expect(api.actions, [('alice-token', 'request-1', 'approve')]);
      await checkReload(3, 1);
      unawaited(count.refresh());
      await checkReload(4, 0);
    },
  );

  test(
    'held approval invalidates the cached page before and after its reply',
    () async {
      final approvalReply = api.approvalReply = Completer<void>();
      addTearDown(() {
        if (!approvalReply.isCompleted) approvalReply.complete();
      });
      Future<NoticePage> list() =>
          groups.listNotices(limit: GroupService.noticeFeedPageSize);
      final pendingNotice = Notice(
        id: 'request-1',
        type: 'group.join_request',
        title: '申请入群',
        text: '',
        createdAt: DateTime.utc(2026),
        read: false,
        state: NoticeState.pending,
        actions: const [
          NoticeAction(id: 'approve', label: '同意', available: true),
        ],
      );
      final before = list();
      api.reads.single.response.complete(
        NoticePage(items: [pendingNotice], pendingCount: 1, unreadCount: 1),
      );
      final notice = (await before).items.single;
      final action = groups.executeNoticeAction(
        notificationId: notice.id,
        actionId: notice.actions.single.id,
      );
      expect(api.actions, [('alice-token', 'request-1', 'approve')]);

      final during = list();
      final concurrent = list();
      final readCount = api.reads.length;
      if (readCount > 1) {
        api.reads.last.response.complete(_page(0));
      }
      expect((readCount, (await during).pendingCount), (2, 0));
      expect(await concurrent, same(await during));

      // A pre-commit read can succeed with the old server state. Pages
      // returned while an approval is unsettled never become snapshots.
      final later = list();
      expect(api.reads, hasLength(3));
      api.reads.last.response.complete(_page(0));
      expect((await later).pendingCount, 0);

      approvalReply.complete();
      final resolved = await action;
      expect(resolved.state, NoticeState.processed);
      final after = list();
      expect(api.reads, hasLength(4));
      api.reads.last.response.complete(
        NoticePage(items: [resolved], pendingCount: 0, unreadCount: 0),
      );
      expect((await after).items.single.actions, isEmpty);
      expect(await list(), same(await after));
    },
  );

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

  test(
    'invalidation replaces a held request and ignores its response',
    () async {
      final observed = <int?>[];
      count.addListener(() => observed.add(count.value));
      final stale = count.retry();
      final refresh = count.refresh();
      expect(api.reads, hasLength(2));
      api.reads.last.response.complete(_page(0));
      await refresh;
      expect(observed, [0]);

      api.reads.first.response.complete(_page(1));
      await stale;
      expect(observed, [0]);
      expect(api.reads, hasLength(2));
    },
  );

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
