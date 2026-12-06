import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/group_models.dart';
import 'package:bb_client/ui/chat/chat_header.dart';
import 'package:bb_client/ui/chat/directory_name.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';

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
}
