import 'dart:io';

import 'auth_session.dart';
import 'avatar_cache.dart';
import 'chat_ledger.dart';
import 'download_manager.dart';
import 'media_disk_cache.dart';
import 'private_cache_scope.dart';

/// The production layout and cleanup for private, re-downloadable files.
/// Flutter and the standalone client build these stores in the same place.
class ClientPrivateCaches {
  ClientPrivateCaches({
    required File sessionFile,
    required this.server,
    required AuthSession session,
    Directory? avatarRoot,
    Directory? chatRoot,
    Future<Directory?> Function()? legacyMediaRoot,
  }) {
    final root = sessionFile.parent.uri;
    PrivateCacheScope? viewer() =>
        PrivateCacheScope.of(server, session.identity?.account);
    avatars = AvatarCache.onDisk(
      directory: avatarRoot ?? Directory.fromUri(root.resolve('avatar-cache/')),
      scope: viewer,
    );
    groupAvatars = AvatarCache.onDisk(
      directory: Directory.fromUri(root.resolve('group-avatar-cache/')),
      scope: viewer,
    );
    media = MediaDiskCache(
      directory: Directory.fromUri(root.resolve('space-media/')),
      legacyRoot: legacyMediaRoot,
    );
    chatDirectory = chatRoot ?? Directory.fromUri(root.resolve('chat-cache/'));
    _legacyLedger = File.fromUri(root.resolve('chat-ledger.json'));
  }

  final Uri server;
  late final AvatarCache avatars;
  late final AvatarCache groupAvatars;
  late final MediaDiskCache media;
  late final Directory chatDirectory;
  late final File _legacyLedger;

  Future<ChatLedger> openLedger({required bool claimLegacy}) =>
      ChatLedger.forServer(_legacyLedger, server, claimLegacy: claimLegacy);

  Future<void> clearAccount(
    String? account, {
    required DownloadManager downloads,
  }) async {
    final scope = PrivateCacheScope.of(server, account);
    await Future.wait([
      avatars.clearScope(scope),
      groupAvatars.clearScope(scope),
      media.clearScope(scope),
      downloads.clearPrivateCache(scope, legacyLedger: _legacyLedger),
      downloads.ledger.clearMigrationBackups(_legacyLedger),
    ]);
  }
}
