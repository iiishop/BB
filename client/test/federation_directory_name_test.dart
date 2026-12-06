import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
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
}
