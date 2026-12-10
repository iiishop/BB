import 'dart:typed_data';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/conversation_access.dart';
import 'package:bb_client/services/media_disk_cache.dart';
import 'package:bb_client/services/private_cache_scope.dart';
import 'package:bb_client/ui/chat/chat_avatars.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:bb_client/ui/space/space_image_viewer.dart';
import 'package:bb_client/ui/space/space_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';
import 'support/fake_space_gateway.dart';
import 'support/space_fixtures.dart';

class _TestDisk extends MediaDiskCache {
  final _bytes = <String, Uint8List>{};

  @override
  Future<Uint8List?> read(MediaCacheKey media) async =>
      _bytes[media.storageKey];

  @override
  Future<void> write(MediaCacheKey media, Uint8List bytes) async {
    _bytes[media.storageKey] = bytes;
  }

  @override
  Future<void> delete(MediaCacheKey media) async {
    _bytes.remove(media.storageKey);
  }
}

class _ChatWithDisk extends FakeChatService {
  _ChatWithDisk(this._disk)
    : super(
        self: const AuthUser(account: '10000001', username: 'alice'),
        users: [],
      );

  final MediaDiskCache _disk;

  @override
  MediaDiskCache get mediaDisk => _disk;
}

void main() {
  testWidgets(
    'Space tile decodes the cached original at thumbnail size and withdraws on deletion',
    (tester) async {
      final disk = _TestDisk();
      final gateway = FakeSpaceGateway()
        ..failNext('get_image', upstreamTimeout);
      final image = spaceImage(byteSize: 300 * 1024);
      final scope = PrivateCacheScope.of(gateway.serverUri, gateway.account)!;
      final key = scope.key('space-original', image.imageId);
      await disk.write(key, spaceTinyPng);
      final loader = SpaceImageLoader(gateway, disk: disk);
      final post = spacePost(images: [image]);
      loader.observePost(post);
      addTearDown(loader.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SpaceImageGrid(
              images: [image],
              loader: loader,
              onOpen: (_, _) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final tile = find.byType(Image);
      expect(tile, findsOneWidget);
      final provider = tester.widget<Image>(tile).image as ResizeImage;
      expect((provider.imageProvider as MemoryImage).bytes, spaceTinyPng);
      expect(provider.width, inInclusiveRange(1, 2048));
      expect(provider.height, inInclusiveRange(1, 2048));
      expect(gateway.calls, isNot(contains('get_image')));

      await loader.invalidatePost(post.postId);
      await tester.pump();
      expect(tile, findsNothing);
      expect(await disk.read(key), isNull);
    },
  );

  testWidgets(
    'Chat bubble displays a bounded cached original and withdraws on group access loss',
    (tester) async {
      final disk = _TestDisk();
      final chat = _ChatWithDisk(disk)..listPreviewFails = true;
      final avatars = ChatAvatarController(
        profile: FakeProfileGateway(),
        accounts: [],
      );
      final access = ConversationAccessController();
      final conversation = ConversationRef.group('group:${'a' * 32}');
      final scope = PrivateCacheScope.of(chat.api.baseUri, chat.selfAccount)!;
      final key = scope.key(chatOriginalCategory(conversation.id), 'original');
      await disk.write(key, chat.pngBytes);
      final message = ChatMessage(
        id: 'photo',
        position: 1,
        senderAccount: '10000002',
        createdAt: DateTime.utc(2026),
        conversation: conversation,
        kind: ChatMessageKind.body,
        parts: const [ImagePart('original')],
      );
      addTearDown(avatars.dispose);
      addTearDown(chat.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: message,
              selfAccount: chat.selfAccount,
              peerUsername: 'bob',
              chat: chat,
              avatars: avatars,
              mediaAccess: access,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final tile = find.descendant(
        of: find.byKey(const ValueKey('chat-media-original')),
        matching: find.byType(Image),
      );
      expect(tile, findsOneWidget);
      final provider = tester.widget<Image>(tile).image as ResizeImage;
      expect((provider.imageProvider as MemoryImage).bytes, chat.pngBytes);
      expect(provider.width, inInclusiveRange(1, 2048));
      expect(chat.listPreviewCalls, isEmpty);
      expect(chat.metadataCalls, isEmpty);

      await access.revoke(chat.selfAccount, conversation.id);
      await tester.pump();
      expect(tile, findsNothing);
    },
  );
}
