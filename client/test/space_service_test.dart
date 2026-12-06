import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/federation_refs.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/media_disk_cache.dart';
import 'package:bb_client/services/private_cache_scope.dart';
import 'package:bb_client/services/space_api_client.dart';
import 'package:bb_client/services/space_service.dart';
import 'package:bb_client/ui/space/space_gateway.dart';
import 'package:bb_client/ui/space/space_controller.dart';
import 'package:bb_client/ui/space/space_image_viewer.dart';
import 'package:bb_client/ui/space/space_local_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/space_fixtures.dart';

class ContractApi extends SpaceApiClient {
  ContractApi(this.handler)
    : super(baseUri: Uri.parse('http://127.0.0.1:8888'));
  final Future<Map<String, dynamic>> Function(
    String,
    Map<String, dynamic>,
    String,
  )
  handler;
  @override
  Future<Map<String, dynamic>> call(
    String action,
    Map<String, dynamic> body, {
    required String token,
  }) async {
    validateSpace(action, body);
    final result = await handler(action, body, token);
    validateSpace(action, result, kind: 'response');
    return result;
  }
}

class _FederatedSpaceChatApi extends ChatApiClient {
  _FederatedSpaceChatApi()
    : super(baseUri: Uri.parse('http://127.0.0.1:8888'), application: true);

  @override
  Future<bool> supportsSpaceFederation(String token) async => true;

  @override
  Future<FederationRef> directorySelf({
    required String token,
    required String account,
  }) async =>
      FederationRef.fromJson({'instance_id': 'a' * 64, 'user_id': 'a' * 32});
}

Map<String, dynamic> receipt(String id) => {
  'operation_id': id,
  'status': 'succeeded',
  'action': 'create_draft',
  'resource_id': 'draft',
  'resource_version': 1,
};
void main() {
  late Directory root;
  late ChatLedger ledger;
  late AuthSession session;
  late ChatService chat;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('space-service-');
    ledger = ChatLedger.atPath('${root.path}/ledger.json');
    session = AuthSession()
      ..establish(
        token: 'synthetic',
        user: const AuthUser(account: '10000001', username: 'Alice'),
      );
    chat = ChatService(
      api: ChatApiClient(baseUri: Uri.parse('http://127.0.0.1:8888')),
      session: session,
      ledger: ledger,
      cacheRoot: root,
    );
  });
  tearDown(() async {
    await chat.dispose();
    await root.delete(recursive: true);
  });

  SpaceServiceGateway federatedGateway(ContractApi api) {
    final federatedChat = ChatService(
      api: _FederatedSpaceChatApi(),
      session: session,
      ledger: ledger,
      cacheRoot: root,
    );
    addTearDown(federatedChat.dispose);
    return SpaceServiceGateway(
      SpaceService(api: api, session: session, chat: federatedChat),
    );
  }

  test(
    'federated feed projects a locked card returned on a continuation',
    () async {
      final remote = 'b' * 64;
      final requests = <Map<String, dynamic>>[];
      final api = ContractApi((action, body, token) async {
        expect(action, 'federation/list_posts');
        expect(token, 'synthetic');
        requests.add(body);
        final continuation = body['cursor'] == 'c1';
        return {
          'items': [
            {
              'access': 'followers_only',
              'post': {
                'instance_id': remote,
                'post_id': continuation ? 'locked-2' : 'locked-1',
              },
              'author': {
                'user': {'instance_id': remote, 'user_id': 'c' * 32},
                'username': '林午',
              },
              'published_at': '2026-12-06T04:10:00Z',
              'visibility': 'followers',
              'can_follow': true,
            },
          ],
          'partial': false,
          'next_cursor': continuation ? null : 'c1',
        };
      });
      final gateway = federatedGateway(api);
      final first = await gateway.listPosts(limit: 1);
      expect(first.items.single.postId, '${remote}_locked-1');
      expect(first.hasMore, isTrue);
      final next = await gateway.listPosts(cursor: first.nextCursor, limit: 1);
      expect(requests, [
        {'limit': 1},
        {'cursor': 'c1', 'limit': 1},
      ]);
      final locked = next.items.single as SpaceLockedFeedPost;
      expect(locked.postId, '${remote}_locked-2');
      expect(locked.author.username, '林午');
      expect(locked.canFollow, isTrue);
      expect(locked.text, isEmpty);
      expect(locked.images, isEmpty);
      expect(locked.reference, isNull);
      expect(next.hasMore, isFalse);
    },
  );

  test('federated visibility uses viewer authorization for feed, open detail and quotes', () async {
    final origin = 'b' * 64;
    final sourceRef = {'instance_id': origin, 'post_id': 'source'};
    final repostRef = {'instance_id': origin, 'post_id': 'repost'};
    final author = {
      'user': {'instance_id': origin, 'user_id': 'c' * 32},
      'username': '林午',
    };
    const published = '2026-12-06T04:10:00Z';
    const sourceImage = {
      'image_id': 'photo',
      'filename': 'photo.png',
      'mime_type': 'image/png',
      'byte_size': 3,
    };
    var visibility = 'public';
    var version = 1;
    var canRead = true;
    var sourceOffline = false;
    var sourceReads = 0;
    var repostReads = 0;
    var failNextRepostRead = false;
    var pauseNextRepostRead = false;
    final repostReadStarted = Completer<void>();
    final releaseRepostRead = Completer<void>();
    Map<String, dynamic> sourceCard() => {
      'access': 'readable',
      'post': sourceRef,
      'author': author,
      'published_at': published,
      'visibility': visibility,
      'following': canRead && visibility == 'followers',
      'version': version,
      'text': '原帖正文',
      'images': [sourceImage],
      'liked': false,
      'like_count': 0,
      'reference': null,
    };
    Map<String, dynamic> repostCard() => {
      ...sourceCard(),
      'post': repostRef,
      'visibility': 'public',
      'version': 1,
      'text': '转发正文',
      'images': [],
      'reference': sourceRef,
      'reference_preview': {
        'access': canRead ? 'readable' : 'restricted',
        'message': canRead ? null : '原帖收紧了可见范围',
        'text': canRead ? '服务端引用摘要' : null,
        'images': canRead ? [sourceImage] : [],
      },
    };
    final locked = {
      'access': 'followers_only',
      'post': sourceRef,
      'author': author,
      'published_at': published,
      'visibility': 'followers',
      'can_follow': true,
    };
    final gateway = federatedGateway(
      ContractApi((action, body, _) async {
        switch (action) {
          case 'federation/list_posts':
            return {
              'items': [canRead ? sourceCard() : locked, repostCard()],
              'partial': false,
              'next_cursor': null,
            };
          case 'federation/get_post':
            final target = (body['post'] as Map)['post_id'];
            if (target == 'source') {
              sourceReads++;
              if (sourceOffline) throw upstreamUnavailable;
            } else if (target == 'repost') {
              repostReads++;
              if (failNextRepostRead) {
                failNextRepostRead = false;
                throw upstreamUnavailable;
              }
              final card = repostCard();
              if (pauseNextRepostRead) {
                pauseNextRepostRead = false;
                repostReadStarted.complete();
                await releaseRepostRead.future;
              }
              return {
                'items': [card],
              };
            }
            return {
              'items': [if (canRead) sourceCard()],
            };
          case 'federation/list_comments':
            return {'items': [], 'next_cursor': null};
          case 'overview':
            return spaceOverview().toJson();
          case 'read_events':
            return spaceEventPage([]).toJson();
          default:
            fail('unexpected request $action');
        }
      }),
    );
    final controller = SpaceController(
      gateway: gateway,
      autoPoll: false,
      store: SpaceLocalStore(scopeKey: gateway.scopeKey),
    );
    addTearDown(controller.dispose);
    addTearDown(controller.images.dispose);
    controller.posts.addAll((await gateway.listPosts()).items);
    final sourceKey = spaceFederatedKey(origin, 'source');
    final repostKey = spaceFederatedKey(origin, 'repost');
    final repostDetail = (await controller.openPost(repostKey))!;
    final sourceDetail = (await controller.openReference(sourceKey))!;
    final photoId = sourceDetail.post!.images.single.imageId;
    SpacePost feedPost(String key) =>
        controller.posts.singleWhere((post) => post.postId == key);
    Future<void> publishEvent(String type) => controller.applyFederationEvent(
      gateway,
      ServerEvent(
        eventId: version,
        type: type,
        occurredAt: DateTime.parse(published),
        resource: sourceRef,
        resourceRevision: version,
      ),
    );

    visibility = 'followers';
    version++;
    await publishEvent('space.access_revoked');
    expect(feedPost(sourceKey).visibility, 'followers');
    expect(feedPost(sourceKey).authorFollowing, isTrue);
    expect(sourceDetail.post?.visibility, 'followers');
    expect(sourceDetail.deleted, isFalse);
    expect(repostDetail.post?.reference?.text, '服务端引用摘要');
    expect(controller.images.imageInvalidated(photoId), isFalse);

    canRead = false;
    version++;
    await publishEvent('space.access_revoked');
    final lockedCard = feedPost(sourceKey);
    expect(lockedCard, isA<SpaceLockedFeedPost>());
    expect(lockedCard.text, isEmpty);
    expect(lockedCard.images, isEmpty);
    expect(sourceDetail.post, isNull);
    expect(sourceDetail.deleted, isTrue);
    expect(controller.images.imageInvalidated(photoId), isTrue);
    expect(feedPost(repostKey).reference?.visibilityRestricted, isTrue);
    expect(repostDetail.post?.reference?.text, isNull);
    expect(repostDetail.post?.reference?.image, isNull);

    canRead = true;
    visibility = 'public';
    version++;
    await publishEvent('space.changed');
    expect(feedPost(sourceKey).text, '原帖正文');
    expect(sourceDetail.post?.text, '原帖正文');
    expect(sourceDetail.deleted, isFalse);
    expect(feedPost(repostKey).reference?.text, '服务端引用摘要');
    expect(repostDetail.post?.reference?.text, '服务端引用摘要');
    expect(repostDetail.post?.reference?.image?.imageId, photoId);
    expect(controller.images.imageInvalidated(photoId), isFalse);

    for (final (entry, retry) in [
      ('refresh', controller.refresh),
      ('poll', controller.pollEventsOnce),
      ('event replay', () => publishEvent('space.changed')),
    ]) {
      canRead = false;
      visibility = 'followers';
      version++;
      await publishEvent('space.access_revoked');
      expect(repostDetail.post?.reference?.visibilityRestricted, isTrue);
      expect(controller.images.imageInvalidated(photoId), isTrue);

      canRead = true;
      visibility = 'public';
      version++;
      failNextRepostRead = true;
      await publishEvent('space.changed');
      expect(failNextRepostRead, isFalse);
      expect(sourceDetail.post?.text, '原帖正文');
      expect(feedPost(repostKey).reference?.text, '服务端引用摘要');
      expect(repostDetail.post?.reference?.visibilityRestricted, isTrue);
      expect(repostDetail.post?.reference?.image, isNull);

      final sourceReadsBeforeRetry = sourceReads;
      final repostReadsBeforeRetry = repostReads;
      await retry();
      expect(repostReads, repostReadsBeforeRetry + 1, reason: entry);
      expect(
        sourceReads,
        sourceReadsBeforeRetry + (entry == 'event replay' ? 1 : 0),
        reason: entry,
      );
      expect(feedPost(repostKey).reference?.text, '服务端引用摘要', reason: entry);
      expect(repostDetail.post?.reference?.text, '服务端引用摘要', reason: entry);
      expect(
        repostDetail.post?.reference?.image?.imageId,
        photoId,
        reason: entry,
      );

      await publishEvent('space.changed');
      expect(repostDetail.post?.reference?.text, '服务端引用摘要');
    }

    visibility = 'followers';
    sourceOffline = true;
    version++;
    await publishEvent('space.access_revoked');
    expect(
      controller.posts.map((post) => post.postId),
      isNot(contains(sourceKey)),
    );
    expect(sourceDetail.post, isNull);
    expect(repostDetail.post?.reference?.visibilityRestricted, isTrue);

    sourceOffline = false;
    await controller.refresh();
    expect(feedPost(sourceKey).visibility, 'followers');
    expect(sourceDetail.post?.text, '原帖正文');
    expect(repostDetail.post?.reference?.text, '服务端引用摘要');

    canRead = false;
    version++;
    await publishEvent('space.access_revoked');
    canRead = true;
    visibility = 'public';
    version++;
    failNextRepostRead = true;
    await publishEvent('space.changed');

    pauseNextRepostRead = true;
    final retryInFlight = controller.pollEventsOnce();
    try {
      await repostReadStarted.future.timeout(const Duration(seconds: 2));
      canRead = false;
      visibility = 'followers';
      version++;
      await publishEvent('space.access_revoked');
    } finally {
      releaseRepostRead.complete();
      await retryInFlight;
    }
    expect(feedPost(sourceKey), isA<SpaceLockedFeedPost>());
    expect(feedPost(repostKey).reference?.visibilityRestricted, isTrue);
    expect(repostDetail.post?.reference?.visibilityRestricted, isTrue);
    expect(repostDetail.post?.reference?.text, isNull);
    expect(repostDetail.post?.reference?.image, isNull);
    expect(controller.images.imageInvalidated(photoId), isTrue);
  });

  test('partial feed retains a readable post during outage, then drops it after access loss', () async {
    final remote = 'b' * 64;
    final postRef = {'instance_id': remote, 'post_id': 'cached-post'};
    final readable = {
      'access': 'readable',
      'post': postRef,
      'author': {
        'user': {'instance_id': remote, 'user_id': 'c' * 32},
        'username': '林午',
      },
      'published_at': '2026-12-06T04:10:00Z',
      'visibility': 'followers',
      'following': true,
      'version': 1,
      'text': '仅已授权时可见',
      'images': [
        {
          'image_id': 'saved-image',
          'filename': 'saved.png',
          'mime_type': 'image/png',
          'byte_size': 3,
        },
      ],
      'liked': false,
      'like_count': 0,
      'reference': null,
    };
    var partial = false;
    var offline = false;
    var checks = 0;
    final gateway = federatedGateway(
      ContractApi((action, body, _) async {
        if (action == 'federation/list_posts') {
          return {
            'items': partial ? [] : [readable],
            'partial': partial,
            'next_cursor': null,
          };
        }
        expect(action, 'federation/get_post');
        expect(body, {'post': postRef});
        checks++;
        if (offline) throw upstreamUnavailable;
        return {'items': []};
      }),
    );
    expect((await gateway.listPosts()).items.single.text, '仅已授权时可见');
    partial = true;
    offline = true;
    expect((await gateway.listPosts()).items.single.text, '仅已授权时可见');
    offline = false;
    expect((await gateway.listPosts()).items, isEmpty);
    offline = true;
    expect((await gateway.listPosts()).items, isEmpty);
    expect(checks, 2);

    partial = false;
    offline = false;
    final reauthorized = (await gateway.listPosts()).items.single;
    final imageId = reauthorized.images.single.imageId;
    final cacheDirectory = Directory('${root.path}/media');
    final disk = MediaDiskCache(directory: cacheDirectory);
    final scope = PrivateCacheScope.of(gateway.serverUri, gateway.account)!;
    final loader = SpaceImageLoader(gateway, disk: disk);
    addTearDown(loader.dispose);
    final controller = SpaceController(
      gateway: gateway,
      autoPoll: false,
      store: SpaceLocalStore(scopeKey: gateway.scopeKey),
      images: loader,
    );
    addTearDown(controller.dispose);
    controller.posts.add(reauthorized);
    loader.observePost(reauthorized);
    final variants = ['original', 'thumb'];
    for (final variant in variants) {
      final bytes = Uint8List.fromList([4, 8, 2]);
      await disk.write(scope.key('space-$variant', imageId), bytes);
      expect(await loader.peek(imageId, variant: variant), bytes);
    }
    final cachedFiles = await cacheDirectory
        .list(recursive: true)
        .where((entity) => entity is File && entity.path.endsWith('.bin'))
        .cast<File>()
        .toList();
    expect(cachedFiles, hasLength(2));
    partial = true;
    await controller.applyFederationEvent(
      gateway,
      ServerEvent(
        eventId: 1,
        type: 'space.access_revoked',
        occurredAt: DateTime.utc(2026, 12, 6),
        resource: postRef,
      ),
    );
    expect(controller.posts, isEmpty);
    for (final file in cachedFiles) {
      expect(await file.exists(), isFalse);
    }
    for (final variant in variants) {
      expect(loader.cached(imageId, variant: variant), isNull);
      expect(await disk.read(scope.key('space-$variant', imageId)), isNull);
    }
  });

  test('consumer cannot reuse another consumer operation ID on same server/account', () async {
    final a = jsonEncode(['server', '10000001', 'consumer-a']);
    final b = jsonEncode(['server', '10000001', 'consumer-b']);
    await ledger.planSpaceOperation(a, 'op', 'create_draft', 'digest');
    expect(await ledger.spaceOperation(b, 'op'), isNull);
    await expectLater(
      ledger.planSpaceOperation(b, 'op', 'create_draft', 'digest'),
      throwsA(isA<AuthFailure>()),
    );
    await ledger.planSpaceOperation(
      jsonEncode(['other-server', '10000001', 'consumer-b']),
      'op',
      'create_draft',
      'digest',
    );
  });
  test(
    'lost publish reply reconciles without sending a second mutation',
    () async {
      var sends = 0;
      final api = ContractApi((action, body, token) async {
        if (action == 'get_operation') return receipt('op');
        sends++;
        throw upstreamTimeout;
      });
      final service = SpaceService(api: api, session: session, chat: chat);
      await expectLater(
        service.createDraft(operationId: 'op', text: 'body'),
        throwsA(isA<AuthFailure>()),
      );
      expect(
        (await service.createDraft(operationId: 'op', text: 'body')).resourceId,
        'draft',
      );
      expect(sends, 1);
      await expectLater(
        service.createDraft(operationId: 'op', text: 'changed'),
        throwsA(isA<AuthFailure>()),
      );
      final reopened = ChatLedger.atPath('${root.path}/ledger.json');
      final scope = jsonEncode([api.baseUri.toString(), '10000001', 'human']);
      expect(
        (await reopened.spaceOperation(scope, 'op'))!['receipt'],
        receipt('op'),
      );
      expect(
        await File('${root.path}/ledger.json').readAsString(),
        isNot(contains('body')),
      );
    },
  );
  test('in-flight switch saves original receipt but fences result and cross-account query', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final api = ContractApi((action, body, token) async {
      if (action == 'get_operation') return receipt('op');
      expect(token, 'synthetic');
      started.complete();
      await release.future;
      return receipt('op');
    });
    final service = SpaceService(api: api, session: session, chat: chat);
    final pending = service.createDraft(operationId: 'op', text: 'private');
    final assertion = expectLater(
      pending,
      throwsA(
        isA<AuthFailure>().having((e) => e.code, 'code', 'stale_identity'),
      ),
    );
    await started.future;
    session.establish(
      token: 'other',
      user: const AuthUser(account: '10000002', username: 'Bob'),
    );
    release.complete();
    await assertion;
    await expectLater(
      service.getOperation(operationId: 'op'),
      throwsA(isA<AuthFailure>().having((e) => e.status, 'status', 404)),
    );
    session.establish(
      token: 'relogin',
      user: const AuthUser(account: '10000001', username: 'Alice'),
    );
    expect((await service.getOperation(operationId: 'op')).resourceId, 'draft');
  });
  test(
    'intent flush failure prevents IO and rollback survives cold reopen',
    () async {
      var requests = 0;
      var fail = true;
      ledger = ChatLedger.atPath(
        '${root.path}/fault.json',
        beforeReplace: () async {
          if (fail) throw const FileSystemException('injected');
        },
      );
      final localChat = ChatService(
        api: chat.api,
        session: session,
        ledger: ledger,
        cacheRoot: root,
      );
      final api = ContractApi((action, body, token) async {
        requests++;
        return receipt('op');
      });
      final service = SpaceService(api: api, session: session, chat: localChat);
      await expectLater(
        service.createDraft(operationId: 'op', text: 'x'),
        throwsA(isA<FileSystemException>()),
      );
      expect(requests, 0);
      final scope = jsonEncode([api.baseUri.toString(), '10000001', 'human']);
      expect(await ledger.spaceOperation(scope, 'op'), isNull);
      fail = false;
      await service.createDraft(operationId: 'op', text: 'x');
      expect(requests, 1);
      expect(
        (await ChatLedger.atPath('${root.path}/fault.json')
            .spaceOperation(scope, 'op'))!['receipt'],
        receipt('op'),
      );
      await localChat.dispose();
    },
  );
  test('schema rejects unknown fields, wrong type, duplicate images and blank comments', () {
    expect(
      () => validateSpace('overview', {'author': '10000001'}),
      throwsFormatException,
    );
    expect(
      () => validateSpace('list_posts', {'limit': true}),
      throwsFormatException,
    );
    expect(
      () => validateSpace('update_draft', {
        'operation_id': 'op',
        'draft_id': 'd',
        'expected_version': 1,
        'text': '',
        'image_ids': ['same', 'same'],
      }),
      throwsFormatException,
    );
    expect(
      () => validateSpace('create_comment', {
        'operation_id': 'op',
        'post_id': 'p',
        'text': '  ',
      }),
      throwsFormatException,
    );
  });
}
