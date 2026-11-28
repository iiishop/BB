import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';

void main() {
  testWidgets('narrow composer keeps its outline through wrapping and scroll', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const Key captureKey = Key('composer-golden');
    final FakeChatService chat = FakeChatService(
      self: const AuthUser(account: '10000001', username: 'alice'),
      users: const [],
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: RepaintBoundary(
              key: captureKey,
              child: ChatComposer(
                chat: chat,
                peerAccount: '10000002',
                onSent: (_, _) {},
              ),
            ),
          ),
        ),
      ),
    );

    final Finder input = find.byKey(ChatComposer.inputKey);
    final Finder editable = find.descendant(
      of: input,
      matching: find.byType(EditableText),
    );
    final Finder scrollable = find.descendant(
      of: editable,
      matching: find.byType(Scrollable),
    );
    final Finder attach = find.byKey(ChatComposer.attachMenuKey);
    final Finder send = find.byKey(ChatComposer.sendKey);
    final EditableTextState editor = tester.state<EditableTextState>(editable);
    final RenderEditable renderer = editor.renderEditable;
    final ScrollPosition scroll = tester
        .state<ScrollableState>(scrollable)
        .position;
    final Rect attachBounds = tester.getRect(attach);
    final Rect sendBounds = tester.getRect(send);
    expect(tester.getRect(editable).left - tester.getRect(input).left, 4);
    expect(tester.getRect(input).right - tester.getRect(editable).right, 4);

    Future<void> type(String text) async {
      await tester.enterText(input, text);
      await tester.pumpAndSettle();
      expect(editor.widget.focusNode.hasFocus, isTrue);
      expect(tester.getRect(attach), attachBounds);
      expect(tester.getRect(send), sendBounds);
    }

    void expectCaretVisible(int offset) {
      final Rect caret = renderer.getLocalRectForCaret(
        TextPosition(offset: offset),
      );
      expect(caret.top, greaterThanOrEqualTo(0));
      expect(caret.bottom, lessThanOrEqualTo(renderer.size.height));
    }

    Future<void> golden(String state) => expectLater(
      find.byKey(captureKey),
      matchesGoldenFile('goldens/chat_composer_$state.png'),
    );

    const String first = 'First line';
    const String four = '$first Second line Third line Fourth line';
    const String five = '$four\nFifth line';
    const String overflow = '$five\nSixth line\nSeventh line\nEighth line';

    await type(first);
    final double lineHeight = renderer.size.height;
    expectCaretVisible(0);
    expectCaretVisible(first.length);

    await type(four);
    expect(renderer.size.height, closeTo(lineHeight * 4, 1));
    expectCaretVisible(0);
    expectCaretVisible(four.length);
    await golden('four_lines');

    await type(five);
    final double maxHeight = renderer.size.height;
    expect(maxHeight, closeTo(lineHeight * 5, 1));
    expect(scroll.maxScrollExtent, 0);
    expectCaretVisible(0);
    expectCaretVisible(five.length);
    await golden('five_lines');

    await type(overflow);
    expect(renderer.size.height, maxHeight);
    expect(scroll.maxScrollExtent, greaterThan(0));
    expect(scroll.pixels, scroll.maxScrollExtent);
    expectCaretVisible(overflow.length);
    await golden('scrolled_end');

    await tester.drag(editable, const Offset(0, 140));
    await tester.pumpAndSettle();
    expect(scroll.pixels, 0);
    expectCaretVisible(0);
    await golden('scrolled_start');

    await type(first);
    expect(renderer.size.height, lineHeight);
    expect(scroll.pixels, 0);
    expectCaretVisible(0);
    expectCaretVisible(first.length);
    await golden('one_line');

    await tester.tap(attach);
    await tester.pumpAndSettle();
    expect(find.byKey(ChatComposer.attachSheetKey), findsOneWidget);
    await tester.tapAt(const Offset(195, 200));
    await tester.pumpAndSettle();
    expect(find.byKey(ChatComposer.attachSheetKey), findsNothing);
    expect(editor.widget.controller.text, first);

    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(chat.sentTexts, [first]);
    expect(editor.widget.controller.text, isEmpty);
  });
}
