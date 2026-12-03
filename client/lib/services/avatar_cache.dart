import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'private_cache_scope.dart';

/// Cached avatar bytes and the server version they were fetched for.
class CachedAvatar {
  const CachedAvatar({required this.bytes, required this.version});

  final Uint8List bytes;
  final String version;
}

/// Avatar cache contract (memory is always used; disk is optional).
///
/// `thumb` selects the small derivative used by lists and bubbles. The original
/// and the derivative are cached separately: they have different bytes, different
/// ETags, and a client may legitimately hold both.
abstract class AvatarCacheStore {
  Future<CachedAvatar?> read(String account, {bool thumb = false});

  Future<void> write(
    String account,
    Uint8List bytes,
    String version, {
    bool thumb = false,
  });

  Future<void> invalidate(String account);
}

/// Bounded in-memory LRU cache with an optional disk mirror.
///
/// The server remains the single source of truth: the cache is only reused
/// after a `304 Not Modified` for the stored `avatar_version`. Opening another
/// user's Profile and every MCP `view_avatar` still call the server.
class AvatarCache implements AvatarCacheStore {
  AvatarCache({this.maxEntries = 24}) : directory = null, scope = null;

  AvatarCache.onDisk({
    required Directory this.directory,
    required this.scope,
    this.maxEntries = 24,
  });

  /// Without an authenticated viewer, entries can only live in memory.
  final Directory? directory;
  final PrivateCacheScope? Function()? scope;
  final int maxEntries;
  final _memory = <String, CachedAvatar>{};
  Future<void>? _tail;

  Future<T> _ordered<T>(Future<T> Function() action) async {
    final previous = _tail;
    final release = Completer<void>();
    _tail = release.future;
    try {
      if (previous != null) await previous;
      return await action();
    } finally {
      if (identical(_tail, release.future)) _tail = null;
      release.complete();
    }
  }

  String _key(String account, bool thumb) => jsonEncode([account, thumb]);
  String _memoryKey(PrivateCacheScope? viewer, String key) =>
      '${viewer?.tag ?? ''}|$key';

  Directory? _partition(PrivateCacheScope? viewer) {
    final root = directory;
    return root == null ? null : viewer?.directory(root);
  }

  File _record(Directory partition, String key) =>
      File.fromUri(partition.uri.resolve('${cachePathToken(key)}.avatar'));

  @override
  Future<CachedAvatar?> read(String account, {bool thumb = false}) {
    final viewer = scope?.call();
    final key = _key(account, thumb);
    final memoryKey = _memoryKey(viewer, key);
    return _ordered(() async {
      final cached = _memory.remove(memoryKey);
      if (cached != null) {
        _memory[memoryKey] = cached;
        return cached;
      }
      final partition = _partition(viewer);
      if (partition == null) return null;
      try {
        final data = jsonDecode(await _record(partition, key).readAsString());
        if (data is! Map || data['key'] != key) return null;
        final version = data['version'];
        final encoded = data['bytes'];
        if (version is! String || version.isEmpty || encoded is! String) {
          return null;
        }
        final bytes = base64Decode(encoded);
        if (bytes.isEmpty) return null;
        final cached = CachedAvatar(bytes: bytes, version: version);
        _remember(memoryKey, cached);
        return cached;
      } on IOException {
        return null;
      } on FormatException {
        return null;
      }
    });
  }

  @override
  Future<void> write(
    String account,
    Uint8List bytes,
    String version, {
    bool thumb = false,
  }) {
    if (bytes.isEmpty || version.isEmpty) return Future<void>.value();
    final viewer = scope?.call();
    final key = _key(account, thumb);
    return _ordered(() async {
      _remember(
        _memoryKey(viewer, key),
        CachedAvatar(bytes: bytes, version: version),
      );
      final partition = _partition(viewer);
      if (partition == null) return;
      final record = _record(partition, key);
      final nonce = Random.secure().nextInt(1 << 32);
      final temporary = File('${record.path}.$pid.$nonce.tmp');
      try {
        await partition.create(recursive: true);
        await temporary.writeAsString(
          jsonEncode({
            'key': key,
            'version': version,
            'bytes': base64Encode(bytes),
          }),
        );
        await temporary.rename(record.path);
      } on IOException {
        // A cache write failure must leave fetched avatars usable.
      } finally {
        try {
          if (await temporary.exists()) await temporary.delete();
        } on IOException {
          // Only complete .avatar records can be read.
        }
      }
    });
  }

  @override
  Future<void> invalidate(String account) {
    final viewer = scope?.call();
    return _ordered(() async {
      final partition = _partition(viewer);
      for (final thumb in [false, true]) {
        final key = _key(account, thumb);
        _memory.remove(_memoryKey(viewer, key));
        if (partition == null) continue;
        try {
          final record = _record(partition, key);
          if (await record.exists()) await record.delete();
        } on IOException {
          // Callers revalidate the cached version with the server.
        }
      }
    });
  }

  Future<void> clearScope(PrivateCacheScope? viewer) => _ordered(() async {
    if (viewer != null) {
      _memory.removeWhere((key, _) => key.startsWith('${viewer.tag}|'));
      final partition = _partition(viewer);
      if (partition != null &&
          await FileSystemEntity.type(partition.path, followLinks: false) ==
              FileSystemEntityType.directory) {
        await partition.delete(recursive: true);
      }
    }
    final root = directory;
    if (root == null || !await root.exists()) return;
    await for (final entry in root.list(followLinks: false)) {
      if (entry is File &&
          (entry.path.endsWith('.png') ||
              entry.path.endsWith('.version') ||
              RegExp(r'\.png\.\d+\.\d+\.tmp$').hasMatch(entry.path))) {
        await entry.delete();
      }
    }
  });

  void _remember(String key, CachedAvatar cached) {
    _memory.remove(key);
    _memory[key] = cached;
    while (_memory.length > maxEntries) {
      _memory.remove(_memory.keys.first);
    }
  }
}
