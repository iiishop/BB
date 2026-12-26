import 'dart:async';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/ui/chat/bubble_text.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/clipboard_paste.dart';
import 'package:bb_client/ui/chat/media_actions.dart';
import 'package:bb_client/ui/chat/media_viewer.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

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

// Keep the history scrollable past a full drag even with short message gaps.
const int _historyLength = 42;

ChatMessage _text(int position, {required String sender, String? text}) {
  return ChatMessage(
    id: 'm$position',
    position: position,
    senderAccount: sender,
    targetAccount: sender == _self.account ? _bob.account : _self.account,
    createdAt: DateTime.now().toUtc().subtract(
      Duration(minutes: 60 - position),
    ),
    kind: ChatMessageKind.body,
    parts: <MessagePart>[TextPart(text ?? '消息 $position')],
  );
}

class _ClipboardFiles implements ClipboardMediaReader {
  _ClipboardFiles(this.files);

  final List<PickedMedia> files;

  @override
  Future<ClipboardPaste> read() async => ClipboardPaste(files: files);
}

void main() {
  late FakeChatService chat;

  setUp(() {
    chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[_bob],
      conversations: <String, List<ChatMessage>>{
        _bob.account: <ChatMessage>[
          for (int position = 1; position <= _historyLength; position += 1)
            _text(
              position,
              sender: position.isEven ? _self.account : _bob.account,
            ),
        ],
      },
    );
  });

  Future<void> pumpChat(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    bool reducedMotion = false,
    TargetPlatform? platform,
    ClipboardMediaReader clipboard = const PlatformClipboardMediaReader(),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() => tester.view.resetViewInsets());
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme().copyWith(platform: platform),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: reducedMotion),
          child: child!,
        ),
        home: ChatPage(
          peer: _bob,
          chat: chat,
          profile: FakeProfileGateway(),
          clipboard: clipboard,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  double listOffset(WidgetTester tester) {
    return tester
        .widget<ListView>(find.byKey(ChatPage.listKey))
        .controller!
        .offset;
  }

  testWidgets(
    'keyboard raises the transcript together with the input, header fixed',
    (WidgetTester tester) async {
      await pumpChat(tester);
      final Rect header = tester.getRect(find.byType(AppBar));
      final Rect composer = tester.getRect(find.byType(ChatComposer));
      final Rect list = tester.getRect(find.byKey(ChatPage.listKey));
      final Rect lastBubble = tester.getRect(find.byType(MessageBubble).last);
      expect(composer.bottom, closeTo(844, 0.1));
      expect(list.bottom, closeTo(composer.top, 0.1));

      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      final Rect keyboardHeader = tester.getRect(find.byType(AppBar));
      final Rect keyboardComposer = tester.getRect(find.byType(ChatComposer));
      final Rect keyboardList = tester.getRect(find.byKey(ChatPage.listKey));
      final Rect keyboardLast = tester.getRect(find.byType(MessageBubble).last);
      expect(keyboardHeader.top, closeTo(header.top, 0.1));
      expect(keyboardHeader.bottom, closeTo(header.bottom, 0.1));
      // The whole column rises: the input sits on the keyboard and the
      // transcript's bottom edge stays exactly on top of it.
      expect(keyboardComposer.bottom, closeTo(844 - 300, 0.1));
      expect(keyboardList.bottom, closeTo(keyboardComposer.top, 0.1));
      expect(
        keyboardLast.bottom,
        closeTo(lastBubble.bottom - 300, 0.5),
        reason: 'the newest message is lifted with the input, not left behind',
      );
      // No second jump once the transition has settled.
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        tester.getRect(find.byType(ChatComposer)).bottom,
        closeTo(keyboardComposer.bottom, 0.1),
      );

      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        tester.getRect(find.byType(ChatComposer)).bottom,
        closeTo(composer.bottom, 0.1),
      );
      expect(tester.getRect(find.byType(AppBar)).top, closeTo(header.top, 0.1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('opening the keyboard in history keeps the reading position', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);
    await tester.drag(find.byKey(ChatPage.listKey), const Offset(0, 360));
    await tester.pumpAndSettle();
    final double offset = listOffset(tester);
    expect(offset, greaterThan(0));

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(listOffset(tester), closeTo(offset, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'mobile attachment panel trades height with the keyboard in history',
    (tester) async {
      await pumpChat(tester, platform: TargetPlatform.android);
      final list = find.byKey(ChatPage.listKey);
      await tester.drag(list, const Offset(0, 470));
      await tester.pumpAndSettle();
      final reading = listOffset(tester);
      final input = find.byKey(ChatComposer.inputKey);
      await tester.enterText(input, '还在写的草稿');
      tester.view.viewInsets = const FakeViewPadding(bottom: 285);
      await tester.pump();
      final bottom = tester.getRect(list).bottom;
      expect(listOffset(tester), closeTo(reading, 0.5));

      await tester.tap(find.byKey(ChatComposer.attachMenuKey));
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 140);
      await tester.pump(const Duration(milliseconds: 70));
      expect(tester.getRect(list).bottom, closeTo(bottom, 0.5));
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump(const Duration(milliseconds: 70));
      expect(find.byKey(ChatComposer.imageKey).hitTestable(), findsOneWidget);
      expect(tester.getRect(list).bottom, closeTo(bottom, 0.5));
      expect(listOffset(tester), closeTo(reading, 0.5));

      await tester.tap(input);
      await tester.pump();
      expect(find.byKey(ChatComposer.imageKey).hitTestable(), findsNothing);
      tester.view.viewInsets = const FakeViewPadding(bottom: 135);
      await tester.pump(const Duration(milliseconds: 70));
      expect(tester.getRect(list).bottom, closeTo(bottom, 0.5));
      tester.view.viewInsets = const FakeViewPadding(bottom: 285);
      await tester.pump(const Duration(milliseconds: 70));
      expect(tester.getRect(list).bottom, closeTo(bottom, 0.5));
      expect(listOffset(tester), closeTo(reading, 0.5));
      expect(find.text('还在写的草稿'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'draft chips retract beside neighbors and send starts before the strip settles',
    (tester) async {
      await pumpChat(
        tester,
        clipboard: _ClipboardFiles([
          PickedMedia(
            bytes: chat.pngBytes,
            filename: 'photo.png',
            mimeType: 'image/png',
          ),
          PickedMedia(
            bytes: Uint8List.fromList([65]),
            filename: 'note.txt',
            mimeType: 'text/plain',
          ),
        ]),
      );
      final list = find.byKey(ChatPage.listKey);
      await tester.drag(list, const Offset(0, 460));
      await tester.pumpAndSettle();
      final reading = listOffset(tester);
      final composer = find.byType(ChatComposer);
      final originalHeight = tester.getSize(composer).height;
      await tester.tap(find.byKey(ChatComposer.inputKey));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump(AppMotion.micro ~/ 2);
      expect(
        tester.getSize(composer).height,
        inExclusiveRange(originalHeight, originalHeight + 64),
      );
      await tester.pump(AppMotion.micro ~/ 2);
      expect(tester.getSize(composer).height, originalHeight + 64);
      expect(listOffset(tester), closeTo(reading, 0.5));

      final note = find.text('note.txt');
      final before = tester.getTopLeft(note).dx;
      final remove = find.descendant(
        of: composer,
        matching: find.byIcon(Icons.close),
      );
      expect(remove, findsNWidgets(2));
      await tester.tap(remove.first);
      await tester.pump();
      await tester.pump(AppMotion.micro ~/ 2);
      final intermediate = tester.getTopLeft(note).dx;
      expect(intermediate, lessThan(before));
      await tester.pump(AppMotion.micro ~/ 2);
      expect(tester.getTopLeft(note).dx, lessThan(intermediate));
      expect(remove, findsOneWidget);
      expect(listOffset(tester), closeTo(reading, 0.5));

      final gate = Completer<void>();
      chat.sendGate = gate;
      await tester.tap(find.byKey(ChatComposer.sendKey));
      await tester.pump();
      expect(chat.sendCalls, 1);
      expect(tester.getSize(composer).height, originalHeight + 64);
      await tester.pump(AppMotion.micro ~/ 2);
      expect(
        tester.getSize(composer).height,
        inExclusiveRange(originalHeight, originalHeight + 64),
      );
      gate.complete();
      await tester.pump(AppMotion.micro);
      expect(tester.getSize(composer).height, originalHeight);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('manual refresh preserves a reader parked in history', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);
    final Finder list = find.byKey(ChatPage.listKey);
    await tester.drag(list, const Offset(0, 480));
    await tester.pumpAndSettle();
    final double readingOffset = listOffset(tester);
    final double maximum = tester
        .widget<ListView>(list)
        .controller!
        .position
        .maxScrollExtent;
    expect(maximum - readingOffset, greaterThan(96));

    await tester.tap(find.byKey(ChatPage.refreshKey));
    await tester.pumpAndSettle();
    expect(listOffset(tester), closeTo(readingOffset, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('text zoom keeps the latest message above the composer', (
    WidgetTester tester,
  ) async {
    final scale = ValueNotifier(1.0);
    addTearDown(scale.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        builder: (context, child) => ValueListenableBuilder(
          valueListenable: scale,
          child: child,
          builder: (context, value, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(value)),
            child: child!,
          ),
        ),
        home: ChatPage(peer: _bob, chat: chat, profile: FakeProfileGateway()),
      ),
    );
    await tester.pumpAndSettle();
    final ScrollPosition position = tester
        .widget<ListView>(find.byKey(ChatPage.listKey))
        .controller!
        .position;
    expect(position.pixels, closeTo(position.maxScrollExtent, 0.5));
    scale.value = 1.3;
    await tester.pumpAndSettle();
    expect(position.pixels, closeTo(position.maxScrollExtent, 0.5));
    final latest = find.ancestor(
      of: find.text('消息 $_historyLength'),
      matching: find.byType(BubbleText),
    );
    expect(latest.hitTestable(), findsOneWidget);
    // The center of "消息 42" is the space, which opens message actions.
    await tester.longPressAt(
      tester.getRect(latest).centerLeft + const Offset(8, 0),
    );
    await tester.pumpAndSettle();
    expect(find.text('复制所选').hitTestable(), findsOneWidget);
    expect(position.pixels, closeTo(position.maxScrollExtent, 0.5));
  });

  testWidgets('new messages in history show a counted pill instead of moving '
      'the list, and the pill returns to the latest', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);
    await tester.drag(find.byKey(ChatPage.listKey), const Offset(0, 420));
    await tester.pumpAndSettle();
    final double reading = listOffset(tester);
    expect(reading, greaterThan(0));
    expect(
      reading,
      lessThan(
        tester
            .widget<ListView>(find.byKey(ChatPage.listKey))
            .controller!
            .position
            .maxScrollExtent,
      ),
    );

    chat.conversations[_bob.account]!.add(
      _text(_historyLength + 1, sender: _bob.account, text: '刚来的新消息'),
    );
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();

    expect(find.byKey(ChatPage.newMessagesKey), findsOneWidget);
    expect(find.text('1 条新消息'), findsOneWidget);
    expect(listOffset(tester), closeTo(reading, 0.5));

    await tester.tap(find.byKey(ChatPage.newMessagesKey));
    await tester.pumpAndSettle();
    final ListView list = tester.widget<ListView>(find.byKey(ChatPage.listKey));
    expect(
      list.controller!.offset,
      closeTo(list.controller!.position.maxScrollExtent, 1),
    );
    expect(find.byKey(ChatPage.newMessagesKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a new message while the keyboard is open in history does not '
      'pin the list back to the end', (WidgetTester tester) async {
    await pumpChat(tester);
    await tester.drag(find.byKey(ChatPage.listKey), const Offset(0, 420));
    await tester.pumpAndSettle();
    final double reading = listOffset(tester);
    expect(reading, greaterThan(0));

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(listOffset(tester), closeTo(reading, 0.5));

    chat.conversations[_bob.account]!.add(
      _text(_historyLength + 1, sender: _bob.account, text: '键盘打开时到达'),
    );
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(listOffset(tester), closeTo(reading, 0.5));
    expect(find.byKey(ChatPage.newMessagesKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('only the first bubble of a same-sender run shows the avatar', (
    WidgetTester tester,
  ) async {
    final DateTime base = DateTime.now().toUtc();
    chat.conversations[_bob.account] = <ChatMessage>[
      ChatMessage(
        id: 'm1',
        position: 1,
        senderAccount: _bob.account,
        targetAccount: _self.account,
        createdAt: base.subtract(const Duration(minutes: 5)),
        kind: ChatMessageKind.body,
        parts: const <MessagePart>[TextPart('bob 第一条')],
      ),
      ChatMessage(
        id: 'm2',
        position: 2,
        senderAccount: _bob.account,
        targetAccount: _self.account,
        createdAt: base.subtract(const Duration(minutes: 4)),
        kind: ChatMessageKind.body,
        parts: const <MessagePart>[TextPart('bob 第二条')],
      ),
      ChatMessage(
        id: 'm3',
        position: 3,
        senderAccount: _self.account,
        targetAccount: _bob.account,
        createdAt: base.subtract(const Duration(minutes: 3)),
        kind: ChatMessageKind.body,
        parts: const <MessagePart>[TextPart('alice 回复')],
      ),
    ];
    await pumpChat(tester);
    final List<MessageBubble> bubbles = tester
        .widgetList<MessageBubble>(find.byType(MessageBubble))
        .toList();
    expect(bubbles.length, 3);
    expect(bubbles[0].showAvatar, isTrue, reason: 'run head shows the avatar');
    expect(bubbles[1].showAvatar, isFalse, reason: 'same sender stays grouped');
    expect(
      bubbles[2].showAvatar,
      isTrue,
      reason: 'a different sender is a new group',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('new-message entrance is the 160ms starting point', (
    WidgetTester tester,
  ) async {
    const MessageEntrance entrance = MessageEntrance(
      animate: true,
      child: SizedBox(),
    );
    expect(entrance.duration, const Duration(milliseconds: 160));
  });

  testWidgets('typing plain text does not grow the composer', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);
    final double before = tester.getRect(find.byType(ChatComposer)).height;
    await tester.enterText(find.byKey(ChatComposer.inputKey), '半句草稿');
    await tester.pump();
    expect(
      tester.getRect(find.byType(ChatComposer)).height,
      closeTo(before, 0.1),
      reason: 'the staged strip is for parts/attachments, not the text field',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('send button is emphasised only when something is sendable', (
    WidgetTester tester,
  ) async {
    await pumpChat(tester);
    Color sendColor() => tester
        .widget<Material>(
          find.descendant(
            of: find.byKey(ChatComposer.sendKey),
            matching: find.byType(Material),
          ),
        )
        .color!;
    expect(sendColor(), AppColors.surface);
    await tester.enterText(find.byKey(ChatComposer.inputKey), '可发送');
    await tester.pump();
    expect(sendColor(), AppColors.accentDeep);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'video tile is picture-first, actions live in the message menu, and the '
    'viewer keeps the original reading position',
    (WidgetTester tester) async {
      chat.conversations[_bob.account] = <ChatMessage>[
        for (int position = 1; position <= 12; position += 1)
          _text(position, sender: _bob.account),
        ChatMessage(
          id: 'video',
          position: 13,
          senderAccount: _bob.account,
          targetAccount: _self.account,
          createdAt: DateTime.now().toUtc(),
          kind: ChatMessageKind.attachment,
          attachment: const Attachment(
            mediaId: 'video1',
            kind: AttachmentKind.video,
            filename: 'clip.mp4',
            mimeType: 'video/mp4',
            byteSize: 4096,
            coverMediaId: 'cover1',
          ),
        ),
      ];
      await pumpChat(tester);
      final Finder tile = find.byKey(
        const ValueKey<String>('chat-media-video1'),
      );
      expect(tile, findsOneWidget);
      expect(find.text('clip.mp4'), findsOneWidget);
      expect(find.text('下载'), findsNothing);
      expect(find.text('播放'), findsNothing);
      expect(find.text('另存为'), findsNothing);
      expect(find.byType(VideoPlayer), findsNothing, reason: 'no autoplay');

      await tester.longPress(tile);
      await tester.pumpAndSettle();
      expect(find.text('下载'), findsOneWidget);
      expect(find.text('播放'), findsOneWidget);
      expect(find.text('另存为'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      final double reading = listOffset(tester);

      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.byType(MediaViewer), findsOneWidget);
      // The viewer is the existing one, opened on the tapped video page.
      expect(find.byKey(MediaViewer.keys.pages), findsOneWidget);

      await tester.tap(find.byKey(MediaViewer.closeKey));
      await tester.pumpAndSettle();
      expect(listOffset(tester), closeTo(reading, 0.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'reduced motion opens and closes media without an origin flight',
    (WidgetTester tester) async {
      chat.conversations[_bob.account] = [
        ChatMessage(
          id: 'direct-image',
          position: 1,
          senderAccount: _bob.account,
          targetAccount: _self.account,
          createdAt: DateTime.utc(2026),
          kind: ChatMessageKind.body,
          parts: const [ImagePart('img-1')],
        ),
      ];
      await pumpChat(tester, reducedMotion: true);
      final Finder tile = find.byKey(
        const ValueKey<String>('chat-media-img-1'),
      );
      final double offset = listOffset(tester);
      await tester.tap(tile);
      await tester.pump();
      expect(find.byType(MediaViewer), findsOneWidget);
      expect(find.byKey(const Key('photo-hero-flight')), findsNothing);
      await tester.tap(find.byKey(MediaViewer.closeKey));
      await tester.pump();
      expect(find.byType(MediaViewer), findsNothing);
      expect(listOffset(tester), offset);
    },
  );

  testWidgets('image tap expands from the tile and returns to its message', (
    WidgetTester tester,
  ) async {
    chat.conversations[_bob.account] = <ChatMessage>[
      ChatMessage(
        id: 'img',
        position: 1,
        senderAccount: _bob.account,
        targetAccount: _self.account,
        createdAt: DateTime.now().toUtc(),
        kind: ChatMessageKind.body,
        parts: const <MessagePart>[TextPart('看图'), ImagePart('img-1')],
      ),
    ];
    await pumpChat(tester);
    await tester.tap(find.byKey(const ValueKey<String>('chat-media-img-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    // The origin frame is on screen while the viewer is still fading in.
    expect(find.byKey(const Key('photo-hero-flight')), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byType(MediaViewer), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byKey(const Key('photo-hero-flight')), findsOneWidget);
    await tester.pump(AppMotion.sharedMediaExit);
    await tester.pump();
    expect(find.byType(MediaViewer), findsNothing);
    expect(find.text('看图'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'one image sent in two messages renders twice and each tile is its own '
    'transition origin',
    (WidgetTester tester) async {
      // QA counterexample: accepted messages with distinct ids may reference
      // the same media id. Keying the thumbnail anchor by media alone put two
      // live RepaintBoundaries on one GlobalKey and crashed the transcript.
      final DateTime now = DateTime.now().toUtc();
      chat.conversations[_bob.account] = <ChatMessage>[
        for (int position = 1; position <= 2; position += 1)
          ChatMessage(
            id: 'img-$position',
            position: position,
            senderAccount: _bob.account,
            targetAccount: _self.account,
            createdAt: now.add(Duration(seconds: position)),
            kind: ChatMessageKind.body,
            parts: const <MessagePart>[ImagePart('img-1')],
          ),
      ];
      await pumpChat(tester);
      final Finder tiles = find.byKey(
        const ValueKey<String>('chat-media-img-1'),
      );
      expect(tiles, findsNWidgets(2));
      expect(tester.takeException(), isNull);

      // Both tiles share a media ID but own distinct rendered origins.
      Future<Rect> openFrom(int index) async {
        await tester.tap(tiles.at(index));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        final overlay = find.byKey(const Key('photo-hero-flight'));
        expect(overlay, findsOneWidget);
        final Rect origin = tester.getRect(overlay);
        await tester.pumpAndSettle();
        expect(find.byType(MediaViewer), findsOneWidget);
        await tester.tap(find.byKey(MediaViewer.closeKey));
        await tester.pumpAndSettle();
        expect(find.byType(MediaViewer), findsNothing);
        return origin;
      }

      for (final int index in <int>[1, 0]) {
        final Rect tile = tester.getRect(tiles.at(index));
        final Rect origin = await openFrom(index);
        expect(
          origin.center.dy,
          closeTo(tile.center.dy, 6),
          reason: 'the transition starts from tile $index, not its twin',
        );
        expect(origin.width, closeTo(tile.width, 6));
        expect(tester.takeException(), isNull);
      }
    },
  );
}
