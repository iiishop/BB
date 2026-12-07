import 'dart:convert';
import 'dart:io';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/conversation_models.dart';
import 'package:bb_client/models/os_notification.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_delivery_remote.dart';
import 'package:bb_client/services/notification_checkpoint.dart';
import 'package:bb_client/services/notification_preferences.dart';
import 'package:bb_client/services/notification_preferences.dart';
import 'package:bb_client/services/notification_replay.dart';
import 'package:bb_client/services/notification_runtime.dart';
import 'package:bb_client/services/os_notification_platform.dart';
import 'package:flutter_test/flutter_test.dart';

typedef Json = Map<String, dynamic>;

void main() {
  // This starts the same uvicorn/Pydantic/SQLite application used in production.
  if (Platform.environment['QA_REQUIRE_NOTIFICATION_SERVER'] != '1') {
    test(
      'notification business API integration',
      () {},
      skip:
          'Run with QA_REQUIRE_NOTIFICATION_SERVER=1 and the locked uv project',
    );
    return;
  }

  late Directory directory;
  late Process server;
  late HttpClient http;
  late Uri origin;
  late ChatApiClient api;
  late HttpNotificationPushProvider provider;
  late HttpNotificationPreferences remote;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp(
      'bb-notification-server-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final python = await Process.run('uv', [
      'run',
      '--project',
      '../server',
      '--locked',
      'python',
      '-c',
      'import sys; print(sys.executable)',
    ]);
    expect(python.exitCode, 0, reason: python.stderr.toString());
    server = await Process.start((python.stdout as String).trim(), [
      '-u',
      '-c',
      '''
import socket
import sys
import uvicorn
from bb_server.app import create_app

listener = socket.socket()
listener.bind(("127.0.0.1", 0))
listener.listen()
app = create_app(sys.argv[1])
print(listener.getsockname()[1])
uvicorn.Server(uvicorn.Config(app, access_log=False)).run(sockets=[listener])
''',
      '${directory.path}/bb.sqlite',
    ]);
    final stderr = server.stderr.transform(utf8.decoder).listen((_) {});
    addTearDown(() async {
      server.kill();
      await server.exitCode.timeout(const Duration(seconds: 8));
      await stderr.cancel();
    });
    final port = await server.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 15));
    origin = Uri.parse('http://127.0.0.1:$port');
    http = HttpClient();
    addTearDown(() => http.close(force: true));
    api = ChatApiClient(baseUri: origin, application: true);
    provider = HttpNotificationPushProvider(ChatDeliveryRemote(api));
    remote = HttpNotificationPreferences(api);
  });

  Future<Json> request(
    String path, {
    AuthIdentity? owner,
    Json? body,
    int status = 200,
  }) async {
    final request = await http.openUrl(
      body == null ? 'GET' : 'POST',
      origin.resolve(path),
    );
    if (owner != null) {
      request.headers.set('authorization', 'Bearer ${owner.token}');
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    expect(response.statusCode, status, reason: '$path: $text');
    return jsonDecode(text) as Json;
  }

  Future<AuthSession> login(String account) async {
    final entry = await request(
      '/auth/login',
      body: {'account': account, 'password': 'Abc123'},
    );
    return AuthSession()..establish(
      token: entry['token'] as String,
      user: AuthUser(account: account, username: 'QA'),
    );
  }

  Future<AuthSession> register(String name) async {
    final entry = await request(
      '/auth/register',
      status: 201,
      body: {'username': name, 'password': 'Abc123'},
    );
    return login(entry['account'] as String);
  }

  Future<void> waitFor(bool Function() ready) async {
    final time = Stopwatch()..start();
    while (!ready() && time.elapsed < const Duration(seconds: 12)) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    expect(ready(), isTrue, reason: 'Expected the live replay to commit');
  }

  test(
    'business snapshot, opt-in head/HTTP/WS, CAS and original receipt',
    () async {
      final alice = (await register('Prefs Alice')).identity!;
      final bob = (await register('Prefs Bob')).identity!;
      final other = (await login(alice.account)).identity!;
      final direct = ConversationRef.direct(alice.account, bob.account);
      expect(await remote.read(alice, direct), (muted: false, revision: 0));
      final before = await provider.head(alice);
      final original = await remote.write(alice, direct, (
        muted: true,
        revision: 0,
      ), 'mute-a');
      expect(original, (muted: true, revision: 1));
      expect(await provider.head(alice), greaterThan(before));
      expect(await api.eventHead(token: alice.token), before);
      final facts = (await provider.replay(other, before)).facts;
      expect(facts.single.type, 'conversation.notification_preference_changed');
      expect(facts.single.data['conversation'], direct.toJson());
      expect((await provider.replay(bob, 0)).facts, isEmpty);

      // There is no old-wire event for this account, so a hint requires WS opt-in.
      final hints = await provider.hints(other);
      await hints.first.timeout(const Duration(seconds: 6));
      await expectLater(
        remote.write(other, direct, (muted: false, revision: 0), 'stale-a'),
        throwsA(
          isA<NotificationRevisionConflict>().having(
            (conflict) => conflict.current,
            'current',
            original,
          ),
        ),
      );
      final cleared = await remote.write(other, direct, (
        muted: false,
        revision: 1,
      ), 'clear-a');
      expect(cleared, (muted: false, revision: 2));
      expect(
        await remote.write(alice, direct, (muted: true, revision: 0), 'mute-a'),
        original,
      );
      await expectLater(
        remote.write(alice, direct, (muted: false, revision: 0), 'mute-a'),
        throwsA(
          isA<AuthFailure>().having(
            (failure) => failure.code,
            'code',
            'idempotency_conflict',
          ),
        ),
      );
      expect(await remote.read(alice, direct), cleared);
      expect(await api.notificationPreferenceSnapshot(token: alice.token), {
        'items': [
          {'conversation': direct.toJson(), 'muted': false, 'revision': 2},
        ],
        'event_id': await provider.head(alice),
      });
    },
  );

  test(
    'cold mute recovery, group mention and muted call use real replay',
    () async {
      final alice = (await register('Chat Alice')).identity!;
      final session = await register('Chat Bob');
      final bob = session.identity!;
      final second = (await login(bob.account)).identity!;
      final direct = ConversationRef.direct(alice.account, bob.account);
      final created = await request(
        '/chat/groups/create',
        owner: alice,
        body: {'name': 'Notification QA', 'operation_id': 'make-chat'},
      );
      final group = ConversationRef.fromJson(created['conversation']);
      await request(
        '/chat/app/groups/apply',
        owner: bob,
        body: {'conversation': group.toJson()},
      );
      final application = (await provider.replay(
        alice,
        0,
      )).facts.singleWhere((fact) => fact.type == 'group.enrollment_notice');
      await request(
        '/chat/notices/execute_action',
        owner: alice,
        body: {
          'notification_id': application.data['notice_id'],
          'action_id': 'approve',
        },
      );
      final checkpoint = NotificationCheckpoint(directory, origin, bob);
      await checkpoint.advance(await provider.head(bob));
      await remote.write(second, group, (
        muted: true,
        revision: 0,
      ), 'mute-group');
      await remote.write(second, direct, (
        muted: true,
        revision: 0,
      ), 'mute-call');
      Future<void> send(
        String nonce,
        List<Json> content,
        AuthIdentity sender,
      ) async {
        await request(
          '/messages',
          owner: sender,
          body: {
            'conversation': group.toJson(),
            'client_nonce': nonce,
            'content': content,
          },
        );
      }

      await send('plain', [
        {'type': 'text', 'text': 'plain'},
      ], alice);
      await send('outbound', [
        {'type': 'text', 'text': 'outbound'},
      ], bob);
      final calls = <ServerEvent>[];
      final platform = _RecordingPlatform();
      final runtime = NotificationRuntime(
        session: session,
        api: api,
        platform: platform,
        directory: directory,
        onCall: (_, event) => calls.add(event),
        recoverRinging: (_) async {},
        isRinging: (_) => true,
      );
      final received = <ServerEvent>[];
      final events = runtime.events.listen((entry) => received.add(entry.$2));
      addTearDown(() async {
        await events.cancel();
        await runtime.dispose();
        platform.isViewing.dispose();
      });
      await waitFor(
        () => received.where((event) => event.isGroupMessage).length == 2,
      );
      expect(runtime.preferences.muted(group), isTrue);
      expect(runtime.preferences.muted(direct), isTrue);
      expect(platform.shown, isEmpty);

      final lookup = await request(
        '/chat/app/users/search',
        owner: alice,
        body: {'query': bob.account},
      );
      final card = (lookup['items'] as List).single as Json;
      expect(card['account'], bob.account);
      await request(
        '/chat/app/calls/invite-user',
        owner: alice,
        body: {
          'user_id': card['user_id'],
          'operation_id': 'call-muted',
          'protocol': 'bb-audio-v1',
        },
      );
      await waitFor(() => calls.any((event) => event.type == 'call.incoming'));
      expect(calls.first.conversation, direct);
      expect(platform.shown, isEmpty);

      await send('mention', [
        {'type': 'mention', 'account': bob.account},
      ], alice);
      await waitFor(() => platform.shown.isNotEmpty);
      expect(platform.shown.single.body, NotifyCategory.group.summary);
      await remote.write(second, group, (
        muted: false,
        revision: 1,
      ), 'unmute-group');
      await waitFor(() => !runtime.preferences.muted(group));
      await send('ordinary', [
        {'type': 'text', 'text': 'ordinary'},
      ], alice);
      await waitFor(() => platform.shown.length == 2);
      expect(platform.shown.last.silent, isTrue);
      expect(platform.shown.every((item) => !item.urgent), isTrue);
    },
  );

  test(
    'real enrollment and Space projections deliver only to intended accounts',
    () async {
      final session = await register('Notice Alice');
      final alice = session.identity!;
      final bob = (await register('Notice Bob')).identity!;
      final carol = (await register('Notice Carol')).identity!;
      final platform = _RecordingPlatform();
      final runtime = NotificationRuntime(
        session: session,
        api: api,
        platform: platform,
        directory: directory,
        onCall: (_, _) {},
        recoverRinging: (_) async {},
        isRinging: (_) => false,
      );
      addTearDown(() async {
        await runtime.dispose();
        platform.isViewing.dispose();
      });
      final created = await request(
        '/chat/groups/create',
        owner: alice,
        body: {'name': 'Enrollment QA', 'operation_id': 'new-group'},
      );
      final group = created['conversation'];
      // Shared group creation reaches the runtime only after the initial snapshot.
      // The preference snapshot watermark is also visible before earlier events replay.
      await waitFor(() => runtime.preferences.snapshotThrough >= 0);
      await request(
        '/chat/app/groups/apply',
        owner: bob,
        body: {'conversation': group},
      );
      await waitFor(() => platform.shown.isNotEmpty);
      final enrollment = (await provider.replay(
        alice,
        0,
      )).facts.singleWhere((fact) => fact.type == 'group.enrollment_notice');
      expect(enrollment.data['target'], group);
      expect(platform.shown.first.body, NotifyCategory.enrollment.summary);
      await request(
        '/chat/notices/execute_action',
        owner: alice,
        body: {
          'notification_id': enrollment.data['notice_id'],
          'action_id': 'approve',
        },
      );
      final decision = (await provider.replay(
        bob,
        0,
      )).facts.singleWhere((fact) => fact.type == 'group.enrollment_notice');
      expect(decision.data['state'], 'accepted');
      expect(decision.data['request_id'], enrollment.data['request_id']);
      expect(decision.data['target'], group);
      await waitFor(() => platform.cancelled.contains(platform.shown.first.id));

      final draft = await request(
        '/space/create_draft',
        owner: alice,
        body: {'text': 'Synthetic notification post', 'operation_id': 'draft'},
      );
      final published = await request(
        '/space/publish_draft',
        owner: alice,
        body: {
          'draft_id': draft['resource_id'],
          'expected_version': 1,
          'operation_id': 'publish',
        },
      );
      final post = published['resource_id'];
      await request(
        '/space/set_like',
        owner: bob,
        body: {'post_id': post, 'liked': true, 'operation_id': 'like'},
      );
      await waitFor(() => platform.shown.length == 2);
      final interaction = (await provider.replay(
        alice,
        0,
      )).facts.singleWhere((fact) => fact.type == 'space.interaction_notice');
      expect((interaction.data['post_ref'] as Json)['post_id'], post);
      expect(platform.shown.last.body, NotifyCategory.spaceLike.summary);
      for (final owner in [bob, carol]) {
        expect(
          (await provider.replay(
            owner,
            0,
          )).facts.where((fact) => fact.type == 'space.interaction_notice'),
          isEmpty,
        );
      }
      await request(
        '/space/set_like',
        owner: bob,
        body: {'post_id': post, 'liked': false, 'operation_id': 'unlike'},
      );
      await waitFor(() => platform.cancelled.contains(platform.shown.last.id));

      await request(
        '/space/set_follow',
        owner: bob,
        body: {'target_account': alice.account, 'following': true},
      );
      await waitFor(() => platform.shown.length == 3);
      expect(platform.shown.last.body, NotifyCategory.spaceFollow.summary);
      expect(
        (await provider.replay(
          bob,
          0,
        )).facts.where((fact) => fact.type == 'space.interaction_notice'),
        isEmpty,
      );
      await request(
        '/space/set_follow',
        owner: bob,
        body: {'target_account': alice.account, 'following': false},
      );
      await waitFor(() => platform.cancelled.contains(platform.shown.last.id));
    },
  );

  test(
    'cold runtime opens an authorized click after withdrawing its banner',
    () async {
      final alice = (await register('Cold notice Alice')).identity!;
      final session = await register('Cold notice Bob');
      final bob = session.identity!;
      final direct = ConversationRef.direct(alice.account, bob.account);
      await request(
        '/messages',
        owner: alice,
        body: {
          'conversation': direct.toJson(),
          'client_nonce': 'cold-notice',
          'content': [
            {'type': 'text', 'text': 'cold notice fixture'},
          ],
        },
      );
      final preferences = NotificationPreferences(
        session: session,
        server: origin,
        remote: remote,
        directory: directory,
      );
      try {
        await preferences.saveSettings(
          const NotificationSettings(hideDetails: true),
        );
      } finally {
        preferences.dispose();
      }
      final checkpoint = NotificationCheckpoint(directory, origin, bob);
      await checkpoint.remember('detailed-before-privacy', (
        event: NotifyEvent(
          category: NotifyCategory.direct,
          entityId: 'cold-notice',
          revision: 1,
          occurredAt: DateTime.now().toUtc(),
          conversation: direct,
        ),
        mayShowDetails: true,
      ));
      await checkpoint.advance(await provider.head(bob));
      final platform = _RecordingPlatform(initialId: 'detailed-before-privacy');
      final runtime = NotificationRuntime(
        session: session,
        api: api,
        platform: platform,
        directory: directory,
        onCall: (_, _) {},
        recoverRinging: (_) async {},
        isRinging: (_) => false,
      );
      addTearDown(() async {
        await runtime.dispose();
        platform.isViewing.dispose();
      });

      final opened = await runtime.activations.first.timeout(
        const Duration(seconds: 12),
      );
      expect(opened.conversation, direct);
      expect(platform.cancelled, ['detailed-before-privacy']);
      expect(platform.shown, isEmpty);
    },
  );
}

class _RecordingPlatform extends OsNotificationPlatform {
  _RecordingPlatform({String? initialId})
    : _initialId = initialId,
      super(prepareExit: () async {});
  String? _initialId;
  final shown = <PresentedNotification>[];
  final cancelled = <String>[];

  @override
  String? get pendingInitialActivation => _initialId;

  @override
  String? takeInitialActivation() {
    final id = _initialId;
    _initialId = null;
    return id;
  }

  @override
  Future<void> show(PresentedNotification notification) async {
    shown.add(notification);
  }

  @override
  Future<void> cancel(String id) async {
    cancelled.add(id);
  }
}
