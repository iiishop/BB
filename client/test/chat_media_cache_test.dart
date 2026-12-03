import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/chat_media.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/conversation_access.dart';
import 'package:bb_client/services/media_disk_cache.dart';
import 'package:bb_client/services/private_cache_scope.dart';
import 'package:bb_client/ui/chat/chat_photo_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bb_client/ui/media/photo_page.dart';

class _FakeMediaApi extends ChatApiClient {
  _FakeMediaApi(Uri base) : super(baseUri: base);

  final List<String?> variants = <String?>[];
  final List<String> metadataCalls = <String>[];
  int originalCalls = 0;
  int thumbCalls = 0;
  bool failThumb = false;
  int? deniedStatus;
  Completer<void>? thumbRequested;
  Completer<void>? thumbResponse;

  @override
  Future<MediaResponse> fetchMedia({
    required String token,
    required String mediaId,
    String? range,
    String? variant,
    void Function(int received, int? total)? onProgress,
  }) async {
    variants.add(variant);
    if (deniedStatus case final status?) {
      throw AuthFailure(
        status: status,
        code: 'media_denied',
        message: 'media denied',
      );
    }
    if (variant == 'thumb') {
      thumbCalls += 1;
      thumbRequested?.complete();
      await thumbResponse?.future;
      if (failThumb) {
        throw const AuthFailure(
          status: 503,
          code: 'thumbnail_unavailable',
          message: '缩略图暂不可用',
        );
      }
      final Uint8List bytes = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0x00]);
      return MediaResponse(
        status: 200,
        bytes: bytes,
        mimeType: 'image/jpeg',
        byteSize: bytes.length,
      );
    }
    originalCalls += 1;
    return MediaResponse(
      status: 200,
      bytes: Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47, 1]),
      mimeType: 'image/png',
      byteSize: 5,
    );
  }

  @override
  Future<Attachment> fetchMediaMetadata({
    required String token,
    required String mediaId,
  }) async {
    metadataCalls.add(mediaId);
    return Attachment(
      mediaId: mediaId,
      kind: AttachmentKind.image,
      filename: 'big.png',
      mimeType: 'image/png',
      byteSize: 3 * 1024 * 1024,
    );
  }
}

ChatService _chat(_FakeMediaApi api, AuthSession session) {
  return ChatService(
    api: api,
    session: session,
    ledger: ChatLedger.inMemory(),
    cacheRoot: Directory.systemTemp,
    webSocketHints: false,
  );
}

class _ObservedDisk extends MediaDiskCache {
  _ObservedDisk(Directory directory) : super(directory: directory);

  final List<MediaCacheKey> reads = [];
  final List<MediaCacheKey> writes = [];

  @override
  Future<Uint8List?> read(MediaCacheKey key) async {
    reads.add(key);
    return super.read(key);
  }

  @override
  Future<void> write(MediaCacheKey key, Uint8List bytes) async {
    writes.add(key);
    await super.write(key, bytes);
  }
}

void main() {
  for (final status in [401, 403, 404]) {
    test(
      'Chat cache-only read and authority withdrawal on HTTP $status',
      () async {
        final root = await Directory.systemTemp.createTemp('bb-chat-photo-');
        addTearDown(() => root.delete(recursive: true));
        final disk = MediaDiskCache(directory: root);
        final session = AuthSession()
          ..establish(
            token: 'token',
            user: const AuthUser(account: '10000001', username: 'alice'),
          );
        final api = _FakeMediaApi(Uri.parse('https://bb.test'))
          ..failThumb = true;
        final chat = _chat(api, session);
        addTearDown(chat.dispose);
        final conversation = ConversationRef.direct('10000001', '10000002');
        final message = ChatMessage(
          id: 'photo',
          position: 1,
          createdAt: DateTime.utc(2026),
          conversation: conversation,
          kind: ChatMessageKind.body,
          parts: const [ImagePart('photo')],
        );
        final source = ChatPhotoSource(
          item: ChatMediaItem(
            message: message,
            kind: ChatMediaKind.image,
            mediaId: 'photo',
            senderLabel: 'bob',
          ),
          chat: chat,
          disk: disk,
        );
        addTearDown(source.dispose);
        final page = PhotoPageController(source: source);
        addTearDown(page.dispose);
        final access = ChatMediaAccess(
          chat: chat,
          mediaId: 'photo',
          conversation: conversation,
          disk: disk,
        );
        final original = Uint8List.fromList([9, 8, 7]);
        await disk.write(source.diskKey!, original);
        expect(await access.loadListPreview(), original);
        await page.start();
        expect(page.bytes, original);
        expect(page.phase, PhotoPhase.ready);
        expect(api.metadataCalls, isEmpty);
        expect(api.variants, isEmpty);

        api.deniedStatus = status;
        await page.loadOriginal();
        expect(page.bytes, isNull);
        expect(page.phase, PhotoPhase.failed);
        expect(await disk.read(source.diskKey!), isNull);
        await expectLater(
          access.loadListPreview(),
          throwsA(isA<AuthFailure>()),
        );
        expect(api.variants, [null]);
      },
    );
  }

  test('a media denial from an earlier group membership cannot block re-authorized reads', () async {
    final session = AuthSession()
      ..establish(
        token: 'token',
        user: const AuthUser(account: '10000001', username: 'alice'),
      );
    final api = _FakeMediaApi(Uri.parse('https://bb.test'))..deniedStatus = 403;
    final chat = _chat(api, session);
    addTearDown(chat.dispose);
    final access = ConversationAccessController();
    final conversation = ConversationRef.group('group:${'a' * 32}');
    ChatMediaAccess open() => ChatMediaAccess(
      chat: chat,
      access: access,
      conversation: conversation,
      mediaId: 'image',
    );
    access.grant('10000001', conversation.id, membershipRevision: 1);
    final prior = open();
    await expectLater(prior.loadListPreview(), throwsA(isA<AuthFailure>()));
    expect(open().invalidated, isTrue);

    await access.revoke('10000001', conversation.id, membershipRevision: 2);
    access.grant('10000001', conversation.id, membershipRevision: 3);
    api.deniedStatus = null;
    expect(prior.invalidated, isTrue);
    expect(await open().loadListPreview(), isNotEmpty);
  });

  test(
    'a concurrent media refusal does not deny a different conversation',
    () async {
      final session = AuthSession()
        ..establish(
          token: 'token',
          user: const AuthUser(account: '10000001', username: 'alice'),
        );
      final api = _FakeMediaApi(Uri.parse('https://bb.test'))
        ..thumbRequested = Completer<void>()
        ..thumbResponse = Completer<void>();
      final chat = _chat(api, session);
      addTearDown(chat.dispose);
      final first = ChatMediaAccess(
        chat: chat,
        mediaId: 'image',
        conversation: ConversationRef.direct('10000001', '10000002'),
      );
      final second = ChatMediaAccess(
        chat: chat,
        mediaId: 'image',
        conversation: ConversationRef.direct('10000001', '10000003'),
      );
      final pending = expectLater(
        second.loadListPreview(),
        throwsA(
          isA<AuthFailure>().having((failure) => failure.status, 'status', 409),
        ),
      );
      await api.thumbRequested!.future;
      api.deniedStatus = 403;
      await expectLater(
        first.read(() => chat.fetchOriginalMedia('image')),
        throwsA(
          isA<AuthFailure>().having((failure) => failure.status, 'status', 403),
        ),
      );
      api.deniedStatus = null;
      api.thumbResponse!.complete();
      await pending;
      api.thumbRequested = null;
      api.thumbResponse = null;
      expect(first.invalidated, isTrue);
      expect(second.invalidated, isFalse);
      expect(await second.loadListPreview(), isNotEmpty);
    },
  );

  for (final missing in ['conversation', 'server', 'viewer']) {
    test(
      'photo source skips disk reads and writes without a $missing',
      () async {
        final root = await Directory.systemTemp.createTemp('bb-chat-photo-');
        addTearDown(() => root.delete(recursive: true));
        final disk = _ObservedDisk(root);
        final session = AuthSession()
          ..establish(
            token: 'token-a',
            user: const AuthUser(account: '10000001', username: 'alice'),
          );
        final api = _FakeMediaApi(
          Uri.parse(
            missing == 'server'
                ? 'file:///missing-upstream'
                : 'https://bb.test',
          ),
        );
        final chat = _chat(api, session);
        addTearDown(chat.dispose);
        final source = ChatPhotoSource(
          item: ChatMediaItem(
            message: ChatMessage(
              id: 'message-1',
              position: 1,
              createdAt: DateTime.utc(2026),
              kind: ChatMessageKind.body,
            ),
            kind: ChatMediaKind.image,
            mediaId: 'same_media',
            senderLabel: 'alice',
          ),
          conversation: missing == 'conversation'
              ? null
              : ConversationRef.direct('10000001', '10000002'),
          account: missing == 'viewer' ? '' : null,
          chat: chat,
          disk: disk,
        );
        addTearDown(source.dispose);

        expect(await source.readCachedOriginal(), isNull);
        expect(await source.loadOriginal(), isNotEmpty);
        expect(disk.reads, isEmpty);
        expect(disk.writes, isEmpty);
      },
    );
  }

  test(
    'media cache is isolated by server, account, media and variant',
    () async {
      final AuthSession session = AuthSession()
        ..establish(
          token: 'token-a',
          user: const AuthUser(account: '10000001', username: 'alice'),
        );
      final _FakeMediaApi api = _FakeMediaApi(Uri.parse('http://127.0.0.1:1'));
      final ChatService chat = _chat(api, session);
      addTearDown(chat.dispose);

      await chat.mediaBytes('media-1');
      await chat.mediaBytes('media-1');
      expect(api.originalCalls, 1);
      expect(api.thumbCalls, 0);

      await chat.loadThumbnail('media-1');
      await chat.loadThumbnail('media-1');
      expect(api.thumbCalls, 1);
      expect(
        api.originalCalls,
        1,
        reason: 'variant bytes use a separate cache',
      );

      await chat.loadMediaMetadata('media-1');
      await chat.loadMediaMetadata('media-1');
      expect(api.metadataCalls, <String>['media-1']);

      // Another account on the same server must not reuse A's cached bytes.
      session.establish(
        token: 'token-b',
        user: const AuthUser(account: '10000002', username: 'bob'),
      );
      await chat.mediaBytes('media-1');
      expect(api.originalCalls, 2);

      // Another server must not reuse the previous server's cache either.
      final _FakeMediaApi otherApi = _FakeMediaApi(
        Uri.parse('http://127.0.0.1:2'),
      );
      final ChatService other = _chat(otherApi, session);
      addTearDown(other.dispose);
      await other.mediaBytes('media-1');
      expect(otherApi.originalCalls, 1);
    },
  );

  test(
    'thumbnail failure never silently fetches the remote original',
    () async {
      final AuthSession session = AuthSession()
        ..establish(
          token: 'token-a',
          user: const AuthUser(account: '10000001', username: 'alice'),
        );
      final _FakeMediaApi api = _FakeMediaApi(Uri.parse('http://127.0.0.1:3'))
        ..failThumb = true;
      final ChatService chat = _chat(api, session);
      addTearDown(chat.dispose);

      await expectLater(
        chat.loadListPreview('media-big'),
        throwsA(isA<AuthFailure>()),
      );
      expect(api.thumbCalls, 1);
      expect(
        api.originalCalls,
        0,
        reason: 'a failed thumbnail must not fall back to the remote original',
      );
    },
  );
}
