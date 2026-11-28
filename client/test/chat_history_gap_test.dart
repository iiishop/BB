import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

const AuthUser _self = AuthUser(account: '10000001', username: 'alice');
const ChatUser _bob = ChatUser(
  account: '10000002',
  username: 'bob',
  avatarUrl: '/avatars/10000002.png',
  avatarVersion: 'v1',
  presence: Presence.online,
);

/// Positions 1..1000, alternating sender with pauses at 889 and 954.
List<ChatMessage> thousandMessages() {
  final DateTime base = DateTime.utc(2026, 1, 1, 12);
  return <ChatMessage>[
    for (int position = 1; position <= 1000; position++)
      ChatMessage(
        id: 'm$position',
        position: position,
        senderAccount: position.isEven ? _self.account : _bob.account,
        targetAccount: position.isEven ? _bob.account : _self.account,
        createdAt: base.add(
          Duration(
            seconds: position,
            minutes: (position >= 889 ? 12 : 0) + (position >= 954 ? 12 : 0),
          ),
        ),
        kind: ChatMessageKind.body,
        parts: <MessagePart>[TextPart('m$position')],
      ),
  ];
}

Future<void> pumpChat(
  WidgetTester tester,
  FakeChatService chat, {
  void Function(List<ChatMessage> messages)? onMessages,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: ChatPage(
        peer: _bob,
        chat: chat,
        profile: FakeProfileGateway(),
        onMessagesChanged: onMessages,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a long conversation opens on the newest window only', (
    WidgetTester tester,
  ) async {
    final FakeChatService chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[_bob],
      conversations: <String, List<ChatMessage>>{
        _bob.account: thousandMessages(),
      },
      pageSize: 100,
    );

    List<ChatMessage> captured = const <ChatMessage>[];
    await pumpChat(
      tester,
      chat,
      onMessages: (List<ChatMessage> m) => captured = m,
    );

    // One backward request, one page: 901..1000. Not ten serial round trips.
    expect(chat.beforeCalls.length, 1);
    expect(chat.beforeCalls.single, isNotNull);
    expect(chat.conversationCalls, hasLength(1));
    expect(captured, hasLength(100));
    expect(captured.first.position, 901);
    expect(captured.last.position, 1000);
    expect(find.text('m1000'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reaching the top backfills one older page at a time', (
    WidgetTester tester,
  ) async {
    final FakeChatService chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[_bob],
      conversations: <String, List<ChatMessage>>{
        _bob.account: thousandMessages(),
      },
      pageSize: 100,
    );

    await pumpChat(tester, chat);
    expect(chat.beforeCalls, hasLength(1));
    final Finder list = find.byKey(ChatPage.listKey);
    Key timeKey(int position) =>
        ValueKey<String>('chat-time-column-m$position@$position');
    Iterable<Key?> timelineKeys() =>
        (tester.widget<ListView>(list).childrenDelegate
                as SliverChildListDelegate)
            .children
            .map((Widget row) => row.key);
    // The initial day label exists even when the first row is off screen.
    expect(timelineKeys(), contains(timeKey(901)));
    expect(timelineKeys(), contains(timeKey(922)));
    final Finder stableTime = find.byKey(timeKey(996));
    final Finder stableMessage = find.text('m996');
    expect(stableTime, findsOneWidget);
    expect(
      tester.getBottomLeft(stableTime).dy,
      lessThanOrEqualTo(tester.getTopLeft(stableMessage).dy),
    );

    // Drag toward the past until a second page has been requested.
    for (int attempt = 0; attempt < 12; attempt++) {
      await tester.drag(list, const Offset(0, 700));
      await tester.pumpAndSettle();
      if (chat.beforeCalls.length > 1) {
        break;
      }
    }

    expect(
      chat.beforeCalls.length,
      greaterThan(1),
      reason: 'reaching the top must ask for older messages',
    );
    // The second boundary is the oldest loaded position, so the pages abut.
    expect(chat.beforeCalls[1], 901);
    // The earlier real gap at 889 extends across the seam to 910. The
    // existing gap at 954 still anchors the label on message 996.
    expect(timelineKeys(), containsAllInOrder([timeKey(889), timeKey(910)]));
    expect(timelineKeys(), isNot(contains(timeKey(901))));
    expect(timelineKeys(), isNot(contains(timeKey(922))));
    expect(find.byKey(timeKey(910)), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('m900'),
      -120,
      scrollable: find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
    expect(find.text('m900'), findsOneWidget);

    expect(stableTime, findsNothing);
    expect(stableMessage, findsNothing);

    final ScrollController controller = tester
        .widget<ListView>(list)
        .controller!;
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(stableTime, findsOneWidget);
    expect(
      tester.getBottomLeft(stableTime).dy,
      lessThanOrEqualTo(tester.getTopLeft(stableMessage).dy),
    );
    expect(tester.takeException(), isNull);
  });
}
