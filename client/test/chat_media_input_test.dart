import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/media_source.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/clipboard_paste.dart';
import 'package:bb_client/ui/chat/media_actions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/chat_keyboard.dart';
import 'support/fake_chat_service.dart';

const AuthUser _self = AuthUser(account: '10000001', username: 'alice');

class _FakeClipboard implements ClipboardMediaReader {
  _FakeClipboard(this.media);

  final PickedMedia? media;
  int calls = 0;

  @override
  Future<ClipboardPaste> read() async {
    calls += 1;
    final PickedMedia? single = media;
    return ClipboardPaste(
      files: single == null ? const <PickedMedia>[] : <PickedMedia>[single],
    );
  }
}

void main() {
  late Directory root;
  late Uint8List videoBytes;
  late String videoPath;
  late ResolvedMedia realCover;
  late Uint8List videoWebmBytes;
  late Uint8List audioOnlyMp4Bytes;
  late Uint8List audioOnlyWebmBytes;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('bb-media-input-');
    videoPath = '${root.path}/clip.mp4';
    final ProcessResult result = await Process.run('ffmpeg', <String>[
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=c=orange:s=64x64:d=1',
      '-pix_fmt',
      'yuv420p',
      '-movflags',
      '+faststart',
      videoPath,
    ]);
    expect(result.exitCode, 0, reason: 'ffmpeg fixture: ${result.stderr}');
    videoBytes = await File(videoPath).readAsBytes();
    final String webmPath = '${root.path}/clip.webm';
    final ProcessResult webmResult = await Process.run('ffmpeg', <String>[
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=c=teal:s=64x64:d=1',
      '-c:v',
      'libvpx',
      '-f',
      'webm',
      webmPath,
    ]);
    expect(webmResult.exitCode, 0, reason: 'ffmpeg webm: ${webmResult.stderr}');
    videoWebmBytes = await File(webmPath).readAsBytes();
    final String audioMp4Path = '${root.path}/audio-only.mp4';
    final ProcessResult audioResult = await Process.run('ffmpeg', <String>[
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=0.5',
      '-c:a',
      'aac',
      '-f',
      'mp4',
      audioMp4Path,
    ]);
    expect(
      audioResult.exitCode,
      0,
      reason: 'ffmpeg audio fixture: ${audioResult.stderr}',
    );
    audioOnlyMp4Bytes = await File(audioMp4Path).readAsBytes();
    audioOnlyWebmBytes = await File('test/fixtures/media/audio-only.webm')
        .readAsBytes();
    final ResolvedMedia? cover = await MediaActions.extractVideoCover(
      path: videoPath,
      bytes: videoBytes,
      filename: 'clip.mp4',
    );
    expect(cover, isNotNull);
    realCover = cover!;
  });

  tearDownAll(() async {
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  test(
    'video cover accepts a real path and a bytes-only clipboard source',
    () async {
      final ResolvedMedia? fromPath = await MediaActions.extractVideoCover(
        path: videoPath,
        bytes: videoBytes,
        filename: 'clip.mp4',
      );
      expect(fromPath, isNotNull);
      expect(fromPath!.mimeType, 'image/png');
      expect(fromPath.bytes, isNotEmpty);

      final ResolvedMedia? fromBytes = await MediaActions.extractVideoCover(
        bytes: videoBytes,
        filename: 'clip.mp4',
      );
      expect(
        fromBytes,
        isNotNull,
        reason: 'bytes-only paste stages a temp file',
      );
      expect(fromBytes!.mimeType, 'image/png');
      expect(fromBytes.bytes, isNotEmpty);
    },
  );

  test('clipboard URI parser accepts local files only', () {
    expect(parseClipboardMediaUri('file:///tmp/a.png')?.scheme, 'file');
    expect(parseClipboardMediaUri('/tmp/a.mp4')?.path, '/tmp/a.mp4');
    expect(parseClipboardMediaUri('https://example.com/a.mp4'), isNull);
    expect(parseClipboardMediaUri('not a uri'), isNull);
  });

  test('clipboard URI parser keeps every local file in order', () {
    final List<Uri> uris = parseClipboardFileUris(
      'file:///tmp/a.png\r\n'
      'file:///tmp/b.zip\n'
      '# comment\n'
      'file:///tmp/a.png\n'
      'https://example.com/c.png\n',
    );
    expect(uris.map((Uri uri) => uri.path), <String>[
      '/tmp/a.png',
      '/tmp/b.zip',
    ]);
  });

  test('video containers stay video and have a real video track', () {
    expect(hasVideoTrackInContainer(videoBytes), isTrue);
    expect(sniffMime(videoBytes, 'clip.mp4'), 'video/mp4');
    expect(sniffMime(videoBytes, 'renamed'), 'video/mp4');
    expect(hasVideoTrackInContainer(videoWebmBytes), isTrue);
    expect(sniffMime(videoWebmBytes, 'clip.webm'), 'video/webm');
    expect(sniffMime(videoWebmBytes, 'renamed'), 'video/webm');
  });

  test('ordinary filenames use generic MIME unless the type is known', () {
    final bytes = Uint8List.fromList('## Attachment only'.codeUnits);
    for (final filename in [
      'file.md',
      'file.csv',
      'file.json',
      'file.zip',
      'file.log',
      'file',
    ]) {
      expect(sniffMime(bytes, filename), 'application/octet-stream');
    }
    expect(sniffMime(bytes, 'file.txt'), 'text/plain');
  });

  test('plain text mentioning a media signature stays a file', () {
    for (final text in [
      'The ftyp box identifies a container.\n',
      'RIFF is WEBP in this document.\n',
      'RIFF is WAVE in this document.\n',
      'ID3 tags are discussed here.\n',
    ]) {
      final bytes = Uint8List.fromList(text.codeUnits);
      expect(sniffMime(bytes, 'notes.md'), 'application/octet-stream');
      expect(sniffMime(bytes, 'notes.txt'), 'text/plain');
    }
  });

  test('a video suffix alone does not establish a video track', () {
    final bytes = Uint8List.fromList('Ordinary file'.codeUnits);
    expect(sniffMime(bytes, 'file.mp4'), 'application/octet-stream');
    expect(sniffMime(bytes, 'file.webm'), 'application/octet-stream');
  });

  test('an EBML DocType other than WebM stays a generic file', () {
    final bytes = Uint8List.fromList([
      0x1A, 0x45, 0xDF, 0xA3, 0x8B, // EBML header and size
      0x42, 0x82, 0x88, // DocType and size
      ...'matroska'.codeUnits,
    ]);
    expect(sniffMime(bytes, 'file.mkv'), 'application/octet-stream');
    expect(attachmentKindForMime('video/x-matroska'), AttachmentKind.other);
  });

  test('audio-only webm is a generic attachment, not a cover-less video', () {
    expect(hasVideoTrackInContainer(audioOnlyWebmBytes), isFalse);
    expect(
      sniffMime(audioOnlyWebmBytes, 'audio-only.webm'),
      'application/octet-stream',
    );
  });

  test('audio-only mp4 is detected from its track list, not its brand', () {
    expect(hasVideoTrackInContainer(audioOnlyMp4Bytes), isFalse);
    expect(
      sniffMime(audioOnlyMp4Bytes, 'audio-only.mp4'),
      'application/octet-stream',
    );
  });

  test('ISO file type boxes without tracks stay generic files', () {
    final Uint8List m4a = Uint8List.fromList(<int>[
      0,
      0,
      0,
      0x10,
      0x66,
      0x74,
      0x79,
      0x70,
      0x4D,
      0x34,
      0x41,
      0x20,
      0,
      0,
      0,
      0,
    ]);
    expect(sniffMime(m4a, 'voice.m4a'), 'application/octet-stream');
    final Uint8List mp4 = Uint8List.fromList(<int>[
      0,
      0,
      0,
      0x10,
      0x66,
      0x74,
      0x79,
      0x70,
      0x69,
      0x73,
      0x6F,
      0x6D,
      0,
      0,
      0,
      0,
    ]);
    expect(sniffMime(mp4, 'clip.mp4'), 'application/octet-stream');
  });

  testWidgets('pasted image enters the ordered body draft', (
    WidgetTester tester,
  ) async {
    final FakeChatService chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[],
    );
    final _FakeClipboard clipboard = _FakeClipboard(
      PickedMedia(
        bytes: base64Png,
        filename: 'paste.png',
        mimeType: 'image/png',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatComposer(
            chat: chat,
            peerAccount: '10000002',
            clipboard: clipboard,
            onSent: (List<ChatMessage> _, Map<String, Uint8List> _) {},
          ),
        ),
      ),
    );
    await pasteFromClipboard(tester);
    await tester.tap(find.byKey(ChatComposer.sendKey));
    await tester.pumpAndSettle();
    expect(clipboard.calls, 1);
    expect(chat.lastSentBody, hasLength(1));
    expect(chat.lastSentBody.single, isA<OutgoingImage>());
    expect(chat.lastSentAttachments, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('pasted video enters the attachment draft with a real cover', (
    WidgetTester tester,
  ) async {
    final FakeChatService chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[],
    );
    String? seenPath;
    final _FakeClipboard clipboard = _FakeClipboard(
      PickedMedia(
        bytes: videoBytes,
        filename: 'clip.mp4',
        mimeType: 'video/mp4',
        path: videoPath,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatComposer(
            chat: chat,
            peerAccount: '10000002',
            clipboard: clipboard,
            coverExtractor:
                ({
                  String? path,
                  required Uint8List bytes,
                  required String filename,
                }) async {
                  seenPath = path;
                  return realCover;
                },
            onSent: (List<ChatMessage> _, Map<String, Uint8List> _) {},
          ),
        ),
      ),
    );
    await tester.enterText(find.byKey(ChatComposer.inputKey), '混排正文');
    await pasteFromClipboard(tester);
    await tester.tap(find.byKey(ChatComposer.sendKey));
    await tester.pumpAndSettle();
    expect(clipboard.calls, 1);
    expect(chat.lastSentBody, hasLength(1));
    expect(chat.lastSentAttachments, hasLength(1));
    final OutgoingAttachment attachment = chat.lastSentAttachments.single;
    expect(seenPath, videoPath);
    expect(attachment.source.mimeType, 'video/mp4');
    expect(attachment.cover, isNotNull, reason: 'real cover was extracted');
    expect(attachment.cover!.mimeType, 'image/png');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}

final Uint8List base64Png = Uint8List.fromList(<int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x02,
  0x00,
  0x00,
  0x00,
  0x02,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x72,
  0xB6,
  0x0D,
  0x24,
  0x00,
  0x00,
  0x00,
  0x14,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0xFC,
  0xCF,
  0xC0,
  0xF0,
  0x9F,
  0x81,
  0x81,
  0x81,
  0x81,
  0x09,
  0x00,
  0x0A,
  0x00,
  0x1F,
  0x17,
  0x02,
  0x02,
  0x4F,
  0x94,
  0xCE,
  0xBE,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);
