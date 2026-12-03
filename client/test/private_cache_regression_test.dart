import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/services/avatar_cache.dart';
import 'package:bb_client/services/media_disk_cache.dart';
import 'package:bb_client/services/private_cache_scope.dart';
import 'package:bb_client/ui/space/space_controller.dart';
import 'package:bb_client/ui/space/space_image_viewer.dart';
import 'package:bb_client/ui/space/space_local_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bb_client/ui/media/photo_page.dart';

import 'support/fake_space_gateway.dart';
import 'support/space_fixtures.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bb-private-caches-');
  });

  tearDown(() => root.delete(recursive: true));

  for (final status in [401, 403, 404]) {
    test(
      'Space reuses a cold original and withdraws after HTTP $status',
      () async {
        final gateway = FakeSpaceGateway();
        final image = spaceImage(byteSize: 300 * 1024);
        final scope = PrivateCacheScope.of(gateway.serverUri, gateway.account)!;
        final key = scope.key('space-original', image.imageId);
        final disk = MediaDiskCache(directory: root);
        await disk.write(key, spaceTinyPng);
        final loader = SpaceImageLoader(gateway, disk: disk);
        addTearDown(loader.dispose);
        final page = PhotoPageController(
          source: SpacePhotoSource(image: image, loader: loader),
        );
        addTearDown(page.dispose);
        expect(await loader.loadThumbnail(image.imageId), spaceTinyPng);
        await page.start();
        expect(page.bytes, spaceTinyPng);
        expect(page.phase, PhotoPhase.ready);
        expect(gateway.calls, isNot(contains('get_image')));

        gateway.failNext(
          'get_image',
          AuthFailure(
            status: status,
            code: 'media_denied',
            message: 'media denied',
          ),
        );
        await expectLater(
          loader.load(image.imageId),
          throwsA(isA<AuthFailure>()),
        );
        expect(page.bytes, isNull);
        expect(page.phase, PhotoPhase.failed);
        expect(await disk.read(key), isNull);
        await expectLater(
          loader.loadThumbnail(image.imageId),
          throwsA(isA<SpaceImageInvalidated>()),
        );
      },
    );
  }

  test(
    'Space clears a previously written image across loaders and disk',
    () async {
      final disk = MediaDiskCache(directory: root);
      final gateway = FakeSpaceGateway()
        ..imageBytes['img_1'] = Uint8List.fromList([1]);
      final feed = SpaceImageLoader(gateway, disk: disk);
      final profile = SpaceImageLoader(gateway, disk: disk);
      await feed.load('img_1');
      await profile.load('img_1', variant: 'original');
      final files = await root
          .list(recursive: true)
          .where((entry) => entry is File)
          .toList();
      expect(files, hasLength(2));
      expect(await profile.peek('img_1'), [1]);
      await feed.invalidateImage('img_1');

      expect(profile.cached('img_1'), isNull);
      expect(profile.cached('img_1', variant: 'original'), isNull);
      for (final file in files) {
        expect(await file.exists(), isFalse);
      }
      expect(
        await SpaceImageLoader(
          gateway,
          disk: MediaDiskCache(directory: root),
        ).peek('img_1'),
        isNull,
      );
    },
  );

  test('Space disk bytes never cross server or viewer', () async {
    final disk = MediaDiskCache(directory: root);
    final gateway = FakeSpaceGateway()
      ..imageBytes['same'] = Uint8List.fromList([1]);
    await SpaceImageLoader(gateway, disk: disk).load('same');
    for (final other in [
      FakeSpaceGateway(uri: 'http://other.test'),
      FakeSpaceGateway(account: '10000002'),
      FakeSpaceGateway(account: ''),
      FakeSpaceGateway(uri: 'file:///missing-upstream'),
    ]) {
      expect(await SpaceImageLoader(other, disk: disk).peek('same'), isNull);
    }
  });

  test(
    'Space deletion fences a response in flight from another loader',
    () async {
      final disk = MediaDiskCache(directory: root);
      final gateway = FakeSpaceGateway()
        ..imageBytes['img-1'] = spaceTinyPng
        ..imageCaptured = Completer<void>()
        ..imageGate = Completer<void>();
      final feed = SpaceImageLoader(gateway, disk: disk);
      final profile = SpaceImageLoader(gateway, disk: disk);
      final request = expectLater(
        profile.load('img-1'),
        throwsA(isA<SpaceImageInvalidated>()),
      );
      await gateway.imageCaptured!.future;
      await feed.invalidateImage('img-1');
      gateway.imageGate!.complete();
      await request;
      expect(await profile.peek('img-1'), isNull);
      expect(
        await root
            .list(recursive: true)
            .where((entry) => entry is File)
            .isEmpty,
        isTrue,
      );
    },
  );

  test(
    'Space replays an unseen post deletion after reopening the cache',
    () async {
      final oldGateway = FakeSpaceGateway()..imageBytes['img-1'] = spaceTinyPng;
      final oldDisk = MediaDiskCache(directory: root);
      final old = SpaceImageLoader(oldGateway, disk: oldDisk);
      await old.saveEventCursor(10);
      await old.load('img-1');
      final otherScope = FakeSpaceGateway(account: '10000002')
        ..imageBytes['img-1'] = spaceTinyPng;
      await SpaceImageLoader(otherScope, disk: oldDisk).load('img-1');

      final gateway = FakeSpaceGateway()
        ..overviewResult = spaceOverview(latestEventId: 11)
        ..eventPages.add(
          spaceEventPage([
            spaceEvent(eventId: 11, type: 'post.deleted'),
          ], nextEventId: 11),
        );
      final disk = MediaDiskCache(directory: root);
      final loader = SpaceImageLoader(gateway, disk: disk);
      final controller = SpaceController(
        gateway: gateway,
        store: SpaceLocalStore(scopeKey: gateway.scopeKey),
        images: loader,
        autoPoll: false,
      );
      addTearDown(controller.dispose);
      expect(await loader.peek('img-1'), spaceTinyPng);
      await controller.start();
      expect(await loader.peek('img-1'), isNull);
      expect(await loader.restoreEventCursor(11), 11);
      expect(
        await SpaceImageLoader(otherScope, disk: disk).peek('img-1'),
        spaceTinyPng,
      );
    },
  );

  for (final variant in ['thumb', 'original']) {
    test('detail not-found clears $variant from disk', () async {
      final post = spacePost(images: [spaceImage()]);
      final gateway = FakeSpaceGateway()
        ..posts[post.postId] = post
        ..imageBytes['img-1'] = spaceTinyPng;
      final loader = SpaceImageLoader(
        gateway,
        disk: MediaDiskCache(directory: root),
      );
      final controller = SpaceController(
        gateway: gateway,
        store: SpaceLocalStore(scopeKey: gateway.scopeKey),
        images: loader,
        autoPoll: false,
      );
      addTearDown(controller.dispose);
      await controller.start();
      await controller.openPost(post.postId);
      await loader.load('img-1', variant: variant);
      controller.closeDetail();
      gateway.posts.remove(post.postId);
      final detail = await controller.openPost(post.postId);
      expect(detail!.deleted, isTrue);
      expect(detail.post, isNull);
      expect(loader.cached('img-1', variant: variant), isNull);
      final cold = SpaceImageLoader(
        gateway,
        disk: MediaDiskCache(directory: root),
      );
      expect(
        await cold.peek('img-1', variant: variant),
        isNull,
        reason: 'detail already observed deletion',
      );
    });
  }

  test(
    'temporary detail failure recovers before refresh confirms deletion',
    () async {
      final post = spacePost(images: [spaceImage()]);
      final gateway = FakeSpaceGateway()
        ..posts[post.postId] = post
        ..imageBytes['img-1'] = spaceTinyPng;
      final loader = SpaceImageLoader(
        gateway,
        disk: MediaDiskCache(directory: root),
      );
      final controller = SpaceController(
        gateway: gateway,
        store: SpaceLocalStore(scopeKey: gateway.scopeKey),
        images: loader,
        autoPoll: false,
      );
      addTearDown(controller.dispose);
      await controller.start();
      await loader.load('img-1');
      gateway.failNext(
        'get_post',
        const AuthFailure(
          status: 503,
          code: 'upstream_unavailable',
          message: 'synthetic temporary failure',
        ),
      );
      final detail = (await controller.openPost(post.postId))!;
      expect(detail.offline, isTrue);
      expect(detail.deleted, isFalse);
      expect(await loader.peek('img-1'), spaceTinyPng);
      await detail.load();
      expect(detail.offline, isFalse);
      expect(detail.post?.postId, post.postId);
      gateway.posts.remove(post.postId);
      await detail.refreshFacts();
      expect(detail.deleted, isTrue);
      expect(detail.post, isNull);
      final cold = SpaceImageLoader(
        gateway,
        disk: MediaDiskCache(directory: root),
      );
      expect(await cold.peek('img-1'), isNull);
    },
  );

  test(
    'duplicate deletion after a cold detail 404 keeps other images',
    () async {
      final gateway = FakeSpaceGateway()
        ..imageBytes['img-1'] = spaceTinyPng
        ..imageBytes['unrelated'] = spaceTinyPng;
      final prior = SpaceImageLoader(
        gateway,
        disk: MediaDiskCache(directory: root),
      );
      await prior.saveEventCursor(10);
      await prior.load('img-1');

      final loader = SpaceImageLoader(
        gateway,
        disk: MediaDiskCache(directory: root),
      );
      final controller = SpaceController(
        gateway: gateway,
        store: SpaceLocalStore(scopeKey: gateway.scopeKey),
        images: loader,
        autoPoll: false,
      );
      addTearDown(controller.dispose);
      await controller.start();
      expect(await loader.peek('img-1'), spaceTinyPng);
      final missing = (await controller.openPost('post-1'))!;
      expect(missing.deleted, isTrue);
      expect(await loader.peek('img-1'), isNull);
      await loader.load('unrelated');
      gateway.eventPages.add(
        spaceEventPage([
          spaceEvent(eventId: 11, type: 'post.deleted'),
        ], nextEventId: 11),
      );
      await controller.pollEventsOnce();

      final cold = SpaceImageLoader(
        gateway,
        disk: MediaDiskCache(directory: root),
      );
      expect(await cold.peek('img-1'), isNull);
      expect(await cold.peek('unrelated'), spaceTinyPng);
      expect(await cold.restoreEventCursor(11), 11);
    },
  );

  test(
    'media disk rebuilds the LRU safely with special IDs and purges one scope',
    () async {
      final server = Uri.parse('https://bb.test');
      final scope = PrivateCacheScope.of(server, 'a_b')!;
      final other = PrivateCacheScope.of(server, 'a:b')!;
      final legacy = await File('${root.path}/original_old_id.bin')
          .writeAsString('legacy');
      final first = scope.key('space-original', 'a_b|:é/..');
      final second = scope.key('space-original', 'a|b_:é/..');
      final survivor = other.key('space-original', first.id);
      final disk = MediaDiskCache(directory: root);
      final bytes = Uint8List(100);
      await disk.write(first, bytes);
      await disk.write(second, bytes);
      await disk.write(survivor, bytes);
      expect(await disk.read(scope.key('space-original', 'old_id')), isNull);
      final files = await scope
          .directory(root)
          .list()
          .where((entry) => entry is File)
          .cast<File>()
          .toList();
      for (final file in files) {
        final data = await file.readAsBytes();
        final length = ByteData.sublistView(data).getUint32(0);
        final key = String.fromCharCodes(data.sublist(4, 4 + length));
        await file.setLastModified(
          DateTime.utc(2020, 1, key.contains('a_b|') ? 1 : 2),
        );
      }
      final cold = MediaDiskCache(
        directory: root,
        maxBytes: disk.byteCount - 1,
      );
      expect(
        await cold.read(first),
        isNull,
        reason: 'oldest file is evicted on restart',
      );
      expect(await cold.read(second), bytes);
      expect(await cold.read(survivor), bytes);
      await cold.clearScope(scope);
      expect(await scope.directory(root).exists(), isFalse);
      expect(await legacy.exists(), isFalse);
      expect(await cold.read(survivor), bytes);
    },
  );

  test('personal and group avatar partitions fence viewers, servers and invalidation', () async {
    final server = Uri.parse('https://bb.test');
    final otherServer = Uri.parse('https://remote.test');
    final avatarRoot = Directory.fromUri(root.uri.resolve('avatar-cache/'));
    final groupRoot = Directory.fromUri(
      root.uri.resolve('group-avatar-cache/'),
    );
    const target = 'group:42_A/../群';
    for (final directory in [avatarRoot, groupRoot]) {
      AvatarCache cache(Uri host, String viewer) => AvatarCache.onDisk(
        directory: directory,
        scope: () => PrivateCacheScope.of(host, viewer),
        maxEntries: 1,
      );
      final first = cache(server, 'viewer_a');
      await first.write(target, Uint8List.fromList([1]), 'v1');
      await first.write('another', Uint8List.fromList([2]), 'v2');
      expect((await first.read(target))?.bytes, [
        1,
      ], reason: 'disk refills the memory LRU');
      expect(await cache(server, 'viewer_b').read(target), isNull);
      expect(await cache(otherServer, 'viewer_a').read(target), isNull);
      await cache(
        otherServer,
        'viewer_a',
      ).write(target, Uint8List.fromList([3]), 'v3');
      await first.clearScope(PrivateCacheScope.of(server, 'viewer_a'));
      expect(await cache(server, 'viewer_a').read(target), isNull);
      expect((await cache(otherServer, 'viewer_a').read(target))?.bytes, [3]);
    }
  });

  test('avatar filenames preserve distinct accounts and variants', () async {
    PrivateCacheScope? scope() =>
        PrivateCacheScope.of(Uri.parse('https://bb.test'), 'viewer');
    final cache = AvatarCache.onDisk(directory: root, scope: scope);
    await cache.write('a_b', Uint8List.fromList([1]), 'v1', thumb: true);
    await cache.write('a_b-thumb', Uint8List.fromList([2]), 'v2');
    final cold = AvatarCache.onDisk(directory: root, scope: scope);
    expect((await cold.read('a_b', thumb: true))?.bytes, [1]);
    expect((await cold.read('a_b-thumb'))?.bytes, [2]);
  });
}
