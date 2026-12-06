import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/auth_models.dart';
import '../models/chat_models.dart';
import 'auth_session.dart';
import 'chat_api_client.dart';
import 'chat_ledger.dart';
import 'client_identity.dart';
import 'private_cache_scope.dart';
import 'media_source.dart';

class _Recovery {
  const _Recovery({this.task}) : blocked = false, normal = false;
  const _Recovery.blocked() : task = null, blocked = true, normal = false;
  const _Recovery.normal() : task = null, blocked = false, normal = true;

  final DownloadTask? task;
  final bool blocked;
  final bool normal;
}

/// Async attachment downloads owned by the client.
///
/// A start call only reserves a path and persists the task; bytes are fetched
/// afterwards. Completion/failure is appended to the originating consumer
/// session's durable local event feed, so a plugin can wake the exact session
/// that asked for the file.
class DownloadManager {
  DownloadManager({
    required this.api,
    required this.session,
    required this.ledger,
    required this.cacheRoot,
    required this.onEvent,
    this.fetchScoped,
  });

  final ChatApiClient api;
  final AuthSession session;
  final ChatLedger ledger;
  final Directory cacheRoot;
  final Future<void> Function(LocalEvent event) onEvent;
  final Future<Uint8List> Function(AuthIdentity, MediaResourceRef)? fetchScoped;

  final Map<String, Future<void>> _active = <String, Future<void>>{};
  Future<void> _tail = Future<void>.value();
  bool _disposed = false;

  Future<T> _locked<T>(Future<T> Function() action) {
    final Completer<void> gate = Completer<void>();
    final Future<void> previous = _tail;
    _tail = gate.future;
    return previous.then((_) async {
      try {
        return await action();
      } finally {
        gate.complete();
      }
    });
  }

  Future<DownloadTask> start({
    required String operationId,
    required String consumerSession,
    required String mediaId,
    String? directory,
    ExpectedIdentity? expectedIdentity,
    Attachment? attachment,
    Future<Uint8List> Function()? loadOriginal,
    void Function()? requireAccess,
    MediaResourceRef? sourceRef,
  }) async {
    if (!_operationIdPattern.hasMatch(operationId)) {
      throw _validation('operation_id 只能包含 A-Z a-z 0-9 _ -，长度 1–128');
    }
    if (consumerSession.trim().isEmpty || consumerSession.length > 200) {
      throw _validation('consumer_session 无效');
    }
    final captured = session.identity;
    if (captured == null) throw unauthenticated;
    final account = captured.account;

    Future<DownloadTask?> existing() async {
      if (!session.isCurrent(captured)) throw staleIdentity;
      requireAccess?.call();
      final id = await ledger.downloadTaskForOperation(account, operationId);
      if (id == null) return null;
      final prior = await ledger.download(account, id);
      if (!session.isCurrent(captured)) throw staleIdentity;
      requireAccess?.call();
      if (prior == null) throw upstreamMalformed;
      if (prior.mediaId != null && prior.mediaId != mediaId) {
        throw _conflict('operation_id 已用于另一份附件');
      }
      if (prior.sourceRef != sourceRef) {
        throw _conflict('operation_id 已用于另一份附件引用');
      }
      if (prior.consumerSession != consumerSession) {
        throw _conflict('operation_id 已绑定另一个会话');
      }
      if (!prior.status.terminal) {
        _spawn(
          captured,
          prior,
          resumed: true,
          loadOriginal: loadOriginal,
          requireAccess: requireAccess,
        );
      }
      return prior;
    }

    final prior = await _locked(existing);
    if (prior != null) return prior;
    if (mediaId.isEmpty ||
        (attachment != null && attachment.mediaId != mediaId)) {
      throw _validation('media_id 无效');
    }
    // Keep the network outside the filesystem lock so logout can clean up
    // even while a download probe or transfer is stalled.
    final probe = attachment == null
        ? await api.probeMedia(token: captured.token, mediaId: mediaId)
        : null;
    return _locked(() async {
      final prior = await existing();
      if (prior != null) return prior;
      final kind = attachment?.kind ?? attachmentKindForMime(probe!.mimeType);
      final filename = sanitizeFilename(
        attachment?.filename ??
            probe?.filename ??
            'attachment-${_short(mediaId)}',
      );
      final privateCache = directory == null || directory.trim().isEmpty;
      final targetDirectory = await _resolveDirectory(
        directory,
        kind,
        account,
        sourceRef,
      );
      if (!session.isCurrent(captured)) throw staleIdentity;
      requireAccess?.call();
      final planned = await _reserve(targetDirectory, filename);
      final task = DownloadTask(
        taskId: _taskId(),
        operationId: operationId,
        consumerSession: consumerSession,
        status: DownloadStatus.pending,
        plannedPath: planned.path,
        mediaId: mediaId,
        kind: kind,
        filename: filename,
        originIdentity: expectedIdentity?.toJson(),
        privateCache: privateCache,
        sourceRef: sourceRef,
      );
      // Once reserved, record ownership even if logout began during reserve.
      // Cleanup has to distinguish this accepted work from a disposable file.
      await ledger.saveDownload(account, task);
      await ledger.saveDownloadOperation(account, operationId, task.taskId);
      _spawn(
        captured,
        task,
        loadOriginal: loadOriginal,
        requireAccess: requireAccess,
      );
      return task;
    });
  }

  Future<DownloadTask?> get({
    required String taskId,
    required String consumerSession,
  }) {
    return _locked(() async {
      final AuthIdentity? captured = session.identity;
      if (captured == null) {
        throw unauthenticated;
      }
      final String account = captured.account;
      final DownloadTask? task = await ledger.download(account, taskId);
      if (task == null || task.consumerSession != consumerSession) {
        return null;
      }
      if (task.status.terminal && !_active.containsKey(task.taskId)) {
        // Repair a terminal task whose event commit was interrupted, and
        // deliver it if a previous account switch deferred it.
        final LocalEvent event = _terminalEvent(account, task);
        await ledger.finishDownload(account: account, task: task, event: event);
        try {
          await onEvent(event);
        } catch (_) {
          // Pending delivery remains durable for the origin account.
        }
        await _cleanupPrepare(
          task.taskId,
          account: captured.account,
          consumerSession: task.consumerSession,
        );
      } else if ((task.status == DownloadStatus.pending ||
              task.status == DownloadStatus.running) &&
          !_active.containsKey(task.taskId)) {
        _spawn(captured, task, resumed: true);
      }
      if (!session.isCurrent(captured)) {
        throw unauthenticated;
      }
      return task;
    });
  }

  /// Resumes accepted-but-unfinished tasks after a restart.
  Future<void> resumePending() async {
    final AuthIdentity? captured = session.identity;
    if (captured == null) {
      return;
    }
    final List<DownloadTask> tasks = await ledger.downloads(captured.account);
    for (final DownloadTask task in tasks) {
      if (!session.isCurrent(captured)) return;
      if (task.status == DownloadStatus.pending ||
          task.status == DownloadStatus.running) {
        _spawn(captured, task, resumed: true);
      } else if (task.status.terminal) {
        final LocalEvent event = _terminalEvent(captured.account, task);
        await ledger.finishDownload(
          account: captured.account,
          task: task,
          event: event,
        );
        try {
          await onEvent(event);
        } catch (_) {
          // Pending delivery remains durable.
        }
        await _cleanupPrepare(
          task.taskId,
          account: captured.account,
          consumerSession: task.consumerSession,
        );
      }
    }
  }

  void _spawn(
    AuthIdentity identity,
    DownloadTask task, {
    bool resumed = false,
    Future<Uint8List> Function()? loadOriginal,
    void Function()? requireAccess,
  }) {
    if (_disposed || _active.containsKey(task.taskId)) {
      return;
    }
    final Future<void> work = _run(
      identity,
      task,
      resumed: resumed,
      loadOriginal: loadOriginal,
      requireAccess: requireAccess,
    );
    _active[task.taskId] = work;
    unawaited(
      work.whenComplete(() {
        _active.remove(task.taskId);
      }),
    );
  }

  Future<void> _run(
    AuthIdentity identity,
    DownloadTask task, {
    bool resumed = false,
    Future<Uint8List> Function()? loadOriginal,
    void Function()? requireAccess,
  }) async {
    final account = identity.account;
    bool normalPending = !resumed;
    try {
      if (resumed) {
        final _Recovery? recovery = await _locked(() async {
          if (!session.isCurrent(identity)) return null;
          requireAccess?.call();
          return _recoverPrepared(account, task);
        });
        if (recovery == null || !session.isCurrent(identity)) return;
        if (recovery.task != null) {
          final bool committed = await _commitSucceeded(
            account,
            recovery.task!,
          );
          if (committed) {
            await _cleanupPrepare(
              task.taskId,
              account: account,
              consumerSession: task.consumerSession,
            );
          }
          return;
        }
        if (recovery.blocked) {
          return;
        }
        normalPending = recovery.normal;
      }
      if (!session.isCurrent(identity)) return;
      requireAccess?.call();
      final source = task.sourceRef;
      final bytes = source != null
          ? await (fetchScoped ?? (throw upstreamMalformed))(identity, source)
          : loadOriginal == null
          ? (await api.fetchMedia(
              token: identity.token,
              mediaId: task.mediaId ?? '',
            )).bytes
          : await loadOriginal();
      if (bytes.isEmpty) throw _failure('empty_file');

      await _locked(() async {
        if (!session.isCurrent(identity)) return;
        requireAccess?.call();
        File target = File(task.plannedPath);
        // Reuse our own reservation only when it is still empty; never overwrite
        // a file the user placed there in the meantime.
        if (!await target.exists() || await target.length() != 0) {
          await target.parent.create(recursive: true);
          target = await _reserve(target.parent, task.filename ?? 'attachment');
        }
        final Directory stagingDirectory = Directory(
          '${cacheRoot.path}${Platform.pathSeparator}.staging',
        );
        await stagingDirectory.create(recursive: true);
        final int size = bytes.length;
        final String digest = sha256.convert(bytes).toString();
        // Persist the trusted expected length/digest before any staging bytes.
        // Recovery must compare against this value, never re-derive it from a
        // leftover staging file.
        if (!await _writeExpected(
          account: account,
          task: task,
          size: size,
          digest: digest,
        )) {
          return;
        }
        final File staging = File(_stagingPath(task.taskId));
        await staging.writeAsBytes(bytes, flush: true);
        if (!await _matches(staging, size, digest)) {
          return;
        }
        // Preparation is durable before the final path is touched. A failure to
        // persist this record leaves only the task-specific staging file; it
        // never places/overwrites the final file and never invents a transport
        // failure.
        if (!await _writePrepare(
          account: account,
          task: task,
          stagingPath: staging.path,
          finalPath: target.path,
          size: size,
          digest: digest,
        )) {
          return;
        }
        try {
          requireAccess?.call();
        } on AuthFailure {
          await _cleanupPrepare(
            task.taskId,
            account: account,
            consumerSession: task.consumerSession,
          );
          rethrow;
        }
        if (!await _placePrepared(
          staging,
          target,
          size,
          digest,
          task.taskId,
          account,
          task.consumerSession,
        )) {
          return;
        }
        final DownloadTask done = task.copyWith(
          status: DownloadStatus.succeeded,
          plannedPath: target.path,
          actualPath: target.path,
        );
        final bool committed = await _commitSucceeded(account, done);
        if (committed) {
          await _cleanupPrepare(
            task.taskId,
            account: account,
            consumerSession: task.consumerSession,
          );
        }
      });
    } catch (error) {
      if (!session.isCurrent(identity) || (resumed && !normalPending)) {
        return;
      }
      if (error is AuthFailure &&
          (error.status == 401 || error.status == 403)) {
        // A stale/expired token must not become a permanent business failure;
        // leave the accepted task resumable for the origin account.
        return;
      }
      await _locked(() async {
        if (session.isCurrent(identity)) {
          await _recordFailed(account, task, error);
        }
      });
      return;
    }
  }

  Future<bool> _commitSucceeded(String account, DownloadTask done) async {
    final LocalEvent event = _terminalEvent(account, done);
    bool committed = false;
    for (int attempt = 0; attempt < 3 && !committed; attempt++) {
      try {
        await ledger.finishDownload(account: account, task: done, event: event);
        committed = true;
      } catch (_) {
        if (attempt < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    }
    if (!committed) {
      // Keep the prepare record and pending task for the next recovery pass.
      return false;
    }
    try {
      await onEvent(event);
    } catch (_) {
      // The durable pending event is retried on the origin account's next
      // read/wait or restart; a successful saved file is never reclassified.
    }
    return true;
  }

  String _preparePath(String taskId) =>
      '${cacheRoot.path}${Platform.pathSeparator}.terminal'
      '${Platform.pathSeparator}$taskId.json';

  String _stagingPath(String taskId) =>
      '${cacheRoot.path}${Platform.pathSeparator}.staging'
      '${Platform.pathSeparator}$taskId.part';

  String _expectedPath(String taskId) =>
      '${cacheRoot.path}${Platform.pathSeparator}.staging'
      '${Platform.pathSeparator}$taskId.expect.json';

  String _cleanupPath(String taskId) =>
      '${cacheRoot.path}${Platform.pathSeparator}.terminal'
      '${Platform.pathSeparator}$taskId.cleanup.json';

  String _newTemporaryPath(String targetPath, String taskId) {
    final String nonce = Random.secure().nextInt(1 << 32).toRadixString(16);
    return '$targetPath.part-$taskId-$nonce';
  }

  Future<bool> _writeCleanupRecord(
    File record,
    Map<String, dynamic> ownership,
  ) async {
    try {
      await record.parent.create(recursive: true);
      final File recordTemp = File(
        '${record.path}.part-${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        await recordTemp.writeAsString(jsonEncode(ownership), flush: true);
        await recordTemp.rename(record.path);
      } finally {
        if (await recordTemp.exists()) {
          await recordTemp.delete();
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<String?> _claimTemporary({
    required String targetPath,
    required String taskId,
    required String account,
    required String consumerSession,
  }) async {
    final File record = File(_cleanupPath(taskId));
    if (await record.exists()) {
      try {
        final Object? decoded = jsonDecode(await record.readAsString());
        if (decoded is! Map<String, dynamic> ||
            decoded['version'] != 1 ||
            decoded['task_id'] != taskId ||
            decoded['account'] != account ||
            decoded['consumer_session'] != consumerSession ||
            decoded['temporary_path'] is! String) {
          return null;
        }
        final String path = decoded['temporary_path'] as String;
        final String? state = decoded['state'] as String?;
        if (state == 'owned') {
          final File owned = File(path);
          if (await owned.exists()) {
            return path;
          }
          try {
            await owned.create(exclusive: true);
            return path;
          } on FileSystemException {
            return null;
          }
        }
        if (state == 'intent') {
          final File pending = File(path);
          if (await pending.exists()) {
            // Ownership was never confirmed. The object may be foreign; keep
            // both it and the intent record, and do not open/delete it.
            return null;
          }
          try {
            await pending.create(exclusive: true);
          } on FileSystemException {
            return null;
          }
          final Map<String, dynamic> confirmed = Map<String, dynamic>.from(
            decoded,
          )..['state'] = 'owned';
          if (await _writeCleanupRecord(record, confirmed)) {
            return path;
          }
          // The empty object is ours only if the record is durable. If the
          // confirmation failed, leave the intent and object untouched.
          return null;
        }
        // Legacy records without a state are not ownership proof.
        return null;
      } catch (_) {
        return null;
      }
    }

    for (int attempt = 0; attempt < 5; attempt++) {
      final String path = _newTemporaryPath(targetPath, taskId);
      final Map<String, dynamic> intent = <String, dynamic>{
        'version': 1,
        'state': 'intent',
        'task_id': taskId,
        'account': account,
        'consumer_session': consumerSession,
        'temporary_path': path,
      };
      if (!await _writeCleanupRecord(record, intent)) {
        return null;
      }
      final File temporary = File(path);
      try {
        await temporary.create(exclusive: true);
      } on FileSystemException {
        try {
          await record.delete();
        } catch (_) {
          // An intent + foreign object is preserved for diagnosis.
        }
        continue;
      }
      final Map<String, dynamic> owned = Map<String, dynamic>.from(intent)
        ..['state'] = 'owned';
      if (!await _writeCleanupRecord(record, owned)) {
        // Do not delete or overwrite an object whose ownership confirmation
        // failed; leave the intent and empty object for safe diagnosis.
        return null;
      }
      return path;
    }
    return null;
  }

  Future<bool> _cleanupOwnedTemporary(
    String taskId, {
    required String account,
    required String consumerSession,
  }) async {
    final File record = File(_cleanupPath(taskId));
    if (!await record.exists()) {
      return true;
    }
    try {
      final Object? decoded = jsonDecode(await record.readAsString());
      if (decoded is! Map<String, dynamic> ||
          decoded['version'] != 1 ||
          decoded['state'] != 'owned' ||
          decoded['task_id'] != taskId ||
          decoded['account'] != account ||
          decoded['consumer_session'] != consumerSession ||
          decoded['temporary_path'] is! String) {
        return false;
      }
      final File temporary = File(decoded['temporary_path'] as String);
      if (await temporary.exists()) {
        await temporary.delete();
      }
      if (await temporary.exists()) {
        return false;
      }
      await record.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _discardOwnedTemporary(
    String taskId, {
    required String account,
    required String consumerSession,
  }) async {
    if (await _cleanupOwnedTemporary(
      taskId,
      account: account,
      consumerSession: consumerSession,
    )) {
      return;
    }
    // Keep the ownership record for a later authorized retry.
  }

  Future<bool> _writePrepare({
    required String account,
    required DownloadTask task,
    required String stagingPath,
    required String finalPath,
    required int size,
    required String digest,
  }) async {
    try {
      final Map<String, dynamic> record = <String, dynamic>{
        'version': 2,
        'state': 'prepared',
        'task_id': task.taskId,
        'operation_id': task.operationId,
        'account': account,
        'consumer_session': task.consumerSession,
        'media_id': task.mediaId,
        'staging_path': stagingPath,
        'final_path': finalPath,
        'size': size,
        'sha256': digest,
      };
      final File target = File(_preparePath(task.taskId));
      await target.parent.create(recursive: true);
      final File temporary = File(
        '${target.path}.part-${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        await temporary.writeAsString(jsonEncode(record), flush: true);
        await temporary.rename(target.path);
      } finally {
        if (await temporary.exists()) {
          await temporary.delete();
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _placePrepared(
    File staging,
    File target,
    int size,
    String digest,
    String taskId,
    String account,
    String consumerSession,
  ) async {
    File? temporary;
    try {
      if (await target.exists() && await target.length() > 0) {
        return false;
      }
      final String? temporaryPath = await _claimTemporary(
        targetPath: target.path,
        taskId: taskId,
        account: account,
        consumerSession: consumerSession,
      );
      if (temporaryPath == null) {
        return false;
      }
      temporary = File(temporaryPath);
      final IOSink sink = temporary.openWrite();
      try {
        await sink.addStream(staging.openRead());
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (!await _matches(temporary, size, digest)) {
        return false;
      }
      if (await target.exists()) {
        if (await target.length() != 0) {
          return false;
        }
        await target.delete();
      }
      await temporary.rename(target.path);
      temporary = null;
      return await _matches(target, size, digest);
    } catch (_) {
      return false;
    } finally {
      if (temporary != null && await temporary.exists()) {
        try {
          await temporary.delete();
        } catch (_) {
          // Keep the ownership record; recovery retries the exact path.
        }
      }
      if (temporary != null) {
        await _discardOwnedTemporary(
          taskId,
          account: account,
          consumerSession: consumerSession,
        );
      }
    }
  }

  Future<bool> _matches(File file, int size, String digest) async {
    try {
      return await file.exists() &&
          await file.length() == size &&
          sha256.convert(await file.readAsBytes()).toString() == digest;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _writeExpected({
    required String account,
    required DownloadTask task,
    required int size,
    required String digest,
  }) async {
    try {
      final File target = File(_expectedPath(task.taskId));
      await target.parent.create(recursive: true);
      final File temporary = File(
        '${target.path}.part-${DateTime.now().microsecondsSinceEpoch}',
      );
      final Map<String, dynamic> expected = <String, dynamic>{
        'version': 1,
        'task_id': task.taskId,
        'operation_id': task.operationId,
        'account': account,
        'consumer_session': task.consumerSession,
        'media_id': task.mediaId,
        'size': size,
        'sha256': digest,
      };
      try {
        await temporary.writeAsString(jsonEncode(expected), flush: true);
        await temporary.rename(target.path);
      } finally {
        if (await temporary.exists()) {
          await temporary.delete();
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<_Recovery> _recoverPrepared(String account, DownloadTask task) async {
    final File record = File(_preparePath(task.taskId));
    if (await record.exists()) {
      try {
        final Object? decoded = jsonDecode(await record.readAsString());
        if (decoded is! Map<String, dynamic>) {
          return const _Recovery.blocked();
        }
        final int? version = decoded['version'] as int?;
        // Backwards-compatible recovery of the previous v1 completion marker.
        if (version == 1) {
          final String? actualPath = decoded['actual_path'] as String?;
          final int? size = decoded['size'] as int?;
          final String? digest = decoded['sha256'] as String?;
          if (decoded['task_id'] != task.taskId ||
              decoded['operation_id'] != task.operationId ||
              decoded['account'] != account ||
              decoded['consumer_session'] != task.consumerSession ||
              actualPath == null ||
              size == null ||
              digest == null) {
            return const _Recovery.blocked();
          }
          final File file = File(actualPath);
          if (!await file.exists() ||
              await file.length() != size ||
              sha256.convert(await file.readAsBytes()).toString() != digest) {
            return const _Recovery.blocked();
          }
          return _Recovery(
            task: task.copyWith(
              status: DownloadStatus.succeeded,
              plannedPath: actualPath,
              actualPath: actualPath,
            ),
          );
        }
        final String? stagingPath = decoded['staging_path'] as String?;
        final String? finalPath = decoded['final_path'] as String?;
        final int? size = decoded['size'] as int?;
        final String? digest = decoded['sha256'] as String?;
        if (version != 2 ||
            decoded['task_id'] != task.taskId ||
            decoded['operation_id'] != task.operationId ||
            decoded['account'] != account ||
            decoded['consumer_session'] != task.consumerSession ||
            decoded['media_id'] != task.mediaId ||
            stagingPath == null ||
            finalPath == null ||
            size == null ||
            digest == null) {
          return const _Recovery.blocked();
        }
        final File finalFile = File(finalPath);
        final File stagingFile = File(stagingPath);
        if (await finalFile.exists() &&
            await finalFile.length() == size &&
            sha256.convert(await finalFile.readAsBytes()).toString() ==
                digest) {
          return _Recovery(
            task: task.copyWith(
              status: DownloadStatus.succeeded,
              plannedPath: finalPath,
              actualPath: finalPath,
            ),
          );
        }
        if (await stagingFile.exists() &&
            await stagingFile.length() == size &&
            sha256.convert(await stagingFile.readAsBytes()).toString() ==
                digest) {
          if (!await _placePrepared(
            stagingFile,
            finalFile,
            size,
            digest,
            task.taskId,
            account,
            task.consumerSession,
          )) {
            return const _Recovery.blocked();
          }
          return _Recovery(
            task: task.copyWith(
              status: DownloadStatus.succeeded,
              plannedPath: finalPath,
              actualPath: finalPath,
            ),
          );
        }
        return const _Recovery.blocked();
      } catch (_) {
        return const _Recovery.blocked();
      }
    }

    // Without a prepare record, only a separately persisted expected
    // size/digest can authenticate a task-specific staging file. Never derive
    // the expected value from the leftover bytes themselves.
    final File expected = File(_expectedPath(task.taskId));
    final File staging = File(_stagingPath(task.taskId));
    if (await expected.exists()) {
      try {
        final Object? decoded = jsonDecode(await expected.readAsString());
        if (decoded is! Map<String, dynamic>) {
          return const _Recovery.blocked();
        }
        final int? size = decoded['size'] as int?;
        final String? digest = decoded['sha256'] as String?;
        if (decoded['version'] != 1 ||
            decoded['task_id'] != task.taskId ||
            decoded['operation_id'] != task.operationId ||
            decoded['account'] != account ||
            decoded['consumer_session'] != task.consumerSession ||
            decoded['media_id'] != task.mediaId ||
            size == null ||
            digest == null) {
          return const _Recovery.blocked();
        }
        final File finalFile = File(task.plannedPath);
        if (await finalFile.exists() && await finalFile.length() > 0) {
          return const _Recovery.blocked();
        }
        if (!await staging.exists() || !await _matches(staging, size, digest)) {
          return const _Recovery.blocked();
        }
        if (!await _writePrepare(
          account: account,
          task: task,
          stagingPath: staging.path,
          finalPath: task.plannedPath,
          size: size,
          digest: digest,
        )) {
          return const _Recovery.blocked();
        }
        return await _recoverPrepared(account, task);
      } catch (_) {
        return const _Recovery.blocked();
      }
    }
    if (await staging.exists()) {
      // Orphan/legacy staging without an independent expected value.
      return const _Recovery.blocked();
    }
    final File finalFile = File(task.plannedPath);
    if (await finalFile.exists() && await finalFile.length() > 0) {
      // Old pending ledger with a non-empty target: no proof this task owns it.
      return const _Recovery.blocked();
    }
    return const _Recovery.normal();
  }

  Future<void> _cleanupPrepare(
    String taskId, {
    required String account,
    required String consumerSession,
  }) async {
    // Cleanup only an exact temporary path backed by a live ownership record
    // containing the full account/consumer/task identity.
    if (!await _cleanupOwnedTemporary(
      taskId,
      account: account,
      consumerSession: consumerSession,
    )) {
      return;
    }
    try {
      final File record = File(_preparePath(taskId));
      if (await record.exists()) {
        await record.delete();
      }
      final File staging = File(_stagingPath(taskId));
      if (await staging.exists()) {
        await staging.delete();
      }
      final File expected = File(_expectedPath(taskId));
      if (await expected.exists()) {
        await expected.delete();
      }
    } catch (_) {
      // Cleanup is retried from the retained ownership record on restart.
    }
  }

  Future<void> _recordFailed(
    String account,
    DownloadTask task,
    Object error,
  ) async {
    final String code = error is AuthFailure ? error.code : 'download_failed';
    final File planned = File(task.plannedPath);
    try {
      if (await planned.exists() && await planned.length() == 0) {
        await planned.delete();
      }
    } catch (_) {
      // A leftover zero-byte reservation is harmless; report the real error.
    }
    final DownloadTask failed = task.copyWith(
      status: DownloadStatus.failed,
      errorCode: code,
    );
    final LocalEvent event = _terminalEvent(account, failed);
    try {
      await ledger.finishDownload(account: account, task: failed, event: event);
      await onEvent(event);
    } catch (_) {
      // Keep the accepted task resumable rather than inventing a second
      // failure fact when the ledger commit itself failed.
    }
  }

  LocalEvent _terminalEvent(String account, DownloadTask task) {
    final bool succeeded = task.status == DownloadStatus.succeeded;
    return LocalEvent(
      eventId: 'download:${task.taskId}:${succeeded ? 'succeeded' : 'failed'}',
      account: account,
      consumerSession: task.consumerSession,
      type: succeeded
          ? LocalEventType.downloadSucceeded
          : LocalEventType.downloadFailed,
      taskId: task.taskId,
      operationId: task.operationId,
      actualPath: succeeded ? task.actualPath : null,
      errorCode: succeeded ? null : task.errorCode ?? 'download_failed',
      originIdentity: task.originIdentity,
    );
  }

  /// Human "另存为": writes to the exact chosen path, never silently
  /// overwriting an existing file (a numeric suffix is used instead).
  Future<String> saveAsCopy({
    required String mediaId,
    required String targetPath,
    Future<Uint8List> Function()? loadOriginal,
    void Function()? requireAccess,
  }) async {
    if (targetPath.trim().isEmpty) {
      throw _validation('保存路径不能为空');
    }
    final AuthIdentity? captured = session.identity;
    if (captured == null) {
      throw unauthenticated;
    }
    final String account = captured.account;
    final bytes = loadOriginal == null
        ? (await api.fetchMedia(token: captured.token, mediaId: mediaId)).bytes
        : await loadOriginal();
    void checkOwner() {
      if (!session.isCurrent(captured)) throw staleIdentity;
      requireAccess?.call();
    }

    checkOwner();
    final File chosen = await _uniqueFile(File(targetPath));
    final Directory parent = chosen.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    final File temporary = File(
      '${chosen.path}.part-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      checkOwner();
      await temporary.writeAsBytes(bytes, flush: true);
      checkOwner();
      await temporary.rename(chosen.path);
    } finally {
      if (await temporary.exists()) {
        await temporary.delete();
      }
    }
    // Persist the human-visible copy as a completed task too, so the UI can
    // show a durable record and the agent can query it.
    final DownloadTask task = DownloadTask(
      taskId: _taskId(),
      operationId: 'save_${DateTime.now().microsecondsSinceEpoch}',
      consumerSession: 'human:$account',
      status: DownloadStatus.succeeded,
      plannedPath: chosen.path,
      actualPath: chosen.path,
      mediaId: mediaId,
      filename: chosen.uri.pathSegments.last,
      privateCache: false,
    );
    await ledger.saveDownload(account, task);
    return chosen.path;
  }

  Future<Directory> _resolveDirectory(
    String? directory,
    AttachmentKind kind,
    String account, [
    MediaResourceRef? sourceRef,
  ]) async {
    Directory target;
    if (directory == null || directory.trim().isEmpty) {
      final scope = PrivateCacheScope.of(api.baseUri, account);
      if (scope == null) throw unauthenticated;
      target = Directory.fromUri(
        scope.directory(cacheRoot).uri.resolve('${kind.cacheDirectory}/'),
      );
      if (sourceRef != null) {
        final key = cachePathToken(jsonEncode(sourceRef.toJson()));
        target = Directory.fromUri(target.uri.resolve('$key/'));
      }
    } else {
      final String raw = directory.trim();
      if (raw.contains('\u0000') || _hasTraversal(raw)) {
        throw _validation('目录不能包含 .. 或空字符');
      }
      if (_isAbsolute(raw)) {
        target = Directory(raw);
      } else {
        if (_hasTraversal(cacheRoot.path)) {
          throw _validation('缓存目录无效');
        }
        target = Directory('${cacheRoot.path}${Platform.pathSeparator}$raw');
      }
    }
    try {
      if (!await target.exists()) {
        await target.create(recursive: true);
      }
    } on FileSystemException {
      throw _failure('directory_not_writable');
    }
    return target;
  }

  Future<File> _reserve(Directory directory, String filename) async {
    final String safe = sanitizeFilename(filename);
    final int dot = safe.lastIndexOf('.');
    final String stem = dot > 0 ? safe.substring(0, dot) : safe;
    final String extension = dot > 0 ? safe.substring(dot) : '';
    for (int index = 1; index <= 500; index++) {
      final String name = index == 1 ? safe : '$stem ($index)$extension';
      final File candidate = File(
        '${directory.path}${Platform.pathSeparator}$name',
      );
      try {
        await candidate.create(exclusive: true);
        return candidate;
      } on FileSystemException {
        continue;
      }
    }
    throw _failure('path_conflict');
  }

  Future<File> _uniqueFile(File file) async {
    if (!await file.exists()) {
      return file;
    }
    final String path = file.path;
    final int dot = path.lastIndexOf('.');
    final int separator = path.lastIndexOf(Platform.pathSeparator);
    final String stem = dot > separator ? path.substring(0, dot) : path;
    final String extension = dot > separator ? path.substring(dot) : '';
    for (int index = 2; index <= 500; index++) {
      final File candidate = File('$stem ($index)$extension');
      if (!await candidate.exists()) {
        return candidate;
      }
    }
    throw _failure('path_conflict');
  }

  /// Clears re-downloadable default files. Explicit destinations and any file
  /// or reservation still needed by the task ledger are retained.
  // Older clients already wrote full original downloads into the scoped
  // private cache. Those records only admit completed, app-owned originals.
  Future<Uint8List?> readOriginalDownload(
    AuthIdentity identity,
    ConversationRef conversation,
    String mediaId,
  ) async {
    final scope = PrivateCacheScope.of(api.baseUri, identity.account);
    if (scope == null || !session.isCurrent(identity)) return null;
    final prefix = scope.directory(cacheRoot).absolute.uri.toString();
    final legacyPeer = conversation.directPeerFor(identity.account);
    final consumers = {
      'ui:${identity.account}:${conversation.id}',
      if (legacyPeer != null) 'ui:${identity.account}:$legacyPeer',
    };
    for (final task in await ledger.downloads(identity.account)) {
      final path = task.actualPath;
      if (path == null ||
          task.privateCache != true ||
          task.status != DownloadStatus.succeeded ||
          task.mediaId != mediaId ||
          !consumers.contains(task.consumerSession)) {
        continue;
      }
      final file = File(path);
      try {
        if (file.absolute.uri.normalizePath().toString().startsWith(prefix) &&
            await FileSystemEntity.type(file.path, followLinks: false) ==
                FileSystemEntityType.file) {
          final bytes = await file.readAsBytes();
          if (!session.isCurrent(identity)) return null;
          if (bytes.isNotEmpty) return bytes;
        }
      } on FileSystemException {
        // Cache eviction can race the read.
      }
    }
    return null;
  }

  Future<void> clearConversationDownloads(
    PrivateCacheScope scope,
    String account,
    String conversationId,
    Set<String> mediaIds, {
    bool onlyMedia = false,
  }) => _locked(() async {
    final prefix = scope.directory(cacheRoot).absolute.uri.toString();
    final legacyPeer = ConversationRef.parseId(conversationId)
        .directPeerFor(account);
    final consumers = {
      'ui:$account:$conversationId',
      if (legacyPeer != null) 'ui:$account:$legacyPeer',
    };
    for (final task in await ledger.downloads(account)) {
      final path = task.actualPath;
      if (path == null ||
          task.privateCache != true ||
          (task.consumerSession.startsWith('ui:')
              ? !consumers.contains(task.consumerSession)
              : !mediaIds.contains(task.mediaId)) ||
          (onlyMedia && !mediaIds.contains(task.mediaId))) {
        continue;
      }
      final file = File(path);
      if (file.absolute.uri.normalizePath().toString().startsWith(prefix) &&
          await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.file) {
        await file.delete();
      }
    }
  });

  Future<void> clearPrivateCache(
    PrivateCacheScope? scope, {
    required File legacyLedger,
  }) => _locked(() async {
    final tasks = await ledger.downloadsForCacheCleanup(legacyLedger);
    String pathKey(File file) {
      final path = file.absolute.uri.normalizePath().toString();
      return Platform.isWindows ? path.toLowerCase() : path;
    }

    final protectedPaths = <String>{};
    for (final task in tasks) {
      final terminal = task.status.terminal;
      final explicit =
          task.privateCache == false ||
          (task.privateCache == null && task.operationId.startsWith('save_'));
      if (!terminal ||
          explicit ||
          await File(_preparePath(task.taskId)).exists() ||
          await File(_cleanupPath(task.taskId)).exists()) {
        for (final path in [task.plannedPath, ?task.actualPath]) {
          protectedPaths.add(pathKey(File(path)));
        }
      }
    }
    final scoped = scope?.directory(cacheRoot);
    for (final root in [cacheRoot, ?scoped]) {
      for (final kind in AttachmentKind.values) {
        final category = Directory.fromUri(
          root.uri.resolve('${kind.cacheDirectory}/'),
        );
        if (await FileSystemEntity.type(category.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        await for (final entry in category.list(followLinks: false)) {
          if (entry is File && !protectedPaths.contains(pathKey(entry))) {
            await entry.delete();
          }
        }
        if (await category.list(followLinks: false).isEmpty) {
          await category.delete();
        }
      }
    }
    if (scoped != null &&
        await scoped.exists() &&
        await scoped.list(followLinks: false).isEmpty) {
      await scoped.delete();
    }
  });

  Future<void> dispose({bool waitForTransfers = true}) async {
    _disposed = true;
    if (waitForTransfers) {
      await Future.wait<void>(_active.values.toList());
    } else {
      await _locked(() async {});
    }
  }

  static final RegExp _operationIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  static bool _hasTraversal(String value) {
    final List<String> parts = value.split(RegExp(r'[\\/]'));
    return parts.any((String part) => part == '..');
  }

  static bool _isAbsolute(String value) {
    if (value.startsWith('/')) {
      return true;
    }
    return RegExp(r'^[A-Za-z]:[\\/]').hasMatch(value);
  }

  static String _taskId() {
    final int now = DateTime.now().microsecondsSinceEpoch;
    final int salt = DateTime.now().microsecondsSinceEpoch % 997;
    return 'dl-$now-$salt';
  }

  static String _short(String value) =>
      value.length <= 8 ? value : value.substring(0, 8);

  static AuthFailure _validation(String message) => AuthFailure(
    status: 422,
    code: 'validation_error',
    message: message,
    fields: const <AuthFieldError>[
      AuthFieldError(field: 'path', code: 'invalid', message: '路径无效'),
    ],
  );

  static AuthFailure _failure(String code) =>
      AuthFailure(status: 503, code: code, message: '下载失败');

  static AuthFailure _conflict(String message) =>
      AuthFailure(status: 409, code: 'conflict', message: message);
}
