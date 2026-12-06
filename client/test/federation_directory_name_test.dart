import 'dart:async';
import 'dart:io';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/group_models.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/client_identity.dart';
import 'package:bb_client/ui/chat/chat_header.dart';
import 'package:bb_client/ui/chat/chat_avatars.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:bb_client/ui/chat/directory_name.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

class _Directory extends FakeChatService {
  _Directory(this.resolution)
    : super(
        self: const AuthUser(account: '10000001', username: '测试用户'),
        users: [],
      );

  final DirectoryResolution resolution;

  @override
  Future<DirectoryResolution> directorySources(
    String number,
    ConversationType type,
  ) async => resolution;
}

class _DirectoryApi extends ChatApiClient {
  _DirectoryApi()
    : super(baseUri: Uri.parse('http://127.0.0.1'), application: true);

  var exact = Completer<Map<String, dynamic>>();
  var contacts = const UserPage(items: []);

  @override
  Future<Map<String, dynamic>> resolveDirectoryNumber({
    required String token,
    required String number,
    required ConversationType type,
  }) => exact.future;

  @override
  Future<UserPage> listUsers({
    required String token,
    String afterAccount = '',
    int limit = 50,
  }) async => contacts;
}

void main() {
  final first = FederationRef.fromJson({
    'instance_id': 'a' * 64,
    'user_id': 'c' * 32,
  });
  final second = FederationRef.fromJson({
    'instance_id': 'b' * 64,
    'user_id': 'c' * 32,
  });
  const name = '林午很长的昵称 · Lin Wu';

  test('directory numbers use exact refs and expire with the login', () async {
    final root = await Directory.systemTemp.createTemp('bb-directory-test-');
    addTearDown(() => root.delete(recursive: true));
    final api = _DirectoryApi();
    final session = AuthSession();
    final chat = ChatService(
      api: api,
      session: session,
      ledger: ChatLedger.atPath('${root.path}/ledger.json'),
      cacheRoot: root,
    );
    addTearDown(chat.dispose);
    const firstLogin = AuthUser(account: '10000001', username: '测试用户');
    const secondLogin = AuthUser(account: '10000002', username: '另一个用户');
    const number = '12345678';
    Map<String, dynamic> replyFor(FederationRef ref) => {
      'multiple': false,
      'incomplete': true,
      'candidates': [
        {'ref': ref.toJson(), 'source_label': '青柠服', 'stale': true},
      ],
    };

    session.establish(token: 'test-one', user: firstLogin);
    final resolution = chat.directorySources(number, ConversationType.direct);
    expect(chat.knownDirectoryNumber(first), isNull);
    api.exact.complete(replyFor(first));
    expect((await resolution).labels, isEmpty);
    expect(chat.knownDirectoryNumber(first), number);

    api.contacts = UserPage(
      items: [
        ChatUser(
          account: '56781234',
          username: '另一台服务器的用户',
          avatarUrl: '',
          avatarVersion: '1',
          presence: Presence.offline,
          userRef: second,
        ),
      ],
    );
    expect(
      await chat.directoryNumberFromContacts(session.identity!, second),
      '56781234',
    );
    expect(chat.knownDirectoryNumber(second), '56781234');

    api.exact = Completer();
    final pending = chat.directorySources('20000001', ConversationType.direct);
    final rejected = expectLater(pending, throwsA(same(staleIdentity)));
    final oldIdentity = session.identity!;
    session.establish(token: 'test-two', user: secondLogin);
    api.exact.complete(replyFor(first));
    await rejected;
    chat.rememberDirectoryNumber(oldIdentity, first, number);
    expect(chat.knownDirectoryNumber(first), isNull);
    expect(chat.knownDirectoryNumber(second), isNull);
  });

  testWidgets('reveals both sources on collision and supports 2× text', (
    tester,
  ) async {
    final chat = _Directory(
      DirectoryResolution({
        first: '青柠服名字很长 · Lime Server',
        second: '未命名 9c41',
      }, incomplete: true),
    );
    addTearDown(chat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 230,
                  child: Column(
                    children: [
                      for (final ref in [first, second])
                        DirectoryName(
                          name: name,
                          number: '12345678',
                          reference: ref,
                          chat: chat,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(name), findsNWidgets(2));
    expect(find.text('未命名 9c41'), findsOneWidget);
    expect(find.text('青柠服名字很长 · Lime Server'), findsOneWidget);
    expect(
      tester.getSize(find.text('青柠服名字很长 · Lime Server')).width,
      lessThanOrEqualTo(110),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('suppresses source when the server confirms uniqueness', (
    tester,
  ) async {
    final chat = _Directory(const DirectoryResolution({}, incomplete: false));
    addTearDown(chat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DirectoryName(
            name: name,
            number: '12345678',
            reference: first,
            chat: chat,
            style: null,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(name), findsOneWidget);
    expect(find.byType(Tooltip), findsNothing);
  });

  testWidgets('moves the only group count below a colliding name', (
    tester,
  ) async {
    final group = FederationRef.fromJson({
      'instance_id': 'b' * 64,
      'group_id': 'group:${'d' * 32}',
    });
    final chat = _Directory(
      DirectoryResolution({group: '青柠服'}, incomplete: false),
    );
    addTearDown(chat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Center(
          child: SizedBox(
            width: 320,
            child: ChatHeader(
              displayName: '测试群',
              isGroup: true,
              avatarBytes: null,
              avatarLoading: false,
              avatarSemanticLabel: '群头像',
              onAvatarTap: () {},
              onRefresh: () {},
              groupNumber: '30000001',
              groupCounts: const GroupMemberCounts(online: 9, total: 12),
              chat: chat,
              sourceRef: group,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final count = find.byKey(ChatHeader.headerGroupCountKey);
    expect(count, findsOneWidget);
    expect(find.text('青柠服'), findsOneWidget);
    expect(
      tester.getTopLeft(count).dy,
      greaterThan(tester.getTopLeft(find.text('测试群')).dy),
    );
    expect(tester.takeException(), isNull);
  });

  for (final parts in <List<MessagePart>>[
    [const TextPart('你好')],
    [const TextPart('你好'), const ImagePart('mixed-photo')],
    [const ImagePart('photo-only')],
  ]) {
    for (final collision in [true, false]) {
      testWidgets(
        'group sender and quote, ${parts.map((p) => p.runtimeType)}, collision=$collision',
        (tester) async {
          final chat = _Directory(
            DirectoryResolution(
              collision ? {first: '青柠服', second: '未命名 9c41'} : {},
              incomplete: collision,
            ),
          );
          final avatars = ChatAvatarController(
            profile: FakeProfileGateway(),
            accounts: [],
          );
          addTearDown(chat.dispose);
          addTearDown(avatars.dispose);
          // IDs emitted by the application projection for the two refs above.
          const senderId =
              '5a2a16cc80e313f00189c05084548dc7bad758c870e5c5a0632ac8f633fb791c';
          const authorId =
              '3a226318577c1294000d86d8c1a09b11e92fde1417bc4c805415bf5d56a8a7fd';
          final message = ChatMessage(
            id: 'm1',
            position: 1,
            senderAccount: '12345678',
            senderUsername: name,
            senderId: senderId,
            conversation: ConversationRef.group('group:${'d' * 32}'),
            createdAt: DateTime.utc(2026),
            kind: ChatMessageKind.body,
            parts: parts,
            replyTo: const ReplyQuote(
              messageId: 'm0',
              senderAccount: '12345678',
              senderUsername: '原作者',
              preview: '原消息',
            ),
          );
          await tester.pumpWidget(
            MaterialApp(
              theme: buildAppTheme(),
              home: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 320,
                    child: MessageBubble(
                      message: message,
                      selfAccount: '10000001',
                      peerUsername: name,
                      chat: chat,
                      avatars: avatars,
                      showSenderName: true,
                      loadedQuoteSenderId: authorId,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final sender = find.text(name);
          final author = find.text('原作者');
          expect(sender, findsOneWidget);
          expect(author, findsOneWidget);
          final senderSource = find.text('青柠服');
          final authorSource = find.text('未命名 9c41');
          if (collision) {
            expect(senderSource, findsOneWidget);
            expect(authorSource, findsOneWidget);
            for (final (label, source) in [
              (sender, senderSource),
              (author, authorSource),
            ]) {
              expect(
                tester.getCenter(source).dy,
                closeTo(tester.getCenter(label).dy, 1),
              );
              expect(
                tester.getTopLeft(source).dx,
                greaterThan(tester.getTopLeft(label).dx),
              );
            }
          } else {
            expect(senderSource, findsNothing);
            expect(authorSource, findsNothing);
          }
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
