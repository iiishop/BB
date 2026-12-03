import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'conversation_access.dart';
import 'private_cache_scope.dart';

/// Shared LRU across Space and chat. Each record stores its exact key so a cold
/// start can reconstruct the index without interpreting filenames as IDs.
class MediaDiskCache {
  MediaDiskCache({
    this.maxBytes = 256 * 1024 * 1024,
    this.directory,
    this.legacyRoot,
  });

  final Future<Directory?> Function()? legacyRoot;

  final int maxBytes;
  final Directory? directory;
  Directory? _dir;
  Future<void>? _tail;
  int _bytes = 0;
  final Map<String, int> _sizes = <String, int>{};

  static final RegExp _scopeTag = RegExp(r'^[a-f0-9]{64}$');
  static final RegExp _scopedKey = RegExp(r'^[a-f0-9]{64}\|');

  Future<T> _ordered<T>(Future<T> Function() action) async {
    final Future<void>? previous = _tail;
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

  Future<void> _prepare() async {
    if (_dir != null) return;
    final root = directory;
    if (root == null) return;
    final dir = Directory.fromUri(root.uri.resolve('private-v1/'));
    if (await dir.exists()) {
      final records = <({String key, FileStat stat})>[];
      await for (final partition in dir.list(followLinks: false)) {
        if (partition is! Directory) continue;
        final tag = partition.uri.pathSegments
            .where((part) => part.isNotEmpty)
            .last;
        if (!_scopeTag.hasMatch(tag)) continue;
        await for (final entity in partition.list(followLinks: false)) {
          if (entity is! File || !entity.path.endsWith('.bin')) continue;
          final record = _readHeader(entity);
          if (record != null && record.key.startsWith('$tag|')) {
            records.add(record);
          }
        }
      }
      records.sort((a, b) => a.stat.modified.compareTo(b.stat.modified));
      for (final record in records) {
        _touch(record.key, record.stat.size);
      }
    }
    _dir = dir;
    await _evict();
  }

  ({String key, FileStat stat})? _readHeader(File file) {
    try {
      final handle = file.openSync();
      try {
        final lengthBytes = handle.readSync(4);
        if (lengthBytes.length != 4) return null;
        final length = ByteData.sublistView(lengthBytes).getUint32(0);
        final stat = file.statSync();
        if (length == 0 || length > stat.size - 4) return null;
        final key = utf8.decode(handle.readSync(length));
        if (!_scopedKey.hasMatch(key) ||
            file.uri.pathSegments.last != '${cachePathToken(key)}.bin') {
          return null;
        }
        return (key: key, stat: stat);
      } finally {
        handle.closeSync();
      }
    } on IOException {
      return null;
    } on FormatException {
      return null;
    }
  }

  File _file(String key) => File.fromUri(
    _dir!.uri.resolve('${key.substring(0, 64)}/${cachePathToken(key)}.bin'),
  );

  Future<Uint8List?> read(MediaCacheKey media) async {
    final key = media.storageKey;
    return _ordered(() async {
      try {
        await _prepare();
        if (_dir == null) return null;
        final file = _file(key);
        if (!await file.exists()) {
          _forget(key);
          return null;
        }
        final data = await file.readAsBytes();
        if (data.length < 4) return null;
        final length = ByteData.sublistView(data).getUint32(0);
        if (length > data.length - 4 ||
            utf8.decode(data.sublist(4, 4 + length)) != key) {
          return null;
        }
        _touch(key, data.length);
        try {
          await file.setLastModified(DateTime.now());
        } on IOException {
          // Preserve the in-process LRU on a read-only filesystem.
        }
        return Uint8List.sublistView(data, 4 + length);
      } on IOException {
        return null;
      } on FormatException {
        return null;
      }
    });
  }

  Future<void> write(MediaCacheKey media, Uint8List bytes) async {
    final key = media.storageKey;
    await _ordered(() async {
      File? temporary;
      try {
        await _prepare();
        final dir = _dir;
        if (dir == null) return;
        final file = _file(key);
        await file.parent.create(recursive: true);
        final nonce = Random.secure().nextInt(1 << 32);
        temporary = File('${file.path}.$pid.$nonce.tmp');
        final name = utf8.encode(key);
        final length = ByteData(4)..setUint32(0, name.length);
        final record = BytesBuilder(copy: false)
          ..add(length.buffer.asUint8List())
          ..add(name)
          ..add(bytes);
        final size = record.length;
        await temporary.writeAsBytes(record.takeBytes());
        await temporary.rename(file.path);
        _touch(key, size);
        await _evict();
      } on IOException catch (error) {
        stderr.writeln('[media-cache] 写入失败：${error.runtimeType}');
      } finally {
        if (temporary != null) {
          try {
            if (await temporary.exists()) await temporary.delete();
          } on IOException {
            // The index only admits complete .bin records.
          }
        }
      }
    });
  }

  Future<void> delete(MediaCacheKey media) async {
    final key = media.storageKey;
    await _ordered(() async {
      await _prepare();
      await _delete(key);
    });
  }

  Future<void> clearCategories(
    PrivateCacheScope scope,
    Set<String> categories,
  ) => _ordered(() async {
    await _prepare();
    final prefixes = categories.map(
      (category) => scope.key(category, '').storageKey,
    );
    final targets = _sizes.keys
        .where((key) => prefixes.any(key.startsWith))
        .toList();
    for (final key in targets) {
      await _delete(key);
    }
  });

  Future<void> clearScope(PrivateCacheScope? scope) => _ordered(() async {
    await _prepare();
    final root = directory;
    if (scope != null && root != null) {
      final partition = scope.directory(root);
      if (await FileSystemEntity.type(partition.path, followLinks: false) ==
          FileSystemEntityType.directory) {
        await partition.delete(recursive: true);
      }
      for (final key
          in _sizes.keys
              .where((key) => key.startsWith('${scope.tag}|'))
              .toList()) {
        _forget(key);
      }
    }
    for (final root in [directory, await legacyRoot?.call()]) {
      if (root == null || !await root.exists()) continue;
      await for (final entry in root.list(followLinks: false)) {
        if (entry is File && entry.path.endsWith('.bin')) await entry.delete();
      }
    }
  });

  Future<void> _delete(String key) async {
    if (_dir == null) return;
    final file = _file(key);
    if (await file.exists()) await file.delete();
    _forget(key);
  }

  void _forget(String key) => _bytes -= _sizes.remove(key) ?? 0;

  void _touch(String key, int size) {
    _forget(key);
    _sizes[key] = size;
    _bytes += size;
  }

  Future<void> _evict() async {
    while (_bytes > maxBytes && _sizes.isNotEmpty) {
      final oldest = _sizes.keys.first;
      try {
        await _delete(oldest);
      } on FileSystemException {
        _forget(oldest);
      }
    }
  }

  int get byteCount => _bytes;
  int get entryCount => _sizes.length;
}

String chatOriginalCategory(String conversationId) =>
    'chat-original:$conversationId';

/// Revocation removes a whole conversation, including files from earlier runs.
ConversationCachePurger registerDiskCachePurger({
  required ConversationAccessController access,
  required MediaDiskCache disk,
  required Uri serverUri,
}) {
  Future<void> purger(
    String account,
    String conversationId,
    Set<String> _,
  ) async {
    final scope = PrivateCacheScope.of(serverUri, account);
    if (scope == null) return;
    await disk.clearCategories(scope, {chatOriginalCategory(conversationId)});
  }

  access.registerPurger(purger);
  return purger;
}
