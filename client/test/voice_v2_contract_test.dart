import 'dart:convert';
import 'dart:io';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/chat_v2.dart';
import 'package:bb_client/services/client_identity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('opt-in voice selectors advance the scan cursor and preserve consumer events', () async {
    final root = await Directory.systemTemp.createTemp('voice-v2-');
    addTearDown(() => root.delete(recursive: true));
    final fixtures = jsonDecode(
      await File('../server/contract/chat-v2-cases.json').readAsString(),
    ) as Map<String, dynamic>;
    final outputs = (fixtures['voice'] as Map)['outputs'] as Map;
    final result = (outputs['voice_events_read'] as Map)['result'] as Map;
    final entry = (result['items'] as List).first as Map;
    final event = Map<String, dynamic>.from(entry['event'] as Map);
    final status = Map<String, dynamic>.from(event['call'] as Map);
    status['expires_at'] = DateTime.now().millisecondsSinceEpoch / 1000 + 50;
    final remote = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => remote.close(force: true));
    final queries = <String?>[];
    remote.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      queries.add(request.uri.queryParameters['include_calls']);
      final after = int.parse(request.uri.queryParameters['after_event_id']!);
      request.response.write(
        jsonEncode({
          'items': [
            if (after < 1)
              {
                ...event,
                'version': 1,
                'event_id': 1,
                'occurred_at': DateTime.now().toIso8601String(),
                'call': status,
              }..remove('origin_identity'),
          ],
          'next_event_id': 1,
          'has_more': false,
        }),
      );
      await request.response.close();
    });

    final session = AuthSession()
      ..establish(
        token: 'synthetic',
        user: const AuthUser(account: '10000001', username: 'Viewer'),
      );
    final chat = ChatService(
      api: ChatApiClient(baseUri: Uri.parse('http://127.0.0.1:${remote.port}')),
      session: session,
      ledger: ChatLedger.atPath('${root.path}/ledger.json'),
      cacheRoot: root,
      webSocketHints: false,
    );
    addTearDown(chat.dispose);
    final owner = 'A' * 43;
    final binding = await chat.enrollConsumer(
      ownerKeyHash: ownerKeyHash(owner),
      sessionId: 'VoiceOwner',
    );
    final expected = binding.identity.toJson();
    final router = ChatV2Router(session: session, chat: chat);
    Future<({int status, Map<String, dynamic> body})> read(
      Map<String, dynamic> fields,
    ) => router.handle(
      path: '/v2/events/read',
      ownerKey: owner,
      body: {'expected_identity': expected, ...fields},
    );

    expect((await read({'peer_account': '10000002'})).status, 422);
    expect(
      (await read({'include_calls': true, 'peer_account': '10000001'})).status,
      422,
    );
    expect(
      (await read({
        'include_calls': true,
        'peer_account': '10000002',
        'conversation': event['conversation'],
      })).status,
      422,
    );
    final missed = await read({
      'include_calls': true,
      'peer_account': '10000003',
    });
    expect(missed.status, 200);
    expect(missed.body['result'], {
      'items': [],
      'next_cursor': 1,
      'has_more': false,
    });

    await chat.eventFeed.appendEvent(
      LocalEvent(
        eventId: 'download-event',
        account: binding.account,
        consumerSession: binding.consumerId,
        type: LocalEventType.downloadSucceeded,
        taskId: 'download',
        operationId: 'download-op',
        actualPath: '/synthetic/result',
        originIdentity: expected,
      ),
    );
    final unrelated = await read({
      'include_calls': true,
      'peer_account': '10000003',
    });
    final unrelatedItems = (unrelated.body['result'] as Map)['items'] as List;
    expect(
      (unrelatedItems.single as Map)['event']['type'],
      'download.succeeded',
    );

    final matching = await read({
      'include_calls': true,
      'conversation': event['conversation'],
    });
    final matchingItems = (matching.body['result'] as Map)['items'] as List;
    expect(matchingItems, hasLength(2));
    final call = (matchingItems.first as Map)['event'] as Map;
    expect(call['conversation'], event['conversation']);
    expect(call['peer_account'], event['peer_account']);
    expect(call['call'], status);
    expect(queries, everyElement('true'));

    final legacy = await read({});
    final legacyItems = (legacy.body['result'] as Map)['items'] as List;
    expect((legacyItems.single as Map)['event']['type'], 'download.succeeded');
  });
}
