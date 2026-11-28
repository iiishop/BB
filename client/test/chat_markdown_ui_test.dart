import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/ui/chat/chat_avatars.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_reply_helpers.dart';
import 'package:bb_client/ui/chat/markdown_focus_editor.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

const _self = AuthUser(account: '10000001', username: 'alice');
const _peer = '10000002';
const _viewport = ValueKey('chat-markdown-horizontal');

void main() {
  testWidgets(
    'focus mode keeps the document, logical caret and Enter as newline',
    (tester) async {
      final chat = FakeChatService(self: _self, users: const []);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposer(
                chat: chat,
                peerAccount: _peer,
                onSent: (_, _) {},
              ),
            ),
          ),
        ),
      );
      final input = find.byKey(ChatComposer.inputKey);
      final compact = tester.widget<TextField>(input).controller!;
      const table = '| 时段 | 地点 |\n| --- | --- |\n| 14:00 | 二楼 |';
      const draft = '## 计划\n很长的逻辑行不会因为窗口宽度而切成两段。\n\n\n\n$table';
      await tester.enterText(input, draft);
      compact.selection = const TextSelection.collapsed(offset: 10);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(ChatComposer.expandKey));
      await tester.pumpAndSettle();
      final source = find.byKey(MarkdownFocusEditor.inputKey);
      TextEditingController editor() =>
          tester.widget<TextField>(source).controller!;
      expect(editor().text, '很长的逻辑行不会因为窗口宽度而切成两段。');
      expect(editor().selection.extentOffset, 4);
      expect(find.text('3 个空行'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(chat.sendCalls, 0);
      expect(compact.text, draft.replaceRange(10, 10, '\n'));

      await tester.tap(find.text('14:00'));
      await tester.pumpAndSettle();
      expect(editor().text, table);
      await tester.tap(find.byKey(ChatComposer.collapseKey));
      await tester.pumpAndSettle();
      final before = compact.value;
      await tester.tap(find.byKey(ChatComposer.expandKey));
      await tester.pumpAndSettle();
      expect(editor().text, table);
      expect(compact.value, before);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Markdown blocks own a left drag only when they start with room',
    (tester) async {
      final chat = FakeChatService(self: _self, users: const []);
      final avatars = ChatAvatarController(
        profile: FakeProfileGateway(),
        accounts: [],
      );
      addTearDown(avatars.dispose);
      final message = ChatMessage(
        id: 'markdown-gesture',
        position: 1,
        senderAccount: _peer,
        targetAccount: _self.account,
        createdAt: DateTime.utc(2026),
        kind: ChatMessageKind.body,
        bodyFormat: 'markdown',
        parts: [
          TextPart(
            '```dart\nfinal row = "${'column ' * 28}";\n```\n\n'
            '| 短表 |\n| --- |\n| 好 |',
          ),
        ],
      );
      var replies = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: MessageBubble(
              message: message,
              selfAccount: _self.account,
              peerUsername: 'bob',
              chat: chat,
              avatars: avatars,
              onReply: () => replies++,
            ),
          ),
        ),
      );

      final blocks = find.byKey(_viewport);
      expect(blocks, findsNWidgets(2));
      ScrollPosition scroll(Finder block) => tester
          .state<ScrollableState>(
            find.descendant(of: block, matching: find.byType(Scrollable)),
          )
          .position;
      final wide = scroll(blocks.first);
      expect(wide.maxScrollExtent, greaterThan(200));
      expect(scroll(blocks.last).maxScrollExtent, 0);
      for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
        replies = 0;
        wide.jumpTo(wide.maxScrollExtent - 24);
        await tester.pump();
        Future<void> left(Finder block) async {
          final hold = await tester.startGesture(
            tester.getCenter(block),
            kind: kind,
          );
          for (var i = 0; i < 7; i++) {
            await hold.moveBy(const Offset(-18, 0));
            await tester.pump(const Duration(milliseconds: 16));
          }
          await hold.up();
          await tester.pumpAndSettle();
        }

        await left(blocks.first);
        expect(wide.pixels, wide.maxScrollExtent);
        expect(replies, 0);
        await left(blocks.first);
        expect(replies, 1);
        await left(blocks.last);
        expect(replies, 2);
      }
    },
  );

  testWidgets(
    'Markdown preserves structured links, code and formula semantics',
    (tester) async {
      final chat = FakeChatService(self: _self, users: const []);
      final avatars = ChatAvatarController(
        profile: FakeProfileGateway(),
        accounts: [],
      );
      addTearDown(avatars.dispose);
      final message = ChatMessage(
        id: 'markdown-semantic',
        position: 1,
        senderAccount: _peer,
        targetAccount: _self.account,
        createdAt: DateTime.utc(2026),
        kind: ChatMessageKind.body,
        bodyFormat: 'markdown',
        parts: const [
          TextPart('## **计划**\n\n- [x] 到场\n- [ ] 返程\n\n请 '),
          MentionPart('10000003', '@小林'),
          TextPart(' 看 `@小林`\n\n'),
          TextPart(
            r'$a^2$'
            '\n\n'
            r'$$'
            '\na^2\n'
            r'$$',
          ),
        ],
      );
      String? opened;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: MessageBubble(
              message: message,
              selfAccount: _self.account,
              peerUsername: 'bob',
              chat: chat,
              avatars: avatars,
              onMentionTap: (account) async => opened = account,
            ),
          ),
        ),
      );
      expect(find.text('计划'), findsOneWidget);
      expect(find.byIcon(Icons.check_box), findsOneWidget);
      expect(find.byIcon(Icons.check_box_outline_blank), findsOneWidget);
      expect(find.byType(Math), findsNWidgets(2));
      final tagged = find.byKey(
        MessageBubble.mentionKeyFor(message.identity, 1, 0),
      );
      expect(tagged, findsOneWidget);
      await tester.tap(tagged);
      await tester.pump();
      expect(opened, '10000003');
      await tester.pump(const Duration(milliseconds: 1400));
      expect(copyableMessageBodyText(message), contains('请 @小林 看 `@小林`'));
      expect(messageQuotePreview(message), startsWith('计划 到场 返程'));
    },
  );
}
