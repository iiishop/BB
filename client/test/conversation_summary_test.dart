import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/application_chat_fixture.dart';

const _viewer = AuthUser(account: '10000001', username: 'Viewer');
const _address = 'dm:10000001:10000002';
const _activity = '2026-12-06T16:00:00Z';

Map<String, dynamic> _contact({int? missed}) => {
  'account': '10000002',
  'username': '林麦',
  'avatar_url': '',
  'avatar_version': '',
  'presence': 'offline',
  'conversation': {'type': 'direct', 'id': _address},
  'last_contact_at': _activity,
  'last_message': {
    'id': 'old-summary',
    'preview_body': '先前正文',
    'sender_account': '10000002',
    'sender_username': '林麦',
  },
  if (missed != null) 'missed_call_unread': {'position': missed},
};

void main() {
  test(
    'explicit empty is distinct from a legacy preview and keeps activity',
    () {
      final legacy = ChatUser.fromJson(_contact());
      final empty = ChatUser.fromJson({..._contact(), 'preview_message': null});
      expect(legacy.displayPreview?.previewBody, '先前正文');
      expect(legacy.toJson().containsKey('preview_message'), false);
      expect(empty.displayPreview, isNull);
      expect(empty.lastContactAt, DateTime.parse(_activity));
      expect(empty.toJson().containsKey('preview_message'), true);
      expect(empty.toJson()['preview_message'], isNull);
    },
  );

  test(
    'pending foreign group never falls back to cached last message',
    () async {
      final fixture = ApplicationChatFixture();
      addTearDown(fixture.chat.dispose);
      addTearDown(fixture.groups.dispose);
      final legacy = GroupConversationItem.fromJson(
        fixture.group(appOtherGroup),
      );
      final pending = GroupConversationItem.fromJson({
        ...fixture.group(appOtherGroup),
        'preview_pending': true,
      });
      expect(legacy.displayPreview?.id, isNotNull);
      expect(pending.displayPreview, isNull);
      expect(pending.previewPending, true);
      expect(pending.lastActivityAt, legacy.lastActivityAt);
      expect(pending.latestPosition, legacy.latestPosition);
    },
  );

  test('offline seen intent survives reopening and a newer missed call stays unread', () async {
    final root = await Directory.systemTemp.createTemp('bb-missed-view-');
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => root.delete(recursive: true));
    addTearDown(() => upstream.close(force: true));
    final firstBatch = Completer<void>();
    final posts = <Map<String, dynamic>>[];
    var available = false;
    var missed = 2;
    var synced = 0;
    upstream.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path == '/chat/app/users') {
        request.response.write(
          jsonEncode({
            'items': [_contact(missed: missed > synced ? missed : null)],
            'next_cursor': null,
          }),
        );
      } else {
        expect(request.uri.path, '/chat/app/conversations/missed-calls/seen');
        expect(request.method, 'POST');
        expect(
          request.headers.value(HttpHeaders.authorizationHeader),
          'Bearer viewer-token',
        );
        final payload = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        posts.add(payload);
        if (available) {
          synced = payload['position'] as int;
          request.response.write(jsonEncode({'seen_through_position': synced}));
        } else {
          request.response.statusCode = 503;
          request.response.write('{}');
        }
      }
      await request.response.close();
      if (posts.length == 2 && !firstBatch.isCompleted) firstBatch.complete();
    });

    final path = '${root.path}/ledger.json';
    ChatService open() => ChatService(
      api: ChatApiClient(
        baseUri: Uri.parse('http://127.0.0.1:${upstream.port}'),
        application: true,
      ),
      session: AuthSession()..establish(token: 'viewer-token', user: _viewer),
      ledger: ChatLedger.atPath(path),
      cacheRoot: root,
      webSocketHints: false,
    );
    final first = open();
    final before = (await first.listUsers()).items.single;
    expect(before.missedCallPosition, 2);
    expect(posts, isEmpty);
    first.viewMissedCall(before);
    expect(first.hasViewedMissedCall(before), true);
    await firstBatch.future.timeout(const Duration(seconds: 3));
    expect(posts, List.filled(2, {'conversation_id': _address, 'position': 2}));
    expect(await first.ledger.pendingMissedCalls(_viewer.account), {
      _address: 2,
    });
    await first.dispose();

    available = true;
    missed = 3;
    final reopened = open();
    addTearDown(reopened.dispose);
    final confirmed = reopened.conversationSummaryChanges.firstWhere(
      (reload) => reload,
    );
    final newer = (await reopened.listUsers()).items.single;
    expect(newer.missedCallPosition, 3);
    expect(reopened.hasViewedMissedCall(before), true);
    expect(reopened.hasViewedMissedCall(newer), false);
    await confirmed.timeout(const Duration(seconds: 3));
    expect(synced, 2);
    expect(await reopened.ledger.pendingMissedCalls(_viewer.account), isEmpty);
    expect((await reopened.listUsers()).items.single.missedCallPosition, 3);
  });
}
