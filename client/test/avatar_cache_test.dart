import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/services/avatar_cache.dart';
import 'package:bb_client/services/private_cache_scope.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _bytes(int seed) => Uint8List.fromList(<int>[seed, seed, seed]);

PrivateCacheScope? _scope() =>
    PrivateCacheScope.of(Uri.parse('https://cache.test'), 'viewer');

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bb-avatar-cache-');
  });

  tearDown(() async {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });

  test('memory cache returns the stored bytes and version', () async {
    final AvatarCache cache = AvatarCache();
    await cache.write('12345678', _bytes(1), 'v1');
    final CachedAvatar? cached = await cache.read('12345678');
    expect(cached?.version, 'v1');
    expect(cached?.bytes, _bytes(1));
  });

  test('invalidate removes both memory and disk entries', () async {
    final AvatarCache cache = AvatarCache.onDisk(
      directory: directory,
      scope: _scope,
    );
    await cache.write('12345678', _bytes(1), 'v1');
    final files = await directory
        .list(recursive: true)
        .where((entry) => entry is File)
        .toList();
    expect(files, hasLength(1));
    await cache.invalidate('12345678');
    expect(await cache.read('12345678'), isNull);
    expect(await files.single.exists(), isFalse);
  });

  test('disk cache survives a new cache instance', () async {
    final AvatarCache first = AvatarCache.onDisk(
      directory: directory,
      scope: _scope,
    );
    await first.write('12345678', _bytes(7), 'v7');
    final AvatarCache second = AvatarCache.onDisk(
      directory: directory,
      scope: _scope,
    );
    final CachedAvatar? cached = await second.read('12345678');
    expect(cached?.bytes, _bytes(7));
    expect(cached?.version, 'v7');
  });

  test('a cold disk read repopulates the memory LRU', () async {
    final disk = AvatarCache.onDisk(directory: directory, scope: _scope);
    await disk.write('12345678', _bytes(7), 'v7');
    final reopened = AvatarCache.onDisk(directory: directory, scope: _scope);
    final cold = await reopened.read('12345678');
    expect(cold?.bytes, _bytes(7));
    final record = await directory
        .list(recursive: true)
        .where((entry) => entry is File)
        .single;
    await record.delete();
    expect(await reopened.read('12345678'), same(cold));
    expect(
      await AvatarCache.onDisk(
        directory: directory,
        scope: _scope,
      ).read('12345678'),
      isNull,
    );
  });

  test('legacy avatar files with a valid version are ignored', () async {
    final AvatarCache cache = AvatarCache.onDisk(
      directory: directory,
      scope: _scope,
    );
    await directory.create(recursive: true);
    await File('${directory.path}${Platform.pathSeparator}12345678.png')
        .writeAsBytes(_bytes(3));
    await File('${directory.path}/12345678.version').writeAsString('v3');
    expect(await cache.read('12345678'), isNull);
  });

  test('memory cache is bounded (LRU)', () async {
    final AvatarCache cache = AvatarCache(maxEntries: 2);
    await cache.write('11111111', _bytes(1), 'v1');
    await cache.write('22222222', _bytes(2), 'v2');
    // Touch the first entry so the second becomes the eviction candidate.
    expect(await cache.read('11111111'), isNotNull);
    await cache.write('33333333', _bytes(3), 'v3');
    expect(await cache.read('22222222'), isNull);
    expect(await cache.read('11111111'), isNotNull);
    expect(await cache.read('33333333'), isNotNull);
  });

  test('original and derivative are cached separately', () async {
    final AvatarCache cache = AvatarCache.onDisk(
      directory: directory,
      scope: _scope,
    );
    await cache.write('12345678', _bytes(1), 'v1');
    await cache.write('12345678', _bytes(2), 'v1-thumb.jpg', thumb: true);

    final CachedAvatar? original = await cache.read('12345678');
    final CachedAvatar? thumb = await cache.read('12345678', thumb: true);
    expect(original?.bytes, _bytes(1));
    expect(thumb?.bytes, _bytes(2));
    expect(thumb?.version, 'v1-thumb.jpg');

    // A replacement drops both, so a new upload cannot leave a stale derivative.
    await cache.invalidate('12345678');
    expect(await cache.read('12345678'), isNull);
    expect(await cache.read('12345678', thumb: true), isNull);
  });

  test('derivative survives a new cache instance on disk', () async {
    await AvatarCache.onDisk(
      directory: directory,
      scope: _scope,
    ).write('12345678', _bytes(3), 'v2-thumb.jpg', thumb: true);
    final CachedAvatar? cached = await AvatarCache.onDisk(
      directory: directory,
      scope: _scope,
    ).read('12345678', thumb: true);
    expect(cached?.bytes, _bytes(3));
    expect(cached?.version, 'v2-thumb.jpg');
    // The original slot stays empty: the two variants never collide.
    expect(
      await AvatarCache.onDisk(
        directory: directory,
        scope: _scope,
      ).read('12345678'),
      isNull,
    );
  });
}
