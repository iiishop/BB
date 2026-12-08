import 'dart:async';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/presence_directory.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';

const AuthUser _self = AuthUser(account: '10000001', username: 'alice');

ChatUser _peer(String account, String username, Presence presence) {
  return ChatUser(
    account: account,
    username: username,
    avatarUrl: '/avatars/$account.png',
    avatarVersion: 'v1',
    presence: presence,
  );
}

void main() {
  late FakeChatService chat;

  setUp(() {
    chat = FakeChatService(
      self: _self,
      users: <ChatUser>[
        _peer('10000002', 'bob', Presence.online),
        _peer('10000003', 'carol', Presence.offline),
      ],
    );
  });

  tearDown(() => chat.dispose());

  test('presenceOf reads the single row directly before the peer', () async {
    expect(await chat.presenceOf('10000002'), Presence.online);
    expect(chat.listUsersCalls.last, (afterAccount: '10000001', limit: 1));

    expect(await chat.presenceOf('10000003'), Presence.offline);
    expect(chat.listUsersCalls.last, (afterAccount: '10000002', limit: 1));

    // The smallest account has no predecessor cursor; a missing account must
    // stay unknown rather than be read as offline.
    expect(await chat.presenceOf('10000009'), isNull);
    expect(await chat.presenceOf('10000000'), isNull);
  });

  test('a watched account refreshes from the shared source', () async {
    final PresenceDirectory directory = PresenceDirectory(chat: chat);
    addTearDown(directory.dispose);
    // The list page this directory adopted still said both peers were offline;
    // only bob is watched now, so carol must not be refreshed by bob's page.
    chat.users[1] = _peer('10000003', 'carol', Presence.online);
    directory.seed(<ChatUser>[
      _peer('10000002', 'bob', Presence.offline),
      _peer('10000003', 'carol', Presence.offline),
    ]);
    expect(directory.valueFor('10000002'), Presence.offline);

    int notifications = 0;
    directory.addListener(() => notifications += 1);
    directory.watch('10000002');
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(directory.valueFor('10000002'), Presence.online);
    expect(notifications, greaterThan(0));
    expect(
      directory.valueFor('10000003'),
      Presence.offline,
      reason: 'an unwatched account keeps its last confirmed value',
    );
  });

  test('a disposed directory drops an in-flight refresh', () async {
    final Completer<void> gate = Completer<void>();
    chat.listUsersGate = gate;
    final PresenceDirectory directory = PresenceDirectory(chat: chat);
    int notifications = 0;
    directory.addListener(() => notifications += 1);

    directory.watch('10000002');
    await Future<void>.delayed(Duration.zero);
    directory.dispose();
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(notifications, 0);
    expect(directory.valueFor('10000002'), isNull);
  });

  test(
    'application search selects exact user ID and expires at server TTL',
    () async {
      final api = _ApplicationDirectoryApi();
      final application = FakeChatService(self: _self, users: [], api: api);
      addTearDown(application.dispose);
      var elapsed = Duration.zero;
      final directory = PresenceDirectory(
        chat: application,
        elapsed: () => elapsed,
      );
      addTearDown(directory.dispose);
      final home = api.users.last;
      final remote = api.users.first;
      directory.seed([remote]);
      expect(directory.valueFor(remote.identityKey), isNull);
      directory.watch(home.identityKey, peer: home);
      await Future<void>.delayed(Duration.zero);
      expect(api.searches, 1);
      expect(directory.valueFor(home.identityKey), Presence.online);
      elapsed += const Duration(seconds: 2);
      expect(directory.valueFor(home.identityKey), Presence.online);
      elapsed += const Duration(seconds: 1);
      expect(directory.valueFor(home.identityKey), isNull);
    },
  );

  test('older directory responses use a conservative 30-second lifetime', () {
    var elapsed = Duration.zero;
    final directory = PresenceDirectory(chat: chat, elapsed: () => elapsed);
    addTearDown(directory.dispose);
    final user = chat.users.first;
    final observation = directory.beginObservation();
    elapsed += const Duration(seconds: 20);
    directory.seed([user], observation: observation);
    expect(directory.valueFor(user.identityKey), Presence.online);
    elapsed += const Duration(seconds: 10);
    expect(directory.valueFor(user.identityKey), isNull);
  });
}

class _ApplicationDirectoryApi extends ChatApiClient {
  _ApplicationDirectoryApi()
    : super(baseUri: Uri.parse('http://127.0.0.1:1'), application: true);

  final users = [
    ChatUser(
      account: '10000002',
      userId: 'a' * 64,
      username: 'remote',
      avatarUrl: '',
      avatarVersion: 'v1',
      presence: Presence.offline,
      conversation: ConversationRef.parseId('dm:${'1' * 64}'),
    ),
    ChatUser(
      account: '10000002',
      userId: 'b' * 64,
      username: 'home',
      avatarUrl: '',
      avatarVersion: 'v1',
      presence: Presence.online,
      presenceTtlSeconds: 3,
    ),
  ];
  int searches = 0;

  @override
  Future<UserPage> searchUsers({
    required String token,
    required String query,
    String? cursor,
    int limit = 20,
    bool includeRefs = false,
  }) async {
    expect(query, '10000002');
    searches++;
    return UserPage(items: users, nextCursor: null);
  }
}
