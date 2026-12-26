import "dart:async";

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

const _source = 'A**Q7M4** [Map](https://example.invalid) `B2`!\n\nNext';
const _peer = ChatUser(
  account: '10000002',
  username: 'bob',
  avatarUrl: '',
  avatarVersion: 'v1',
  presence: Presence.online,
);
const _self = AuthUser(account: '10000001', username: 'alice');

Future<void> _pump(WidgetTester tester, {String text = _source}) async {
  final chat = FakeChatService(
    self: _self,
    users: [_peer],
    conversations: {
      _peer.account: [
        for (final (i, body) in ['Neighbor', text].indexed)
          ChatMessage(
            id: 'm$i',
            position: i + 1,
            senderAccount: _peer.account,
            targetAccount: _self.account,
            createdAt: DateTime.utc(2026, 11, 28, 12, i),
            kind: ChatMessageKind.body,
            bodyFormat: i == 1 ? 'markdown' : null,
            parts: [TextPart(body)],
          ),
      ],
    },
  );
  addTearDown(chat.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      home: ChatPage(peer: _peer, chat: chat, profile: FakeProfileGateway()),
    ),
  );
  await tester.pumpAndSettle();
}

Offset _at(
  WidgetTester tester,
  String prefix,
  int index, {
  double fraction = .25,
}) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find
        .byWidgetPredicate(
          (w) => w is RichText && w.text.toPlainText().startsWith(prefix),
        )
        .first,
  );
  final rect = paragraph
      .getBoxesForSelection(
        TextSelection(baseOffset: index, extentOffset: index + 1),
      )
      .first
      .toRect();
  return paragraph.localToGlobal(
    Offset(rect.left + rect.width * fraction, rect.center.dy),
  );
}

void main() {
  final selected = find.text('复制所选');
  final whole = find.byKey(MessageBubble.copyActionKey);
  final writes = <String>[];
  setUp(() {
    writes.clear();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        writes.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
  });

  testWidgets(
    'hold one glyph then extend across emphasis, link, code and paragraphs',
    (tester) async {
      await _pump(tester);
      final g = await tester.startGesture(_at(tester, 'AQ', 1));
      await tester.pump(const Duration(milliseconds: 499));
      expect(find.textContaining('松开选字'), findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.textContaining('松开选字'), findsOneWidget);
      expect(whole, findsNothing);
      await g.moveTo(_at(tester, 'Next', 2));
      await tester.pump(const Duration(milliseconds: 800));
      expect(whole, findsNothing);
      expect(selected, findsNothing);
      await g.up();
      await tester.pumpAndSettle();
      await tester.tap(selected);
      await tester.pumpAndSettle();
      expect(writes, ['Q7M4 Map B2!\n\nNe']);
    },
  );
  testWidgets(
    '1200 ms from down opens actions, release does nothing, mask restores one letter',
    (tester) async {
      await _pump(tester);
      final g = await tester.startGesture(_at(tester, 'AQ', 2));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 699));
      expect(whole, findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pumpAndSettle();
      expect(whole, findsOneWidget);
      expect(selected, findsNothing);
      await g.up();
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(whole, findsNothing);
      await tester.tap(selected);
      await tester.pumpAndSettle();
      expect(writes, ['7']);
    },
  );

  testWidgets(
    'blank space opens full source copy directly and outside clears a plain selection',
    (tester) async {
      await _pump(tester);
      await tester.longPressAt(tester.getCenter(find.text('Neighbor')));
      await tester.pumpAndSettle();
      expect(selected, findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(selected, findsNothing);
      final blank = _at(tester, 'AQ', 0) - const Offset(9, 0);
      await tester.longPressAt(blank);
      await tester.pumpAndSettle();
      expect(selected, findsNothing);
      await tester.tap(whole);
      await tester.pumpAndSettle();
      expect(writes, [_source]);
    },
  );

  testWidgets(
    'mouse drag, right click, escape and Ctrl+C keep only the selected range',
    (tester) async {
      await _pump(tester);
      final p = _at(tester, 'AQ', 1);
      final g = await tester.startGesture(p, kind: PointerDeviceKind.mouse);
      await g.moveTo(_at(tester, 'AQ', 5));
      await g.up();
      await tester.pumpAndSettle();
      expect(selected, findsOneWidget);
      expect(find.bySemanticsLabel('调整终点'), findsNothing);
      await tester.tapAt(
        p,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(whole, findsOneWidget);
      expect(selected, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(selected, findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(writes, ['Q7M4']);
    },
  );

  testWidgets('handle extends selection, Cmd+A stays in the message', (
    tester,
  ) async {
    await _pump(tester);
    await tester.longPressAt(_at(tester, 'AQ', 1));
    await tester.pumpAndSettle();
    final handle = find.bySemanticsLabel('调整终点');
    await tester.drag(handle, _at(tester, 'AQ', 5) - _at(tester, 'AQ', 2));
    await tester.pumpAndSettle();
    await tester.tap(selected);
    await tester.pumpAndSettle();
    expect(writes, ['Q7M4']);
    await tester.longPressAt(_at(tester, 'Map', 1));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(writes.last, 'AQ7M4 Map B2!\n\nNext');
  });

  testWidgets('edge drag scrolls a long bubble while manual scroll clears', (
    tester,
  ) async {
    await _pump(tester, text: List.generate(80, (i) => 'line $i').join('\n'));
    final scroll = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(ChatPage.listKey),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    final rect = tester.getRect(find.byWidget(scroll.widget));
    final p = _at(tester, 'line 0', 1);
    final before = scroll.position.pixels;
    final lineHeight = _at(tester, 'line 0', 8).dy - p.dy;
    final line = ((rect.center.dy - p.dy) / lineHeight).round();
    final g = await tester.startGesture(p.translate(0, line * lineHeight));
    await tester.pump(const Duration(milliseconds: 520));
    expect(find.textContaining('松开选字'), findsOneWidget);
    final down = p.dy >= rect.top;
    await g.moveTo(Offset(p.dx, down ? rect.bottom - 2 : rect.top + 2));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(scroll.position.pixels, isNot(before));
    await g.up();
    await tester.pumpAndSettle();
    expect(selected, findsOneWidget);
    await tester.dragFrom(rect.center, Offset(0, down ? 60 : -60));
    await tester.pumpAndSettle();
    expect(selected, findsNothing);
  });
  testWidgets(
    'link tap launches once, hold selects its displayed letter, cancel drops timers',
    (tester) async {
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      final launches = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        launches.add(call.arguments['url'] as String);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await _pump(tester);
      final point = _at(tester, 'Map', 1);
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(launches, ['https://example.invalid']);
      final canceled = await tester.startGesture(point);
      await tester.pump(const Duration(milliseconds: 550));
      await canceled.cancel();
      await tester.pump(const Duration(seconds: 1));
      expect(whole, findsNothing);
      expect(selected, findsNothing);
      await tester.longPressAt(point);
      await tester.pumpAndSettle();
      await tester.tap(selected);
      await tester.pumpAndSettle();
      expect(writes, ['a']);
      expect(launches, hasLength(1));
    },
  );

  testWidgets(
    'failed clipboard keeps selection, in-flight taps write only once',
    (tester) async {
      final pending = Completer<void>();
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          writes.add(call.arguments['text'] as String);
          if (writes.length == 1) throw PlatformException(code: 'unavailable');
          await pending.future;
        }
        return null;
      });
      await _pump(tester);
      await tester.longPressAt(_at(tester, 'AQ', 1));
      await tester.pumpAndSettle();
      await tester.tap(selected);
      await tester.pumpAndSettle();
      expect(selected, findsOneWidget);
      await tester.tap(selected);
      await tester.tap(selected);
      expect(writes, ['Q', 'Q']);
      await tester.longPressAt(_at(tester, 'Map', 1));
      await tester.pumpAndSettle();
      expect(selected, findsOneWidget);
      pending.complete();
      await tester.pumpAndSettle();
      expect(selected, findsOneWidget);
      await tester.tap(selected);
      await tester.pumpAndSettle();
      expect(writes, ['Q', 'Q', 'a']);
    },
  );

  testWidgets(
    'selection handles do not split combining marks and survive a resize',
    (tester) async {
      await _pump(tester, text: 'Xe\u0301yz');
      final p = tester.renderObject<RenderParagraph>(
        find.byWidgetPredicate(
          (w) => w is RichText && w.text.toPlainText().startsWith('Xe'),
        ),
      );
      final rect = p
          .getBoxesForSelection(
            const TextSelection(baseOffset: 1, extentOffset: 3),
          )
          .first
          .toRect();
      await tester.longPressAt(p.localToGlobal(rect.center));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpAndSettle();
      await tester.tap(selected);
      await tester.pumpAndSettle();
      expect(writes, ['e\u0301']);
    },
  );
  testWidgets(
    'plain mouse selection stops at the message boundary even over the next bubble',
    (tester) async {
      await _pump(tester);
      final body = tester.getRect(find.text('Neighbor'));
      final g = await tester.startGesture(
        Offset(body.left + 1, body.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await g.moveTo(_at(tester, 'Next', 2));
      await g.up();
      await tester.pumpAndSettle();
      await tester.tap(selected);
      await tester.pumpAndSettle();
      expect(writes, ['Neighbor']);
    },
  );
}
