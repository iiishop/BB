import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/federation_directory_models.dart';
import '../../services/group_service.dart';
import '../../services/profile_service.dart';
import '../chat/chat_format.dart';
import '../chat/federated_chat_pages.dart';
import 'group_profile_panel.dart';
import 'profile_panel.dart';

/// Opens the cross-server user search surface (local + direct paired servers).
Future<void> openFindUserDialog(
  BuildContext context, {
  required GroupService groups,
  ProfileGateway? profile,
  Future<void> Function(ChatUser user)? onOpenDirectChat,
  ValueChanged<FederatedDirectChatSelection>? onSelectFederatedDirectChat,
  Future<void> Function(FederatedDirectChatSelection selection)?
  onOpenFederatedDirectChat,
  VoidCallback? onSessionExpired,
}) => openProfileSurface<void>(
  context,
  label: '找用户',
  builder: (_) => FederatedUserSearchSheet(
    groups: groups,
    profile: profile,
    onOpenDirectChat: onOpenDirectChat,
    onSelectFederatedDirectChat: onSelectFederatedDirectChat,
    onOpenFederatedDirectChat: onOpenFederatedDirectChat,
    onSessionExpired: onSessionExpired,
  ),
);

/// Opens the remote group profile surface for a selected federated group.
Future<void> openFederatedGroupProfile(
  BuildContext context, {
  required GroupService groups,
  required FederatedGroupRef group,
  FederatedLocatedGroup? initialProfile,
  String? localInstanceId,
  VoidCallback? onGroupsChanged,
  VoidCallback? onSessionExpired,
}) => openProfileSurface<void>(
  context,
  label: '跨服群资料',
  slideFromLeftOnMobile: true,
  dialogBarrierColor:
      resolveProfilePanelMode(context) == ProfilePanelMode.desktop
      ? const Color(0x42161D1E)
      : Colors.transparent,
  builder: (_) => FederatedGroupProfileSheet(
    groups: groups,
    group: group,
    initialProfile: initialProfile,
    localInstanceId: localInstanceId,
    onGroupsChanged: onGroupsChanged,
    onSessionExpired: onSessionExpired,
  ),
);

/// Warning banner shown when one or more direct paired servers are unreachable.
class FederationUnavailableBanner extends StatelessWidget {
  const FederationUnavailableBanner({
    super.key,
    required this.unavailable,
    required this.localInstanceId,
    this.subject = '搜索结果',
    this.onRetry,
  });

  final List<FederatedOrigin> unavailable;
  final String localInstanceId;
  final String subject;
  final VoidCallback? onRetry;

  static const Key bannerKey = Key('federation-unavailable-banner');

  @override
  Widget build(BuildContext context) {
    if (unavailable.isEmpty) {
      return const SizedBox.shrink();
    }
    final String origins = unavailable
        .map((FederatedOrigin o) => o.displayLabel(localInstanceId))
        .join('、');
    return Container(
      key: bannerKey,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm + 2,
      ),
      decoration: BoxDecoration(
        color: AppColors.warningSurface,
        borderRadius: BorderRadius.circular(AppRadius.field),
        border: Border.all(color: AppColors.warningBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Padding(
            padding: EdgeInsets.only(top: 1),
            child: Icon(
              Icons.cloud_off_rounded,
              size: 18,
              color: AppColors.warning,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              '以下直连服暂不可达，$subject可能不完整：$origins',
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.45,
                color: AppColors.warning,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (onRetry != null)
            TextButton(
              onPressed: onRetry,
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 32),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                foregroundColor: AppColors.warning,
              ),
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }
}

/// Origin pill distinguishing local vs remote paired servers.
class OriginBadgeChip extends StatelessWidget {
  const OriginBadgeChip({
    super.key,
    required this.origin,
    required this.localInstanceId,
  });

  final FederatedOrigin origin;
  final String localInstanceId;

  bool get _isLocal => origin.instanceId == localInstanceId;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: _isLocal ? const Color(0xFFEFEAE0) : AppColors.accentSoft,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        origin.displayLabel(localInstanceId),
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: _isLocal ? AppColors.inkMuted : AppColors.accentDeep,
        ),
      ),
    );
  }
}

class _CollisionChip extends StatelessWidget {
  const _CollisionChip();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: AppColors.warningSurface,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.warningBorder),
      ),
      child: const Text(
        '同名同号',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: AppColors.warning,
        ),
      ),
    );
  }
}

/// Loads and renders a federated group's avatar via `/chat/federation/groups/avatar`.
class FederatedGroupAvatarBadge extends StatefulWidget {
  const FederatedGroupAvatarBadge({
    super.key,
    required this.groups,
    required this.group,
    required this.avatarVersion,
    required this.name,
    this.size = 48,
  });

  final GroupService groups;
  final FederatedGroupRef group;
  final String avatarVersion;
  final String name;
  final double size;

  @override
  State<FederatedGroupAvatarBadge> createState() =>
      _FederatedGroupAvatarBadgeState();
}

class _FederatedGroupAvatarBadgeState extends State<FederatedGroupAvatarBadge> {
  Uint8List? _bytes;
  int _ticket = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant FederatedGroupAvatarBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.group != widget.group ||
        oldWidget.avatarVersion != widget.avatarVersion) {
      _bytes = null;
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final int ticket = ++_ticket;
    try {
      final Uint8List bytes = await widget.groups.loadFederatedGroupAvatar(
        group: widget.group,
        expectedVersion: widget.avatarVersion,
      );
      if (mounted && _ticket == ticket) {
        setState(() => _bytes = bytes);
      }
    } catch (_) {
      // Fallback cleanly to emblem art when avatar fetch fails.
    }
  }

  @override
  Widget build(BuildContext context) => GroupAvatarBadge(
    bytes: _bytes,
    size: widget.size,
    semanticLabel: '${widget.name}群头像',
  );
}

enum _UserSearchStep { search, profile, pendingRemote }

class _UserSearchEntry {
  const _UserSearchEntry({required this.card, required this.origin});

  final FederatedUserCard card;
  final FederatedOrigin origin;

  String get stableKey => card.user.stableKey;
}

class FederatedUserSearchSheet extends StatefulWidget {
  const FederatedUserSearchSheet({
    super.key,
    required this.groups,
    this.profile,
    this.onOpenDirectChat,
    this.onSelectFederatedDirectChat,
    this.onOpenFederatedDirectChat,
    this.onSessionExpired,
  });

  final GroupService groups;
  final ProfileGateway? profile;
  final Future<void> Function(ChatUser user)? onOpenDirectChat;
  final ValueChanged<FederatedDirectChatSelection>? onSelectFederatedDirectChat;
  final Future<void> Function(FederatedDirectChatSelection selection)?
  onOpenFederatedDirectChat;
  final VoidCallback? onSessionExpired;

  static const Key queryInputKey = Key('find-user-query-input');
  static const Key searchSubmitKey = Key('find-user-submit');
  static const Key clearQueryKey = Key('find-user-clear');
  static const Key sendMessageKey = Key('federated-user-send-message');
  static const Key disambiguationSheetKey = Key('same-number-pick-sheet');
  static const Key pendingRemoteCardKey = Key('federated-direct-pending-card');
  static const Key openDirectChatKey = Key('federated-open-direct-chat');

  @override
  State<FederatedUserSearchSheet> createState() =>
      _FederatedUserSearchSheetState();
}

class _FederatedUserSearchSheetState extends State<FederatedUserSearchSheet> {
  final TextEditingController _queryController = TextEditingController();
  bool _loading = false;
  String? _error;
  String _activeQuery = '';
  String? _localInstanceId;
  List<FederatedUserOriginPage> _originPages = <FederatedUserOriginPage>[];
  List<FederatedOrigin> _unavailable = <FederatedOrigin>[];
  final Set<String> _loadingMoreOrigins = <String>{};
  int _searchTicket = 0;

  _UserSearchStep _step = _UserSearchStep.search;
  _UserSearchEntry? _selectedEntry;
  FederatedDirectChatSelection? _pendingRemoteSelection;

  @override
  void dispose() {
    _queryController.dispose();
    super.dispose();
  }

  List<_UserSearchEntry> get _allEntries {
    final List<_UserSearchEntry> list = <_UserSearchEntry>[];
    final Set<String> seen = <String>{};
    for (final FederatedUserOriginPage page in _originPages) {
      for (final FederatedUserCard card in page.items) {
        if (seen.add(card.user.stableKey)) {
          list.add(_UserSearchEntry(card: card, origin: page.origin));
        }
      }
    }
    return list;
  }

  /// Scenario 3B rule: only exact `(username, account)` collisions trigger
  /// pre-send disambiguation.
  List<_UserSearchEntry> _collidingEntriesFor(FederatedUserCard card) =>
      _allEntries
          .where(
            (_UserSearchEntry e) =>
                e.card.username == card.username &&
                e.card.account == card.account,
          )
          .toList(growable: false);

  bool _isColliding(FederatedUserCard card) =>
      _collidingEntriesFor(card).length > 1;

  Future<void> _search() async {
    final String query = _queryController.text.trim();
    if (query.isEmpty) {
      setState(() => _error = '请输入昵称或 BB 号');
      return;
    }
    if (query.runes.length > 24) {
      setState(() => _error = '搜索关键词不能超过 24 个字符');
      return;
    }
    final int ticket = ++_searchTicket;
    setState(() {
      _loading = true;
      _error = null;
      _activeQuery = query;
      _step = _UserSearchStep.search;
      _selectedEntry = null;
      _pendingRemoteSelection = null;
    });
    try {
      final FederatedUserSearchResult result = await widget.groups
          .searchFederatedUsers(query: query, limit: 15);
      if (!mounted || _searchTicket != ticket) {
        return;
      }
      setState(() {
        _localInstanceId = result.localInstanceId;
        _originPages = result.pages;
        _unavailable = result.unavailable;
        _loading = false;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || _searchTicket != ticket) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _loading = false;
        _error = failure.message;
      });
    } catch (_) {
      if (!mounted || _searchTicket != ticket) {
        return;
      }
      setState(() {
        _loading = false;
        _error = '搜索用户失败，请重试';
      });
    }
  }

  Future<void> _loadMoreForOrigin(FederatedUserOriginPage page) async {
    final String? cursor = page.nextAfterAccount;
    if (cursor == null ||
        _activeQuery.isEmpty ||
        _loadingMoreOrigins.contains(page.origin.instanceId)) {
      return;
    }
    final int ticket = _searchTicket;
    setState(() {
      _loadingMoreOrigins.add(page.origin.instanceId);
      _error = null;
    });
    try {
      final FederatedUserSearchResult more = await widget.groups
          .searchFederatedUsers(
            query: _activeQuery,
            limit: 15,
            instanceId: page.origin.instanceId,
            afterAccount: cursor,
          );
      if (!mounted || _searchTicket != ticket) {
        return;
      }
      final FederatedUserOriginPage? nextPage = more.pages.isEmpty
          ? null
          : more.pages.first;
      setState(() {
        _loadingMoreOrigins.remove(page.origin.instanceId);
        if (nextPage != null) {
          _originPages = _originPages
              .map((FederatedUserOriginPage existing) {
                if (existing.origin.instanceId != page.origin.instanceId) {
                  return existing;
                }
                final List<FederatedUserCard> merged = <FederatedUserCard>[
                  ...existing.items,
                ];
                final Set<String> seen = <String>{
                  for (final FederatedUserCard c in existing.items)
                    c.user.stableKey,
                };
                for (final FederatedUserCard item in nextPage.items) {
                  if (seen.add(item.user.stableKey)) {
                    merged.add(item);
                  }
                }
                return FederatedUserOriginPage(
                  origin: existing.origin,
                  items: List<FederatedUserCard>.unmodifiable(merged),
                  nextAfterAccount: nextPage.nextAfterAccount,
                );
              })
              .toList(growable: false);
        }
        if (more.unavailable.isNotEmpty) {
          final Set<String> seenIds = <String>{
            for (final FederatedOrigin o in _unavailable) o.instanceId,
          };
          _unavailable = <FederatedOrigin>[
            ..._unavailable,
            for (final FederatedOrigin o in more.unavailable)
              if (seenIds.add(o.instanceId)) o,
          ];
        }
      });
    } on AuthFailure catch (failure) {
      if (!mounted || _searchTicket != ticket) {
        return;
      }
      setState(() => _loadingMoreOrigins.remove(page.origin.instanceId));
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted || _searchTicket != ticket) {
        return;
      }
      setState(() => _loadingMoreOrigins.remove(page.origin.instanceId));
      _snack('加载更多用户失败，请重试');
    }
  }

  Future<void> _onStartMessagePressed() async {
    final _UserSearchEntry? current = _selectedEntry;
    if (current == null) {
      return;
    }
    final List<_UserSearchEntry> collisions = _collidingEntriesFor(
      current.card,
    );
    if (collisions.length > 1) {
      final _UserSearchEntry? chosen =
          await showModalBottomSheet<_UserSearchEntry>(
            context: context,
            backgroundColor: AppColors.surface,
            isScrollControlled: true,
            constraints: const BoxConstraints(maxWidth: 480),
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
            ),
            builder: (BuildContext sheetContext) => _SameNumberPickerSheet(
              entries: collisions,
              localInstanceId: _localInstanceId ?? '',
            ),
          );
      if (chosen == null || !mounted) {
        return;
      }
      await _proceedToChat(chosen);
      return;
    }
    await _proceedToChat(current);
  }

  Future<void> _proceedToChat(_UserSearchEntry entry) async {
    final String localId = _localInstanceId ?? '';
    if (entry.origin.instanceId == localId) {
      final ChatUser localUser = ChatUser(
        account: entry.card.account,
        username: entry.card.username,
        avatarUrl: '/avatars/${entry.card.account}.png',
        avatarVersion: '',
        presence: Presence.offline,
      );
      if (!mounted) {
        return;
      }
      Navigator.of(context).pop();
      await widget.onOpenDirectChat?.call(localUser);
      return;
    }
    final FederatedDirectChatSelection selection = FederatedDirectChatSelection(
      card: entry.card,
      origin: entry.origin,
    );
    widget.groups.rememberFederatedPeer(selection);
    if (widget.onSelectFederatedDirectChat != null) {
      widget.onSelectFederatedDirectChat!.call(selection);
      setState(() {
        _selectedEntry = entry;
        _pendingRemoteSelection = selection;
        _step = _UserSearchStep.pendingRemote;
      });
      return;
    }
    await _openRemoteDirectChat(selection);
  }

  Future<void> _openRemoteDirectChat(
    FederatedDirectChatSelection selection,
  ) async {
    if (!mounted) {
      return;
    }
    final NavigatorState navigator = Navigator.of(context);
    navigator.pop();
    if (widget.onOpenFederatedDirectChat != null) {
      await widget.onOpenFederatedDirectChat!.call(selection);
      return;
    }
    await navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => FederatedDirectChatPage(
          groups: widget.groups,
          peer: selection.user,
          peerCard: selection.card,
          origin: selection.origin,
          onSessionExpired: widget.onSessionExpired,
        ),
      ),
    );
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
    if (_step == _UserSearchStep.pendingRemote &&
        _pendingRemoteSelection != null) {
      return _buildPendingRemoteView(_pendingRemoteSelection!);
    }
    if (_step == _UserSearchStep.profile && _selectedEntry != null) {
      return _buildProfileView(_selectedEntry!);
    }
    return _buildSearchView();
  }

  Widget _buildSearchView() {
    final String localId = _localInstanceId ?? '';
    final List<_UserSearchEntry> entries = _allEntries;
    final int originCount = _originPages.length;
    return Material(
      color: AppColors.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppBar(
            title: const Text('找用户'),
            centerTitle: true,
            backgroundColor: AppColors.paper,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            leading: CloseButton(onPressed: () => Navigator.of(context).pop()),
            actions: <Widget>[
              if (originCount > 0)
                Padding(
                  padding: const EdgeInsets.only(right: AppSpacing.md),
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.accentSoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '$originCount 个服',
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.accentDeep,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.xs,
              AppSpacing.md,
              AppSpacing.sm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const Text(
                  '搜索本服及直接互联服的昵称或 8 位 BB 号。',
                  style: TextStyle(fontSize: 12.5, color: AppColors.inkMuted),
                ),
                const SizedBox(height: AppSpacing.sm),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        key: FederatedUserSearchSheet.queryInputKey,
                        controller: _queryController,
                        enabled: !_loading,
                        decoration: InputDecoration(
                          labelText: '昵称或 BB 号',
                          prefixIcon: const Icon(Icons.search_rounded),
                          suffixIcon: _queryController.text.isEmpty
                              ? null
                              : IconButton(
                                  key: FederatedUserSearchSheet.clearQueryKey,
                                  tooltip: '清空',
                                  icon: const Icon(Icons.close_rounded),
                                  onPressed: () {
                                    _queryController.clear();
                                    setState(() {});
                                  },
                                ),
                        ),
                        onChanged: (_) => setState(() {}),
                        onSubmitted: (_) => unawaited(_search()),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    FilledButton(
                      key: FederatedUserSearchSheet.searchSubmitKey,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(76, 52),
                      ),
                      onPressed: _loading ? null : _search,
                      child: Text(_loading ? '搜索中' : '搜索'),
                    ),
                  ],
                ),
                if (_error != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    _error!,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: AppColors.danger,
                    ),
                  ),
                ],
                if (_unavailable.isNotEmpty) ...<Widget>[
                  const SizedBox(height: AppSpacing.sm),
                  FederationUnavailableBanner(
                    unavailable: _unavailable,
                    localInstanceId: localId,
                    subject: '用户搜索结果',
                    onRetry: _loading ? null : _search,
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _activeQuery.isEmpty
                ? const Center(
                    child: Text(
                      '输入昵称或完整 BB 号开始跨服查找',
                      style: TextStyle(color: AppColors.inkMuted),
                    ),
                  )
                : entries.isEmpty
                ? const Center(
                    child: Text(
                      '未找到匹配的用户',
                      style: TextStyle(color: AppColors.inkMuted),
                    ),
                  )
                : ListView(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.md,
                      0,
                      AppSpacing.md,
                      AppSpacing.lg,
                    ),
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Text(
                          '找到 ${entries.length} 人 · 归属服标在行内',
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppColors.inkMuted,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      for (final _UserSearchEntry entry in entries)
                        _UserSearchRow(
                          key: ValueKey<String>(
                            'fed-user-row-${entry.stableKey}',
                          ),
                          entry: entry,
                          localInstanceId: localId,
                          isCollision: _isColliding(entry.card),
                          onTap: () => setState(() {
                            _selectedEntry = entry;
                            _step = _UserSearchStep.profile;
                          }),
                        ),
                      for (final FederatedUserOriginPage page in _originPages)
                        if (page.nextAfterAccount != null)
                          Padding(
                            padding: const EdgeInsets.only(top: AppSpacing.sm),
                            child: OutlinedButton(
                              key: ValueKey<String>(
                                'fed-user-more-${page.origin.instanceId}',
                              ),
                              onPressed:
                                  _loadingMoreOrigins.contains(
                                    page.origin.instanceId,
                                  )
                                  ? null
                                  : () => unawaited(_loadMoreForOrigin(page)),
                              child: Text(
                                _loadingMoreOrigins.contains(
                                      page.origin.instanceId,
                                    )
                                    ? '正在加载 ${page.origin.displayLabel(localId)}…'
                                    : '加载更多（${page.origin.displayLabel(localId)}）',
                              ),
                            ),
                          ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildProfileView(_UserSearchEntry entry) {
    final String localId = _localInstanceId ?? '';
    final bool isLocal = entry.origin.instanceId == localId;
    final bool hasSameNameAndNumber = _isColliding(entry.card);
    final String originLabel = entry.origin.displayLabel(localId);
    return Material(
      color: AppColors.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppBar(
            title: Text(entry.card.username),
            centerTitle: true,
            backgroundColor: AppColors.paper,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            leading: IconButton(
              icon: const Icon(Icons.arrow_back_rounded),
              onPressed: () => setState(() {
                _step = _UserSearchStep.search;
                _pendingRemoteSelection = null;
              }),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              children: <Widget>[
                Center(
                  child: Column(
                    children: <Widget>[
                      _UserInitialCircle(
                        name: entry.card.username,
                        isLocal: isLocal,
                        size: 64,
                      ),
                      const SizedBox(height: AppSpacing.md),
                      Text(
                        entry.card.username,
                        style: Theme.of(context).textTheme.titleLarge
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        alignment: WrapAlignment.center,
                        children: <Widget>[
                          _NeutralChip(label: 'BB号 ${entry.card.account}'),
                          OriginBadgeChip(
                            origin: entry.origin,
                            localInstanceId: localId,
                          ),
                          if (hasSameNameAndNumber) const _CollisionChip(),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                Container(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(AppRadius.card),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Column(
                    children: <Widget>[
                      _FactRow(
                        label: '归属',
                        value: isLocal ? '本站 · 本服' : '$originLabel · 直连服',
                      ),
                      const Divider(height: 20, color: AppColors.border),
                      _FactRow(
                        label: '稳定引用',
                        value:
                            '${entry.card.user.instanceId.substring(0, 8)}… / ${entry.card.user.userId.substring(0, 8)}…',
                      ),
                      const Divider(height: 20, color: AppColors.border),
                      _FactRow(
                        label: '私聊',
                        value: isLocal ? '本服直连会话' : '双方服务器保存授权会话',
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                FilledButton(
                  key: FederatedUserSearchSheet.sendMessageKey,
                  onPressed: () => unawaited(_onStartMessagePressed()),
                  child: const Text('发消息'),
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  hasSameNameAndNumber
                      ? '存在另一位同名同号的 ${entry.card.username}；点发消息会先让你选人。'
                      : '资料页已标明归属服；点发消息直接${isLocal ? '进入私聊' : '确认跨服对象'}。',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: AppColors.inkMuted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPendingRemoteView(FederatedDirectChatSelection selection) {
    final String localId = _localInstanceId ?? '';
    final String originLabel = selection.origin.displayLabel(localId);
    return Material(
      color: AppColors.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppBar(
            title: Text(selection.card.username),
            centerTitle: true,
            backgroundColor: AppColors.paper,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            leading: IconButton(
              icon: const Icon(Icons.arrow_back_rounded),
              onPressed: () => setState(() => _step = _UserSearchStep.profile),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              children: <Widget>[
                Container(
                  key: FederatedUserSearchSheet.pendingRemoteCardKey,
                  padding: const EdgeInsets.all(AppSpacing.md),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(AppRadius.card),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          const Icon(
                            Icons.link_rounded,
                            color: AppColors.accent,
                            size: 20,
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          const Expanded(
                            child: Text(
                              '已选定跨服联系人（待接阶段③）',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                color: AppColors.ink,
                              ),
                            ),
                          ),
                          OriginBadgeChip(
                            origin: selection.origin,
                            localInstanceId: localId,
                          ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.md),
                      _FactRow(label: '昵称', value: selection.card.username),
                      const SizedBox(height: 8),
                      _FactRow(label: 'BB 号', value: selection.card.account),
                      const SizedBox(height: 8),
                      _FactRow(label: '归属服', value: originLabel),
                      const SizedBox(height: 8),
                      _FactRow(
                        label: 'instance_id',
                        value: selection.user.instanceId,
                      ),
                      const SizedBox(height: 8),
                      _FactRow(label: 'user_id', value: selection.user.userId),
                      const SizedBox(height: AppSpacing.md),
                      Container(
                        padding: const EdgeInsets.all(AppSpacing.sm + 2),
                        decoration: BoxDecoration(
                          color: AppColors.accentSoft,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Text(
                          '已锁定完整 {instance_id, user_id} 引用，点击下方按钮可立即开始跨服私聊（首条消息送达后即建立双方会话）。',
                          style: TextStyle(
                            fontSize: 12.5,
                            height: 1.45,
                            color: AppColors.accentDeep,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                FilledButton(
                  key: FederatedUserSearchSheet.openDirectChatKey,
                  onPressed: () => unawaited(_openRemoteDirectChat(selection)),
                  child: const Text('进入跨服私聊'),
                ),
                const SizedBox(height: AppSpacing.sm),
                OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('返回'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _UserSearchRow extends StatelessWidget {
  const _UserSearchRow({
    super.key,
    required this.entry,
    required this.localInstanceId,
    required this.isCollision,
    required this.onTap,
  });

  final _UserSearchEntry entry;
  final String localInstanceId;
  final bool isCollision;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isLocal = entry.origin.instanceId == localInstanceId;
    return Card(
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      elevation: 0,
      color: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: const BorderSide(color: AppColors.border),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.card),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.sm + 4,
          ),
          child: Row(
            children: <Widget>[
              _UserInitialCircle(
                name: entry.card.username,
                isLocal: isLocal,
                size: 42,
              ),
              const SizedBox(width: AppSpacing.sm + 4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          entry.card.username,
                          style: const TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            color: AppColors.ink,
                          ),
                        ),
                        OriginBadgeChip(
                          origin: entry.origin,
                          localInstanceId: localInstanceId,
                        ),
                        if (isCollision) const _CollisionChip(),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      'BB号 ${entry.card.account}',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: AppColors.inkMuted,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                Icons.chevron_right_rounded,
                color: AppColors.inkMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SameNumberPickerSheet extends StatelessWidget {
  const _SameNumberPickerSheet({
    required this.entries,
    required this.localInstanceId,
  });

  final List<_UserSearchEntry> entries;
  final String localInstanceId;

  @override
  Widget build(BuildContext context) {
    final String name = entries.first.card.username;
    final String account = entries.first.card.account;
    return SafeArea(
      key: FederatedUserSearchSheet.disambiguationSheetKey,
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Center(
              child: Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: AppColors.border,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            const Text(
              '发消息给哪一位？',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: AppColors.ink,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '有 ${entries.length} 位「$name」的昵称和 BB 号（$account）相同，只有归属服不同。选错就会把消息发给另一个人。',
              style: const TextStyle(
                fontSize: 13,
                height: 1.45,
                color: AppColors.inkMuted,
              ),
            ),
            const SizedBox(height: 12),
            for (final _UserSearchEntry entry in entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: InkWell(
                  key: ValueKey<String>('same-number-pick-${entry.stableKey}'),
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => Navigator.of(context).pop(entry),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.paper,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: AppColors.border),
                    ),
                    child: Row(
                      children: <Widget>[
                        _UserInitialCircle(
                          name: entry.card.username,
                          isLocal: entry.origin.instanceId == localInstanceId,
                          size: 38,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  Text(
                                    entry.card.username,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.ink,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  OriginBadgeChip(
                                    origin: entry.origin,
                                    localInstanceId: localInstanceId,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'BB号 ${entry.card.account}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: AppColors.inkMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const _NeutralChip(label: '选择'),
                      ],
                    ),
                  ),
                ),
              ),
            const SizedBox(height: 4),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Profile sheet for a remote federated group (`FederatedGroupRef`), supporting
/// profile fetch, remote thumbnail avatar, and idempotent cross-server apply.
class FederatedGroupProfileSheet extends StatefulWidget {
  const FederatedGroupProfileSheet({
    super.key,
    required this.groups,
    required this.group,
    this.initialProfile,
    this.localInstanceId,
    this.onGroupsChanged,
    this.onSessionExpired,
  });

  final GroupService groups;
  final FederatedGroupRef group;
  final FederatedLocatedGroup? initialProfile;
  final String? localInstanceId;
  final VoidCallback? onGroupsChanged;
  final VoidCallback? onSessionExpired;

  static const Key applyButtonKey = Key('federated-group-apply-button');
  static const Key appliedBannerKey = Key('federated-group-applied-banner');
  static const Key openChatButtonKey = Key('federated-group-open-chat');

  @override
  State<FederatedGroupProfileSheet> createState() =>
      _FederatedGroupProfileSheetState();
}

class _FederatedGroupProfileSheetState
    extends State<FederatedGroupProfileSheet> {
  FederatedLocatedGroup? _profile;
  bool _loading = true;
  bool _applying = false;
  String? _error;
  FederatedGroupRequest? _submittedRequest;

  @override
  void initState() {
    super.initState();
    _profile = widget.initialProfile;
    _loading = _profile == null;
    unawaited(_loadProfile());
  }

  Future<void> _loadProfile() async {
    setState(() {
      _loading = _profile == null;
      _error = null;
    });
    try {
      final FederatedLocatedGroup loaded = await widget.groups
          .fetchFederatedGroupProfile(widget.group);
      if (!mounted) {
        return;
      }
      setState(() {
        _profile = loaded;
        _loading = false;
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
        _error = failure.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _error = '跨服群资料加载失败，请重试';
      });
    }
  }

  Future<void> _apply() async {
    if (_applying) {
      return;
    }
    setState(() => _applying = true);
    try {
      final FederatedGroupRequest req = await widget.groups
          .applyToFederatedGroup(widget.group);
      if (!mounted) {
        return;
      }
      setState(() {
        _submittedRequest = req;
        _applying = false;
      });
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() => _applying = false);
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() => _applying = false);
      _snack('跨服入群申请失败，可重试提交');
    }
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
    final FederatedLocatedGroup? group = _profile;
    final String localId = widget.localInstanceId ?? '';
    return Material(
      color: AppColors.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppBar(
            title: const Text('群资料'),
            centerTitle: true,
            backgroundColor: AppColors.paper,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            leading: CloseButton(onPressed: () => Navigator.of(context).pop()),
          ),
          Expanded(
            child: _loading && group == null
                ? const Center(child: CircularProgressIndicator())
                : _error != null && group == null
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(_error!, textAlign: TextAlign.center),
                        TextButton(
                          onPressed: _loadProfile,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  )
                : ListView(
                    padding: const EdgeInsets.all(AppSpacing.lg),
                    children: <Widget>[
                      Center(
                        child: Column(
                          children: <Widget>[
                            FederatedGroupAvatarBadge(
                              groups: widget.groups,
                              group: group!.group,
                              avatarVersion: group.avatarVersion,
                              name: group.name,
                              size: 64,
                            ),
                            const SizedBox(height: AppSpacing.md),
                            Text(
                              group.name,
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.titleLarge
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: AppSpacing.sm),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              alignment: WrapAlignment.center,
                              children: <Widget>[
                                _NeutralChip(label: '群号 ${group.groupNumber}'),
                                OriginBadgeChip(
                                  origin: group.origin,
                                  localInstanceId: localId,
                                ),
                                const _NeutralChip(label: '跨服群'),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: AppSpacing.lg),
                      Container(
                        padding: const EdgeInsets.all(AppSpacing.md),
                        decoration: BoxDecoration(
                          color: AppColors.surface,
                          borderRadius: BorderRadius.circular(AppRadius.card),
                          border: Border.all(color: AppColors.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            _FactRow(
                              label: '群主服',
                              value: group.origin.displayLabel(localId),
                            ),
                            const Divider(height: 20, color: AppColors.border),
                            _FactRow(label: '群 ID', value: group.group.groupId),
                            const Divider(height: 20, color: AppColors.border),
                            const Text(
                              '群简介',
                              style: TextStyle(
                                fontSize: 12,
                                color: AppColors.inkMuted,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              group.description.trim().isEmpty
                                  ? '群主还没有填写群简介'
                                  : group.description,
                              style: const TextStyle(
                                fontSize: 14,
                                height: 1.5,
                                color: AppColors.ink,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: AppSpacing.lg),
                      if (_submittedRequest != null) ...<Widget>[
                        Container(
                          key: FederatedGroupProfileSheet.appliedBannerKey,
                          padding: const EdgeInsets.all(AppSpacing.md),
                          decoration: BoxDecoration(
                            color: AppColors.successSurface,
                            borderRadius: BorderRadius.circular(
                              AppRadius.field,
                            ),
                            border: Border.all(color: AppColors.successBorder),
                          ),
                          child: Text(
                            '申请已提交至群主服（${group.origin.displayLabel(localId)}）· 请求 ID ${_submittedRequest!.requestId.substring(0, 8)}…，等待群主在阶段③审批生效。',
                            style: const TextStyle(
                              fontSize: 13,
                              height: 1.45,
                              color: AppColors.success,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        const FilledButton(
                          onPressed: null,
                          child: Text('申请已提交'),
                        ),
                      ] else
                        FilledButton(
                          key: FederatedGroupProfileSheet.applyButtonKey,
                          onPressed: _applying ? null : _apply,
                          child: Text(_applying ? '正在提交…' : '申请加入'),
                        ),
                      const SizedBox(height: AppSpacing.sm),
                      OutlinedButton.icon(
                        key: FederatedGroupProfileSheet.openChatButtonKey,
                        icon: const Icon(Icons.forum_outlined, size: 18),
                        label: const Text('进入跨服群聊'),
                        onPressed: () {
                          final NavigatorState navigator = Navigator.of(
                            context,
                          );
                          navigator.pop();
                          unawaited(
                            navigator.push(
                              MaterialPageRoute<void>(
                                builder: (_) => FederatedGroupChatPage(
                                  groups: widget.groups,
                                  group: group.group,
                                  name: group.name,
                                  groupNumber: group.groupNumber,
                                  origin: group.origin,
                                  localInstanceId: widget.localInstanceId,
                                  onGroupsChanged: widget.onGroupsChanged,
                                  onSessionExpired: widget.onSessionExpired,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _UserInitialCircle extends StatelessWidget {
  const _UserInitialCircle({
    required this.name,
    required this.isLocal,
    required this.size,
  });

  final String name;
  final bool isLocal;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: isLocal ? const Color(0xFFF3E2DC) : AppColors.accentSoft,
        shape: BoxShape.circle,
        border: Border.all(color: AppColors.border),
      ),
      alignment: Alignment.center,
      child: Text(
        initialsOf(name),
        style: TextStyle(
          fontSize: size * 0.36,
          fontWeight: FontWeight.w700,
          color: isLocal ? const Color(0xFF9E3F2B) : AppColors.accentDeep,
        ),
      ),
    );
  }
}

class _NeutralChip extends StatelessWidget {
  const _NeutralChip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: const Color(0xFFEFEAE0),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: AppColors.inkMuted,
        ),
      ),
    );
  }
}

class _FactRow extends StatelessWidget {
  const _FactRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: 82,
          child: Text(
            label,
            style: const TextStyle(fontSize: 12.5, color: AppColors.inkMuted),
          ),
        ),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.ink,
            ),
          ),
        ),
      ],
    );
  }
}
