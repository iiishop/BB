/// Per-account, per-group complete device cache for federated group media.
///
/// Mirrors `server/contract/federation-media-v1.md`:
/// - Strictly scoped by `(account, group.instanceId, group.groupId, messageId, mediaId)`.
/// - Only promotes completely verified (`sha256` per chunk + final `byte_size`)
///   files so partial downloads can never become cache hits.
/// - Supports immediate revocation cleanup per `(account, group)`.
library;

import 'dart:io';
import 'dart:typed_data';

import '../models/federation_directory_models.dart';

class FederatedMediaCache {
  FederatedMediaCache({this.directory});

  /// Explicit directory for tests or custom app storage root.
  final Directory? directory;

  Directory? _dir;
  bool _unavailable = false;
  final Map<String, Uint8List> _memoryFallback = <String, Uint8List>{};

  static String _safeToken(String value) =>
      value.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');

  static String _memoryKey(
    String account,
    FederatedGroupRef group,
    String messageId,
    String mediaId,
  ) =>
      '$account\u0001${group.instanceId}\u0001${group.groupId}\u0001$messageId\u0001$mediaId';

  static String _memoryGroupPrefix(String account, FederatedGroupRef group) =>
      '$account\u0001${group.instanceId}\u0001${group.groupId}\u0001';

  Future<void> _ensureReady() async {
    if (_dir != null || _unavailable) {
      return;
    }
    final Directory? configured = directory;
    if (configured == null) {
      _unavailable = true;
      return;
    }
    try {
      if (!configured.existsSync()) {
        configured.createSync(recursive: true);
      }
      _dir = configured;
    } catch (_) {
      _dir = null;
      _unavailable = true;
    }
  }

  Directory? _groupDir(
    Directory root,
    String account,
    FederatedGroupRef group,
  ) {
    final String p =
        '${root.path}${Platform.pathSeparator}${_safeToken(account)}${Platform.pathSeparator}${_safeToken(group.instanceId)}${Platform.pathSeparator}${_safeToken(group.groupId)}';
    return Directory(p);
  }

  File _finalFile(Directory groupDir, String messageId, String mediaId) => File(
    '${groupDir.path}${Platform.pathSeparator}${_safeToken(messageId)}_${_safeToken(mediaId)}.bin',
  );

  File _stagingFile(
    Directory groupDir,
    String messageId,
    String mediaId,
  ) => File(
    '${groupDir.path}${Platform.pathSeparator}${_safeToken(messageId)}_${_safeToken(mediaId)}.tmp',
  );

  /// Returns cached complete bytes when present and matching [expectedByteSize],
  /// or `null` on a cache miss. Partial `.tmp` files are never returned.
  Future<Uint8List?> readComplete({
    required String account,
    required FederatedGroupRef group,
    required String messageId,
    required String mediaId,
    int? expectedByteSize,
  }) async {
    await _ensureReady();
    final String memKey = _memoryKey(account, group, messageId, mediaId);
    final Directory? root = _dir;
    if (root == null) {
      final Uint8List? cached = _memoryFallback[memKey];
      if (cached == null) {
        return null;
      }
      if (expectedByteSize != null && cached.length != expectedByteSize) {
        _memoryFallback.remove(memKey);
        return null;
      }
      return cached;
    }
    final Directory? gDir = _groupDir(root, account, group);
    if (gDir == null || !gDir.existsSync()) {
      return null;
    }
    final File file = _finalFile(gDir, messageId, mediaId);
    if (!file.existsSync()) {
      return null;
    }
    try {
      final Uint8List bytes = await file.readAsBytes();
      if (expectedByteSize != null && bytes.length != expectedByteSize) {
        try {
          file.deleteSync();
        } catch (_) {}
        return null;
      }
      return bytes;
    } catch (_) {
      return null;
    }
  }

  /// Writes verified complete bytes atomically via `.tmp` staging before rename.
  Future<void> commitVerified({
    required String account,
    required FederatedGroupRef group,
    required String messageId,
    required String mediaId,
    required Uint8List bytes,
  }) async {
    await _ensureReady();
    final String memKey = _memoryKey(account, group, messageId, mediaId);
    final Directory? root = _dir;
    if (root == null) {
      _memoryFallback[memKey] = bytes;
      return;
    }
    final Directory gDir = _groupDir(root, account, group)!;
    if (!gDir.existsSync()) {
      gDir.createSync(recursive: true);
    }
    final File staging = _stagingFile(gDir, messageId, mediaId);
    final File target = _finalFile(gDir, messageId, mediaId);
    try {
      await staging.writeAsBytes(bytes, flush: true);
      if (target.existsSync()) {
        target.deleteSync();
      }
      staging.renameSync(target.path);
    } catch (_) {
      try {
        if (staging.existsSync()) {
          staging.deleteSync();
        }
      } catch (_) {}
    }
  }

  /// Removes all cached media items belonging to `(account, group)` (e.g. on
  /// group leave, kick, or grant revision/visibility change).
  Future<void> purgeGroup({
    required String account,
    required FederatedGroupRef group,
  }) async {
    await _ensureReady();
    final String prefix = _memoryGroupPrefix(account, group);
    _memoryFallback.removeWhere((String key, _) => key.startsWith(prefix));
    final Directory? root = _dir;
    if (root == null) {
      return;
    }
    final Directory? gDir = _groupDir(root, account, group);
    if (gDir != null && gDir.existsSync()) {
      try {
        gDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}
