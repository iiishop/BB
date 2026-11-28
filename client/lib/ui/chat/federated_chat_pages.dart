import 'dart:async';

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

/// Active cross-server 1:1 DM view backed by `/chat/federation/direct/*`.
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

  int? _nextBeforePosition;
  bool _loading = true;
  bool _loadingOlder = false;
  bool _sending = false;
  String? _error;
  Timer? _pollTimer;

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
    unawaited(_loadLatest());
    _pollTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (mounted && !_loading && !_loadingOlder) {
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

  Future<void> _loadLatest({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final FederatedDirectHistoryPage page = await widget.groups
          .fetchFederatedDirectHistory(peer: widget.peer, limit: 20);
      if (!mounted) {
        return;
      }
      setState(() {
        _mergeMessages(page.items, replaceWindow: true);
        _nextBeforePosition = page.nextBeforePosition;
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
      if (failure.status == 404 && failure.code == 'not_found') {
        setState(() {
          _messages.clear();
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
      if (!mounted) {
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
      if (!mounted) {
        return;
      }
      setState(() {
        _mergeMessages(page.items, replaceWindow: false);
        _nextBeforePosition = page.nextBeforePosition;
        _loadingOlder = false;
      });
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() => _loadingOlder = false);
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted) {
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
    final String text = _inputController.text.trim();
    if (text.isEmpty || _sending) {
      return;
    }
    if (text.length > maxFederatedChatTextLength) {
      _snack('消息正文不能超过 $maxFederatedChatTextLength 字');
      return;
    }
    final String nonce = newOperationId('fdm');
    _inputController.clear();
    await _dispatchSend(clientNonce: nonce, text: text);
  }

  Future<void> _retryFailed(_PendingDirectSend failed) async {
    if (_sending) {
      return;
    }
    await _dispatchSend(
      clientNonce: failed.clientNonce,
      text: failed.text,
      existingPending: failed,
    );
  }

  Future<void> _dispatchSend({
    required String clientNonce,
    required String text,
    _PendingDirectSend? existingPending,
  }) async {
    setState(() => _sending = true);
    try {
      final FederatedDirectMessage delivered = await widget.groups
          .sendFederatedDirectMessage(
            peer: widget.peer,
            clientNonce: clientNonce,
            text: text,
          );
      if (!mounted) {
        return;
      }
      setState(() {
        if (existingPending != null) {
          _pendingFailed.remove(existingPending);
        }
        _mergeMessages(<FederatedDirectMessage>[
          delivered,
        ], replaceWindow: false);
        _sending = false;
        _error = null;
      });
      widget.onMessagesChanged?.call();
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() => _sending = false);
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      _recordPendingFailure(
        clientNonce: clientNonce,
        text: text,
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

  @override
  Widget build(BuildContext context) {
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
          Expanded(
            child: _loading && _messages.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : _error != null && _messages.isEmpty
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
                : _messages.isEmpty && _pendingFailed.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.lg),
                      child: Text(
                        '还没有跨服私聊消息，发送第一条消息后即可建立双方会话。',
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
                      final _PendingDirectSend failed =
                          _pendingFailed[cursor - _messages.length];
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
                                    onPressed: _sending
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
    required this.onSend,
  });

  final TextEditingController controller;
  final bool sending;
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
        decoration: const BoxDecoration(
          color: AppColors.surface,
          border: Border(top: BorderSide(color: AppColors.border)),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                key: FederatedDirectChatPage.inputKey,
                controller: controller,
                maxLines: 4,
                minLines: 1,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => onSend(),
                decoration: const InputDecoration(
                  hintText: '输入跨服私聊消息（最多 1600 字）…',
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            FilledButton(
              key: FederatedDirectChatPage.sendButtonKey,
              style: FilledButton.styleFrom(minimumSize: const Size(76, 48)),
              onPressed: sending ? null : onSend,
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

/// Active cross-server group chat view backed by `/chat/federation/groups/*`.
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
  final List<FederatedGroupMessage> _messages = <FederatedGroupMessage>[];
  final List<_PendingGroupSend> _pendingFailed = <_PendingGroupSend>[];
  final Map<String, FederatedGroupMember> _membersByKey =
      <String, FederatedGroupMember>{};

  FederatedGroupGrant? _grant;
  FederatedGroupMessage? _replyTarget;
  final List<FederatedGroupMember> _selectedMentions = <FederatedGroupMember>[];

  int _lastFetchedPosition = 0;
  bool _canLoadOlder = false;
  bool _loading = true;
  bool _loadingOlder = false;
  bool _sending = false;
  bool _revoked = false;
  bool _mutatingMembership = false;
  String? _error;
  Timer? _pollTimer;

  String get _originLabel =>
      widget.origin?.displayLabel(widget.localInstanceId ?? '') ??
      (widget.group.instanceId == widget.localInstanceId
          ? '本站群'
          : '实例 ${widget.group.instanceId.substring(0, 8)}…');

  bool get _isViewerOwner {
    final String? selfAccount = widget.groups.session.identity?.account;
    if (selfAccount == null) {
      return false;
    }
    return _membersByKey.values.any(
      (FederatedGroupMember m) =>
          m.isOwner &&
          m.account == selfAccount &&
          (widget.localInstanceId == null ||
              m.user.instanceId == widget.group.instanceId),
    );
  }

  bool get _isRemoteGroupHost {
    if (widget.localInstanceId != null) {
      return widget.group.instanceId != widget.localInstanceId;
    }
    return !_isViewerOwner;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_initialLoad());
    _pollTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (mounted && !_loading && !_revoked) {
        unawaited(_pollNewer());
      }
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _inputController.dispose();
    super.dispose();
  }

  Future<void> _initialLoad() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await Future.wait(<Future<void>>[
        _refreshRoster(),
        _loadForwardHistory(),
      ]);
      if (!mounted) {
        return;
      }
      if (!_revoked && (_grant?.active ?? true)) {
        widget.groups.rememberFederatedGroup(
          FederatedGroupBookmark(
            group: widget.group,
            name: widget.name,
            groupNumber: widget.groupNumber,
            origin: widget.origin,
          ),
        );
      }
      setState(() => _loading = false);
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
      setState(() {
        _loading = false;
        _error = failure.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _error = '跨服群聊加载失败，请重试';
      });
    }
  }

  Future<void> _refreshRoster() async {
    final Map<String, FederatedGroupMember> next =
        <String, FederatedGroupMember>{};
    FederatedUserRef? cursor;
    for (int pageIndex = 0; pageIndex < 25; pageIndex += 1) {
      final FederatedGroupRoster page = await widget.groups
          .fetchFederatedGroupMembers(
            group: widget.group,
            afterUser: cursor,
            limit: 20,
          );
      for (final FederatedGroupMember member in page.items) {
        next[member.user.stableKey] = member;
      }
      if (page.nextUser == null || page.items.isEmpty) {
        break;
      }
      cursor = page.nextUser;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _membersByKey
        ..clear()
        ..addAll(next);
    });
  }

  Future<void> _loadForwardHistory({int? afterPosition}) async {
    int? cursor = afterPosition;
    for (int pageIndex = 0; pageIndex < 25; pageIndex += 1) {
      final FederatedGroupHistoryPage page = await widget.groups
          .fetchFederatedGroupHistory(
            group: widget.group,
            afterPosition: cursor,
            limit: 20,
          );
      if (!mounted) {
        return;
      }
      if (!page.grant.active) {
        _markRevoked();
        return;
      }
      _applyGrantAndItems(page, replaceOnGrantReset: afterPosition == null);
      cursor = page.nextPosition;
      _lastFetchedPosition = page.nextPosition;
      if (!page.hasMore || page.items.isEmpty) {
        break;
      }
    }
  }

  Future<void> _pollNewer() async {
    try {
      await _loadForwardHistory(
        afterPosition: _lastFetchedPosition > 0 ? _lastFetchedPosition : null,
      );
      await _refreshRoster();
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else if (failure.status == 404) {
        _markRevoked();
      }
    } catch (_) {
      // Quiet background poll errors keep current messages visible.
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
      final FederatedGroupHistoryPage page = await widget.groups
          .fetchFederatedGroupHistory(
            group: widget.group,
            beforePosition: earliest,
            limit: 20,
          );
      if (!mounted) {
        return;
      }
      if (!page.grant.active) {
        _markRevoked();
        return;
      }
      setState(() {
        _applyGrantAndItems(page, replaceOnGrantReset: false);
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

  void _applyGrantAndItems(
    FederatedGroupHistoryPage page, {
    required bool replaceOnGrantReset,
  }) {
    setState(() {
      final FederatedGroupGrant? previousGrant = _grant;
      _grant = page.grant;
      if (previousGrant != null &&
          (previousGrant.revision != page.grant.revision ||
              previousGrant.visibleAfter != page.grant.visibleAfter)) {
        _messages.clear();
        _replyTarget = null;
      } else if (replaceOnGrantReset && _lastFetchedPosition == 0) {
        _messages.clear();
      }
      final Map<String, FederatedGroupMessage> byId =
          <String, FederatedGroupMessage>{
            for (final FederatedGroupMessage m in _messages) m.id: m,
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
      if (page.nextPosition > _lastFetchedPosition) {
        _lastFetchedPosition = page.nextPosition;
      }
    });
  }

  void _markRevoked() {
    setState(() {
      _revoked = true;
      _loading = false;
      _loadingOlder = false;
      _messages.clear();
      _membersByKey.clear();
      _replyTarget = null;
      _selectedMentions.clear();
      _error = null;
    });
    widget.onGroupsChanged?.call();
  }

  Future<void> _sendNew() async {
    final String text = _inputController.text.trim();
    if (text.isEmpty || _sending || _revoked) {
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
    await _dispatchSend(
      clientNonce: nonce,
      text: text,
      replyTo: replyTo,
      mentions: mentions,
    );
  }

  Future<void> _retryFailed(_PendingGroupSend failed) async {
    if (_sending || _revoked) {
      return;
    }
    await _dispatchSend(
      clientNonce: failed.clientNonce,
      text: failed.text,
      replyTo: failed.replyTo,
      mentions: failed.mentions,
      existingPending: failed,
    );
  }

  Future<void> _dispatchSend({
    required String clientNonce,
    required String text,
    String? replyTo,
    required List<FederatedUserRef> mentions,
    _PendingGroupSend? existingPending,
  }) async {
    setState(() => _sending = true);
    try {
      final FederatedGroupMessage msg = await widget.groups
          .sendFederatedGroupMessage(
            group: widget.group,
            clientNonce: clientNonce,
            text: text,
            replyTo: replyTo,
            mentions: mentions,
          );
      if (!mounted) {
        return;
      }
      setState(() {
        if (existingPending != null) {
          _pendingFailed.remove(existingPending);
        }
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
        if (msg.position > _lastFetchedPosition) {
          _lastFetchedPosition = msg.position;
        }
        _sending = false;
      });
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

  @override
  Widget build(BuildContext context) {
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
            onPressed: _loading || _revoked
                ? null
                : () => unawaited(_initialLoad()),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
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
                            '你已退出或被移出该跨服群，群消息访问权限已失效并已清除本地视图。',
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
                : _loading && _messages.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : _error != null && _messages.isEmpty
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
                : _messages.isEmpty && _pendingFailed.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.lg),
                      child: Text(
                        '当前入群区间内还没有消息，发送一条跨服群消息试试吧。',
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
                    padding: const EdgeInsets.all(AppSpacing.md),
                    itemCount:
                        (_canLoadOlder ? 1 : 0) +
                        _messages.length +
                        _pendingFailed.length,
                    itemBuilder: (BuildContext context, int index) {
                      int cursor = index;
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
                                    onPressed: () {
                                      setState(() => _replyTarget = msg);
                                    },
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
                              if (msg.kind ==
                                  FederatedGroupMessageKind.attachment)
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF6F2EA),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    '[跨服媒体占位] ${msg.text.isEmpty ? '本阶段暂不支持跨服媒体下载' : msg.text}',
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
                      final _PendingGroupSend failed =
                          _pendingFailed[cursor - _messages.length];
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
                                  onPressed: _sending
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

class _GroupComposer extends StatelessWidget {
  const _GroupComposer({
    required this.controller,
    required this.sending,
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
        decoration: const BoxDecoration(
          color: AppColors.surface,
          border: Border(top: BorderSide(color: AppColors.border)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (replyTarget != null)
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
            if (mentions.isNotEmpty)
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
                  onPressed: sending ? null : onPickMention,
                ),
                Expanded(
                  child: TextField(
                    key: FederatedGroupChatPage.inputKey,
                    controller: controller,
                    maxLines: 4,
                    minLines: 1,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => onSend(),
                    decoration: const InputDecoration(
                      hintText: '输入跨服群消息（最多 1600 字）…',
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                FilledButton(
                  key: FederatedGroupChatPage.sendButtonKey,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(76, 48),
                  ),
                  onPressed: sending ? null : onSend,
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
