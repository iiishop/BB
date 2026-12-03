import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Stable cache partition for one server and authenticated viewer.
class PrivateCacheScope {
  PrivateCacheScope._(this.tag);

  static PrivateCacheScope? of(Uri? server, String? account) {
    if (server == null ||
        (server.scheme != 'http' && server.scheme != 'https') ||
        server.host.isEmpty ||
        account == null ||
        account.trim().isEmpty) {
      return null;
    }
    return PrivateCacheScope._(
      cachePathToken(jsonEncode([server.toString(), account])),
    );
  }

  final String tag;

  Directory directory(Directory root) =>
      Directory.fromUri(root.uri.resolve('private-v1/$tag/'));

  MediaCacheKey key(String category, String id) =>
      MediaCacheKey._(this, category, id);
}

final class MediaCacheKey {
  const MediaCacheKey._(this.scope, this.category, this.id);

  final PrivateCacheScope scope;
  final String category;
  final String id;

  String get storageKey => '${scope.tag}|${jsonEncode(category)}|$id';

  @override
  bool operator ==(Object other) =>
      other is MediaCacheKey && storageKey == other.storageKey;

  @override
  int get hashCode => storageKey.hashCode;
}

/// Fixed-length, case-insensitive filesystem name. Cache records also store
/// their original keys, for validation and to rebuild the disk index.
String cachePathToken(String key) =>
    sha256.convert(utf8.encode(key)).toString();
