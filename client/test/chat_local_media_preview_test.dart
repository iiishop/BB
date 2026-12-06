import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/clipboard_paste.dart';
import 'package:bb_client/ui/chat/media_actions.dart';
import 'package:bb_client/ui/chat/media_viewer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/chat_keyboard.dart';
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

class _FakeClipboard implements ClipboardMediaReader {
  _FakeClipboard(this.media);

  final PickedMedia media;

  @override
  Future<ClipboardPaste> read() async {
    return ClipboardPaste(files: <PickedMedia>[media]);
  }
}

class _ColdPhotoChat extends FakeChatService {
  _ColdPhotoChat(ChatMessage photo)
    : super(
        self: _self,
        users: const [_bob],
        conversations: {
          _bob.account: [photo],
        },
      );

  bool senderOffline = true;
  final thumbnailRequests = <bool>[];

  @override
  Future<MediaPreview> loadMediaPreview(
    String mediaId, {
    bool thumbnail = false,
    String? conversationId,
  }) async {
    thumbnailRequests.add(thumbnail);
    if (senderOffline) {
      throw const AuthFailure(
        status: 503,
        code: 'sender_server_offline',
        message: 'offline',
      );
    }
    return MediaPreview(bytes: pngBytes, isDerivative: true);
  }
}

void main() {
  for (final mixed in [false, true]) {
    testWidgets(
      'cold projected photo keeps its size on retry (mixed: $mixed)',
      (tester) async {
        const projection = {
          'type': 'image',
          'media_id': 'cold-picture',
          'filename': '营地照片.png',
          'byte_size': 2048,
          'width': 320,
          'height': 160,
        };
        final image = MessagePart.fromJson(projection)! as ImagePart;
        expect(image.toJson(), projection);
        expect(image.toSendJson(), {
          'type': 'image',
          'media_id': 'cold-picture',
        });
        final chat = _ColdPhotoChat(
          ChatMessage(
            id: 'cold-message',
            position: 1,
            senderAccount: _bob.account,
            targetAccount: _self.account,
            createdAt: DateTime.utc(2026, 12, 6),
            kind: ChatMessageKind.body,
            parts: [if (mixed) const TextPart('行内照片'), image],
          ),
        );
        addTearDown(chat.dispose);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(2)),
              child: child!,
            ),
            home: ChatPage(
              peer: _bob,
              chat: chat,
              profile: FakeProfileGateway(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final media = find.byKey(const ValueKey('chat-media-cold-picture'));
        final tile = find.descendant(
          of: media,
          matching: find.byType(AspectRatio),
        );
        final before = tester.getSize(tile);
        expect(before.aspectRatio, closeTo(2, 0.001));
        expect(find.text('营地照片.png · 2.0 KB'), findsOneWidget);
        expect(find.text('暂不可下载（发件服务器离线）'), findsOneWidget);
        final retry = find.widgetWithText(TextButton, '重试');
        expect(tester.getSize(retry).height, greaterThanOrEqualTo(44));
        expect(chat.thumbnailRequests, [true]);

        chat.senderOffline = false;
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: tile, matching: find.byType(Image)),
          findsOneWidget,
        );
        expect(tester.getSize(tile), before);
        expect(retry, findsNothing);
        expect(chat.thumbnailRequests, [true, true]);
        expect(chat.originalCalls, isEmpty);
        expect(chat.mediaBytesCalls, isEmpty);
      },
    );
  }

  testWidgets(
    'just-sent image stays visible when metadata and thumbnails fail',
    (WidgetTester tester) async {
      final FakeChatService chat = FakeChatService(
        self: _self,
        users: const <ChatUser>[_bob],
        conversations: <String, List<ChatMessage>>{
          _bob.account: <ChatMessage>[],
        },
      );
      chat.metadataFails = true;
      chat.listPreviewFails = true;
      chat.previewFails = true;
      final _FakeClipboard clipboard = _FakeClipboard(
        PickedMedia(
          bytes: chat.pngBytes,
          filename: 'sent.png',
          mimeType: 'image/png',
        ),
      );
      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          home: ChatPage(
            peer: _bob,
            chat: chat,
            profile: FakeProfileGateway(),
            clipboard: clipboard,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await pasteFromClipboard(tester);
      await tester.tap(find.byKey(ChatComposer.sendKey));
      await tester.pumpAndSettle();

      final List<ChatMessage> conversation = chat.conversations[_bob.account]!;
      final ChatMessage sent = conversation.lastWhere(
        (ChatMessage message) =>
            message.parts.whereType<ImagePart>().isNotEmpty,
      );
      final String mediaId = sent.parts.whereType<ImagePart>().first.mediaId;

      expect(
        find.byKey(ValueKey<String>('chat-media-$mediaId')),
        findsOneWidget,
      );
      expect(
        find.byType(Image),
        findsWidgets,
        reason: 'the sender still holds the local bytes for its own image',
      );

      await tester.tap(find.byKey(ValueKey<String>('chat-media-$mediaId')));
      await tester.pumpAndSettle();
      expect(find.byType(MediaViewer), findsOneWidget);
      expect(
        find.byType(Image),
        findsWidgets,
        reason:
            'the viewer reuses the sender local bytes while derivatives fail',
      );
      expect(
        chat.originalCalls,
        isEmpty,
        reason: 'local preview must never be backed by a remote original fetch',
      );
    },
  );

  testWidgets('receiver image failure never requests the remote original', (
    WidgetTester tester,
  ) async {
    final FakeChatService chat = FakeChatService(
      self: _self,
      users: const <ChatUser>[_bob],
      conversations: <String, List<ChatMessage>>{
        _bob.account: <ChatMessage>[
          ChatMessage(
            id: 'm1',
            position: 1,
            senderAccount: _bob.account,
            targetAccount: _self.account,
            createdAt: DateTime.now().toUtc(),
            kind: ChatMessageKind.body,
            parts: const <MessagePart>[ImagePart('peer-image')],
          ),
        ],
      },
    );
    chat.metadataFails = true;
    await tester.pumpWidget(
      MaterialApp(
        home: ChatPage(peer: _bob, chat: chat, profile: FakeProfileGateway()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.image_not_supported_outlined), findsOneWidget);
    expect(chat.mediaBytesCalls, isNot(contains('peer-image')));
    expect(chat.originalCalls, isEmpty);
  });

  testWidgets(
    'a visible image asks for its preview once, not on every rebuild',
    (WidgetTester tester) async {
      final ChatMessage withImage = ChatMessage(
        id: 'm1',
        position: 1,
        senderAccount: _bob.account,
        targetAccount: _self.account,
        createdAt: DateTime.utc(2026, 1, 1, 12),
        kind: ChatMessageKind.body,
        parts: <MessagePart>[ImagePart('media-1')],
      );
      final FakeChatService chat = FakeChatService(
        self: _self,
        users: const <ChatUser>[_bob],
        conversations: <String, List<ChatMessage>>{
          _bob.account: <ChatMessage>[withImage],
        },
      );

      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      Widget build() => MaterialApp(
        home: ChatPage(peer: _bob, chat: chat, profile: FakeProfileGateway()),
      );

      await tester.pumpWidget(build());
      await tester.pumpAndSettle();
      final int afterFirstBuild = chat.listPreviewCalls.length;
      expect(afterFirstBuild, greaterThan(0));

      // A rebuild and a poll tick must not re-fetch the same image: creating the
      // future inside build did exactly that on every ancestor setState.
      await tester.pumpWidget(build());
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      expect(
        chat.listPreviewCalls.length,
        afterFirstBuild,
        reason: '同一条消息的图片只请求一次，rebuild 不该重拉 media',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
