import 'dart:convert';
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
const _generic = 'application/octet-stream';
const _files = <(String, String, String)>[
  ('markdown', '笔记 %TEMP% & guide.md', _generic),
  ('csv', 'quarter.csv', 'text/csv'),
  ('zip', 'bundle.zip', _generic),
  ('no-extension', 'README', _generic),
  ('unsafe-name', '../nested\\report.txt', 'text/plain'),
];
const _pathProvider = MethodChannel('plugins.flutter.io/path_provider');
const _launcher = MethodChannel('bb/chat_attachment');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final bytes = Uint8List.fromList('%PDF-1.7'.codeUnits);
  late Directory cache;
  late FakeChatService chat;
  late List<File> opened;
  late List<String> mimeTypes;
  late bool launchSucceeds;

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('bb-pdf-test-');
    opened = <File>[];
    mimeTypes = <String>[];
    launchSucceeds = true;
    messenger.setMockMethodCallHandler(_pathProvider, (MethodCall call) async {
      expect(call.method, 'getApplicationCacheDirectory');
      return cache.path;
    });
    messenger.setMockMethodCallHandler(_launcher, (MethodCall call) async {
      expect(call.method, 'openAttachment');
      final file = File(call.arguments['path'] as String);
      expect(
        await file.parent.parent.resolveSymbolicLinks(),
        '${await cache.resolveSymbolicLinks()}${Platform.pathSeparator}'
        'chat-attachments',
      );
      expect(await file.readAsBytes(), chat.originalBytes);
      opened.add(file);
      mimeTypes.add(call.arguments['mimeType'] as String);
      if (!launchSucceeds) {
        throw PlatformException(code: 'no_attachment_handler');
      }
      return null;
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

  void showFile(Attachment attachment) {
    chat.conversations[_peer.account] = <ChatMessage>[
      ChatMessage(
        id: 'document-1',
        position: 1,
        senderAccount: _peer.account,
        targetAccount: _self.account,
        createdAt: DateTime.utc(2026, 11, 29),
        kind: ChatMessageKind.attachment,
        attachment: attachment,
      ),
    ];
  }

  Future<void> tapFile(WidgetTester tester, String name) async {
    await tester.runAsync(() async {
      await tester.tap(find.text(name));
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

  testWidgets('text tap fetches its original attachment', (tester) async {
    await pumpChat(tester);
    expect(chat.originalCalls, isEmpty);
    await tapFile(tester, _text.filename);
    expect(chat.originalCalls, <String>[_text.mediaId]);
    expect(opened.single.uri.pathSegments.last, _text.filename);
    expect(mimeTypes, [_text.mimeType]);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('PDF tap opens its original file and cleans expired copies', (
    WidgetTester tester,
  ) async {
    final legacy = Directory('${cache.path}/chat-pdf/pdf-expired');
    final expired = Directory('${cache.path}/chat-attachments/open-expired');
    final recent = Directory('${cache.path}/chat-attachments/open-recent');
    await tester.runAsync(() async {
      for (final copy in [legacy, expired, recent]) {
        await copy.create(recursive: true);
        final file = File('${copy.path}/attachment.pdf');
        await file.writeAsBytes(bytes);
        if (copy != recent) {
          await file.setLastModified(
            DateTime.now().subtract(const Duration(days: 2)),
          );
        }
      }
    });

    await pumpChat(tester);
    expect(chat.originalCalls, isEmpty);
    expect(find.text('另存为'), findsNWidgets(2));

    await tapFile(tester, _pdf.filename);
    expect(chat.originalCalls, <String>[_pdf.mediaId]);
    expect(opened.single.existsSync(), isTrue);
    expect(opened.single.uri.pathSegments.last, _pdf.filename);
    expect(mimeTypes, [_pdf.mimeType]);
    expect(legacy.existsSync(), isFalse);
    expect(expired.existsSync(), isFalse);
    expect(recent.existsSync(), isTrue);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('failed PDF launch shows an error and removes the staged copy', (
    WidgetTester tester,
  ) async {
    launchSucceeds = false;
    await pumpChat(tester);
    await tapFile(tester, _pdf.filename);
    expect(opened, hasLength(1));
    expect(opened.single.existsSync(), isFalse);
    expect(find.text('无法打开 PDF，请检查系统是否已安装 PDF 阅读器'), findsOneWidget);
  });

  testWidgets('a PDF with no filename extension still opens as a PDF', (
    tester,
  ) async {
    const name = 'pdf-report';
    showFile(
      Attachment(
        mediaId: _pdf.mediaId,
        kind: _pdf.kind,
        filename: name,
        mimeType: _pdf.mimeType,
        byteSize: _pdf.byteSize,
      ),
    );
    await pumpChat(tester);
    await tapFile(tester, name);
    expect(opened.single.uri.pathSegments.last, '$name.pdf');
    expect(mimeTypes, [_pdf.mimeType]);
  });

  for (final (id, name, mime) in _files) {
    testWidgets('$id opens without changing its original bytes', (
      tester,
    ) async {
      chat.originalBytes = Uint8List.fromList(utf8.encode('contents of $id'));
      showFile(
        Attachment(
          mediaId: id,
          kind: AttachmentKind.other,
          filename: name,
          mimeType: mime,
          byteSize: chat.originalBytes!.length,
        ),
      );
      await pumpChat(tester);
      expect(chat.originalCalls, isEmpty);
      await tapFile(tester, name);
      expect(chat.originalCalls, [id]);
      expect(
        opened.single.uri.pathSegments.last,
        id == 'unsafe-name' ? '.._nested_report.txt' : name,
      );
      expect(mimeTypes, [mime]);
      expect(find.byType(SnackBar), findsNothing);
    });
  }

  testWidgets('no app shows a hint and lets the user retry', (tester) async {
    launchSucceeds = false;
    await pumpChat(tester);
    await tapFile(tester, _text.filename);
    expect(opened.single.parent.existsSync(), isFalse);
    expect(find.text('无法打开附件，系统没有可处理此文件的应用'), findsOneWidget);

    launchSucceeds = true;
    await tapFile(tester, _text.filename);
    expect(chat.originalCalls, [_text.mediaId]);
    expect(opened, hasLength(2));
    expect(opened.last.existsSync(), isTrue);
  });
}
