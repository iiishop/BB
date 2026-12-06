import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/http_transport.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/application_chat_fixture.dart';
import 'support/fake_profile_gateway.dart';

const _viewer = AuthUser(account: '10000001', username: 'Viewer');
const _address = 'dm:10000001:10000002';
const _activity = '2026-12-06T16:00:00Z';
const _sender = {'sender_account': '10000002', 'sender_username': '林麦'};
const _priorPreview = {..._sender, 'id': 'old-summary', 'preview_body': '先前正文'};
const _missedPreview = {
  ..._sender,
  'id': 'missed-summary',
  'preview_body': '未接听',
};
const _newPreview = {
  ..._sender,
  'id': 'new-summary',
  'preview_body': '漏接后收到的新正文',
};
const _missedMarker = {'position': 2, 'message_id': 'missed-summary'};
const _newCallCaptionPreview = {
  'id': 'direct-3',
  'sender_account': '10000002',
  'sender_username': 'Alice',
  'preview_body': '未接听',
};

Map<String, dynamic> _contact({int? missed}) => {
  'account': '10000002',
  'username': '林麦',
  'avatar_url': '',
  'avatar_version': '',
  'presence': 'offline',
  'conversation': {'type': 'direct', 'id': _address},
  'last_contact_at': _activity,
  'last_message': _priorPreview,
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

  test('contact preview round trips absent, empty and present fallback', () {
    for (final fields in <Map<String, dynamic>>[
      {},
      {'fallback_preview': null},
      {'fallback_preview': _priorPreview},
    ]) {
      final user = ChatUser.fromJson({..._contact(missed: 2), ...fields});
      final restored = ChatUser.fromJson(user.toJson());
      expect(
        restored.hasFallbackPreview,
        fields.containsKey('fallback_preview'),
      );
      expect(restored.fallbackPreview?.toJson(), fields['fallback_preview']);
    }
  });

  test('contact preserves the missed call ID when supplied', () {
    for (final marker in [
      {'position': 2},
      {'position': 2, 'message_id': null},
      _missedMarker,
    ]) {
      final user = ChatUser.fromJson({
        ..._contact(),
        'missed_call_unread': marker,
      });
      expect(user.missedCallPosition, 2);
      expect(user.missedCallMessageId, marker['message_id']);
      expect(user.toJson()['missed_call_unread'], {
        'position': 2,
        'message_id': ?marker['message_id'],
      });
    }
  });

  for (final (name, fields, label) in [
    // Positions 1 and 2 were both missed calls, so no older body can be shown.
    (
      'real newer text with call caption',
      {
        'preview_message': _newCallCaptionPreview,
        'last_message': _newCallCaptionPreview,
        'missed_call_unread': _missedMarker,
        'fallback_preview': null,
      },
      'Alice：未接听',
    ),
    (
      'older visible body',
      {
        'preview_message': {..._missedPreview, 'preview_body': '通话未接通'},
        'missed_call_unread': _missedMarker,
        'fallback_preview': _priorPreview,
      },
      '林麦：先前正文',
    ),
    (
      'explicit empty fallback',
      {'missed_call_unread': _missedMarker, 'fallback_preview': null},
      '暂无消息',
    ),
    (
      'newer visible body',
      {'preview_message': _newPreview, 'fallback_preview': _priorPreview},
      '林麦：漏接后收到的新正文',
    ),
    ('legacy call preview', <String, dynamic>{}, '暂无消息'),
  ]) {
    testWidgets('viewed missed call shows $name before ACK', (tester) async {
      final fixture = _PendingSeenFixture(fields);
      addTearDown(fixture.chat.dispose);
      addTearDown(fixture.groups.dispose);
      addTearDown(() {
        if (!fixture.seenAck.isCompleted) fixture.seenAck.complete();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: UsersListView(
              chat: fixture.chat,
              profile: FakeProfileGateway(),
              onOpenChat: (_) async {},
              onSelect: fixture.chat.viewMissedCall,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final row = find.byKey(UsersListView.rowKey(appOtherUser));
      final red = find.descendant(
        of: row,
        matching: find.byIcon(Icons.call_missed_rounded),
      );
      expect(red, findsOneWidget);

      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(fixture.seenWrites, 1);
      expect(fixture.seenAck.isCompleted, isFalse);
      expect(red, findsNothing);
      expect(
        find.descendant(of: row, matching: find.text(label)),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      fixture.seenAck.complete();
      await tester.pumpAndSettle();
    });
  }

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
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _LoopbackHttpOverrides();
    addTearDown(() => HttpOverrides.global = previousOverrides);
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

class _LoopbackHttpOverrides extends HttpOverrides {}

class _PendingSeenFixture extends ApplicationChatFixture {
  _PendingSeenFixture(this.previewFields);

  final Map<String, dynamic> previewFields;
  final seenAck = Completer<void>();
  int seenWrites = 0;

  @override
  Map<String, dynamic> user(String id) => {
    ...super.user(id),
    'username': '林麦',
    'missed_call_unread': {'position': 2},
    'last_message': _missedPreview,
    if (previewFields.isNotEmpty) 'preview_message': _missedPreview,
    ...previewFields,
  };

  @override
  Future<TransportResponse> send(
    String method,
    Uri url, {
    required String service,
    required Duration timeout,
    required int maxBytes,
    Map<String, String> headers = const {},
    List<int>? body,
    RequestCancellation? cancellation,
    void Function(int, int?)? onProgress,
    bool recoverable = false,
    bool retryRead = false,
  }) async {
    if (url.path == '/chat/app/conversations/missed-calls/seen') {
      expect(method, 'POST');
      expect(jsonDecode(utf8.decode(body!)), {
        'conversation_id': appDirect,
        'position': 2,
      });
      seenWrites++;
      await seenAck.future;
      return TransportResponse(
        200,
        Uint8List.fromList(utf8.encode('{"seen_through_position":2}')),
        const {},
      );
    }
    return super.send(
      method,
      url,
      service: service,
      timeout: timeout,
      maxBytes: maxBytes,
      headers: headers,
      body: body,
      cancellation: cancellation,
      onProgress: onProgress,
      recoverable: recoverable,
      retryRead: retryRead,
    );
  }
}
