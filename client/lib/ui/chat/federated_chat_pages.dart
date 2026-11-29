import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/federation_chat_models.dart';
import '../../models/federation_directory_models.dart';
import '../../services/chat_service.dart';
import '../../services/group_service.dart';
import 'chat_format.dart';

class _PendingDirectSend {
  _PendingDirectSend({
    required this.clientNonce,
    required this.text,
    required this.errorMessage,
  });

  final String clientNonce;
  final String text;
  String errorMessage;
}

/// Active cross-server 1:1 DM view backed by `/chat/federation/direct/*`,
/// `/outbox/*`, and `/peers/access`.
class FederatedDirectChatPage extends StatefulWidget {
  const FederatedDirectChatPage({
    super.key,
    required this.groups,
    required this.peer,
    this.peerCard,
    this.origin,
    this.onSessionExpired,
    this.onMessagesChanged,
  });

  final GroupService groups;
  final FederatedUserRef peer;
  final FederatedUserCard? peerCard;
  final FederatedOrigin? origin;
  final VoidCallback? onSessionExpired;
  final VoidCallback? onMessagesChanged;

  static const Key listKey = Key('fed-direct-list');
  static const Key emptyKey = Key('fed-direct-empty');
  static const Key errorKey = Key('fed-direct-error');
  static const Key unpairedBannerKey = Key('fed-direct-unpaired-banner');
  static const Key inputKey = Key('fed-direct-input');
  static const Key sendButtonKey = Key('fed-direct-send');
  static const Key loadOlderKey = Key('fed-direct-load-older');
  static const Key refreshKey = Key('fed-direct-refresh');

  @override
  State<FederatedDirectChatPage> createState() =>
      _FederatedDirectChatPageState();
}

class _FederatedDirectChatPageState extends State<FederatedDirectChatPage> {
  final TextEditingController _inputController = TextEditingController();
  final List<FederatedDirectMessage> _messages = <FederatedDirectMessage>[];
  final List<_PendingDirectSend> _pendingFailed = <_PendingDirectSend>[];
  final Map<String, FederatedTrackedOutboxEntry> _queuedById =
      <String, FederatedTrackedOutboxEntry>{};

  int? _nextBeforePosition;
  bool _loading = true;
  bool _loadingOlder = false;
  bool _sending = false;
  bool _paired = true;
  String? _error;
  Timer? _pollTimer;
  bool _peerDeleted = false;

  bool get _canSend => _paired && !_peerDeleted;

  FederatedDirectChatSelection? get _knownPeer =>
      widget.groups.lookupKnownFederatedPeer(widget.peer);

  String get _displayTitle =>
      widget.peerCard?.username ??
      _knownPeer?.card.username ??
      '用户 ${widget.peer.userId.substring(0, 8)}…';

  String? get _displayAccount =>
      widget.peerCard?.account ?? _knownPeer?.card.account;

  String get _originLabel =>
      widget.origin?.displayLabel('') ??
      _knownPeer?.origin.displayLabel('') ??
      '实例 ${widget.peer.instanceId.substring(0, 8)}…';

  @override
  void initState() {
    super.initState();
    _restoreLocalDrafts();
    unawaited(_loadLatest());
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (mounted && !_loading && !_loadingOlder && !_peerDeleted) {
        unawaited(_loadLatest(silent: true));
      }
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _inputController.dispose();
    super.dispose();
  }

  void _restoreLocalDrafts() {
    final List<FederatedTrackedOutboxEntry> saved = widget.groups
        .outboxDraftsForTarget(
          kind: 'direct',
          targetStableKey: widget.peer.stableKey,
        );
    for (final FederatedTrackedOutboxEntry entry in saved) {
      _queuedById[entry.id] = entry;
    }
  }

  bool _applyDeletedPeer(AuthFailure failure) {
    if (failure.code != 'federation_peer_deleted') {
      return false;
    }
    widget.groups.clearOutboxDraftsForTarget(
      kind: 'direct',
      targetStableKey: widget.peer.stableKey,
    );
    setState(() {
      _peerDeleted = true;
      _loading = false;
      _loadingOlder = false;
      _sending = false;
      _error = null;
      _nextBeforePosition = null;
      _messages.clear();
      _pendingFailed.clear();
      _queuedById.clear();
      _inputController.clear();
    });
    widget.onMessagesChanged?.call();
    return true;
  }

  Future<void> _refreshPeerAccessSafe() async {
    try {
      final FederatedPeerAccess access = await widget.groups
          .fetchFederatedPeerAccess(widget.peer.instanceId);
      if (!mounted || _peerDeleted) {
        return;
      }
      if (!access.paired) {
        _applyUnpaired();
      } else if (!_paired) {
        setState(() => _paired = true);
      }
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      }
    } catch (_) {
      // Network transient failure leaves current paired status intact.
    }
  }

  void _applyUnpaired() {
    widget.groups.clearOutboxDraftsForTarget(
      kind: 'direct',
      targetStableKey: widget.peer.stableKey,
    );
    setState(() {
      _paired = false;
      _inputController.clear();
      _pendingFailed.clear();
      _queuedById.clear();
    });
  }

  Future<void> _syncOutboxSafe() async {
    if (!mounted || !_canSend) {
      return;
    }
    final GroupService groups = widget.groups;
    final String target = widget.peer.stableKey;
    final identity = groups.session.identity;
    try {
      final FederatedOutboxSyncOutcome? outcome = await groups
          .syncFederatedOutboxForTarget(
            kind: 'direct',
            targetStableKey: target,
          );
      if (!mounted ||
          !_canSend ||
          widget.groups != groups ||
          widget.peer.stableKey != target ||
          !groups.session.isCurrent(identity) ||
          outcome == null) {
        return;
      }
      setState(() {
        _queuedById
          ..clear()
          ..addEntries(
            outcome.activeEntries.map((entry) => MapEntry(entry.id, entry)),
          );
        for (final FederatedQueuedSend job in outcome.confirmedJobs) {
          final message = job.resultDirectMessage;
          if (message != null) {
            _mergeMessages(<FederatedDirectMessage>[
              message,
            ], replaceWindow: false);
            _pendingFailed.removeWhere(
              (pending) => pending.clientNonce == job.clientNonce,
            );
          }
        }
        for (final FederatedTrackedOutboxEntry failed
            in outcome.failedEntries) {
          if (!_pendingFailed.any(
            (pending) => pending.clientNonce == failed.clientNonce,
          )) {
            _pendingFailed.add(
              _PendingDirectSend(
                clientNonce: failed.clientNonce,
                text: failed.text,
                errorMessage: failed.errorCode ?? '发送失败，可点击重试使用相同 nonce 重发',
              ),
            );
          }
        }
      });
      if (outcome.confirmedJobs.isNotEmpty) {
        widget.onMessagesChanged?.call();
      }
    } on AuthFailure catch (failure) {
      if (mounted &&
          groups.session.isCurrent(identity) &&
          failure.status == 401) {
        widget.onSessionExpired?.call();
      }
    } catch (_) {
      // The current queue stays visible if a refresh fails.
    }
  }

  Future<void> _loadLatest({bool silent = false}) async {
    if (_peerDeleted) {
      return;
    }
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    await _refreshPeerAccessSafe();
    await _syncOutboxSafe();
    try {
      final FederatedDirectHistoryPage page = await widget.groups
          .fetchFederatedDirectHistory(peer: widget.peer, limit: 20);
      if (!mounted || _peerDeleted) {
        return;
      }
      setState(() {
        _mergeMessages(page.items, replaceWindow: true);
        _nextBeforePosition = page.nextBeforePosition;
        _loading = false;
        _error = null;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || _peerDeleted) {
        return;
      }
      if (_applyDeletedPeer(failure)) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      if (failure.status == 404 && failure.code == 'not_found') {
        setState(() {
          _nextBeforePosition = null;
          _loading = false;
          _error = null;
        });
        return;
      }
      if (!silent || _messages.isEmpty) {
        setState(() {
          _loading = false;
          _error = failure.message;
        });
      }
    } catch (_) {
      if (!mounted || _peerDeleted) {
        return;
      }
      if (!silent || _messages.isEmpty) {
        setState(() {
          _loading = false;
          _error = '跨服私聊加载失败，请重试';
        });
      }
    }
  }

  Future<void> _loadOlder() async {
    final int? cursor = _nextBeforePosition;
    if (_loadingOlder || cursor == null) {
      return;
    }
    setState(() => _loadingOlder = true);
    try {
      final FederatedDirectHistoryPage page = await widget.groups
          .fetchFederatedDirectHistory(
            peer: widget.peer,
            beforePosition: cursor,
            limit: 20,
          );
      if (!mounted || _peerDeleted) {
        return;
      }
      setState(() {
        _mergeMessages(page.items, replaceWindow: false);
        _nextBeforePosition = page.nextBeforePosition;
        _loadingOlder = false;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || _peerDeleted) {
        return;
      }
      setState(() => _loadingOlder = false);
      if (_applyDeletedPeer(failure)) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted || _peerDeleted) {
        return;
      }
      setState(() => _loadingOlder = false);
      _snack('加载更早消息失败，请重试');
    }
  }

  void _mergeMessages(
    List<FederatedDirectMessage> incoming, {
    required bool replaceWindow,
  }) {
    final Map<String, FederatedDirectMessage> byId =
        <String, FederatedDirectMessage>{
          if (!replaceWindow)
            for (final FederatedDirectMessage msg in _messages) msg.id: msg,
        };
    if (replaceWindow) {
      for (final FederatedDirectMessage msg in _messages) {
        byId[msg.id] = msg;
      }
    }
    for (final FederatedDirectMessage msg in incoming) {
      byId[msg.id] = msg;
    }
    final List<FederatedDirectMessage> merged = byId.values.toList()
      ..sort(
        (FederatedDirectMessage a, FederatedDirectMessage b) =>
            a.position.compareTo(b.position),
      );
    _messages
      ..clear()
      ..addAll(merged);
  }

  Future<void> _sendNew() async {
    if (!_canSend || _sending) {
      return;
    }
    final String text = _inputController.text.trim();
    if (text.isEmpty) {
      return;
    }
    if (text.length > maxFederatedChatTextLength) {
      _snack('消息正文不能超过 $maxFederatedChatTextLength 字');
      return;
    }
    final String nonce = newOperationId('fdm');
    _inputController.clear();
    await _dispatchEnqueue(clientNonce: nonce, text: text);
  }

  Future<void> _retryFailed(_PendingDirectSend failed) async {
    if (!_canSend || _sending) {
      return;
    }
    await _dispatchEnqueue(
      clientNonce: failed.clientNonce,
      text: failed.text,
      existingPending: failed,
    );
  }

  Future<void> _cancelQueued(FederatedTrackedOutboxEntry item) async {
    try {
      final FederatedQueuedSend res = await widget.groups.cancelFederatedOutbox(
        item.id,
      );
      if (!mounted || !_canSend) {
        return;
      }
      setState(() => _queuedById.remove(res.id));
    } on AuthFailure catch (failure) {
      if (!mounted || _peerDeleted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else if (failure.status == 409 || failure.status == 404) {
        await _syncOutboxSafe();
        _snack(failure.message);
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('取消排队失败，请重试');
    }
  }

  Future<void> _dispatchEnqueue({
    required String clientNonce,
    required String text,
    _PendingDirectSend? existingPending,
  }) async {
    setState(() => _sending = true);
    try {
      final FederatedQueuedSend job = await widget.groups
          .enqueueFederatedDirectOutbox(
            peer: widget.peer,
            clientNonce: clientNonce,
            text: text,
          );
      if (!mounted) {
        return;
      }
      setState(() => _sending = false);
      if (!_canSend) {
        widget.groups.removeOutboxDraft(job.id);
        return;
      }
      if (job.state == FederatedDeliveryState.failed) {
        _recordPendingFailure(
          clientNonce: clientNonce,
          text: text,
          message: job.errorCode ?? '发送失败，可点击重试使用相同 nonce 重发',
          existingPending: existingPending,
        );
        return;
      }
      setState(() {
        if (existingPending != null) {
          _pendingFailed.remove(existingPending);
        }
        final message = job.resultDirectMessage;
        if (message != null) {
          _mergeMessages(<FederatedDirectMessage>[
            message,
          ], replaceWindow: false);
          widget.onMessagesChanged?.call();
        }
        _queuedById.clear();
        _restoreLocalDrafts();
      });
      await _syncOutboxSafe();
    } on AuthFailure catch (failure) {
      if (!mounted || _peerDeleted) {
        return;
      }
      setState(() => _sending = false);
      if (_applyDeletedPeer(failure)) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      if (failure.status == 403 || failure.code.contains('unpair')) {
        _applyUnpaired();
        _snack('双方已解除跨服互联，不可继续发送消息');
        return;
      }
      _recordPendingFailure(
        clientNonce: clientNonce,
        text: text,
        message: failure.message,
        existingPending: existingPending,
      );
    } catch (_) {
      if (!mounted || _peerDeleted) {
        return;
      }
      setState(() => _sending = false);
      _recordPendingFailure(
        clientNonce: clientNonce,
        text: text,
        message: '发送失败，可点击重试使用相同 client_nonce 重发',
        existingPending: existingPending,
      );
    }
  }

  void _recordPendingFailure({
    required String clientNonce,
    required String text,
    required String message,
    _PendingDirectSend? existingPending,
  }) {
    setState(() {
      if (existingPending != null) {
        existingPending.errorMessage = message;
      } else {
        _pendingFailed.add(
          _PendingDirectSend(
            clientNonce: clientNonce,
            text: text,
            errorMessage: message,
          ),
        );
      }
    });
    _snack(message);
  }

  void _snack(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _queuedLabel(FederatedDeliveryState state) => switch (state) {
    FederatedDeliveryState.pending => '排队待发送',
    FederatedDeliveryState.sending => '正在发送',
    FederatedDeliveryState.uncertain => '结果待核对（不重复扣发）',
    FederatedDeliveryState.confirmed => '已确认',
    FederatedDeliveryState.cancelled => '已取消',
    FederatedDeliveryState.failed => '发送失败',
  };

  @override
  Widget build(BuildContext context) {
    final List<FederatedTrackedOutboxEntry> queuedList = _queuedById.values
        .toList();
    return Scaffold(
      backgroundColor: AppColors.paper,
      appBar: AppBar(
        backgroundColor: AppColors.paper,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    _displayTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.accentSoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    _originLabel,
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: AppColors.accentDeep,
                    ),
                  ),
                ),
              ],
            ),
            Text(
              _displayAccount != null
                  ? 'BB号 $_displayAccount · 跨服私聊'
                  : '跨服私聊 · ${widget.peer.userId.substring(0, 8)}…',
              style: const TextStyle(fontSize: 11.5, color: AppColors.inkMuted),
            ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            key: FederatedDirectChatPage.refreshKey,
            tooltip: '刷新消息',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _loading ? null : () => unawaited(_loadLatest()),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          if (!_paired && !_peerDeleted)
            Container(
              key: FederatedDirectChatPage.unpairedBannerKey,
              width: double.infinity,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              color: const Color(0xFFF3ECE4),
              child: const Text(
                '双方已解除跨服互联，仅保留已确认历史记录，不可继续发送消息。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: AppColors.inkMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          Expanded(
            child: _loading && _messages.isEmpty && queuedList.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : _error != null && _messages.isEmpty && queuedList.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.lg),
                      child: Column(
                        key: FederatedDirectChatPage.errorKey,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(_error!, textAlign: TextAlign.center),
                          const SizedBox(height: AppSpacing.md),
                          OutlinedButton(
                            onPressed: _loadLatest,
                            child: const Text('重试'),
                          ),
                        ],
                      ),
                    ),
                  )
                : _messages.isEmpty &&
                      queuedList.isEmpty &&
                      _pendingFailed.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.lg),
                      child: Text(
                        _peerDeleted
                            ? '对方账号已注销'
                            : _paired
                            ? '还没有跨服私聊消息，发送第一条消息后即可建立双方会话。'
                            : '双方已解除跨服互联，当前无历史消息。',
                        key: FederatedDirectChatPage.emptyKey,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 13.5,
                          color: AppColors.inkMuted,
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    key: FederatedDirectChatPage.listKey,
                    padding: const EdgeInsets.all(AppSpacing.md),
                    itemCount:
                        (_nextBeforePosition != null ? 1 : 0) +
                        _messages.length +
                        queuedList.length +
                        _pendingFailed.length,
                    itemBuilder: (BuildContext context, int index) {
                      int cursor = index;
                      if (_nextBeforePosition != null) {
                        if (cursor == 0) {
                          return Center(
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: OutlinedButton(
                                key: FederatedDirectChatPage.loadOlderKey,
                                onPressed: _loadingOlder ? null : _loadOlder,
                                child: Text(_loadingOlder ? '正在加载…' : '加载更早消息'),
                              ),
                            ),
                          );
                        }
                        cursor -= 1;
                      }
                      if (cursor < _messages.length) {
                        final FederatedDirectMessage msg = _messages[cursor];
                        final bool fromPeer = msg.sender == widget.peer;
                        return Align(
                          alignment: fromPeer
                              ? Alignment.centerLeft
                              : Alignment.centerRight,
                          child: Container(
                            key: ValueKey<String>('fed-dm-${msg.id}'),
                            constraints: const BoxConstraints(maxWidth: 320),
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: fromPeer
                                  ? AppColors.surface
                                  : AppColors.accentSoft,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: fromPeer
                                    ? AppColors.border
                                    : AppColors.accent.withValues(alpha: 0.35),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  msg.text,
                                  style: const TextStyle(
                                    fontSize: 14.5,
                                    height: 1.45,
                                    color: AppColors.ink,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '#${msg.position} · ${formatClockTime(DateTime.tryParse(msg.createdAt) ?? DateTime.now())}',
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    color: AppColors.inkMuted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      }
                      cursor -= _messages.length;
                      if (cursor < queuedList.length) {
                        final FederatedTrackedOutboxEntry queued =
                            queuedList[cursor];
                        return Align(
                          alignment: Alignment.centerRight,
                          child: Container(
                            key: ValueKey<String>('fed-dm-queued-${queued.id}'),
                            constraints: const BoxConstraints(maxWidth: 320),
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF3EFE6),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: AppColors.border),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  queued.text,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    color: AppColors.ink,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: <Widget>[
                                    Flexible(
                                      child: Text(
                                        _queuedLabel(queued.state),
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          color: AppColors.inkMuted,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    if (queued.state ==
                                        FederatedDeliveryState
                                            .pending) ...<Widget>[
                                      const SizedBox(width: 8),
                                      TextButton(
                                        key: ValueKey<String>(
                                          'fed-dm-cancel-${queued.id}',
                                        ),
                                        onPressed: () =>
                                            unawaited(_cancelQueued(queued)),
                                        child: const Text('取消排队'),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ),
                          ),
                        );
                      }
                      final _PendingDirectSend failed =
                          _pendingFailed[cursor - queuedList.length];
                      return Align(
                        alignment: Alignment.centerRight,
                        child: Container(
                          key: ValueKey<String>(
                            'fed-dm-failed-${failed.clientNonce}',
                          ),
                          constraints: const BoxConstraints(maxWidth: 320),
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppColors.dangerSurface,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: AppColors.dangerBorder),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                failed.text,
                                style: const TextStyle(
                                  fontSize: 14,
                                  color: AppColors.ink,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Flexible(
                                    child: Text(
                                      failed.errorMessage,
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        color: AppColors.danger,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  TextButton(
                                    key: ValueKey<String>(
                                      'fed-dm-retry-${failed.clientNonce}',
                                    ),
                                    onPressed: _sending || !_canSend
                                        ? null
                                        : () => unawaited(_retryFailed(failed)),
                                    child: const Text('重试发送'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
          _DirectComposer(
            controller: _inputController,
            sending: _sending,
            enabled: _canSend,
            onSend: _sendNew,
          ),
        ],
      ),
    );
  }
}

class _DirectComposer extends StatelessWidget {
  const _DirectComposer({
    required this.controller,
    required this.sending,
    required this.enabled,
    required this.onSend,
  });

  final TextEditingController controller;
  final bool sending;
  final bool enabled;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.sm,
          AppSpacing.md,
          AppSpacing.md,
        ),
        decoration: BoxDecoration(
          color: enabled ? AppColors.surface : const Color(0xFFF3EFE6),
          border: const Border(top: BorderSide(color: AppColors.border)),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                key: FederatedDirectChatPage.inputKey,
                controller: controller,
                enabled: enabled,
                maxLines: 4,
                minLines: 1,
                textInputAction: TextInputAction.send,
                onSubmitted: enabled ? (_) => onSend() : null,
                decoration: InputDecoration(
                  hintText: enabled
                      ? '输入跨服私聊消息（最多 1600 字）…'
                      : '已解除跨服互联，仅可查看已保存历史',
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            FilledButton(
              key: FederatedDirectChatPage.sendButtonKey,
              style: FilledButton.styleFrom(minimumSize: const Size(76, 48)),
              onPressed: !enabled || sending ? null : onSend,
              child: Text(sending ? '发送中' : '发送'),
            ),
          ],
        ),
      ),
    );
  }
}

class _PendingGroupSend {
  _PendingGroupSend({
    required this.clientNonce,
    required this.text,
    this.replyTo,
    required this.mentions,
    required this.errorMessage,
  });

  final String clientNonce;
  final String text;
  final String? replyTo;
  final List<FederatedUserRef> mentions;
  String errorMessage;
}

/// Active cross-server group chat view backed by `/chat/federation/groups/*`,
/// `/outbox/*`, `/groups/sessions`, `/groups/cached-history`, and `/groups/media`.
class FederatedGroupChatPage extends StatefulWidget {
  const FederatedGroupChatPage({
    super.key,
    required this.groups,
    required this.group,
    required this.name,
    this.groupNumber,
    this.origin,
    this.localInstanceId,
    this.onSessionExpired,
    this.onGroupsChanged,
  });

  final GroupService groups;
  final FederatedGroupRef group;
  final String name;
  final String? groupNumber;
  final FederatedOrigin? origin;
  final String? localInstanceId;
  final VoidCallback? onSessionExpired;
  final VoidCallback? onGroupsChanged;

  static const Key listKey = Key('fed-group-list');
  static const Key emptyKey = Key('fed-group-empty');
  static const Key errorKey = Key('fed-group-error');
  static const Key revokedKey = Key('fed-group-revoked');
  static const Key unpairedBannerKey = Key('fed-group-unpaired-banner');
  static const Key offlineBannerKey = Key('fed-group-offline-banner');
  static const Key inputKey = Key('fed-group-input');
  static const Key sendButtonKey = Key('fed-group-send');
  static const Key mentionButtonKey = Key('fed-group-mention-button');
  static const Key membersButtonKey = Key('fed-group-members-button');
  static const Key refreshKey = Key('fed-group-refresh');
  static const Key loadOlderKey = Key('fed-group-load-older');

  @override
  State<FederatedGroupChatPage> createState() => _FederatedGroupChatPageState();
}

class _FederatedGroupChatPageState extends State<FederatedGroupChatPage> {
  final TextEditingController _inputController = TextEditingController();
  final ScrollController _historyScroll = ScrollController();
  final List<FederatedGroupMessage> _messages = <FederatedGroupMessage>[];
  final List<_PendingGroupSend> _pendingFailed = <_PendingGroupSend>[];
  final Map<String, FederatedTrackedOutboxEntry> _queuedById =
      <String, FederatedTrackedOutboxEntry>{};
  final Map<String, FederatedGroupMember> _membersByKey =
      <String, FederatedGroupMember>{};

  FederatedGroupGrant? _grant;
  FederatedGroupMessage? _replyTarget;
  final List<FederatedGroupMember> _selectedMentions = <FederatedGroupMember>[];
  FederatedSendAccess _sendAccess = FederatedSendAccess.checking;

  int _historyThrough = 0;
  int? _nextCachedAfter;
  bool _readingCache = false;
  bool _cachePageFailed = false;
  bool _canLoadOlder = false;
  bool _loading = true;
  bool _loadingOlder = false;
  bool _sending = false;
  bool _revoked = false;
  bool _hostOffline = false;
  bool _mutatingMembership = false;
  String? _error;
  String? _resolvedLocalInstanceId;
  Timer? _pollTimer;
  Future<void>? _remoteSessionRefresh;
  Future<void>? _rosterRefresh;

  bool get _canQueue => !_revoked && _sendAccess.allowsInput;

  bool get _browsingCache =>
      _isRemoteGroupHost &&
      (_hostOffline || _sendAccess == FederatedSendAccess.unpaired);

  bool get _canLoadMoreCached =>
      !_revoked && _browsingCache && _nextCachedAfter != null;

  String? get _effectiveLocalInstanceId =>
      widget.localInstanceId ??
      _resolvedLocalInstanceId ??
      widget.groups.cachedLocalInstanceId();

  String get _originLabel =>
      widget.origin?.displayLabel(_effectiveLocalInstanceId ?? '') ??
      (widget.group.instanceId == _effectiveLocalInstanceId
          ? '本站群'
          : '实例 ${widget.group.instanceId.substring(0, 8)}…');

  bool get _isViewerOwner {
    final String? selfAccount = widget.groups.session.identity?.account;
    final String? localId = _effectiveLocalInstanceId;
    if (selfAccount == null) {
      return false;
    }
    if (localId != null && widget.group.instanceId != localId) {
      return false;
    }
    return _membersByKey.values.any(
      (FederatedGroupMember m) =>
          m.isOwner &&
          m.account == selfAccount &&
          (localId == null
              ? m.user.instanceId == widget.group.instanceId
              : m.user.instanceId == localId),
    );
  }

  bool get _isRemoteGroupHost {
    final String? localId = _effectiveLocalInstanceId;
    if (localId != null) {
      return widget.group.instanceId != localId;
    }
    return !_isViewerOwner;
  }

  @override
  void initState() {
    super.initState();
    _historyScroll.addListener(_loadMoreCachedOnScroll);
    _restoreLocalDrafts();
    unawaited(_initialLoad());
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (mounted && !_loading && !_revoked) {
        unawaited(_pollNewer());
      }
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _historyScroll.dispose();
    _inputController.dispose();
    super.dispose();
  }

  void _restoreLocalDrafts() {
    final List<FederatedTrackedOutboxEntry> saved = widget.groups
        .outboxDraftsForTarget(
          kind: 'group',
          targetStableKey: widget.group.stableKey,
        );
    for (final FederatedTrackedOutboxEntry entry in saved) {
      _queuedById[entry.id] = entry;
    }
  }

  void _applyUnpaired() {
    widget.groups.clearOutboxDraftsForTarget(
      kind: 'group',
      targetStableKey: widget.group.stableKey,
    );
    setState(() {
      _sendAccess = FederatedSendAccess.unpaired;
      _inputController.clear();
      _replyTarget = null;
      _selectedMentions.clear();
      _pendingFailed.clear();
      _queuedById.clear();
    });
  }

  Future<void> _refreshRemoteSessionAccessSafe() =>
      _remoteSessionRefresh ??= _refreshRemoteSessionAccess().whenComplete(() {
        _remoteSessionRefresh = null;
      });

  Future<void> _refreshRemoteSessionAccess() async {
    if (!_isRemoteGroupHost) {
      return;
    }
    try {
      await for (final List<FederatedRemoteGroupSession> page
          in widget.groups.federatedRemoteGroupSessionPages()) {
        if (!mounted || _revoked) {
          return;
        }
        for (final FederatedRemoteGroupSession item in page) {
          if (item.group != widget.group) {
            continue;
          }
          if (!item.grant.active ||
              item.sendAccess == FederatedSendAccess.notMember) {
            _markRevoked();
            return;
          }
          if (item.sendAccess == FederatedSendAccess.unpaired) {
            _applyUnpaired();
            return;
          }
          setState(() {
            _sendAccess = item.sendAccess;
            if (item.sendAccess == FederatedSendAccess.offline) {
              _hostOffline = true;
            }
          });
          return;
        }
      }
    } on AuthFailure catch (failure) {
      if (mounted && failure.status == 401) {
        widget.onSessionExpired?.call();
      }
    } catch (_) {
      // Live history can still confirm access after a failed session lookup.
    }
    if (mounted && !_revoked && _sendAccess.allowsInput) {
      setState(() => _sendAccess = FederatedSendAccess.checking);
    }
  }

  void _loadMoreCachedOnScroll() {
    if (!_canLoadMoreCached ||
        _loading ||
        _readingCache ||
        _cachePageFailed ||
        !_historyScroll.hasClients) {
      return;
    }
    final ScrollPosition position = _historyScroll.position;
    if (position.extentAfter <= position.viewportDimension) {
      unawaited(_loadCachedHistorySafe(more: true));
    }
  }

  Future<void> _loadCachedHistorySafe({bool more = false}) async {
    if (!_isRemoteGroupHost || _readingCache || (more && !_canLoadMoreCached)) {
      return;
    }
    _readingCache = true;
    if (more) {
      setState(() => _cachePageFailed = false);
    }
    try {
      int? cursor = more ? _nextCachedAfter : null;
      final int pageCount = more ? 1 : 25;
      for (int p = 0; p < pageCount; p += 1) {
        final FederatedGroupHistoryPage page = await widget.groups
            .fetchFederatedCachedGroupHistory(
              group: widget.group,
              afterPosition: cursor,
              limit: 20,
            );
        if (!mounted || _revoked) {
          return;
        }
        if (!page.grant.active) {
          _markRevoked();
          return;
        }
        final FederatedGroupGrant? previousGrant = _grant;
        if (previousGrant != null &&
            page.grant.revision < previousGrant.revision) {
          return;
        }
        final bool grantChanged =
            previousGrant != null &&
            (page.grant.revision != previousGrant.revision ||
                page.grant.visibleAfter != previousGrant.visibleAfter);
        _applyGrantAndItems(page, forwardFrom: cursor ?? 0, cached: true);
        if (grantChanged &&
            cursor != null &&
            cursor > page.grant.visibleAfter) {
          cursor = page.grant.visibleAfter;
        } else {
          cursor = page.hasMore && page.nextPosition > (cursor ?? 0)
              ? page.nextPosition
              : null;
        }
        _nextCachedAfter = cursor;
        _cachePageFailed = false;
        if (cursor == null) {
          break;
        }
      }
    } on AuthFailure catch (failure) {
      if (!mounted || _revoked) {
        return;
      }
      _cachePageFailed = more;
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else if (more && failure.status == 404) {
        _markRevoked();
      } else if (failure.status == 409 &&
          failure.code == 'membership_verification_required') {
        if (_sendAccess != FederatedSendAccess.unpaired) {
          setState(() => _sendAccess = FederatedSendAccess.checking);
        }
      }
    } catch (_) {
      _cachePageFailed = more;
    } finally {
      _readingCache = false;
      if (more && mounted && !_revoked) {
        setState(() {});
      }
    }
  }

  Future<void> _syncOutboxSafe() async {
    if (!mounted || !_canQueue) {
      return;
    }
    final GroupService groups = widget.groups;
    final String target = widget.group.stableKey;
    final identity = groups.session.identity;
    try {
      final FederatedOutboxSyncOutcome? outcome = await groups
          .syncFederatedOutboxForTarget(kind: 'group', targetStableKey: target);
      if (!mounted ||
          !_canQueue ||
          widget.groups != groups ||
          widget.group.stableKey != target ||
          !groups.session.isCurrent(identity) ||
          outcome == null) {
        return;
      }
      setState(() {
        _queuedById
          ..clear()
          ..addEntries(
            outcome.activeEntries.map((entry) => MapEntry(entry.id, entry)),
          );
        for (final FederatedQueuedSend job in outcome.confirmedJobs) {
          final message = job.resultGroupMessage;
          if (message != null) {
            _upsertMessage(message);
            _pendingFailed.removeWhere(
              (pending) => pending.clientNonce == job.clientNonce,
            );
          }
        }
        for (final FederatedTrackedOutboxEntry failed
            in outcome.failedEntries) {
          if (!_pendingFailed.any(
            (pending) => pending.clientNonce == failed.clientNonce,
          )) {
            _pendingFailed.add(
              _PendingGroupSend(
                clientNonce: failed.clientNonce,
                text: failed.text,
                replyTo: failed.replyTo,
                mentions: failed.mentions,
                errorMessage: failed.errorCode ?? '发送失败，可点击重试使用相同 nonce 重发',
              ),
            );
          }
        }
      });
    } on AuthFailure catch (failure) {
      if (mounted &&
          groups.session.isCurrent(identity) &&
          failure.status == 401) {
        widget.onSessionExpired?.call();
      }
    } catch (_) {
      // The current queue stays visible if a refresh fails.
    }
  }

  Future<void> _resolveLocalInstanceSafe() async {
    if (_effectiveLocalInstanceId != null) {
      return;
    }
    try {
      final String id = await widget.groups.resolveLocalInstanceId();
      if (!mounted) {
        return;
      }
      setState(() => _resolvedLocalInstanceId = id);
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      }
    } catch (_) {
      // Optional identity resolution failure keeps current fallback.
    }
  }

  Future<void> _initialLoad() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    await _resolveLocalInstanceSafe();
    if (!mounted || _revoked) {
      return;
    }
    await _refreshRemoteSessionAccessSafe();
    if (!mounted || _revoked) {
      return;
    }
    await _loadCachedHistorySafe();
    if (!mounted || _revoked) {
      return;
    }
    await _syncOutboxSafe();
    if (!mounted || _revoked) {
      return;
    }
    if (_sendAccess == FederatedSendAccess.unpaired) {
      setState(() => _loading = false);
      return;
    }
    try {
      await Future.wait(<Future<void>>[
        _refreshRoster(),
        _loadForwardHistory(),
      ]);
      if (!mounted || _revoked) {
        return;
      }
      widget.groups.rememberFederatedGroup(
        FederatedGroupBookmark(
          group: widget.group,
          name: widget.name,
          groupNumber: widget.groupNumber,
          origin: widget.origin,
        ),
      );
      setState(() {
        _loading = false;
        _hostOffline = false;
        if (_sendAccess == FederatedSendAccess.checking ||
            _sendAccess == FederatedSendAccess.offline) {
          _sendAccess = FederatedSendAccess.available;
        }
      });
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      if (failure.status == 404) {
        _markRevoked();
        return;
      }
      if (failure.status == 502 ||
          failure.status == 503 ||
          _messages.isNotEmpty) {
        setState(() {
          _loading = false;
          _hostOffline = true;
          if (_sendAccess == FederatedSendAccess.available) {
            _sendAccess = FederatedSendAccess.offline;
          }
        });
        return;
      }
      setState(() {
        _loading = false;
        _error = failure.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      if (_messages.isNotEmpty || _sendAccess == FederatedSendAccess.offline) {
        setState(() {
          _loading = false;
          _hostOffline = true;
        });
      } else {
        setState(() {
          _loading = false;
          _error = '跨服群聊加载失败，请重试';
        });
      }
    }
  }

  Future<void> _refreshRoster() =>
      _rosterRefresh ??= _loadRoster().whenComplete(() {
        _rosterRefresh = null;
      });

  Future<void> _loadRoster() async {
    if (!mounted || _revoked || _sendAccess == FederatedSendAccess.unpaired) {
      return;
    }
    final GroupService groups = widget.groups;
    final FederatedGroupRef group = widget.group;
    final identity = groups.session.identity;
    final Map<String, FederatedGroupMember> next =
        <String, FederatedGroupMember>{};
    FederatedUserRef? cursor;
    while (true) {
      final FederatedGroupRoster page = await groups.fetchFederatedGroupMembers(
        group: group,
        afterUser: cursor,
        captured: identity,
      );
      if (!mounted ||
          _revoked ||
          _sendAccess == FederatedSendAccess.unpaired ||
          widget.groups != groups ||
          widget.group != group ||
          !groups.session.isCurrent(identity)) {
        return;
      }
      for (final FederatedGroupMember member in page.items) {
        next[member.user.stableKey] = member;
      }
      final FederatedUserRef? after = page.nextUser;
      if (after == null) {
        break;
      }
      if (page.items.isEmpty ||
          (cursor != null &&
              after.stableKey.compareTo(cursor.stableKey) <= 0)) {
        throw const FormatException('group roster cursor did not advance');
      }
      cursor = after;
    }
    setState(() {
      _membersByKey
        ..clear()
        ..addAll(next);
    });
  }

  Future<void> _loadForwardHistory() async {
    for (int pageIndex = 0; pageIndex < 25; pageIndex += 1) {
      final int from = _historyThrough;
      final FederatedGroupHistoryPage page = await widget.groups
          .fetchFederatedGroupHistory(
            group: widget.group,
            afterPosition: from > 0 ? from : null,
            limit: 20,
          );
      if (!mounted || _revoked) {
        return;
      }
      if (!page.grant.active) {
        _markRevoked();
        return;
      }
      _applyGrantAndItems(page, forwardFrom: from);
      if (_historyThrough < from) {
        // The request started beyond the beginning of a new grant.
        continue;
      }
      if (!page.hasMore || _historyThrough == from) {
        break;
      }
    }
  }

  Future<void> _pollNewer() async {
    await _refreshRemoteSessionAccessSafe();
    await _syncOutboxSafe();
    if (!mounted || _revoked || _sendAccess == FederatedSendAccess.unpaired) {
      return;
    }
    try {
      await _loadForwardHistory();
      await _refreshRoster();
      if (mounted &&
          !_revoked &&
          _sendAccess != FederatedSendAccess.unpaired &&
          (_hostOffline ||
              _sendAccess == FederatedSendAccess.offline ||
              _sendAccess == FederatedSendAccess.checking)) {
        setState(() {
          _hostOffline = false;
          if (_sendAccess == FederatedSendAccess.offline ||
              _sendAccess == FederatedSendAccess.checking) {
            _sendAccess = FederatedSendAccess.available;
          }
        });
      }
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else if (failure.status == 404) {
        _markRevoked();
      } else if (failure.status == 502 || failure.status == 503) {
        setState(() => _hostOffline = true);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _hostOffline = true);
      }
    }
  }

  Future<void> _loadOlder() async {
    if (_loadingOlder || _messages.isEmpty || _revoked) {
      return;
    }
    final int earliest = _messages.first.position;
    if (earliest <= (_grant?.visibleAfter ?? 0) + 1) {
      setState(() => _canLoadOlder = false);
      return;
    }
    setState(() => _loadingOlder = true);
    try {
      final FederatedGroupHistoryPage page = _browsingCache
          ? await widget.groups.fetchFederatedCachedGroupHistory(
              group: widget.group,
              beforePosition: earliest,
              limit: 20,
            )
          : await widget.groups.fetchFederatedGroupHistory(
              group: widget.group,
              beforePosition: earliest,
              limit: 20,
            );
      if (!mounted || _revoked) {
        return;
      }
      if (!page.grant.active) {
        _markRevoked();
        return;
      }
      setState(() {
        _applyGrantAndItems(page);
        _canLoadOlder = page.hasMore;
        _loadingOlder = false;
      });
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() => _loadingOlder = false);
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else if (failure.status == 404) {
        _markRevoked();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() => _loadingOlder = false);
      _snack('加载更早群消息失败，请重试');
    }
  }

  void _upsertMessage(FederatedGroupMessage msg) {
    final Map<String, FederatedGroupMessage> byId =
        <String, FederatedGroupMessage>{
          for (final FederatedGroupMessage m in _messages) m.id: m,
          msg.id: msg,
        };
    final List<FederatedGroupMessage> sorted = byId.values.toList()
      ..sort(
        (FederatedGroupMessage a, FederatedGroupMessage b) =>
            a.position.compareTo(b.position),
      );
    _messages
      ..clear()
      ..addAll(sorted);
  }

  void _applyGrantAndItems(
    FederatedGroupHistoryPage page, {
    int? forwardFrom,
    bool cached = false,
  }) {
    final FederatedGroupGrant? previousGrant = _grant;
    if (previousGrant != null && page.grant.revision < previousGrant.revision) {
      return;
    }
    setState(() {
      _grant = page.grant;
      if (previousGrant == null ||
          previousGrant.revision != page.grant.revision ||
          previousGrant.visibleAfter != page.grant.visibleAfter) {
        _historyThrough = page.grant.visibleAfter;
        _nextCachedAfter = null;
        if (previousGrant != null) {
          _messages.clear();
          _replyTarget = null;
        }
      }
      final Map<String, FederatedGroupMessage> byId =
          <String, FederatedGroupMessage>{
            for (final FederatedGroupMessage m in _messages)
              if (m.position > page.grant.visibleAfter) m.id: m,
          };
      for (final FederatedGroupMessage item in page.items) {
        if (item.position > page.grant.visibleAfter) {
          byId[item.id] = item;
        }
      }
      final List<FederatedGroupMessage> sorted = byId.values.toList()
        ..sort(
          (FederatedGroupMessage a, FederatedGroupMessage b) =>
              a.position.compareTo(b.position),
        );
      _messages
        ..clear()
        ..addAll(sorted);
      _canLoadOlder =
          _messages.isNotEmpty &&
          _messages.first.position > page.grant.visibleAfter + 1;
      if (forwardFrom != null && forwardFrom <= _historyThrough) {
        if (cached) {
          // The local cache can contain isolated pages fetched out of order.
          for (final FederatedGroupMessage item in page.items) {
            if (item.position > _historyThrough + 1) {
              break;
            }
            if (item.position == _historyThrough + 1) {
              _historyThrough = item.position;
            }
          }
        } else if (page.nextPosition > _historyThrough) {
          _historyThrough = page.nextPosition;
        }
      }
    });
  }

  void _markRevoked() {
    widget.groups.clearOutboxDraftsForTarget(
      kind: 'group',
      targetStableKey: widget.group.stableKey,
    );
    setState(() {
      _revoked = true;
      _historyThrough = 0;
      _nextCachedAfter = null;
      _loading = false;
      _loadingOlder = false;
      _messages.clear();
      _membersByKey.clear();
      _queuedById.clear();
      _pendingFailed.clear();
      _replyTarget = null;
      _selectedMentions.clear();
      _error = null;
    });
    widget.onGroupsChanged?.call();
  }

  Future<void> _sendNew() async {
    if (!_sendAccess.allowsInput || _sending || _revoked) {
      return;
    }
    final String text = _inputController.text.trim();
    if (text.isEmpty) {
      return;
    }
    if (text.length > maxFederatedChatTextLength) {
      _snack('消息正文不能超过 $maxFederatedChatTextLength 字');
      return;
    }
    final String nonce = newOperationId('fgm');
    final String? replyTo = _replyTarget?.id;
    final List<FederatedUserRef> mentions = _selectedMentions
        .map((FederatedGroupMember m) => m.user)
        .toList(growable: false);
    _inputController.clear();
    setState(() {
      _replyTarget = null;
      _selectedMentions.clear();
    });
    await _dispatchEnqueue(
      clientNonce: nonce,
      text: text,
      replyTo: replyTo,
      mentions: mentions,
    );
  }

  Future<void> _retryFailed(_PendingGroupSend failed) async {
    if (!_sendAccess.allowsInput || _sending || _revoked) {
      return;
    }
    await _dispatchEnqueue(
      clientNonce: failed.clientNonce,
      text: failed.text,
      replyTo: failed.replyTo,
      mentions: failed.mentions,
      existingPending: failed,
    );
  }

  Future<void> _cancelQueued(FederatedTrackedOutboxEntry item) async {
    try {
      final FederatedQueuedSend res = await widget.groups.cancelFederatedOutbox(
        item.id,
      );
      if (!mounted || !_canQueue) {
        return;
      }
      setState(() => _queuedById.remove(res.id));
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else if (failure.status == 409 || failure.status == 404) {
        await _syncOutboxSafe();
        _snack(failure.message);
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('取消排队失败，请重试');
    }
  }

  Future<void> _dispatchEnqueue({
    required String clientNonce,
    required String text,
    String? replyTo,
    required List<FederatedUserRef> mentions,
    _PendingGroupSend? existingPending,
  }) async {
    setState(() => _sending = true);
    try {
      final FederatedQueuedSend job = await widget.groups
          .enqueueFederatedGroupOutbox(
            group: widget.group,
            clientNonce: clientNonce,
            text: text,
            replyTo: replyTo,
            mentions: mentions,
          );
      if (!mounted) {
        return;
      }
      setState(() => _sending = false);
      if (!_canQueue) {
        widget.groups.removeOutboxDraft(job.id);
        return;
      }
      if (job.state == FederatedDeliveryState.failed) {
        _recordPendingFailure(
          clientNonce: clientNonce,
          text: text,
          replyTo: replyTo,
          mentions: mentions,
          message: job.errorCode ?? '发送失败，可点击重试使用相同 nonce 重发',
          existingPending: existingPending,
        );
        return;
      }
      setState(() {
        if (existingPending != null) {
          _pendingFailed.remove(existingPending);
        }
        final message = job.resultGroupMessage;
        if (message != null) {
          _upsertMessage(message);
        }
        _queuedById.clear();
        _restoreLocalDrafts();
      });
      await _syncOutboxSafe();
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() => _sending = false);
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      if (failure.status == 404) {
        await _pollNewer();
        return;
      }
      if (failure.status == 403 || failure.code.contains('unpair')) {
        _applyUnpaired();
        _snack('双方已解除跨服互联，不可继续发送消息');
        return;
      }
      _recordPendingFailure(
        clientNonce: clientNonce,
        text: text,
        replyTo: replyTo,
        mentions: mentions,
        message: failure.message,
        existingPending: existingPending,
      );
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() => _sending = false);
      _recordPendingFailure(
        clientNonce: clientNonce,
        text: text,
        replyTo: replyTo,
        mentions: mentions,
        message: '发送失败，可点击重试使用相同 client_nonce 重发',
        existingPending: existingPending,
      );
    }
  }

  void _recordPendingFailure({
    required String clientNonce,
    required String text,
    String? replyTo,
    required List<FederatedUserRef> mentions,
    required String message,
    _PendingGroupSend? existingPending,
  }) {
    setState(() {
      if (existingPending != null) {
        existingPending.errorMessage = message;
      } else {
        _pendingFailed.add(
          _PendingGroupSend(
            clientNonce: clientNonce,
            text: text,
            replyTo: replyTo,
            mentions: mentions,
            errorMessage: message,
          ),
        );
      }
    });
    _snack(message);
  }

  Future<void> _openMentionPicker() async {
    if (_membersByKey.isEmpty) {
      await _refreshRoster().catchError((Object _) {});
    }
    if (!mounted) {
      return;
    }
    final List<FederatedGroupMember> roster = _membersByKey.values.toList();
    final FederatedGroupMember? picked =
        await showModalBottomSheet<FederatedGroupMember>(
          context: context,
          backgroundColor: AppColors.surface,
          isScrollControlled: true,
          constraints: const BoxConstraints(maxWidth: 480),
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          builder: (BuildContext ctx) {
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Padding(
                    padding: EdgeInsets.all(AppSpacing.md),
                    child: Text(
                      '选择要 @ 提及的群成员',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const Divider(height: 1),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: roster.length,
                      itemBuilder: (BuildContext _, int i) {
                        final FederatedGroupMember member = roster[i];
                        final bool alreadyPicked = _selectedMentions.any(
                          (FederatedGroupMember m) => m.user == member.user,
                        );
                        final String instanceTag =
                            member.user.instanceId == widget.group.instanceId
                            ? '群主服'
                            : '实例 ${member.user.instanceId.substring(0, 8)}…';
                        return ListTile(
                          key: ValueKey<String>(
                            'fed-mention-pick-${member.user.stableKey}',
                          ),
                          enabled: !alreadyPicked,
                          title: Text('${member.username} (${member.account})'),
                          subtitle: Text(
                            '$instanceTag${member.isOwner ? ' · 群主' : ''}',
                          ),
                          trailing: alreadyPicked
                              ? const Icon(Icons.check_rounded)
                              : null,
                          onTap: alreadyPicked
                              ? null
                              : () => Navigator.of(ctx).pop(member),
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
    if (picked == null || !mounted) {
      return;
    }
    if (_selectedMentions.length >= maxFederatedGroupMentions) {
      _snack('最多提及 $maxFederatedGroupMentions 位群成员');
      return;
    }
    setState(() {
      if (!_selectedMentions.any((m) => m.user == picked.user)) {
        _selectedMentions.add(picked);
      }
    });
  }

  Future<void> _openMembersSheet() async {
    if (_mutatingMembership) {
      return;
    }
    await _refreshRoster().catchError((Object _) {});
    if (!mounted) {
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 520),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (BuildContext ctx) {
        return StatefulBuilder(
          builder: (BuildContext _, StateSetter setSheetState) {
            final List<FederatedGroupMember> roster = _membersByKey.values
                .toList();
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.all(AppSpacing.md),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            '跨服群成员 · ${roster.length}',
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        if (_isRemoteGroupHost)
                          TextButton(
                            key: const Key('fed-group-leave-button'),
                            onPressed: _mutatingMembership
                                ? null
                                : () async {
                                    Navigator.of(ctx).pop();
                                    await _leaveGroup();
                                  },
                            child: const Text(
                              '退出跨服群',
                              style: TextStyle(color: AppColors.danger),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: roster.length,
                      itemBuilder: (BuildContext _, int index) {
                        final FederatedGroupMember member = roster[index];
                        final bool isRemoteMember =
                            member.user.instanceId != widget.group.instanceId;
                        final bool canRemove =
                            _isViewerOwner && !member.isOwner && isRemoteMember;
                        final String hostTag =
                            member.user.instanceId == widget.group.instanceId
                            ? '群主服'
                            : '实例 ${member.user.instanceId.substring(0, 8)}…';
                        return ListTile(
                          key: ValueKey<String>(
                            'fed-member-row-${member.user.stableKey}',
                          ),
                          title: Text('${member.username} (${member.account})'),
                          subtitle: Text(
                            '$hostTag${member.isOwner ? ' · 群主' : ''}',
                          ),
                          trailing: canRemove
                              ? OutlinedButton(
                                  key: ValueKey<String>(
                                    'fed-member-remove-${member.user.stableKey}',
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size(64, 36),
                                  ),
                                  onPressed: _mutatingMembership
                                      ? null
                                      : () async {
                                          await _removeMember(member);
                                          setSheetState(() {});
                                        },
                                  child: const Text('移出'),
                                )
                              : null,
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _leaveGroup() async {
    if (_mutatingMembership) {
      return;
    }
    setState(() => _mutatingMembership = true);
    try {
      final FederatedGroupGrant grant = await widget.groups.leaveFederatedGroup(
        widget.group,
      );
      if (!mounted) {
        return;
      }
      setState(() => _mutatingMembership = false);
      if (!grant.active) {
        _markRevoked();
        _snack('已退出跨服群');
      }
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() => _mutatingMembership = false);
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() => _mutatingMembership = false);
      _snack('退出跨服群失败，请重试');
    }
  }

  Future<void> _removeMember(FederatedGroupMember member) async {
    if (_mutatingMembership) {
      return;
    }
    setState(() => _mutatingMembership = true);
    try {
      await widget.groups.removeFederatedGroupMember(
        group: widget.group,
        user: member.user,
      );
      await _refreshRoster();
      await _pollNewer();
      if (!mounted) {
        return;
      }
      setState(() => _mutatingMembership = false);
      _snack('已移出 ${member.username}');
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() => _mutatingMembership = false);
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() => _mutatingMembership = false);
      _snack('移出成员失败，请重试');
    }
  }

  String _memberLabel(FederatedUserRef? ref) {
    if (ref == null) {
      return '系统消息';
    }
    final FederatedGroupMember? member = _membersByKey[ref.stableKey];
    if (member != null) {
      return '${member.username} (${member.account})';
    }
    return '成员 ${ref.userId.substring(0, 8)}…';
  }

  FederatedGroupMessage? _findMessageById(String id) {
    for (final FederatedGroupMessage m in _messages) {
      if (m.id == id) {
        return m;
      }
    }
    return null;
  }

  void _snack(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _queuedLabel(FederatedDeliveryState state) => switch (state) {
    FederatedDeliveryState.pending => '排队待发送',
    FederatedDeliveryState.sending => '正在发送',
    FederatedDeliveryState.uncertain => '结果待核对（不重复扣发）',
    FederatedDeliveryState.confirmed => '已确认',
    FederatedDeliveryState.cancelled => '已取消',
    FederatedDeliveryState.failed => '发送失败',
  };

  @override
  Widget build(BuildContext context) {
    final List<FederatedTrackedOutboxEntry> queuedList = _queuedById.values
        .toList();
    final bool canCompose = !_revoked && _sendAccess.allowsInput;
    final bool canLoadMoreCached = _canLoadMoreCached;
    final int timelineCount =
        (_canLoadOlder ? 1 : 0) +
        _messages.length +
        queuedList.length +
        _pendingFailed.length;
    return Scaffold(
      backgroundColor: AppColors.paper,
      appBar: AppBar(
        backgroundColor: AppColors.paper,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    widget.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.accentSoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    _originLabel,
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: AppColors.accentDeep,
                    ),
                  ),
                ),
              ],
            ),
            Text(
              widget.groupNumber != null
                  ? '群号 ${widget.groupNumber} · 跨服群聊'
                  : '跨服群聊 · ${_membersByKey.length} 名成员',
              style: const TextStyle(fontSize: 11.5, color: AppColors.inkMuted),
            ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            key: FederatedGroupChatPage.membersButtonKey,
            tooltip: '群成员与退出',
            icon: const Icon(Icons.group_outlined),
            onPressed: _revoked ? null : () => unawaited(_openMembersSheet()),
          ),
          IconButton(
            key: FederatedGroupChatPage.refreshKey,
            tooltip: '刷新群消息',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _loading || _readingCache || _revoked
                ? null
                : () => unawaited(_initialLoad()),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          if (_sendAccess == FederatedSendAccess.unpaired && !_revoked)
            Container(
              key: FederatedGroupChatPage.unpairedBannerKey,
              width: double.infinity,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              color: const Color(0xFFF3ECE4),
              child: const Text(
                '与群主服已解除跨服互联，仅保留此前获准缓存的历史，不可继续发送消息。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: AppColors.inkMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            )
          else if (_sendAccess == FederatedSendAccess.checking && !_revoked)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              color: AppColors.accentSoft,
              child: const Text(
                '已重新配对，正在向群主服核对成员资格与可读区间…',
                style: TextStyle(
                  fontSize: 12.5,
                  color: AppColors.accentDeep,
                  fontWeight: FontWeight.w600,
                ),
              ),
            )
          else if ((_hostOffline ||
                  _sendAccess == FederatedSendAccess.offline) &&
              !_revoked)
            Container(
              key: FederatedGroupChatPage.offlineBannerKey,
              width: double.infinity,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              color: const Color(0xFFF3ECE4),
              child: const Text(
                '群主服当前离线，正展示本机已缓存历史；新发送消息会进入队列等待恢复送达。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: AppColors.inkMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          Expanded(
            child: _revoked
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.lg),
                      child: Column(
                        key: FederatedGroupChatPage.revokedKey,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const Icon(
                            Icons.lock_outline_rounded,
                            size: 36,
                            color: AppColors.inkMuted,
                          ),
                          const SizedBox(height: AppSpacing.md),
                          const Text(
                            '你已退出或被移出该跨服群，群消息访问权限已失效并已清除本地缓存视图。',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: AppColors.inkMuted),
                          ),
                          const SizedBox(height: AppSpacing.md),
                          OutlinedButton(
                            onPressed: () => Navigator.of(context).pop(),
                            child: const Text('返回'),
                          ),
                        ],
                      ),
                    ),
                  )
                : _loading && _messages.isEmpty && queuedList.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : _error != null && _messages.isEmpty && queuedList.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.lg),
                      child: Column(
                        key: FederatedGroupChatPage.errorKey,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(_error!, textAlign: TextAlign.center),
                          const SizedBox(height: AppSpacing.md),
                          OutlinedButton(
                            onPressed: _initialLoad,
                            child: const Text('重试'),
                          ),
                        ],
                      ),
                    ),
                  )
                : _messages.isEmpty &&
                      queuedList.isEmpty &&
                      _pendingFailed.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.lg),
                      child: Text(
                        _sendAccess == FederatedSendAccess.unpaired
                            ? '当前无已缓存历史，且已解除互联。'
                            : '当前入群区间内还没有消息，发送一条跨服群消息试试吧。',
                        key: FederatedGroupChatPage.emptyKey,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 13.5,
                          color: AppColors.inkMuted,
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    key: FederatedGroupChatPage.listKey,
                    controller: _historyScroll,
                    padding: const EdgeInsets.all(AppSpacing.md),
                    itemCount: timelineCount + (canLoadMoreCached ? 1 : 0),
                    itemBuilder: (BuildContext context, int index) {
                      int cursor = index;
                      if (index == timelineCount) {
                        return Center(
                          child: OutlinedButton(
                            onPressed: _loading || _readingCache
                                ? null
                                : () => unawaited(
                                    _loadCachedHistorySafe(more: true),
                                  ),
                            child: Text(
                              _readingCache
                                  ? '正在加载…'
                                  : _cachePageFailed
                                  ? '重试加载缓存消息'
                                  : '加载更多缓存消息',
                            ),
                          ),
                        );
                      }
                      if (_canLoadOlder) {
                        if (cursor == 0) {
                          return Center(
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: OutlinedButton(
                                key: FederatedGroupChatPage.loadOlderKey,
                                onPressed: _loadingOlder ? null : _loadOlder,
                                child: Text(_loadingOlder ? '正在加载…' : '加载更早消息'),
                              ),
                            ),
                          );
                        }
                        cursor -= 1;
                      }
                      if (cursor < _messages.length) {
                        final FederatedGroupMessage msg = _messages[cursor];
                        if (msg.kind == FederatedGroupMessageKind.system) {
                          return Center(
                            child: Container(
                              key: ValueKey<String>('fed-gm-${msg.id}'),
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFEFEAE0),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                msg.text,
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: AppColors.inkMuted,
                                ),
                              ),
                            ),
                          );
                        }
                        final FederatedGroupMessage? quoted =
                            msg.replyTo == null
                            ? null
                            : _findMessageById(msg.replyTo!);
                        return Container(
                          key: ValueKey<String>('fed-gm-${msg.id}'),
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppColors.surface,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: AppColors.border),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  Expanded(
                                    child: Text(
                                      _memberLabel(msg.author),
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: AppColors.accentDeep,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    '#${msg.position} · ${formatClockTime(DateTime.tryParse(msg.createdAt) ?? DateTime.now())}',
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      color: AppColors.inkMuted,
                                    ),
                                  ),
                                  IconButton(
                                    key: ValueKey<String>(
                                      'fed-gm-reply-btn-${msg.id}',
                                    ),
                                    iconSize: 18,
                                    visualDensity: VisualDensity.compact,
                                    tooltip: '引用回复',
                                    icon: const Icon(Icons.reply_rounded),
                                    onPressed: canCompose
                                        ? () =>
                                              setState(() => _replyTarget = msg)
                                        : null,
                                  ),
                                ],
                              ),
                              if (msg.replyTo != null) ...<Widget>[
                                Container(
                                  width: double.infinity,
                                  margin: const EdgeInsets.only(bottom: 6),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: AppColors.accentSoft,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    quoted != null
                                        ? '回复 ${_memberLabel(quoted.author)}：${quoted.text}'
                                        : '回复消息 ${msg.replyTo!.substring(0, 8)}…',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.inkMuted,
                                    ),
                                  ),
                                ),
                              ],
                              if (msg.segments != null &&
                                  msg.segments!.isNotEmpty) ...<Widget>[
                                for (final FederatedGroupSegment seg
                                    in msg.segments!)
                                  if (seg is FederatedTextSegment)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: Text(
                                        seg.text,
                                        style: const TextStyle(
                                          fontSize: 14.5,
                                          height: 1.45,
                                          color: AppColors.ink,
                                        ),
                                      ),
                                    )
                                  else if (seg is FederatedMediaSegment)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: _FederatedGroupMediaTile(
                                        key: ValueKey<String>(
                                          'fed-media-tile-${msg.id}-${seg.media.mediaId}',
                                        ),
                                        groups: widget.groups,
                                        group: widget.group,
                                        messageId: msg.id,
                                        media: seg.media,
                                        onSessionExpired:
                                            widget.onSessionExpired,
                                      ),
                                    ),
                              ] else if (msg.kind ==
                                  FederatedGroupMessageKind.attachment)
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF6F2EA),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    '[跨服媒体] ${msg.text.isEmpty ? '无媒体段落详情' : msg.text}',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      color: AppColors.inkMuted,
                                    ),
                                  ),
                                )
                              else
                                Text(
                                  msg.text,
                                  style: const TextStyle(
                                    fontSize: 14.5,
                                    height: 1.45,
                                    color: AppColors.ink,
                                  ),
                                ),
                              if (msg.mentions.isNotEmpty) ...<Widget>[
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  children: <Widget>[
                                    for (final FederatedUserRef m
                                        in msg.mentions)
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: AppColors.accentSoft,
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                        ),
                                        child: Text(
                                          '@${_memberLabel(m)}',
                                          style: const TextStyle(
                                            fontSize: 11,
                                            color: AppColors.accentDeep,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        );
                      }
                      cursor -= _messages.length;
                      if (cursor < queuedList.length) {
                        final FederatedTrackedOutboxEntry queued =
                            queuedList[cursor];
                        return Container(
                          key: ValueKey<String>('fed-gm-queued-${queued.id}'),
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF3EFE6),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: AppColors.border),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                queued.text,
                                style: const TextStyle(fontSize: 14),
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: <Widget>[
                                  Expanded(
                                    child: Text(
                                      _queuedLabel(queued.state),
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        color: AppColors.inkMuted,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  if (queued.state ==
                                      FederatedDeliveryState.pending)
                                    TextButton(
                                      key: ValueKey<String>(
                                        'fed-gm-cancel-${queued.id}',
                                      ),
                                      onPressed: () =>
                                          unawaited(_cancelQueued(queued)),
                                      child: const Text('取消排队'),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        );
                      }
                      final _PendingGroupSend failed =
                          _pendingFailed[cursor - queuedList.length];
                      return Container(
                        key: ValueKey<String>(
                          'fed-gm-failed-${failed.clientNonce}',
                        ),
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppColors.dangerSurface,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: AppColors.dangerBorder),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(failed.text),
                            const SizedBox(height: 6),
                            Row(
                              children: <Widget>[
                                Expanded(
                                  child: Text(
                                    failed.errorMessage,
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.danger,
                                    ),
                                  ),
                                ),
                                TextButton(
                                  onPressed: _sending || !canCompose
                                      ? null
                                      : () => unawaited(_retryFailed(failed)),
                                  child: const Text('重试发送'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          if (!_revoked)
            _GroupComposer(
              controller: _inputController,
              sending: _sending,
              enabled: canCompose,
              disabledHint: _sendAccess == FederatedSendAccess.unpaired
                  ? '已解除跨服互联，仅可浏览已保存历史'
                  : '正在核对群成员资格…',
              replyTarget: _replyTarget,
              replyAuthorLabel: _replyTarget == null
                  ? null
                  : _memberLabel(_replyTarget!.author),
              mentions: _selectedMentions,
              onClearReply: () => setState(() => _replyTarget = null),
              onRemoveMention: (FederatedGroupMember m) =>
                  setState(() => _selectedMentions.remove(m)),
              onPickMention: _openMentionPicker,
              onSend: _sendNew,
            ),
        ],
      ),
    );
  }
}

class _FederatedGroupMediaTile extends StatefulWidget {
  const _FederatedGroupMediaTile({
    super.key,
    required this.groups,
    required this.group,
    required this.messageId,
    required this.media,
    this.onSessionExpired,
  });

  final GroupService groups;
  final FederatedGroupRef group;
  final String messageId;
  final FederatedMediaInfo media;
  final VoidCallback? onSessionExpired;

  @override
  State<_FederatedGroupMediaTile> createState() =>
      _FederatedGroupMediaTileState();
}

class _FederatedGroupMediaTileState extends State<_FederatedGroupMediaTile> {
  Uint8List? _bytes;
  bool _fromCache = false;
  bool _loading = false;
  String? _error;

  String get _fetchMediaId =>
      widget.media.isVideo && widget.media.coverMediaId != null
      ? widget.media.coverMediaId!
      : widget.media.mediaId;

  int? get _expectedByteSize =>
      widget.media.isVideo && widget.media.coverMediaId != null
      ? null
      : widget.media.byteSize;

  @override
  void initState() {
    super.initState();
    if (widget.media.isImage ||
        (widget.media.isVideo && widget.media.coverMediaId != null)) {
      unawaited(_fetch());
    }
  }

  Future<void> _fetch() async {
    if (_loading) {
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await widget.groups.loadFederatedGroupMedia(
        group: widget.group,
        messageId: widget.messageId,
        mediaId: _fetchMediaId,
        expectedByteSize: _expectedByteSize,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _bytes = result.bytes;
        _fromCache = result.fromCache;
        _loading = false;
        _error = null;
      });
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _loading = false;
        _error = failure.code == 'federation_media_unavailable'
            ? '来源服务不可达，该媒体尚未在本设备缓存'
            : failure.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _error = '媒体加载失败（本设备未完整缓存）';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final Uint8List? bytes = _bytes;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: const Color(0xFFF6F2EA),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (bytes != null &&
              (widget.media.isImage || widget.media.coverMediaId != null))
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.memory(
                bytes,
                height: 160,
                width: double.infinity,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const Padding(
                  padding: EdgeInsets.all(8),
                  child: Text('图片已缓存（非解码预览测试数据）'),
                ),
              ),
            )
          else if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Row(
                children: <Widget>[
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  SizedBox(width: 8),
                  Text('正在分块校验并缓存媒体…', style: TextStyle(fontSize: 12)),
                ],
              ),
            )
          else if (_error != null)
            Container(
              key: ValueKey<String>(
                'fed-media-unavailable-${widget.messageId}-${widget.media.mediaId}',
              ),
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _error!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.danger,
                      ),
                    ),
                  ),
                  TextButton(
                    key: ValueKey<String>(
                      'fed-media-retry-${widget.messageId}-${widget.media.mediaId}',
                    ),
                    onPressed: _fetch,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 6),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '${widget.media.filename} · ${formatBytes(widget.media.byteSize)}'
                  '${bytes != null ? (_fromCache ? ' · 本机缓存命中' : ' · 已完整缓存') : ''}',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppColors.inkMuted,
                  ),
                ),
              ),
              if (bytes == null && !_loading && _error == null)
                TextButton(
                  key: ValueKey<String>(
                    'fed-media-fetch-${widget.messageId}-${widget.media.mediaId}',
                  ),
                  onPressed: _fetch,
                  child: const Text('读取并缓存'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _GroupComposer extends StatelessWidget {
  const _GroupComposer({
    required this.controller,
    required this.sending,
    required this.enabled,
    required this.disabledHint,
    required this.replyTarget,
    required this.replyAuthorLabel,
    required this.mentions,
    required this.onClearReply,
    required this.onRemoveMention,
    required this.onPickMention,
    required this.onSend,
  });

  final TextEditingController controller;
  final bool sending;
  final bool enabled;
  final String disabledHint;
  final FederatedGroupMessage? replyTarget;
  final String? replyAuthorLabel;
  final List<FederatedGroupMember> mentions;
  final VoidCallback onClearReply;
  final ValueChanged<FederatedGroupMember> onRemoveMention;
  final VoidCallback onPickMention;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.sm,
          AppSpacing.md,
          AppSpacing.md,
        ),
        decoration: BoxDecoration(
          color: enabled ? AppColors.surface : const Color(0xFFF3EFE6),
          border: const Border(top: BorderSide(color: AppColors.border)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (replyTarget != null && enabled)
              Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: AppColors.accentSoft,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '回复 $replyAuthorLabel：${replyTarget!.text}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppColors.accentDeep,
                        ),
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      iconSize: 16,
                      onPressed: onClearReply,
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
            if (mentions.isNotEmpty && enabled)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: <Widget>[
                    for (final FederatedGroupMember member in mentions)
                      InputChip(
                        label: Text('@${member.username}'),
                        onDeleted: () => onRemoveMention(member),
                      ),
                  ],
                ),
              ),
            Row(
              children: <Widget>[
                IconButton(
                  key: FederatedGroupChatPage.mentionButtonKey,
                  tooltip: '提及成员',
                  icon: const Icon(Icons.alternate_email_rounded),
                  onPressed: !enabled || sending ? null : onPickMention,
                ),
                Expanded(
                  child: TextField(
                    key: FederatedGroupChatPage.inputKey,
                    controller: controller,
                    enabled: enabled,
                    maxLines: 4,
                    minLines: 1,
                    textInputAction: TextInputAction.send,
                    onSubmitted: enabled ? (_) => onSend() : null,
                    decoration: InputDecoration(
                      hintText: enabled ? '输入跨服群消息（最多 1600 字）…' : disabledHint,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                FilledButton(
                  key: FederatedGroupChatPage.sendButtonKey,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(76, 48),
                  ),
                  onPressed: !enabled || sending ? null : onSend,
                  child: Text(sending ? '发送中' : '发送'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
