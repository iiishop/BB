import 'dart:io';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

const _self = AuthUser(account: '10000001', username: 'alice');
const _peer = ChatUser(
  account: '10000002',
  username: 'bob',
  avatarUrl: '',
  avatarVersion: '',
  presence: Presence.online,
);
const _pdf = Attachment(
  mediaId: 'pdf-1',
  kind: AttachmentKind.document,
  filename: 'notes.PDF',
  mimeType: 'application/pdf',
  byteSize: 8,
);
const _text = Attachment(
  mediaId: 'text-1',
  kind: AttachmentKind.document,
  filename: 'notes.txt',
  mimeType: 'text/plain',
  byteSize: 8,
);
const _pathProvider = MethodChannel('plugins.flutter.io/path_provider');
const _launcher = MethodChannel('plugins.flutter.io/url_launcher');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final bytes = Uint8List.fromList('%PDF-1.7'.codeUnits);
  late Directory cache;
  late FakeChatService chat;
  late List<File> opened;
  late bool launchSucceeds;

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('bb-pdf-test-');
    opened = <File>[];
    launchSucceeds = true;
    messenger.setMockMethodCallHandler(_pathProvider, (MethodCall call) async {
      expect(call.method, 'getApplicationCacheDirectory');
      return cache.path;
    });
    messenger.setMockMethodCallHandler(_launcher, (MethodCall call) async {
      expect(call.method, 'launch');
      final file = File.fromUri(Uri.parse(call.arguments['url'] as String));
      expect(file.path, endsWith('.pdf'));
      expect(await file.readAsBytes(), bytes);
      opened.add(file);
      return launchSucceeds;
    });
    chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[_peer],
      conversations: <String, List<ChatMessage>>{
        _peer.account: <ChatMessage>[
          for (final (int position, Attachment item) in [(1, _pdf), (2, _text)])
            ChatMessage(
              id: 'message-$position',
              position: position,
              senderAccount: _peer.account,
              targetAccount: _self.account,
              createdAt: DateTime.utc(2026, 11, 29, 15, position),
              kind: ChatMessageKind.attachment,
              attachment: item,
            ),
        ],
      },
    )..originalBytes = bytes;
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(_pathProvider, null);
    messenger.setMockMethodCallHandler(_launcher, null);
    await chat.dispose();
    await cache.delete(recursive: true);
  });

  Future<void> pumpChat(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ChatPage(peer: _peer, chat: chat, profile: FakeProfileGateway()),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tapPdf(WidgetTester tester) async {
    await tester.runAsync(() async {
      await tester.tap(find.text(_pdf.filename));
      await tester.pump();
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (find.text('下载中…').evaluate().isNotEmpty) {
        expect(DateTime.now().isBefore(deadline), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
  }

  testWidgets('PDF tap opens its original file and cleans expired copies', (
    WidgetTester tester,
  ) async {
    final parent = Directory('${cache.path}/chat-pdf');
    final expired = Directory('${parent.path}/pdf-expired');
    final expiredFile = File('${expired.path}/attachment.pdf');
    await tester.runAsync(() async {
      await expired.create(recursive: true);
      await expiredFile.writeAsBytes(bytes);
      await expiredFile.setLastModified(
        DateTime.now().subtract(const Duration(days: 2)),
      );
    });

    await pumpChat(tester);
    expect(chat.originalCalls, isEmpty);
    await tester.tap(find.text(_text.filename));
    await tester.pumpAndSettle();
    expect(chat.originalCalls, isEmpty);
    expect(find.text('另存为'), findsNWidgets(2));

    await tapPdf(tester);
    expect(chat.originalCalls, <String>[_pdf.mediaId]);
    expect(opened.single.existsSync(), isTrue);
    expect(expired.existsSync(), isFalse);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('failed PDF launch shows an error and removes the staged copy', (
    WidgetTester tester,
  ) async {
    launchSucceeds = false;
    await pumpChat(tester);
    await tapPdf(tester);
    expect(opened, hasLength(1));
    expect(opened.single.existsSync(), isFalse);
    expect(find.text('无法打开 PDF，请检查系统是否已安装 PDF 阅读器'), findsOneWidget);
  });
}
