import 'dart:async';

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/federation_directory_models.dart';
import '../../services/chat_service.dart';
import '../../services/group_service.dart';
import '../../services/profile_service.dart';
import '../profile/federated_directory_ui.dart';
import '../profile/profile_panel.dart';
import 'user_identity_row.dart';

class FederatedInviteTarget {
  const FederatedInviteTarget({
    required this.card,
    required this.origin,
    required this.localInstanceId,
  });

  final FederatedUserCard card;
  final FederatedOrigin origin;
  final String localInstanceId;

  String get stableKey => card.user.stableKey;
}

class GroupInviteSelection {
  const GroupInviteSelection({
    required this.localUsers,
    required this.remoteUsers,
  });

  final List<ChatUser> localUsers;
  final List<FederatedInviteTarget> remoteUsers;

  bool get isEmpty => localUsers.isEmpty && remoteUsers.isEmpty;

  int get totalCount => localUsers.length + remoteUsers.length;
}

Future<List<ChatUser>?> openUserDirectoryPicker(
  BuildContext context, {
  required ChatService chat,
  required ProfileGateway profile,
  Set<String> excludedAccounts = const <String>{},
  bool allowEmpty = true,
  VoidCallback? onSessionExpired,
}) => openProfileSurface<List<ChatUser>>(
  context,
  label: '选择用户',
  builder: (_) => UserDirectoryPicker(
    chat: chat,
    profile: profile,
    excludedAccounts: excludedAccounts,
    allowEmpty: allowEmpty,
    onSessionExpired: onSessionExpired,
  ),
);

Future<GroupInviteSelection?> openGroupInvitePicker(
  BuildContext context, {
  required ChatService chat,
  required GroupService groups,
  required ProfileGateway profile,
  Set<String> excludedAccounts = const <String>{},
  VoidCallback? onSessionExpired,
}) => openProfileSurface<GroupInviteSelection>(
  context,
  label: '选择邀请对象',
  builder: (_) => _GroupInvitePickerShell(
    chat: chat,
    groups: groups,
    profile: profile,
    excludedAccounts: excludedAccounts,
    onSessionExpired: onSessionExpired,
  ),
);

class _GroupInvitePickerShell extends StatelessWidget {
  const _GroupInvitePickerShell({
    required this.chat,
    required this.groups,
    required this.profile,
    required this.excludedAccounts,
    this.onSessionExpired,
  });

  final ChatService chat;
  final GroupService groups;
  final ProfileGateway profile;
  final Set<String> excludedAccounts;
  final VoidCallback? onSessionExpired;

  @override
  Widget build(BuildContext context) => UserDirectoryPicker(
    chat: chat,
    groups: groups,
    profile: profile,
    excludedAccounts: excludedAccounts,
    allowEmpty: false,
    onSessionExpired: onSessionExpired,
    onConfirmSelection: (GroupInviteSelection selection) =>
        Navigator.of(context).pop(selection),
  );
}

/// Reads the existing BB directory without sorting by chats or deriving unread.
/// When [groups] is provided, also supports direct-peer federated user search
/// distinguished by `{instance_id, user_id}` for group invitations.
/// An empty selection is a valid creation choice; cancel returns null.
class UserDirectoryPicker extends StatefulWidget {
  const UserDirectoryPicker({
    super.key,
    required this.chat,
    required this.profile,
    this.groups,
    this.excludedAccounts = const <String>{},
    this.allowEmpty = true,
    this.onSessionExpired,
    this.onConfirmSelection,
  });

  final ChatService chat;
  final GroupService? groups;
  final ProfileGateway profile;
  final Set<String> excludedAccounts;
  final bool allowEmpty;
  final VoidCallback? onSessionExpired;
  final ValueChanged<GroupInviteSelection>? onConfirmSelection;

  static const Key confirmKey = Key('directory-confirm');
  static const Key searchKey = Key('directory-search');
  static const Key federatedSearchKey = Key('directory-federated-search');
  static const Key retryKey = Key('directory-retry');
  static const Key listKey = Key('directory-list');

  @override
  State<UserDirectoryPicker> createState() => _UserDirectoryPickerState();
}

class _UserDirectoryPickerState extends State<UserDirectoryPicker> {
  List<ChatUser> _users = <ChatUser>[];
  final Set<String> _selectedLocal = <String>{};
  final Map<String, FederatedInviteTarget> _selectedRemote =
      <String, FederatedInviteTarget>{};
  String _query = '';
  String? _error;
  bool _loading = true;

  bool _federatedLoading = false;
  String? _federatedError;
  String? _localInstanceId;
  List<FederatedInviteTarget> _remoteMatches = <FederatedInviteTarget>[];
  List<FederatedOrigin> _unavailableOrigins = <FederatedOrigin>[];
  List<FederatedUserOriginPage> _remotePages = <FederatedUserOriginPage>[];
  int _federatedSearchTicket = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final Map<String, ChatUser> users = <String, ChatUser>{};
      String after = '';
      while (true) {
        final UserPage page = await widget.chat.listUsers(
          afterAccount: after,
          limit: 100,
        );
        if (!mounted) {
          return;
        }
        for (final ChatUser user in page.items) {
          if (user.account != widget.chat.selfAccount &&
              !widget.excludedAccounts.contains(user.account)) {
            users[user.account] = user;
          }
        }
        final String? next = page.nextCursor;
        if (next == null) {
          break;
        }
        if (next.compareTo(after) <= 0) {
          throw const FormatException('user cursor did not advance');
        }
        after = next;
      }
      setState(() {
        _users = users.values.toList()
          ..sort((a, b) => a.account.compareTo(b.account));
        _selectedLocal.retainAll(users.keys);
        _loading = false;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error is AuthFailure ? error.message : '用户目录加载失败，请重试';
      });
      if (error is AuthFailure && error.status == 401) {
        widget.onSessionExpired?.call();
      }
    }
  }

  Future<void> _searchFederated(String rawQuery) async {
    final GroupService? groups = widget.groups;
    final String trimmed = rawQuery.trim();
    if (groups == null) {
      return;
    }
    final int ticket = ++_federatedSearchTicket;
    if (trimmed.isEmpty) {
      setState(() {
        _federatedLoading = false;
        _federatedError = null;
        _remoteMatches = <FederatedInviteTarget>[];
        _unavailableOrigins = <FederatedOrigin>[];
        _remotePages = <FederatedUserOriginPage>[];
      });
      return;
    }
    if (trimmed.runes.length > 24) {
      return;
    }
    setState(() {
      _federatedLoading = true;
      _federatedError = null;
    });
    try {
      final FederatedUserSearchResult result = await groups
          .searchFederatedUsers(query: trimmed, limit: 15);
      if (!mounted || _federatedSearchTicket != ticket) {
        return;
      }
      _applyFederatedResult(result);
    } on AuthFailure catch (failure) {
      if (!mounted || _federatedSearchTicket != ticket) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      if (failure.status == 404) {
        // Legacy/mock server without federation routes: keep local directory.
        setState(() {
          _federatedLoading = false;
          _federatedError = null;
          _remoteMatches = <FederatedInviteTarget>[];
          _unavailableOrigins = <FederatedOrigin>[];
          _remotePages = <FederatedUserOriginPage>[];
        });
        return;
      }
      setState(() {
        _federatedLoading = false;
        _federatedError = failure.message;
      });
    } catch (_) {
      if (!mounted || _federatedSearchTicket != ticket) {
        return;
      }
      setState(() {
        _federatedLoading = false;
        _federatedError = '跨服用户搜索失败';
      });
    }
  }

  void _applyFederatedResult(FederatedUserSearchResult result) {
    final List<FederatedInviteTarget> remote = <FederatedInviteTarget>[];
    final Set<String> seen = <String>{};
    for (final FederatedUserOriginPage page in result.pages) {
      if (page.origin.instanceId == result.localInstanceId) {
        continue;
      }
      for (final FederatedUserCard card in page.items) {
        if (seen.add(card.user.stableKey)) {
          remote.add(
            FederatedInviteTarget(
              card: card,
              origin: page.origin,
              localInstanceId: result.localInstanceId,
            ),
          );
        }
      }
    }
    setState(() {
      _localInstanceId = result.localInstanceId;
      _remoteMatches = List<FederatedInviteTarget>.unmodifiable(remote);
      _unavailableOrigins = result.unavailable;
      _remotePages = result.pages
          .where((p) => p.origin.instanceId != result.localInstanceId)
          .toList(growable: false);
      _federatedLoading = false;
      _federatedError = null;
    });
  }

  Future<void> _loadMoreRemoteOrigin(FederatedUserOriginPage page) async {
    final GroupService? groups = widget.groups;
    final String? cursor = page.nextAfterAccount;
    final String trimmed = _query.trim();
    if (groups == null || cursor == null || trimmed.isEmpty) {
      return;
    }
    final int ticket = _federatedSearchTicket;
    setState(() => _federatedLoading = true);
    try {
      final FederatedUserSearchResult more = await groups.searchFederatedUsers(
        query: trimmed,
        limit: 15,
        instanceId: page.origin.instanceId,
        afterAccount: cursor,
      );
      if (!mounted || _federatedSearchTicket != ticket) {
        return;
      }
      final FederatedUserOriginPage? nextPage = more.pages.isEmpty
          ? null
          : more.pages.first;
      final List<FederatedInviteTarget> merged = <FederatedInviteTarget>[
        ..._remoteMatches,
      ];
      final Set<String> seen = <String>{
        for (final FederatedInviteTarget t in _remoteMatches) t.stableKey,
      };
      if (nextPage != null) {
        for (final FederatedUserCard card in nextPage.items) {
          if (seen.add(card.user.stableKey)) {
            merged.add(
              FederatedInviteTarget(
                card: card,
                origin: page.origin,
                localInstanceId: more.localInstanceId,
              ),
            );
          }
        }
      }
      setState(() {
        _remoteMatches = List<FederatedInviteTarget>.unmodifiable(merged);
        _remotePages = _remotePages
            .map((FederatedUserOriginPage p) {
              if (p.origin.instanceId != page.origin.instanceId ||
                  nextPage == null) {
                return p;
              }
              return FederatedUserOriginPage(
                origin: p.origin,
                items: <FederatedUserCard>[...p.items, ...nextPage.items],
                nextAfterAccount: nextPage.nextAfterAccount,
              );
            })
            .toList(growable: false);
        _federatedLoading = false;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || _federatedSearchTicket != ticket) {
        return;
      }
      setState(() => _federatedLoading = false);
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        setState(() => _federatedError = failure.message);
      }
    } catch (_) {
      if (!mounted || _federatedSearchTicket != ticket) {
        return;
      }
      setState(() {
        _federatedLoading = false;
        _federatedError = '跨服用户分页加载失败';
      });
    }
  }

  int get _totalSelectedCount => _selectedLocal.length + _selectedRemote.length;

  void _confirm() {
    final List<ChatUser> localUsers = _users
        .where((ChatUser u) => _selectedLocal.contains(u.account))
        .toList(growable: false);
    if (widget.onConfirmSelection != null) {
      widget.onConfirmSelection!(
        GroupInviteSelection(
          localUsers: localUsers,
          remoteUsers: _selectedRemote.values.toList(growable: false),
        ),
      );
      return;
    }
    Navigator.of(context).pop(localUsers);
  }

  @override
  Widget build(BuildContext context) {
    final String query = _query.toLowerCase().trim();
    final List<ChatUser> users = _users
        .where(
          (u) =>
              u.account.contains(query) ||
              u.username.toLowerCase().contains(query),
        )
        .toList();
    final bool hasFederated = widget.groups != null;
    final List<FederatedInviteTarget> remoteMatches = hasFederated
        ? _remoteMatches
        : const <FederatedInviteTarget>[];
    final bool anyItems = users.isNotEmpty || remoteMatches.isNotEmpty;

    return Material(
      color: AppColors.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppBar(
            title: const Text('选择用户'),
            leading: CloseButton(onPressed: () => Navigator.of(context).pop()),
          ),
          Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        key: UserDirectoryPicker.searchKey,
                        decoration: InputDecoration(
                          labelText: hasFederated ? '昵称或BB号（含直连服）' : '昵称或BB号',
                          prefixIcon: const Icon(Icons.search_rounded),
                        ),
                        onChanged: (String value) {
                          setState(() => _query = value);
                          if (hasFederated) {
                            unawaited(_searchFederated(value));
                          }
                        },
                        onSubmitted: hasFederated
                            ? (String value) =>
                                  unawaited(_searchFederated(value))
                            : null,
                      ),
                    ),
                    if (hasFederated) ...<Widget>[
                      const SizedBox(width: AppSpacing.sm),
                      OutlinedButton(
                        key: UserDirectoryPicker.federatedSearchKey,
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(76, 52),
                        ),
                        onPressed: _query.trim().isEmpty || _federatedLoading
                            ? null
                            : () => unawaited(_searchFederated(_query)),
                        child: Text(_federatedLoading ? '搜索中' : '搜跨服'),
                      ),
                    ],
                  ],
                ),
                if (_unavailableOrigins.isNotEmpty) ...<Widget>[
                  const SizedBox(height: AppSpacing.sm),
                  FederationUnavailableBanner(
                    unavailable: _unavailableOrigins,
                    localInstanceId: _localInstanceId ?? '',
                    subject: '直连服候选',
                    onRetry: _query.trim().isEmpty
                        ? null
                        : () => unawaited(_searchFederated(_query)),
                  ),
                ],
                if (_federatedError != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    _federatedError!,
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.danger,
                    ),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                ? Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(AppSpacing.md),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(_error!, textAlign: TextAlign.center),
                          TextButton(
                            key: UserDirectoryPicker.retryKey,
                            onPressed: _load,
                            child: const Text('重试'),
                          ),
                        ],
                      ),
                    ),
                  )
                : !anyItems
                ? Center(child: Text(query.isEmpty ? '暂无可选择的用户' : '没有匹配的用户'))
                : ListView(
                    key: UserDirectoryPicker.listKey,
                    children: <Widget>[
                      for (final ChatUser user in users)
                        UserIdentityRow(
                          user: user,
                          profile: widget.profile,
                          selected: _selectedLocal.contains(user.account),
                          onSelected: (value) => setState(() {
                            value
                                ? _selectedLocal.add(user.account)
                                : _selectedLocal.remove(user.account);
                          }),
                        ),
                      if (remoteMatches.isNotEmpty) ...<Widget>[
                        const Padding(
                          padding: EdgeInsets.fromLTRB(
                            AppSpacing.md,
                            AppSpacing.sm,
                            AppSpacing.md,
                            AppSpacing.xs,
                          ),
                          child: Text(
                            '直连服用户',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: AppColors.inkMuted,
                            ),
                          ),
                        ),
                        for (final FederatedInviteTarget target
                            in remoteMatches)
                          _FederatedInviteRow(
                            key: ValueKey<String>(
                              'fed-invite-row-${target.stableKey}',
                            ),
                            target: target,
                            selected: _selectedRemote.containsKey(
                              target.stableKey,
                            ),
                            onChanged: (bool value) => setState(() {
                              if (value) {
                                _selectedRemote[target.stableKey] = target;
                              } else {
                                _selectedRemote.remove(target.stableKey);
                              }
                            }),
                          ),
                        for (final FederatedUserOriginPage page in _remotePages)
                          if (page.nextAfterAccount != null)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: AppSpacing.md,
                                vertical: AppSpacing.xs,
                              ),
                              child: OutlinedButton(
                                onPressed: _federatedLoading
                                    ? null
                                    : () => unawaited(
                                        _loadMoreRemoteOrigin(page),
                                      ),
                                child: Text(
                                  '加载更多（${page.origin.displayLabel(_localInstanceId ?? '')}）',
                                ),
                              ),
                            ),
                      ],
                    ],
                  ),
          ),
          Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: FilledButton(
              key: UserDirectoryPicker.confirmKey,
              onPressed:
                  _loading ||
                      _error != null ||
                      (!widget.allowEmpty && _totalSelectedCount == 0)
                  ? null
                  : _confirm,
              child: Text(
                _totalSelectedCount == 0
                    ? (widget.allowEmpty ? '跳过，暂不邀请' : '请选择用户')
                    : '确认选择（$_totalSelectedCount）',
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FederatedInviteRow extends StatelessWidget {
  const _FederatedInviteRow({
    super.key,
    required this.target,
    required this.selected,
    required this.onChanged,
  });

  final FederatedInviteTarget target;
  final bool selected;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? AppColors.accentSoft : Colors.transparent,
      child: CheckboxListTile(
        value: selected,
        onChanged: (bool? value) => onChanged(value ?? false),
        title: Row(
          children: <Widget>[
            Flexible(
              child: Text(
                target.card.username,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const SizedBox(width: 6),
            OriginBadgeChip(
              origin: target.origin,
              localInstanceId: target.localInstanceId,
            ),
          ],
        ),
        subtitle: Text(
          'BB号 ${target.card.account}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ),
    );
  }
}
