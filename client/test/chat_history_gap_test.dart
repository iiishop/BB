import 'dart:async';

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

/// Positions 1..1000, alternating sender with pauses in the recent history.
List<ChatMessage> thousandMessages({bool pauseBeforeSeam = true}) {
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
            minutes:
                (position >= 790 ? 12 : 0) +
                (pauseBeforeSeam && position >= 889 ? 12 : 0) +
                (position >= 954 ? 12 : 0),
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
  bool settle = true,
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
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    for (int frame = 0; frame < 20; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }
}

class _BlockedTimeSeedChat extends FakeChatService {
  _BlockedTimeSeedChat(this.boundary)
    : super(
        self: _self,
        users: const [_bob],
        conversations: {_bob.account: thousandMessages()},
        pageSize: 100,
      );

  final int boundary;
  final seedReleased = Completer<void>();
  final seedRequested = Completer<void>();

  @override
  Future<MessagePage> loadConversation({
    required String peerAccount,
    int? afterPosition,
    int? beforePosition,
    int limit = 50,
  }) async {
    if (beforePosition == boundary && !seedRequested.isCompleted) {
      seedRequested.complete();
      await seedReleased.future;
    }
    return super.loadConversation(
      peerAccount: peerAccount,
      afterPosition: afterPosition,
      beforePosition: beforePosition,
      limit: limit,
    );
  }
}

void main() {
  for (final status in [null, 403, 504]) {
    testWidgets(
      'latest authorized page renders with time seed held (status=$status)',
      (tester) async {
        final chat = _BlockedTimeSeedChat(901);
        List<ChatMessage> shown = [];
        await pumpChat(
          tester,
          chat,
          onMessages: (messages) => shown = messages,
          settle: false,
        );
        expect(chat.seedRequested.isCompleted, isTrue);
        expect(find.text('m1000'), findsOneWidget);
        final positions = List.generate(100, (index) => 901 + index);
        expect(shown.map((message) => message.position), positions);
        final alreadyViewed = chat.viewedMessageIds.toSet();
        expect(alreadyViewed, isNotEmpty);
        expect(alreadyViewed, isNot(contains('m889')));

        if (status == null) {
          chat.seedReleased.complete();
        } else {
          chat.seedReleased.completeError(
            AuthFailure(
              status: status,
              code: 'seed_failed',
              message: 'seed failed',
            ),
          );
        }
        await tester.pumpAndSettle();
        final list = tester.widget<ListView>(find.byKey(ChatPage.listKey));
        final rows =
            (list.childrenDelegate as SliverChildListDelegate).children;
        final seedLabel = const ValueKey('chat-time-column-m910@910');
        expect(rows.any((row) => row.key == seedLabel), status == null);
        expect(shown.map((message) => message.position), positions);
        expect(chat.viewedMessageIds, unorderedEquals(alreadyViewed));
        expect(find.text('m1000'), findsOneWidget);
      },
    );
  }

  testWidgets('an older page appears while its own time seed is held', (
    tester,
  ) async {
    final chat = _BlockedTimeSeedChat(801);
    await pumpChat(tester, chat);
    final list = find.byKey(ChatPage.listKey);
    final controller = tester.widget<ListView>(list).controller!;
    controller.jumpTo(1);
    await tester.pumpAndSettle();
    expect(chat.seedRequested.isCompleted, isTrue);
    List<Key?> rows() =>
        (tester.widget<ListView>(list).childrenDelegate
                as SliverChildListDelegate)
            .children
            .map((row) => row.key)
            .toList();
    final keys = rows();
    expect(
      keys,
      containsAllInOrder([
        const ValueKey('chat-column-m801@801'),
        const ValueKey('chat-column-m900@900'),
        const ValueKey('chat-column-m901@901'),
        const ValueKey('chat-column-m1000@1000'),
      ]),
    );
    expect(chat.viewedMessageIds, isNot(contains('m790')));
    chat.seedReleased.complete();
    await tester.pumpAndSettle();
    expect(rows(), contains(const ValueKey('chat-time-column-m811@811')));
    expect(chat.viewedMessageIds, isNot(contains('m790')));
  });

  testWidgets(
    'time labels keep their message IDs across a shifted first page',
    (WidgetTester tester) async {
      final DateTime start = DateTime(2026, 1, 1, 12);
      final FakeChatService chat = FakeChatService(
        self: _self,
        users: const <ChatUser>[_bob],
        conversations: <String, List<ChatMessage>>{
          _bob.account: <ChatMessage>[
            for (int position = 1; position <= 64; position++)
              ChatMessage(
                id: 'm$position',
                position: position,
                senderAccount: _bob.account,
                targetAccount: _self.account,
                createdAt: start.add(Duration(seconds: position)),
                kind: ChatMessageKind.body,
                parts: <MessagePart>[TextPart('m$position')],
              ),
          ],
        },
        pageSize: 50,
      );
      List<ChatMessage> opened = const <ChatMessage>[];
      await pumpChat(tester, chat, onMessages: (messages) => opened = messages);
      expect(opened.map((message) => message.position), <int>[
        for (int position = 15; position <= 64; position++) position,
      ]);
      expect(chat.viewedMessageIds, isNot(contains('m1')));

      final Finder list = find.byKey(ChatPage.listKey);
      List<Key?> rowKeys() =>
          (tester.widget<ListView>(list).childrenDelegate
                  as SliverChildListDelegate)
              .children
              .map((Widget row) => row.key)
              .toList();
      Key label(int position) =>
          ValueKey<String>('chat-time-column-m$position@$position');
      void expectSameLabels() {
        final List<Key?> keys = rowKeys();
        for (final int position in <int>[22, 43, 64]) {
          final int index = keys.indexOf(label(position));
          expect(
            index,
            isNonNegative,
            reason: 'message m$position has a label',
          );
          expect(
            keys[index + 1],
            ValueKey<String>('chat-column-m$position@$position'),
          );
        }
        for (final int position in <int>[15, 36, 57]) {
          expect(
            keys,
            isNot(contains(label(position))),
            reason: 'message m$position has no label',
          );
        }
      }

      expectSameLabels();
      final Finder newestTime = find.byKey(label(64));
      expect(newestTime, findsOneWidget);
      final ScrollController controller = tester
          .widget<ListView>(list)
          .controller!;
      controller.jumpTo(1);
      await tester.pumpAndSettle();
      expect(rowKeys(), contains(label(1)));
      expectSameLabels();
      expect(newestTime, findsNothing);
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(newestTime, findsOneWidget);
      expectSameLabels();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a long conversation opens on the newest window only', (
    WidgetTester tester,
  ) async {
    final FakeChatService chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[_bob],
      conversations: <String, List<ChatMessage>>{
        _bob.account: thousandMessages(pauseBeforeSeam: false),
      },
      pageSize: 100,
    );

    List<ChatMessage> captured = const <ChatMessage>[];
    await pumpChat(
      tester,
      chat,
      onMessages: (List<ChatMessage> m) => captured = m,
    );

    // The time anchor at 790 lies two pages back. Those pages are used only
    // for counting, and the search stops before the rest of the history.
    expect(chat.beforeCalls, <int>[9007199254740991, 901, 801]);
    expect(captured, hasLength(100));
    expect(captured.first.position, 901);
    expect(captured.last.position, 1000);
    expect(find.text('m1000'), findsOneWidget);
    expect(chat.viewedMessageIds, isNot(contains('m790')));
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
    final int initialReads = chat.beforeCalls.length;
    expect(initialReads, 2);
    final Finder list = find.byKey(ChatPage.listKey);
    Key timeKey(int position) =>
        ValueKey<String>('chat-time-column-m$position@$position');
    Iterable<Key?> timelineKeys() =>
        (tester.widget<ListView>(list).childrenDelegate
                as SliverChildListDelegate)
            .children
            .map((Widget row) => row.key);
    // The gap at 889 seeds the first displayed window before it is prepended.
    expect(timelineKeys(), contains(timeKey(910)));
    expect(timelineKeys(), isNot(contains(timeKey(901))));
    expect(timelineKeys(), isNot(contains(timeKey(922))));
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
      if (chat.beforeCalls.length > initialReads) {
        break;
      }
    }

    expect(
      chat.beforeCalls.length,
      greaterThan(initialReads),
      reason: 'reaching the top must ask for older messages',
    );
    // The second boundary is the oldest loaded position, so the pages abut.
    expect(chat.beforeCalls[initialReads], 901);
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
