import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:bb_client/ui/chat/media_viewer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

const AuthUser _self = AuthUser(account: '10000001', username: 'alice');

ChatMessage _text(
  int position, {
  required String sender,
  required String text,
  DateTime? at,
}) {
  return ChatMessage(
    id: 'm$position',
    position: position,
    senderAccount: sender,
    targetAccount: sender == _self.account ? '10000002' : _self.account,
    createdAt: at ?? DateTime.now().toUtc(),
    kind: ChatMessageKind.body,
    parts: <MessagePart>[TextPart(text)],
  );
}

void main() {
  late FakeChatService chat;
  late FakeProfileGateway profile;

  setUp(() {
    chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[
        ChatUser(
          account: '10000002',
          username: 'bob',
          avatarUrl: '/avatars/10000002.png',
          avatarVersion: 'v1',
          presence: Presence.online,
        ),
      ],
      conversations: <String, List<ChatMessage>>{
        '10000002': <ChatMessage>[
          _text(1, sender: '10000002', text: '刚从海边回来。'),
          _text(2, sender: '10000002', text: '给你看今天的月亮。'),
          _text(3, sender: _self.account, text: '这个蓝色好漂亮。'),
        ],
      },
    );
    profile = FakeProfileGateway();
  });

  Future<void> pumpChat(
    WidgetTester tester, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: ChatPage(
          peer: const ChatUser(
            account: '10000002',
            username: 'bob',
            avatarUrl: '/avatars/10000002.png',
            avatarVersion: 'v1',
            presence: Presence.online,
          ),
          chat: chat,
          profile: profile,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Color? fillOf(WidgetTester tester, String text) {
    final Finder container = find
        .ancestor(of: find.text(text), matching: find.byType(Container))
        .first;
    final BoxDecoration decoration =
        tester.widget<Container>(container).decoration! as BoxDecoration;
    return decoration.color;
  }

  testWidgets('the peer bubble separates from the transcript paper', (
    WidgetTester tester,
  ) async {
    // Owner feedback: the first beige was too close to the warm paper.
    expect(
      (AppColors.chatPaper.computeLuminance() -
              AppColors.bubblePeer.computeLuminance())
          .abs(),
      greaterThan(0.06),
    );
    await pumpChat(tester);
    expect(fillOf(tester, '刚从海边回来。'), AppColors.bubblePeer);
    expect(AppColors.bubblePeer, isNot(AppColors.chatPaper));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'short bubbles hug their text and the group head carries a tail',
    (WidgetTester tester) async {
      await pumpChat(tester);

      final double shortWidth = tester.getSize(find.text('刚从海边回来。')).width;
      final double otherWidth = tester.getSize(find.text('给你看今天的月亮。')).width;
      expect(shortWidth, lessThan(otherWidth));
      // Both render on the beige peer surface with dark regular text, and only
      // the group head has the little tail.
      expect(fillOf(tester, '刚从海边回来。'), AppColors.bubblePeer);
      expect(fillOf(tester, '给你看今天的月亮。'), AppColors.bubblePeer);
      expect(
        tester
            .widget<SelectableText>(find.byType(SelectableText).first)
            .style
            ?.fontWeight,
        FontWeight.w400,
      );
      // Two runs => two tails: the peer's group head and the own reply's head.
      // The second peer message in the same run adds none.
      expect(find.byKey(MessageBubble.tailKey), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('own replies sit right without an avatar slot', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);

    expect(fillOf(tester, '这个蓝色好漂亮。'), AppColors.bubbleMine);
    final Rect mine = tester.getRect(
      find
          .ancestor(of: find.text('这个蓝色好漂亮。'), matching: find.byType(Container))
          .first,
    );
    final Rect peer = tester.getRect(
      find
          .ancestor(of: find.text('刚从海边回来。'), matching: find.byType(Container))
          .first,
    );
    expect(mine.right, greaterThan(peer.right + 100));
    // The peer's own avatar column stays on the left; nothing mirrors it on
    // the right, so the own bubble can reach the transcript's right edge.
    expect(mine.right, greaterThan(390 - 30));
    // Two tails: one at each run head (peer group + own group).
    expect(find.byKey(MessageBubble.tailKey), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('rapid alternating messages share the first centred time', (
    WidgetTester tester,
  ) async {
    final DateTime start = DateTime(2026, 1, 1, 2, 32);
    chat.conversations['10000002'] = <ChatMessage>[
      _text(1, sender: '10000002', text: '刚从海边回来。', at: start),
      _text(
        2,
        sender: _self.account,
        text: '看到月亮了吗？',
        at: start.add(const Duration(minutes: 1)),
      ),
      _text(
        3,
        sender: '10000002',
        text: '看到了，在云后面。',
        at: start.add(const Duration(minutes: 2)),
      ),
      _text(
        4,
        sender: _self.account,
        text: '我也看见了。',
        at: start.add(const Duration(minutes: 2)),
      ),
    ];
    await pumpChat(tester);

    expect(find.text('我也看见了。'), findsOneWidget);
    final Finder time = find.byKey(ChatPage.groupTimeKey);
    expect(time, findsOneWidget);
    expect(tester.widget<Text>(time).data, endsWith(' 02:32'));
    final Rect first = tester.getRect(time);
    final Rect list = tester.getRect(find.byKey(ChatPage.listKey));
    expect(first.center.dx, closeTo(list.center.dx, 2));
    expect(find.byKey(MessageBubble.tailKey), findsNWidgets(4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('time labels use exact gaps between adjacent messages', (
    WidgetTester tester,
  ) async {
    DateTime at = DateTime(2026, 1, 1, 2);
    final List<ChatMessage> messages = <ChatMessage>[
      _text(1, sender: '10000002', text: '出发了。', at: at),
    ];
    const String peer = '10000002';
    final List<({String sender, Duration gap, bool showTime})> cases = [
      (
        sender: peer,
        gap: const Duration(minutes: 30, microseconds: -1),
        showTime: false,
      ),
      (sender: peer, gap: const Duration(minutes: 30), showTime: false),
      (
        sender: peer,
        gap: const Duration(minutes: 30, microseconds: 1),
        showTime: true,
      ),
      (
        sender: _self.account,
        gap: const Duration(minutes: 10, microseconds: -1),
        showTime: false,
      ),
      (sender: peer, gap: const Duration(minutes: 10), showTime: false),
      (
        sender: _self.account,
        gap: const Duration(minutes: 10, microseconds: 1),
        showTime: true,
      ),
    ];
    for (final entry in cases) {
      at = at.add(entry.gap);
      final int position = messages.length + 1;
      messages.add(
        _text(position, sender: entry.sender, text: '路况 $position', at: at),
      );
    }
    chat.conversations[peer] = messages;
    await pumpChat(tester);

    for (final (index, entry) in cases.indexed) {
      final int position = index + 2;
      expect(find.text('路况 $position'), findsOneWidget);
      expect(
        find.byKey(ValueKey<String>('chat-time-column-m$position@$position')),
        entry.showTime ? findsOneWidget : findsNothing,
        reason: 'message $position follows a gap of ${entry.gap}',
      );
    }
  });

  testWidgets('a new day keeps its date and time across a short gap', (
    WidgetTester tester,
  ) async {
    chat.conversations['10000002'] = <ChatMessage>[
      _text(
        1,
        sender: '10000002',
        text: '今年第一场雪。',
        at: DateTime(2026, 1, 1, 23, 59),
      ),
      _text(2, sender: '10000002', text: '雪停了。', at: DateTime(2026, 1, 2)),
    ];
    await pumpChat(tester);

    final Finder times = find.byKey(ChatPage.groupTimeKey);
    expect(times, findsNWidgets(2));
    expect(tester.widget<Text>(times.last).data, endsWith(' 00:00'));
  });

  testWidgets('the 21st bubble gets one time label and resets the count', (
    WidgetTester tester,
  ) async {
    final DateTime start = DateTime(2026, 1, 1, 12);
    DateTime timeOf(int position) => start.add(
      Duration(
        seconds: position,
        minutes: (position >= 8 ? 31 : 0) + (position >= 50 ? 11 : 0),
      ),
    );
    chat.conversations['10000002'] = <ChatMessage>[
      for (int position = 1; position <= 71; position++)
        if (position == 14)
          ChatMessage(
            id: 'm14',
            position: 14,
            senderAccount: '10000002',
            targetAccount: _self.account,
            createdAt: timeOf(14),
            kind: ChatMessageKind.body,
            parts: const <MessagePart>[
              TextPart('before the image'),
              ImagePart('mixed-photo'),
              TextPart('after the image'),
            ],
          )
        else
          _text(
            position,
            sender: position < 50 ? '10000002' : _self.account,
            text: 'message $position',
            at: timeOf(position),
          ),
    ];
    await pumpChat(tester);

    final List<Widget> rows =
        (tester.widget<ListView>(find.byKey(ChatPage.listKey)).childrenDelegate
                as SliverChildListDelegate)
            .children;
    final List<Key> timeKeys = <Key>[
      for (final int position in <int>[1, 8, 29, 50, 71])
        ValueKey<String>('chat-time-column-m$position@$position'),
    ];
    // The early gap at 8 resets the count. Message 50 satisfies both the
    // count and the sender-change gap, and must own exactly one label.
    expect(
      rows
          .map((Widget row) => row.key)
          .where(
            (Key? key) =>
                key is ValueKey<String> &&
                key.value.startsWith('chat-time-column-'),
          ),
      timeKeys,
    );
    expect(find.byKey(timeKeys.last), findsOneWidget);
    expect(find.text('message 71'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a picture-only message is a standalone rounded photo', (
    WidgetTester tester,
  ) async {
    final Uint8List photo = File('test/fixtures/media/horizon.png')
        .readAsBytesSync();
    chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[
        ChatUser(
          account: '10000002',
          username: 'bob',
          avatarUrl: '/avatars/10000002.png',
          avatarVersion: 'v1',
          presence: Presence.online,
        ),
      ],
      conversations: <String, List<ChatMessage>>{
        '10000002': <ChatMessage>[
          _text(1, sender: '10000002', text: '给你看今天的月亮。'),
          ChatMessage(
            id: 'photo',
            position: 2,
            senderAccount: '10000002',
            targetAccount: _self.account,
            createdAt: DateTime.now().toUtc(),
            kind: ChatMessageKind.body,
            parts: const <MessagePart>[ImagePart('photo-1')],
          ),
        ],
      },
      png: photo,
    );
    await pumpChat(tester);

    final Finder tile = find.byKey(
      const ValueKey<String>('chat-media-photo-1'),
    );
    expect(tile, findsOneWidget);
    final Size size = tester.getSize(tile);
    // Original 3:2 photo, about two thirds of the message area (390 - 2*16).
    expect(size.width / size.height, closeTo(1.5, 0.02));
    expect(size.width, closeTo((390 - 32) * 0.66, 6));
    // No bubble fill around it: the nearest bubble-shaped Container is absent,
    // and the picture is its own rounded block in the transcript.
    expect(
      find.ancestor(of: tile, matching: find.byType(IntrinsicWidth)).evaluate(),
      isEmpty,
    );
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(find.byType(MediaViewer), findsOneWidget);
    await tester.tap(find.byKey(MediaViewer.closeKey));
    await tester.pumpAndSettle();
    expect(tile, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the composer is a round plus, a pill and a round send arrow', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);

    expect(find.byKey(ChatComposer.attachMenuKey), findsOneWidget);
    expect(find.byKey(ChatComposer.imageKey), findsNothing);
    expect(find.byKey(ChatComposer.fileKey), findsNothing);
    expect(
      tester
          .widget<Icon>(
            find.descendant(
              of: find.byKey(ChatComposer.sendKey),
              matching: find.byType(Icon),
            ),
          )
          .icon,
      Icons.arrow_forward_rounded,
    );

    await tester.tap(find.byKey(ChatComposer.attachMenuKey));
    await tester.pumpAndSettle();
    expect(find.byKey(ChatComposer.imageKey), findsOneWidget);
    expect(find.byKey(ChatComposer.fileKey), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // Empty: quiet surface. Draft: deep teal, same round shape.
    Color sendColor() => tester
        .widget<Material>(
          find.descendant(
            of: find.byKey(ChatComposer.sendKey),
            matching: find.byType(Material),
          ),
        )
        .color!;
    expect(sendColor(), AppColors.surface);
    await tester.enterText(find.byKey(ChatComposer.inputKey), '好啊，等一个晴天。');
    await tester.pump();
    expect(sendColor(), AppColors.accentDeep);

    // The pill is exactly as tall as the round buttons and centred with them.
    final Rect pill = tester.getRect(
      find
          .ancestor(
            of: find.byKey(ChatComposer.inputKey),
            matching: find.byType(Container),
          )
          .first,
    );
    final Rect send = tester.getRect(find.byKey(ChatComposer.sendKey));
    final Rect plus = tester.getRect(find.byKey(ChatComposer.attachMenuKey));
    expect(pill.height, closeTo(send.height, 0.5));
    expect(pill.height, closeTo(44, 0.5));
    expect(pill.center.dy, closeTo(send.center.dy, 0.5));
    expect(pill.center.dy, closeTo(plus.center.dy, 0.5));
    // The "+" is a soft teal chip, not a nearly invisible outline.
    expect(
      tester
          .widget<Material>(
            find.descendant(
              of: find.byKey(ChatComposer.attachMenuKey),
              matching: find.byType(Material),
            ),
          )
          .color,
      AppColors.accentSoft,
    );
    expect(tester.takeException(), isNull);
  });
}
