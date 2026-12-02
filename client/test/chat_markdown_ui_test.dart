import 'dart:async';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/chat_markdown_syntax.dart';
import 'package:bb_client/services/mermaid_snapshot.dart';
import 'package:bb_client/ui/chat/chat_avatars.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_markdown.dart';
import 'package:bb_client/ui/chat/chat_reply_helpers.dart';
import 'package:bb_client/ui/chat/markdown_focus_editor.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mermaid_core/mermaid_core.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

const _self = AuthUser(account: '10000001', username: 'alice');
const _peer = '10000002';
const _viewport = ValueKey('chat-markdown-horizontal');

void main() {
  testWidgets('inline links, objects and formulas follow text scaling once', (
    tester,
  ) async {
    const style = TextStyle(fontSize: 16);
    final objects = MarkdownObjects('');
    final mention = objects.add(const Text('@Lin', style: style));
    final nodes = objects.parse(
      '正文 [Coast](https://example.org/) $mention '
      r'$a^2$ 正文',
    );
    final inlines = [find.text('Coast'), find.text('@Lin'), find.byType(Math)];
    final unscaledWidths = <double>[];

    for (final scale in [1.0, 1.3, 2.0]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: ChatMarkdown(nodes: nodes, style: style, objects: objects),
            ),
          ),
        ),
      );
      for (final (index, inline) in inlines.indexed) {
        final width =
            tester.getTopRight(inline).dx - tester.getTopLeft(inline).dx;
        if (scale == 1.0) {
          expect(width, greaterThan(0));
          unscaledWidths.add(width);
        }
        expect(width / unscaledWidths[index], closeTo(scale, 0.05));
      }
    }
  });

  testWidgets('scaled Markdown links wrap and open only allowed destinations', (
    tester,
  ) async {
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    final launches = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      launches.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final nodes = MarkdownObjects('').parse(
      'Meet [Coast walk along the shore](https://example.org/) here.\n\n'
      '[Map](http://example.org/map)\n\n'
      '[Script](javascript:alert)\n\n'
      '[NoHost](https:///relative)\n\n'
      '[UserInfo](https://name@example.org/)',
    );
    Future<void> show({bool editPreview = false}) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(2)),
              child: SizedBox(
                width: 240,
                child: ChatMarkdown(
                  nodes: nodes,
                  style: const TextStyle(fontSize: 16),
                  editPreview: editPreview,
                ),
              ),
            ),
          ),
        ),
      );
    }

    final coast = find.text('Coast walk along the shore');
    final map = find.text('Map');
    final semantics = tester.ensureSemantics();
    try {
      await show();
      final linkSemantics = tester.getSemantics(coast);
      expect(linkSemantics.label, contains('Coast walk along the shore'));
      expect(linkSemantics, isSemantics(isLink: true, hasTapAction: true));
    } finally {
      semantics.dispose();
    }
    expect(tester.getRect(coast).right.round(), lessThanOrEqualTo(240));
    expect(
      tester.getRect(coast).height,
      greaterThan(tester.getRect(map).height),
    );
    expect(find.byType(InkWell), findsNWidgets(2));
    for (final label in ['Script', 'NoHost', 'UserInfo']) {
      await tester.tap(find.text(label, findRichText: true));
    }
    expect(launches, isEmpty);
    await tester.tap(coast);
    await tester.tap(map);
    await tester.pump();
    expect(launches.map((call) => call.method), ['launch', 'launch']);
    expect(launches.map((call) => call.arguments['url']), [
      'https://example.org/',
      'http://example.org/map',
    ]);
    expect(launches.map((call) => call.arguments['useWebView']), [
      false,
      false,
    ]);

    await show(editPreview: true);
    expect(find.byType(InkWell), findsNothing);
    expect(
      find.textContaining('Coast walk along the shore', findRichText: true),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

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

  for (final mode in ['plain', 'compact-preview', 'fullscreen']) {
    testWidgets('Backspace joins two lines in $mode', (tester) async {
      final chat = FakeChatService(self: _self, users: const []);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: ChatComposer(
              chat: chat,
              peerAccount: _peer,
              onSent: (_, _) {},
            ),
          ),
        ),
      );
      final field = find.byKey(ChatComposer.inputKey);
      final draft = tester.widget<TextField>(field).controller!;
      final first = mode == 'compact-preview' ? '# first' : 'first';
      await tester.enterText(field, '$first\nsecond');
      await tester.pumpAndSettle();
      if (mode == 'fullscreen') {
        await tester.tap(find.byKey(ChatComposer.expandKey));
        await tester.pumpAndSettle();
      }
      final active = mode == 'fullscreen'
          ? find.byKey(MarkdownFocusEditor.inputKey)
          : field;
      await tester.tap(active);
      draft.selection = TextSelection.collapsed(offset: first.length + 1);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(active).focusNode!.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pumpAndSettle();
      expect(draft.text, '${first}second');
      expect(draft.selection, TextSelection.collapsed(offset: first.length));
      expect(chat.sendCalls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Delete at line end joins next line in focus mode', (
    tester,
  ) async {
    final draft = TextEditingController(text: '# first\n\nsecond');
    final focus = FocusNode();
    addTearDown(() {
      draft.dispose();
      focus.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: MarkdownFocusEditor(draft: draft, focusNode: focus),
        ),
      ),
    );
    await tester.tap(find.byKey(MarkdownFocusEditor.inputKey));
    draft.selection = const TextSelection.collapsed(offset: 7);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(draft.text, '# first\nsecond');
    expect(draft.selection, const TextSelection.collapsed(offset: 7));
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(draft.text, '# firstsecond');
    expect(draft.selection, const TextSelection.collapsed(offset: 7));
  });

  testWidgets(
    'Invalid Mermaid shows its local error and preserves adjacent text',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final nodes = chatMarkdown().parse(
        'Before\n\n```mermaid\n!! broken\n```\n\nAfter',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: SizedBox(
              width: 390,
              child: ChatMarkdown(
                nodes: nodes,
                style: const TextStyle(),
                editPreview: true,
              ),
            ),
          ),
        ),
      );
      final builder = tester.widget<FutureBuilder<dynamic>>(
        find.byWidgetPredicate((w) => w is FutureBuilder<dynamic>),
      );
      final result = await tester.runAsync(() async => await builder.future);
      expect(result, isNull);
      await tester.pump();
      expect(find.text('After', findRichText: true), findsOneWidget);
      expect(
        find.textContaining('!! broken', findRichText: true),
        findsOneWidget,
      );
      expect(find.byTooltip('复制本块'), findsOneWidget);
      expect(find.textContaining('语法错误', findRichText: true), findsOneWidget);
      expect(find.textContaining('准备超时', findRichText: true), findsNothing);
      await tester.tap(find.byTooltip('复制本块'));
      await tester.pump();
      expect(copied, '!! broken\n');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Timed-out Mermaid preview stays distinct from syntax error', (
    tester,
  ) async {
    final nodes = chatMarkdown().parse(
      'Before\n\n```mermaid\nflowchart LR\nA --> B\n```\n\nAfter',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: ChatMarkdown(
            nodes: nodes,
            style: const TextStyle(),
            editPreview: true,
            mermaidRenderer: (_, _) async => const MermaidSnapshotResult(
              status: MermaidSnapshotStatus.timeout,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('After', findRichText: true), findsOneWidget);
    expect(find.textContaining('A --> B', findRichText: true), findsOneWidget);
    expect(find.byTooltip('复制本块'), findsOneWidget);
    expect(find.text('Mermaid 准备超时'), findsOneWidget);
    expect(find.textContaining('预览准备超时', findRichText: true), findsOneWidget);
    expect(find.textContaining('语法错误', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final key in [LogicalKeyboardKey.backspace, LogicalKeyboardKey.delete]) {
    testWidgets('CRLF is removed as a unit by ${key.keyLabel}', (tester) async {
      final draft = TextEditingController(text: 'abc\r\ndef');
      draft.selection = TextSelection.collapsed(
        offset: key == LogicalKeyboardKey.delete ? 3 : 5,
      );
      final focus = FocusNode();
      addTearDown(() {
        draft.dispose();
        focus.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: MarkdownFocusEditor(draft: draft, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(draft.text, 'abcdef');
      expect(draft.selection.extentOffset, 3);
    });
  }

  testWidgets('Valid wide Mermaid hits size limit without a syntax error', (
    tester,
  ) async {
    final graph =
        'flowchart LR\n${List.generate(40, (i) => 'A$i').join(' --> ')}';
    final scene = const Mermaid(measurer: ApproximateTextMeasurer())
        .render(graph);
    expect(scene.size.width, greaterThan(2048));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: SizedBox(
            width: 390,
            child: ChatMarkdown(
              nodes: chatMarkdown().parse('```mermaid\n$graph\n```\n\nAfter'),
              style: const TextStyle(),
              editPreview: true,
            ),
          ),
        ),
      ),
    );
    final builder = tester.widget<FutureBuilder<dynamic>>(
      find.byWidgetPredicate((w) => w is FutureBuilder<dynamic>),
    );
    final result = await tester.runAsync(() async => await builder.future);
    expect(result, isNull);
    await tester.pump();
    expect(find.text('After', findRichText: true), findsOneWidget);
    expect(find.textContaining('A39', findRichText: true), findsOneWidget);
    expect(find.byTooltip('复制本块'), findsOneWidget);
    expect(find.text('Mermaid 超出尺寸限制'), findsOneWidget);
    expect(find.textContaining('2048', findRichText: true), findsOneWidget);
    expect(find.textContaining('语法错误', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Other Mermaid failure stays distinct from syntax error', (
    tester,
  ) async {
    final nodes = chatMarkdown().parse(
      'Before\n\n```mermaid\nflowchart LR\nA --> B\n```\n\nAfter',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: ChatMarkdown(
            nodes: nodes,
            style: const TextStyle(),
            editPreview: true,
            mermaidRenderer: (_, _) async => const MermaidSnapshotResult(
              status: MermaidSnapshotStatus.failed,
              errorMessage: '暂不支持该图表类型',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('After', findRichText: true), findsOneWidget);
    expect(find.textContaining('A --> B', findRichText: true), findsOneWidget);
    expect(find.byTooltip('复制本块'), findsOneWidget);
    expect(find.text('Mermaid 预览未完成'), findsOneWidget);
    expect(
      find.textContaining('暂不支持该图表类型', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('语法错误', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('An obsolete render result cannot replace the newer notice', (
    tester,
  ) async {
    final a = Completer<MermaidSnapshotResult>();
    final b = Completer<MermaidSnapshotResult>();
    Future<MermaidSnapshotResult> render(String code, Duration _) =>
        code.contains('old') ? a.future : b.future;
    Future<void> show(String source) => tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: ChatMarkdown(
            nodes: chatMarkdown().parse('```mermaid\n$source\n```'),
            style: const TextStyle(),
            editPreview: true,
            mermaidRenderer: render,
          ),
        ),
      ),
    );
    await show('old');
    await show('new');
    b.complete(
      const MermaidSnapshotResult(status: MermaidSnapshotStatus.timeout),
    );
    await tester.pumpAndSettle();
    expect(find.text('Mermaid 准备超时'), findsOneWidget);
    a.complete(
      const MermaidSnapshotResult(status: MermaidSnapshotStatus.syntaxError),
    );
    await tester.pumpAndSettle();
    expect(find.text('Mermaid 准备超时'), findsOneWidget);
    expect(find.textContaining('语法错误'), findsNothing);
  });
}
