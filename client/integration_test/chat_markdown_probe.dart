import 'dart:io';
import 'dart:ui' as ui;

import 'package:bb_client/app.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/group_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/chat_reply_helpers.dart';
import 'package:bb_client/ui/chat/clipboard_paste.dart';
import 'package:bb_client/ui/chat/markdown_focus_editor.dart';
import 'package:bb_client/ui/chat/media_viewer.dart';
import 'package:bb_client/ui/chat/media_actions.dart';
import 'package:bb_client/ui/chat/mention_widgets.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/fake_profile_gateway.dart';

const markdownProbeUrl = String.fromEnvironment('BB_MARKDOWN_TEST_API');
const _evidenceDir = String.fromEnvironment('BB_MARKDOWN_EVIDENCE_DIR');
const _table =
    '| 序号 | 内容 | 说明 |\n| --- | --- | --- |\n'
    '| 1 | 真实换行 | 不按屏宽折行 |\n| 2 | 空行压缩 | 编辑时可展开 |';
const _code = '```text\n代码块里的空行保持：\n\n第 7 行仍然保留\n```';
const _formula =
    r'$$'
    '\na^2 + b^2 = c^2\n'
    r'$$';
const _longLine = '这是一条很长的逻辑行，窗口变窄也只会折行，不会变成两个块；光标在这一行时才显示源码。';

Future<void> runMarkdownProbe(WidgetTester tester) async {
  final origin = Uri.parse(markdownProbeUrl);
  expect(origin.host, '127.0.0.1');
  final cache = await Directory.systemTemp.createTemp('bb-markdown-ui-');
  addTearDown(() => cache.delete(recursive: true));
  final auth = AuthApiClient(baseUri: origin);
  final api = ChatApiClient(baseUri: origin);

  Future<ChatService> account(String name) async {
    final session = AuthSession();
    final service = AuthService(api: auth, session: session);
    final user = await service.register(username: name, password: 'Abc123');
    await service.login(account: user.account, password: 'Abc123');
    final chat = ChatService(
      api: api,
      session: session,
      ledger: ChatLedger.atPath('${cache.path}/${user.account}.json'),
      cacheRoot: Directory('${cache.path}/${user.account}-cache'),
      webSocketHints: false,
    );
    addTearDown(chat.dispose);
    return chat;
  }

  final sender = await account('看展搭子');
  final recipient = await account('白露同学');
  ChatUser peer(ChatService chat) => ChatUser(
    account: chat.selfAccount,
    username: chat.session.user!.username,
    avatarUrl: '',
    avatarVersion: '',
    presence: Presence.online,
  );
  final png = File('test/fixtures/media/horizon.png').readAsBytesSync();
  final images = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => images.close(force: true));
  var requests = 0;
  String? unexpectedAuthorization;
  var originAvailable = true;
  images.listen((request) async {
    unexpectedAuthorization ??= request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    requests++;
    if (!originAvailable) {
      request.response.statusCode = 410;
      await request.response.close();
      return;
    }
    request.response.headers.contentType = ContentType('image', 'png');
    request.response.add(png);
    await request.response.close();
  });
  final external = '![展厅现场](http://127.0.0.1:${images.port}/hall.png)';
  const diagram = '```mermaid\nflowchart LR\nA[开始] --> B[展馆]\n```';
  const damaged = '```mermaid\n!! broken\n```';
  final quoted = await api.sendMessage(
    token: recipient.session.tokenForRequest!,
    targetAccount: sender.selfAccount,
    clientNonce: 'legacy-ui-probe',
    content: const [TextPart('周四的票我取好了，两张。')],
  );

  final captureKey = GlobalKey();
  Future<void> capture(String name) async {
    if (_evidenceDir.isEmpty) return;
    final boundary =
        captureKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final photo = await boundary.toImage();
    final data = await photo.toByteData(format: ui.ImageByteFormat.png);
    photo.dispose();
    await File('$_evidenceDir/$name.png')
        .writeAsBytes(data!.buffer.asUint8List());
  }

  Future<void> open(ChatService mine, ChatService other) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        builder: (context, child) =>
            RepaintBoundary(key: captureKey, child: child!),
        home: ChatPage(
          peer: peer(other),
          chat: mine,
          profile: FakeProfileGateway(),
          clipboard: _MarkdownProbeClipboard([
            PickedMedia(
              bytes: png,
              filename: '展馆入口.png',
              mimeType: 'image/png',
            ),
            PickedMedia(
              bytes: Uint8List.fromList('%PDF-1.4\n%%EOF'.codeUnits),
              filename: '看展动线.pdf',
              mimeType: 'application/pdf',
            ),
          ]),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await open(sender, recipient);
  expect(
    find.text(quoted.parts.whereType<TextPart>().single.text),
    findsOneWidget,
  );

  final anchor = find.text('周四的票我取好了，两张。');
  Future<void> swipe(
    Finder target, {
    int steps = 5,
    double distance = 120,
  }) async {
    final point =
        tester.getCenter(target) +
        Offset(tester.getSize(target).width * 0.18, 0);
    final drag = await tester.startGesture(
      point,
      kind: PointerDeviceKind.touch,
    );
    for (var i = 0; i < steps; i++) {
      await drag.moveBy(Offset(-distance / steps, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await drag.up();
    await tester.pumpAndSettle();
  }

  await swipe(anchor);
  expect(find.byKey(ChatComposer.replyBarKey), findsOneWidget);

  final compact = find.byKey(ChatComposer.inputKey);
  TextEditingController controller(Finder field) =>
      tester.widget<TextField>(field).controller!;
  await tester.enterText(compact, '入口照片');
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
  expect(find.byType(Image), findsWidgets);
  expect(find.text('看展动线.pdf'), findsOneWidget);

  final draft =
      '## 周末看展 · 行块样例\n$_longLine\n\n上面留了三个空行。\n\n\n\n'
      '表格整块源码：光标点进表格，整块变源码。\n\n$_table\n\n$_code\n\n$_formula\n\n'
      '$diagram\n\n$damaged\n\n$external\n\n'
      '```dart\nfinal value = "${'wide code ' * 35}";\n```\n\n'
      '| 短表 |\n| --- |\n| 好 |';
  await tester.enterText(compact, draft);
  final originalCaret = draft.indexOf(_longLine) + 6;
  final projected = find.byType(MarkdownFocusEditor);
  final sharedDraft = projected.evaluate().isEmpty
      ? controller(compact)
      : tester.widget<MarkdownFocusEditor>(projected).draft;
  sharedDraft.selection = TextSelection.collapsed(offset: originalCaret);
  await tester.pump();
  await tester.tap(find.byKey(ChatComposer.expandKey));
  await tester.pumpAndSettle();
  final source = find.byKey(MarkdownFocusEditor.inputKey);
  expect(controller(source).text, _longLine);
  expect(controller(source).selection.extentOffset, 6);
  expect(find.byKey(ChatComposer.replyBarKey), findsOneWidget);
  expect(find.text('看展动线.pdf'), findsOneWidget);
  expect(find.text('3 个空行'), findsOneWidget);
  await capture('flutter-1440-editor');

  await tester.tap(find.byKey(ChatComposer.contextKey));
  await tester.pumpAndSettle();
  expect(find.textContaining('周四的票我取好了，两张。'), findsWidgets);
  await tester.tap(find.byKey(ChatComposer.contextKey));
  await tester.pumpAndSettle();
  tester.view.physicalSize = const Size(390, 844);
  await tester.pumpAndSettle();
  expect(controller(source).selection.extentOffset, 6);
  await capture('flutter-390-editor');

  final tableCell = find.text('真实换行').first;
  await tester.ensureVisible(tableCell);
  await tester.tap(tableCell);
  await tester.pumpAndSettle();
  expect(controller(source).text, _table);
  final code = find.textContaining('代码块里的空行保持：').first;
  await tester.ensureVisible(code);
  await tester.tap(code);
  await tester.pumpAndSettle();
  expect(controller(source).text, _code);
  await tester.tap(find.byKey(ChatComposer.collapseKey));
  await tester.pumpAndSettle();
  expect(sharedDraft.text, draft);
  final codeCaret = sharedDraft.selection;
  await tester.tap(find.byKey(ChatComposer.expandKey));
  await tester.pumpAndSettle();
  expect(controller(source).text, _code);
  expect(
    controller(source).selection.extentOffset,
    codeCaret.extentOffset - draft.indexOf(_code),
  );

  await tester.tap(source);
  controller(source).selection = const TextSelection.collapsed(offset: 12);
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await tester.pumpAndSettle();
  expect(find.byKey(ChatComposer.collapseKey), findsOneWidget);
  expect(
    (await recipient.loadConversation(peerAccount: sender.selfAccount)).items,
    hasLength(1),
  );
  await tester.tap(find.byKey(ChatComposer.sendKey));
  await tester.pumpAndSettle();
  expect(find.byKey(ChatComposer.collapseKey), findsNothing);

  final history = (await recipient.loadConversation(
    peerAccount: sender.selfAccount,
  )).items;
  expect(
    history.where((message) => message.attachment?.filename == '看展动线.pdf'),
    hasLength(1),
  );
  final received = history.singleWhere(
    (message) => message.bodyFormat == 'markdown',
  );
  expect(received.bodyFormat, 'markdown');
  expect(received.replyTo?.messageId, quoted.id);
  final pictures = received.parts.whereType<ImagePart>().toList();
  expect(pictures.map((part) => part.markdownSource), [
    null,
    diagram,
    external,
  ]);
  expect(copyableMessageBodyText(received), contains(damaged));
  expect(copyableMessageBodyText(received), contains(diagram));
  expect(requests, 1);
  expect(unexpectedAuthorization, isNull);
  originAvailable = false;

  await open(recipient, sender);
  expect(requests, 1);
  expect(find.text('周末看展 · 行块样例'), findsWidgets);
  final lastPhoto = find.byKey(
    ValueKey<String>('chat-media-${pictures.last.mediaId}'),
  );
  await tester.ensureVisible(lastPhoto);
  await tester.tap(lastPhoto);
  await tester.pumpAndSettle();
  expect(find.byType(MediaViewer), findsOneWidget);
  expect(find.text('第 3 / 共 3'), findsOneWidget);
  await tester.tap(find.byKey(MediaViewer.closeKey));
  await tester.pumpAndSettle();

  final horiz = find.byKey(const ValueKey('chat-markdown-horizontal'));
  ScrollPosition position(Finder widget) => tester
      .state<ScrollableState>(
        find.descendant(of: widget, matching: find.byType(Scrollable)),
      )
      .position;
  final wide = horiz
      .evaluate()
      .map((e) => find.byElementPredicate((test) => test == e))
      .firstWhere((f) => position(f).maxScrollExtent > 150);
  await tester.ensureVisible(wide);
  final widePosition = position(wide);
  widePosition.jumpTo(widePosition.maxScrollExtent - 25);
  await tester.pump();
  await swipe(wide);
  expect(widePosition.pixels, widePosition.maxScrollExtent);
  expect(find.byKey(ChatComposer.replyBarKey), findsNothing);
  await swipe(wide);
  expect(find.byKey(ChatComposer.replyBarKey), findsOneWidget);
  await tester.tap(find.byKey(ChatComposer.replyCancelKey));
  await tester.pumpAndSettle();
  final short = horiz
      .evaluate()
      .map((e) => find.byElementPredicate((test) => test == e))
      .lastWhere(
        (f) => position(f).maxScrollExtent == 0 && tester.getSize(f).width > 65,
      );
  await tester.ensureVisible(short);
  await swipe(short, distance: 110);
  expect(find.byKey(ChatComposer.replyBarKey), findsOneWidget);
  expect(tester.takeException(), isNull);
  await capture('flutter-390-chat');

  final clipboard = <String>[];
  final binary =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  binary.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      clipboard.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(
    () => binary.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  final blockCopy = find.byTooltip('复制本块').first;
  await Scrollable.ensureVisible(tester.element(blockCopy), alignment: 0.45);
  await tester.pumpAndSettle();
  expect(blockCopy.hitTestable(), findsOneWidget);
  await tester.tap(blockCopy);
  await tester.pumpAndSettle();
  final editedCode = _code.replaceRange(12, 12, '\n');
  expect(
    clipboard.single,
    editedCode.substring(
      editedCode.indexOf('\n') + 1,
      editedCode.lastIndexOf('```'),
    ),
  );

  final copyTarget = find.text('周末看展 · 行块样例').first;
  await Scrollable.ensureVisible(tester.element(copyTarget), alignment: 0.45);
  await tester.pumpAndSettle();
  final title = tester.renderObject<RenderParagraph>(copyTarget);
  final glyph = title
      .getBoxesForSelection(const TextSelection(baseOffset: 1, extentOffset: 2))
      .first;
  final letter = title.localToGlobal(glyph.toRect().center);
  await tester.longPressAt(letter);
  await tester.pumpAndSettle();
  await tester.tap(find.text('复制所选'));
  await tester.pumpAndSettle();
  expect(clipboard.last, '末');

  final hold = await tester.startGesture(letter);
  await tester.pump(const Duration(milliseconds: 1300));
  await hold.up();
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(MessageBubble.copyActionKey));
  await tester.pumpAndSettle();
  expect(clipboard.last, copyableMessageBodyText(received));

  final created = await sender.groups.createGroup(
    operationId: 'make-markdown-group',
    name: '周末看展群',
    invitees: [recipient.selfAccount],
  );
  final notice = (await recipient.groups.listNotices(
    filter: NoticeFilter.pending,
  )).items.single;
  await recipient.groups.executeNoticeAction(
    notificationId: notice.id,
    actionId: 'accept',
  );
  Future<void> openGroup(ChatService mine) async {
    final shared = mine.sharedConversations;
    final group = (await shared.listSharedConversations()).items
        .whereType<GroupConversationItem>()
        .singleWhere((item) => item.conversation == created.conversation);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: ChatPage(
          group: group,
          chat: mine,
          profile: FakeProfileGateway(),
          groups: mine.groups,
          shared: shared,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  tester.view.physicalSize = const Size(1440, 1000);
  await openGroup(sender);
  await tester.tap(find.byKey(ChatComposer.expandKey));
  await tester.pumpAndSettle();
  const literal = '代码 `@白露同学`，请 ';
  await tester.enterText(source, '$literal@');
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(MentionMemberPickerOverlay.rowKey(recipient.selfAccount)),
  );
  await tester.pumpAndSettle();
  expect(controller(source).text, startsWith('$literal@白露同学'));
  await tester.tap(find.byKey(ChatComposer.collapseKey));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ChatComposer.expandKey));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ChatComposer.sendKey));
  await tester.pumpAndSettle();
  final groupHistory = await api.conversationHistory(
    token: recipient.session.tokenForRequest!,
    conversation: created.conversation,
  );
  final groupMessage = groupHistory.items.singleWhere(
    (message) => message.bodyFormat == 'markdown',
  );
  final mention = groupMessage.parts.whereType<MentionPart>().single;
  expect(mention.account, recipient.selfAccount);
  expect(mention.text, '@白露同学');
  expect(groupMessage.parts.whereType<TextPart>().first.text, literal);
  final mentionIndex = groupMessage.parts.indexOf(mention);
  await openGroup(recipient);
  expect(
    find.byKey(
      MessageBubble.mentionKeyFor(groupMessage.identity, mentionIndex, 0),
    ),
    findsOneWidget,
  );
  await tester.pumpWidget(const SizedBox.shrink());
}

class _MarkdownProbeClipboard implements ClipboardMediaReader {
  const _MarkdownProbeClipboard(this.files);
  final List<PickedMedia> files;

  @override
  Future<ClipboardPaste> read() async => ClipboardPaste(files: files);
}
