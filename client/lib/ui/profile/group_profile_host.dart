import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/federation_chat_models.dart';
import '../../models/federation_directory_models.dart';
import '../../models/group_models.dart';
import '../../services/chat_service.dart';
import '../../services/group_service.dart';
import '../../services/media_source.dart';
import '../../services/profile_service.dart';
import '../chat/chat_format.dart';
import '../chat/federated_chat_pages.dart';
import '../chat/user_directory_picker.dart';
import '../chat/user_identity_row.dart';
import '../notifications/notification_center.dart';
import 'avatar_picker.dart';
import 'federated_directory_ui.dart';
import 'group_profile_panel.dart';
import 'profile_panel.dart';

/// Opens the complete group creation workflow:
/// 1) pick initial invitees (optional / skippable);
/// 2) fill group name (required) & description/avatar;
/// 3) call [GroupService.createGroup] and return the created [GroupProfile].
Future<GroupProfile?> openCreateGroupFlow(
  BuildContext context, {
  required ChatService chat,
  required GroupService groups,
  required ProfileGateway profile,
  AvatarImagePicker? avatarPicker,
  VoidCallback? onSessionExpired,
}) async {
  final List<ChatUser>? picked = await openUserDirectoryPicker(
    context,
    chat: chat,
    profile: profile,
    allowEmpty: true,
    onSessionExpired: onSessionExpired,
  );
  if (picked == null || !context.mounted) {
    return null;
  }
  return openProfileSurface<GroupProfile>(
    context,
    label: '创建群',
    builder: (BuildContext surfaceContext) => _CreateGroupSheet(
      groups: groups,
      invitees: picked.map((ChatUser u) => u.account).toList(growable: false),
      avatarPicker: avatarPicker ?? const FileSelectorAvatarImagePicker(),
      onSessionExpired: onSessionExpired,
    ),
  );
}

class _FindGroupOutcome {
  const _FindGroupOutcome.local(this.localProfile)
    : localGroupNumber = null,
      remoteGroup = null,
      initialRemoteProfile = null,
      localInstanceId = null;

  const _FindGroupOutcome.localNumber(this.localGroupNumber)
    : localProfile = null,
      remoteGroup = null,
      initialRemoteProfile = null,
      localInstanceId = null;

  const _FindGroupOutcome.remote({
    required this.remoteGroup,
    required this.localInstanceId,
    this.initialRemoteProfile,
  }) : localProfile = null,
       localGroupNumber = null;

  final GroupProfile? localProfile;
  final String? localGroupNumber;
  final FederatedGroupRef? remoteGroup;
  final FederatedLocatedGroup? initialRemoteProfile;
  final String? localInstanceId;
}

/// Opens the group-number lookup surface and transitions to local
/// [openGroupProfileByNumber] or remote [openFederatedGroupProfile].
Future<void> openFindGroupDialog(
  BuildContext context, {
  required GroupService groups,
  ChatService? chat,
  ProfileGateway? profile,
  Future<void> Function(ChatUser user)? onOpenDirectChat,
  VoidCallback? onGroupsChanged,
  VoidCallback? onSessionExpired,
}) async {
  final _FindGroupOutcome? found = await openProfileSurface<_FindGroupOutcome>(
    context,
    label: '申请加入群',
    builder: (BuildContext surfaceContext) =>
        _FindGroupSheet(groups: groups, onSessionExpired: onSessionExpired),
  );
  if (found == null || !context.mounted) {
    return;
  }
  if (found.remoteGroup != null) {
    await openFederatedGroupProfile(
      context,
      groups: groups,
      group: found.remoteGroup!,
      initialProfile: found.initialRemoteProfile,
      localInstanceId: found.localInstanceId,
      onGroupsChanged: onGroupsChanged,
      onSessionExpired: onSessionExpired,
    );
    return;
  }
  final String? groupNumber =
      found.localGroupNumber ?? found.localProfile?.groupNumber;
  if (groupNumber == null) {
    return;
  }
  await openGroupProfileByNumber(
    context,
    groupNumber: groupNumber,
    initialProfile: found.localProfile,
    groups: groups,
    chat: chat,
    profile: profile,
    onOpenDirectChat: onOpenDirectChat,
    onGroupsChanged: onGroupsChanged,
    onSessionExpired: onSessionExpired,
  );
}

/// Opens a live [GroupProfilePanel] inside [openProfileSurface] (phone/folded/
/// desktop adaptive) backed by [GroupService].
Future<void> openGroupProfileByNumber(
  BuildContext context, {
  required String groupNumber,
  required GroupService groups,
  GroupProfile? initialProfile,
  ChatService? chat,
  ProfileGateway? profile,
  AvatarImagePicker? avatarPicker,
  Future<void> Function(ChatUser user)? onOpenDirectChat,
  VoidCallback? onGroupsChanged,
  VoidCallback? onSessionExpired,
}) => openProfileSurface<void>(
  context,
  label: '群资料',
  slideFromLeftOnMobile: true,
  dialogBarrierColor:
      resolveProfilePanelMode(context) == ProfilePanelMode.desktop
      ? const Color(0x42161D1E)
      : Colors.transparent,
  builder: (_) => _GroupProfileHost(
    groupNumber: groupNumber,
    initialProfile: initialProfile,
    groups: groups,
    chat: chat,
    profile: profile,
    avatarPicker: avatarPicker ?? const FileSelectorAvatarImagePicker(),
    onOpenDirectChat: onOpenDirectChat,
    onGroupsChanged: onGroupsChanged,
    onSessionExpired: onSessionExpired,
  ),
);

/// Wired general notification center backed by [GroupService].
///
/// Separate from Space notifications. Opening this page leaves notices unread.
class NotificationCenterHost extends StatefulWidget {
  const NotificationCenterHost({
    super.key,
    required this.groups,
    this.chat,
    this.profile,
    this.active = true,
    this.refreshTrigger,
    this.onOpenDirectChat,
    this.onGroupsChanged,
    this.onNoticeActionSucceeded,
    this.onSelectFederatedInboxDecision,
    this.onSessionExpired,
  });

  final GroupService groups;
  final ChatService? chat;
  final ProfileGateway? profile;
  final bool active;
  final ValueListenable<int>? refreshTrigger;
  final Future<void> Function(ChatUser user)? onOpenDirectChat;
  final VoidCallback? onGroupsChanged;
  final VoidCallback? onNoticeActionSucceeded;
  final ValueChanged<FederatedPendingDecisionSelection>?
  onSelectFederatedInboxDecision;
  final VoidCallback? onSessionExpired;

  @override
  State<NotificationCenterHost> createState() => NotificationCenterHostState();
}

class _NoticeFeed {
  const _NoticeFeed({
    this.items = const <Notice>[],
    this.nextCursor,
    this.loaded = false,
    this.pagesLoaded = 0,
    this.unreadCount,
    this.pendingCount,
  });

  final List<Notice> items;
  final String? nextCursor;
  final bool loaded;
  final int pagesLoaded;
  final int? unreadCount;
  final int? pendingCount;
}

class NotificationCenterHostState extends State<NotificationCenterHost> {
  _NoticeFeed _feed = const _NoticeFeed();
  int _reloadCommitEpoch = 0;
  bool _loading = true;
  bool _loadingMore = false;
  String? _error;
  String? _loadMoreError;
  bool _busyAction = false;
  int _reloadGeneration = 0;
  int _loadMoreGeneration = 0;
  String? _inFlightLoadMoreCursor;

  FederatedInboxResult? _federatedInbox;
  String? _federatedError;
  final Set<String> _loadingMoreFederatedOrigins = <String>{};
  final Set<String> _decidingFederatedRequests = <String>{};
  final Map<String, FederatedEnrollmentResult> _decidedFederatedResults =
      <String, FederatedEnrollmentResult>{};

  void _onRefreshSignal() {
    if (mounted) {
      unawaited(reload(silent: true));
    }
  }

  @override
  void initState() {
    super.initState();
    widget.refreshTrigger?.addListener(_onRefreshSignal);
    unawaited(reload());
  }

  @override
  void dispose() {
    widget.refreshTrigger?.removeListener(_onRefreshSignal);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant NotificationCenterHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshTrigger != widget.refreshTrigger) {
      oldWidget.refreshTrigger?.removeListener(_onRefreshSignal);
      widget.refreshTrigger?.addListener(_onRefreshSignal);
    }
    if (!oldWidget.active && widget.active) {
      unawaited(reload(silent: true));
    }
  }

  static List<Notice> _mergeNotices(
    List<Notice> existing,
    List<Notice> incoming,
  ) {
    final List<Notice> merged = <Notice>[];
    final Set<String> seenIds = <String>{};
    for (final Notice item in existing) {
      if (seenIds.add(item.id)) {
        merged.add(item);
      }
    }
    for (final Notice item in incoming) {
      if (seenIds.add(item.id)) {
        merged.add(item);
      }
    }
    return List<Notice>.unmodifiable(merged);
  }

  Future<void> reload({bool silent = false}) async {
    final _NoticeFeed previous = _feed;
    final int reloadGen = ++_reloadGeneration;
    if ((!silent || !previous.loaded) && mounted) {
      _loadMoreGeneration += 1;
      _inFlightLoadMoreCursor = null;
      setState(() {
        _loading = true;
        _loadingMore = false;
        _error = null;
        _loadMoreError = null;
      });
    }
    try {
      final Future<({FederatedInboxResult? inbox, String? error, bool expired})>
      fedFuture = _fetchFederatedInboxSafe();
      final List<Notice> collected = <Notice>[];
      final Set<String> seenIds = <String>{};
      String? cursor;
      String? nextCursor;
      int pagesLoaded = 0;
      int? unreadCount;
      int? pendingCount;
      while (true) {
        final NoticePage page = await widget.groups.listNotices(
          cursor: cursor,
          limit: 100,
        );
        if (!mounted || reloadGen != _reloadGeneration) {
          return;
        }
        for (final Notice item in page.items) {
          if (seenIds.add(item.id)) {
            collected.add(item);
          }
        }
        unreadCount = page.unreadCount;
        pendingCount = page.pendingCount;
        pagesLoaded += 1;
        nextCursor = page.nextCursor;
        // Re-check expanded page count after each page fetch so a concurrent
        // loadMore() that completed while refresh was in flight keeps its pages.
        final int desiredPages = math.max(
          math.max(1, previous.pagesLoaded),
          _feed.pagesLoaded,
        );
        if (pagesLoaded >= desiredPages ||
            nextCursor == null ||
            nextCursor == cursor) {
          break;
        }
        cursor = nextCursor;
      }
      setState(() {
        _reloadCommitEpoch += 1;
        _feed = _NoticeFeed(
          items: List<Notice>.unmodifiable(collected),
          nextCursor: nextCursor,
          loaded: true,
          pagesLoaded: pagesLoaded,
          unreadCount: unreadCount,
          pendingCount: pendingCount,
        );
        _loading = false;
        _loadingMore = _inFlightLoadMoreCursor != null;
        _error = null;
        if (_inFlightLoadMoreCursor == null) {
          _loadMoreError = null;
        }
      });
      final ({FederatedInboxResult? inbox, String? error, bool expired}) fed =
          await fedFuture;
      if (!mounted || reloadGen != _reloadGeneration) {
        return;
      }
      if (fed.expired) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _federatedInbox = fed.inbox;
        _federatedError = fed.error;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || reloadGen != _reloadGeneration) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _loading = false;
        _loadingMore = _inFlightLoadMoreCursor != null;
        if (_feed.items.isEmpty) {
          _error = failure.message;
        }
      });
    } catch (_) {
      if (!mounted || reloadGen != _reloadGeneration) {
        return;
      }
      setState(() {
        _loading = false;
        _loadingMore = _inFlightLoadMoreCursor != null;
        if (_feed.items.isEmpty) {
          _error = '通知加载失败，请重试';
        }
      });
    }
  }

  Future<void> loadMore() async {
    final String? initialCursor = _feed.nextCursor;
    if (_loading || _loadingMore || initialCursor == null) {
      return;
    }
    final int loadMoreGen = ++_loadMoreGeneration;
    _inFlightLoadMoreCursor = initialCursor;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    String cursor = initialCursor;
    try {
      while (true) {
        final int reloadCommitBefore = _reloadCommitEpoch;
        final NoticePage page = await widget.groups.listNotices(
          cursor: cursor,
          limit: 100,
        );
        if (!mounted || loadMoreGen != _loadMoreGeneration) {
          return;
        }
        final _NoticeFeed latest = _feed;
        final bool refreshedDuringFetch =
            _reloadCommitEpoch != reloadCommitBefore;
        // If a reload committed while this page fetch was in
        // flight, invalidate the stale page response and re-fetch from
        // latest.nextCursor even if the cursor value itself stayed unchanged.
        if (refreshedDuringFetch ||
            (latest.loaded && latest.nextCursor != cursor)) {
          final String? updatedCursor = latest.nextCursor;
          if (updatedCursor == null) {
            _inFlightLoadMoreCursor = null;
            setState(() {
              _loadingMore = false;
              _loadMoreError = null;
            });
            return;
          }
          cursor = updatedCursor;
          _inFlightLoadMoreCursor = updatedCursor;
          continue;
        }
        _inFlightLoadMoreCursor = null;
        setState(() {
          _feed = _NoticeFeed(
            items: _mergeNotices(latest.items, page.items),
            nextCursor: page.nextCursor,
            loaded: true,
            pagesLoaded: latest.pagesLoaded + 1,
            unreadCount: page.unreadCount,
            pendingCount: page.pendingCount,
          );
          _loadingMore = false;
          _loadMoreError = null;
        });
        return;
      }
    } on AuthFailure catch (failure) {
      if (!mounted || loadMoreGen != _loadMoreGeneration) {
        return;
      }
      _inFlightLoadMoreCursor = null;
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _loadingMore = false;
        _loadMoreError = failure.message;
      });
    } catch (_) {
      if (!mounted || loadMoreGen != _loadMoreGeneration) {
        return;
      }
      _inFlightLoadMoreCursor = null;
      setState(() {
        _loadingMore = false;
        _loadMoreError = '加载更多失败，请重试';
      });
    }
  }

  Future<void> _executeAction(Notice notice, NoticeAction action) async {
    if (_busyAction) {
      return;
    }
    setState(() => _busyAction = true);
    try {
      await widget.groups.executeNoticeAction(
        notificationId: notice.id,
        actionId: action.id,
      );
      if (!mounted) {
        return;
      }
      widget.onNoticeActionSucceeded?.call();
      widget.onGroupsChanged?.call();
      await reload(silent: true);
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
        await reload(silent: true);
      }
    } catch (_) {
      _snack('处理通知失败，请重试');
      await reload(silent: true);
    } finally {
      if (mounted) {
        setState(() => _busyAction = false);
      }
    }
  }

  Future<void> _markRead(Notice notice) async {
    try {
      await widget.groups.markNoticeRead(notice.id);
      await reload(silent: true);
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('标为已读失败');
    }
  }

  Future<void> _openLink(NoticeLink link) async {
    if (link.type == 'group') {
      await openGroupProfileByNumber(
        context,
        groupNumber: link.id,
        groups: widget.groups,
        chat: widget.chat,
        profile: widget.profile,
        onOpenDirectChat: widget.onOpenDirectChat,
        onGroupsChanged: widget.onGroupsChanged,
        onSessionExpired: widget.onSessionExpired,
      );
      if (mounted) {
        await reload(silent: true);
      }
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

  Future<({FederatedInboxResult? inbox, String? error, bool expired})>
  _fetchFederatedInboxSafe() async {
    try {
      final FederatedInboxResult inbox = await widget.groups
          .fetchFederatedInbox(limit: 15);
      return (inbox: inbox, error: null, expired: false);
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        return (inbox: null, error: null, expired: true);
      }
      if (failure.status == 404) {
        return (inbox: null, error: null, expired: false);
      }
      return (inbox: _federatedInbox, error: failure.message, expired: false);
    } catch (_) {
      return (inbox: _federatedInbox, error: '跨服收件箱加载失败，请重试', expired: false);
    }
  }

  Future<void> _loadMoreFederatedOrigin(
    FederatedOriginRequestsPage page,
  ) async {
    final String? cursor = page.nextBeforeRequestId;
    final FederatedInboxResult? current = _federatedInbox;
    if (cursor == null ||
        current == null ||
        _loadingMoreFederatedOrigins.contains(page.origin.instanceId)) {
      return;
    }
    setState(() => _loadingMoreFederatedOrigins.add(page.origin.instanceId));
    try {
      final FederatedInboxResult more = await widget.groups.fetchFederatedInbox(
        instanceId: page.origin.instanceId,
        limit: 15,
        beforeRequestId: cursor,
      );
      if (!mounted) {
        return;
      }
      final FederatedOriginRequestsPage? nextPage = more.pages.isEmpty
          ? null
          : more.pages.first;
      setState(() {
        _loadingMoreFederatedOrigins.remove(page.origin.instanceId);
        if (nextPage != null) {
          final List<FederatedOriginRequestsPage> updatedPages = current.pages
              .map((FederatedOriginRequestsPage existing) {
                if (existing.origin.instanceId != page.origin.instanceId) {
                  return existing;
                }
                final List<FederatedGroupRequest> merged =
                    <FederatedGroupRequest>[...existing.items];
                final Set<String> seen = <String>{
                  for (final FederatedGroupRequest r in existing.items)
                    r.requestId,
                };
                for (final FederatedGroupRequest item in nextPage.items) {
                  if (seen.add(item.requestId)) {
                    merged.add(item);
                  }
                }
                return FederatedOriginRequestsPage(
                  origin: existing.origin,
                  items: List<FederatedGroupRequest>.unmodifiable(merged),
                  nextBeforeRequestId: nextPage.nextBeforeRequestId,
                );
              })
              .toList(growable: false);
          _federatedInbox = FederatedInboxResult(
            localInstanceId: current.localInstanceId,
            pages: List<FederatedOriginRequestsPage>.unmodifiable(updatedPages),
            unavailable: current.unavailable,
          );
        }
      });
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(
        () => _loadingMoreFederatedOrigins.remove(page.origin.instanceId),
      );
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(
        () => _loadingMoreFederatedOrigins.remove(page.origin.instanceId),
      );
      _snack('加载更多跨服记录失败');
    }
  }

  Future<void> _openFederatedInboxGroup(
    FederatedGroupRef group,
    String localInstanceId,
  ) async {
    if (group.instanceId == localInstanceId) {
      try {
        final FederatedLocatedGroup located = await widget.groups
            .fetchFederatedGroupProfile(group);
        if (!mounted) {
          return;
        }
        await openGroupProfileByNumber(
          context,
          groupNumber: located.groupNumber,
          groups: widget.groups,
          chat: widget.chat,
          profile: widget.profile,
          onOpenDirectChat: widget.onOpenDirectChat,
          onGroupsChanged: widget.onGroupsChanged,
          onSessionExpired: widget.onSessionExpired,
        );
      } on AuthFailure catch (failure) {
        if (failure.status == 401) {
          widget.onSessionExpired?.call();
        } else {
          _snack(failure.message);
        }
      } catch (_) {
        _snack('打开群资料失败，请重试');
      }
      return;
    }
    await openFederatedGroupProfile(
      context,
      groups: widget.groups,
      group: group,
      localInstanceId: localInstanceId,
      onGroupsChanged: widget.onGroupsChanged,
      onSessionExpired: widget.onSessionExpired,
    );
  }

  Future<void> _decideFederatedRequest(
    FederatedGroupRequest request,
    FederatedOrigin origin,
    String action,
  ) async {
    if (_decidingFederatedRequests.contains(request.requestId)) {
      return;
    }
    final bool accept = action == 'accept';
    setState(() => _decidingFederatedRequests.add(request.requestId));
    try {
      final FederatedEnrollmentResult result = await widget.groups
          .decideFederatedGroupRequest(
            group: request.group,
            requestId: request.requestId,
            accept: accept,
            groupName: request.groupName,
            origin: origin,
          );
      if (!mounted) {
        return;
      }
      widget.onSelectFederatedInboxDecision?.call(
        FederatedPendingDecisionSelection(
          request: result.request,
          origin: origin,
          action: action,
        ),
      );
      setState(() {
        _decidingFederatedRequests.remove(request.requestId);
        _decidedFederatedResults[request.requestId] = result;
      });
      widget.onGroupsChanged?.call();
      widget.onNoticeActionSucceeded?.call();
      _snack(
        result.state == FederatedEnrollmentState.accepted
            ? (request.kind == FederatedGroupRequestKind.application
                  ? '已同意入群申请'
                  : '已接受跨服群聊邀请')
            : '已拒绝该请求',
      );
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      setState(() => _decidingFederatedRequests.remove(request.requestId));
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() => _decidingFederatedRequests.remove(request.requestId));
      _snack('跨服审批提交失败，请重试');
    }
  }

  Future<void> _openFederatedGroupChat(
    FederatedGroupRequest request,
    FederatedOrigin origin,
    String localInstanceId,
  ) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => FederatedGroupChatPage(
          groups: widget.groups,
          group: request.group,
          name: request.groupName,
          origin: origin,
          localInstanceId: localInstanceId,
          onGroupsChanged: widget.onGroupsChanged,
          onSessionExpired: widget.onSessionExpired,
        ),
      ),
    );
    if (mounted) {
      await reload(silent: true);
    }
  }

  Widget? _buildFederatedBanner() {
    final FederatedInboxResult? inbox = _federatedInbox;
    if (_federatedError != null) {
      return Container(
        key: const Key('federated-inbox-error'),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm + 2,
        ),
        decoration: BoxDecoration(
          color: AppColors.dangerSurface,
          borderRadius: BorderRadius.circular(AppRadius.field),
          border: Border.all(color: AppColors.dangerBorder),
        ),
        child: Row(
          children: <Widget>[
            const Icon(Icons.error_outline, size: 18, color: AppColors.danger),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                _federatedError!,
                style: const TextStyle(fontSize: 12.5, color: AppColors.danger),
              ),
            ),
            TextButton(onPressed: reload, child: const Text('重试')),
          ],
        ),
      );
    }
    if (inbox == null || inbox.unavailable.isEmpty) {
      return null;
    }
    return FederationUnavailableBanner(
      unavailable: inbox.unavailable,
      localInstanceId: inbox.localInstanceId,
      subject: '跨服收件箱',
      onRetry: reload,
    );
  }

  Widget? _buildFederatedInboxSection() {
    final FederatedInboxResult? inbox = _federatedInbox;
    if (inbox == null) {
      return null;
    }
    final List<({FederatedOriginRequestsPage page, FederatedGroupRequest item})>
    rows = <({FederatedOriginRequestsPage page, FederatedGroupRequest item})>[
      for (final FederatedOriginRequestsPage page in inbox.pages)
        for (final FederatedGroupRequest item in page.items)
          (page: page, item: item),
    ];
    final bool hasPagination = inbox.pages.any(
      (FederatedOriginRequestsPage p) => p.nextBeforeRequestId != null,
    );
    if (rows.isEmpty && !hasPagination) {
      return null;
    }
    return Column(
      key: const Key('federated-inbox-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            const Text(
              '跨服收件箱',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: AppColors.ink,
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
              decoration: BoxDecoration(
                color: AppColors.accentSoft,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '${rows.length}',
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.accentDeep,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        for (final entry in rows)
          _FederatedInboxCard(
            key: ValueKey<String>('fed-inbox-card-${entry.item.requestId}'),
            request: entry.item,
            origin: entry.page.origin,
            localInstanceId: inbox.localInstanceId,
            busy: _decidingFederatedRequests.contains(entry.item.requestId),
            decidedResult: _decidedFederatedResults[entry.item.requestId],
            onOpenGroupProfile: () => unawaited(
              _openFederatedInboxGroup(entry.item.group, inbox.localInstanceId),
            ),
            onOpenGroupChat: () => unawaited(
              _openFederatedGroupChat(
                entry.item,
                entry.page.origin,
                inbox.localInstanceId,
              ),
            ),
            onDecision: (String action) => unawaited(
              _decideFederatedRequest(entry.item, entry.page.origin, action),
            ),
          ),
        for (final FederatedOriginRequestsPage page in inbox.pages)
          if (page.nextBeforeRequestId != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: OutlinedButton(
                key: ValueKey<String>(
                  'fed-inbox-more-${page.origin.instanceId}',
                ),
                onPressed:
                    _loadingMoreFederatedOrigins.contains(
                      page.origin.instanceId,
                    )
                    ? null
                    : () => unawaited(_loadMoreFederatedOrigin(page)),
                child: Text(
                  _loadingMoreFederatedOrigins.contains(page.origin.instanceId)
                      ? '正在加载 ${page.origin.displayLabel(inbox.localInstanceId)}…'
                      : '加载更多跨服记录（${page.origin.displayLabel(inbox.localInstanceId)}）',
                ),
              ),
            ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final _NoticeFeed feed = _feed;
    final List<NotificationEntry> entries = <NotificationEntry>[
      for (final Notice notice in feed.items)
        NotificationEntry(
          id: notice.id,
          type: notice.type,
          title: notice.title,
          body: notice.text,
          timeLabel: formatContactTime(notice.createdAt),
          read: notice.read,
          statusLabel: switch (notice.state) {
            NoticeState.pending => '待处理',
            NoticeState.processed => '已处理',
            NoticeState.invalidated => '已失效',
            NoticeState.informational => '仅告知',
          },
          invalidated: notice.state == NoticeState.invalidated,
          actions: <NotificationEntryAction>[
            for (final NoticeAction action in notice.actions)
              NotificationEntryAction(
                id: action.id,
                label: action.label,
                available: action.available,
                onPressed: action.available && !_busyAction
                    ? () => unawaited(_executeAction(notice, action))
                    : null,
              ),
          ],
          onOpenDetails: notice.link == null
              ? null
              : () => unawaited(_openLink(notice.link!)),
          onMarkRead: !notice.read && notice.state != NoticeState.invalidated
              ? () => unawaited(_markRead(notice))
              : null,
        ),
    ];
    return NotificationCenter(
      entries: entries,
      available: true,
      loading: _loading && feed.items.isEmpty,
      error: _error,
      onRetry: reload,
      hasMore: feed.nextCursor != null,
      loadingMore: _loadingMore,
      loadMoreError: _loadMoreError,
      onLoadMore: loadMore,
      pendingCount: feed.loaded ? feed.pendingCount : null,
      unreadCount: feed.loaded ? feed.unreadCount : null,
      topBanner: _buildFederatedBanner(),
      extraSection: _buildFederatedInboxSection(),
    );
  }
}

class _FederatedInboxCard extends StatelessWidget {
  const _FederatedInboxCard({
    super.key,
    required this.request,
    required this.origin,
    required this.localInstanceId,
    this.busy = false,
    this.decidedResult,
    required this.onOpenGroupProfile,
    required this.onOpenGroupChat,
    required this.onDecision,
  });

  final FederatedGroupRequest request;
  final FederatedOrigin origin;
  final String localInstanceId;
  final bool busy;
  final FederatedEnrollmentResult? decidedResult;
  final VoidCallback onOpenGroupProfile;
  final VoidCallback onOpenGroupChat;
  final ValueChanged<String> onDecision;

  @override
  Widget build(BuildContext context) {
    final bool isApplication =
        request.kind == FederatedGroupRequestKind.application;
    final String kindLabel = isApplication ? '跨服入群申请' : '跨服入群邀请';
    final String summary = isApplication
        ? '来自实例 ${request.actor.instanceId.substring(0, 8)}… 的用户申请加入「${request.groupName}」'
        : '「${request.groupName}」（${origin.displayLabel(localInstanceId)}）邀请你加入群聊';
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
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
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      kindLabel,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: AppColors.ink,
                      ),
                    ),
                    OriginBadgeChip(
                      origin: origin,
                      localInstanceId: localInstanceId,
                    ),
                  ],
                ),
              ),
              Text(
                request.createdAt,
                style: const TextStyle(
                  fontSize: 11.5,
                  color: AppColors.inkMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            summary,
            style: const TextStyle(
              fontSize: 13.5,
              height: 1.45,
              color: AppColors.ink,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'request_id ${request.requestId.substring(0, 8)}… · 群 ${request.group.groupId}',
            style: const TextStyle(fontSize: 11.5, color: AppColors.inkMuted),
          ),
          if (decidedResult != null) ...<Widget>[
            const SizedBox(height: 8),
            Container(
              key: ValueKey<String>('fed-inbox-decided-${request.requestId}'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: decidedResult!.state == FederatedEnrollmentState.accepted
                    ? AppColors.successSurface
                    : AppColors.accentSoft,
                borderRadius: BorderRadius.circular(10),
                border:
                    decidedResult!.state == FederatedEnrollmentState.accepted
                    ? Border.all(color: AppColors.successBorder)
                    : null,
              ),
              child: Text(
                decidedResult!.state == FederatedEnrollmentState.accepted
                    ? (isApplication
                          ? '已通过入群审批（request_id ${request.requestId.substring(0, 8)}…）'
                          : '已接受跨服群聊邀请（可立即进入群聊）')
                    : '已拒绝该跨服请求',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color:
                      decidedResult!.state == FederatedEnrollmentState.accepted
                      ? AppColors.success
                      : AppColors.accentDeep,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 38),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: onOpenGroupProfile,
                child: const Text('查看群资料'),
              ),
              if (decidedResult?.state == FederatedEnrollmentState.accepted)
                FilledButton.tonal(
                  key: ValueKey<String>(
                    'fed-inbox-${request.requestId}-open-chat',
                  ),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 38),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  onPressed: onOpenGroupChat,
                  child: const Text('进入跨服群聊'),
                )
              else if (decidedResult == null) ...<Widget>[
                FilledButton(
                  key: ValueKey<String>(
                    'fed-inbox-${request.requestId}-accept',
                  ),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 38),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  onPressed: busy ? null : () => onDecision('accept'),
                  child: Text(
                    busy ? '处理中…' : (isApplication ? '同意入群' : '接受邀请'),
                  ),
                ),
                OutlinedButton(
                  key: ValueKey<String>(
                    'fed-inbox-${request.requestId}-reject',
                  ),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 38),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  onPressed: busy ? null : () => onDecision('reject'),
                  child: const Text('拒绝'),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _CreateGroupSheet extends StatefulWidget {
  const _CreateGroupSheet({
    required this.groups,
    required this.invitees,
    required this.avatarPicker,
    this.onSessionExpired,
  });

  final GroupService groups;
  final List<String> invitees;
  final AvatarImagePicker avatarPicker;
  final VoidCallback? onSessionExpired;

  @override
  State<_CreateGroupSheet> createState() => _CreateGroupSheetState();
}

class _CreateGroupSheetState extends State<_CreateGroupSheet> {
  bool _busy = false;
  String? _error;
  AvatarPick? _avatar;
  final String _operationId = newOperationId('cg');

  Future<void> _pickAvatar() async {
    final AvatarPick? picked = await widget.avatarPicker.pickImage();
    if (!mounted || picked == null) {
      return;
    }
    setState(() => _avatar = picked);
  }

  Future<void> _submit(String name, String? description) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final MediaSource? avatarSource = _avatar == null
          ? null
          : MediaSource(bytes: _avatar!.bytes, path: _avatar!.path);
      final GroupProfile created = await widget.groups.createGroup(
        operationId: _operationId,
        name: name,
        description: description ?? '',
        invitees: widget.invitees,
        avatar: avatarSource,
      );
      if (!mounted) {
        return;
      }
      Navigator.of(context).pop(created);
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _busy = false;
        _error = failure.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = '创建群失败，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) => Material(
    color: AppColors.paper,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppBar(
          title: const Text('新建群聊'),
          leading: CloseButton(onPressed: () => Navigator.of(context).pop()),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.lg,
            AppSpacing.sm,
            AppSpacing.lg,
            0,
          ),
          child: Row(
            children: <Widget>[
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                onPressed: _busy ? null : _pickAvatar,
                icon: const Icon(Icons.photo_outlined, size: 18),
                label: Text(
                  _avatar == null ? '自选头像（可选）' : '已选 ${_avatar!.name}',
                ),
              ),
              if (_avatar != null) ...<Widget>[
                const SizedBox(width: AppSpacing.xs),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() => _avatar = null),
                  child: const Text('恢复默认'),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: GroupDetailsForm(
            onSubmit: _submit,
            busy: _busy,
            error: _error,
          ),
        ),
      ],
    ),
  );
}

class _FindGroupSheet extends StatefulWidget {
  const _FindGroupSheet({required this.groups, this.onSessionExpired});

  final GroupService groups;
  final VoidCallback? onSessionExpired;

  @override
  State<_FindGroupSheet> createState() => _FindGroupSheetState();
}

class _FindGroupSheetState extends State<_FindGroupSheet> {
  final TextEditingController _controller = TextEditingController();
  bool _busy = false;
  String? _error;
  FederatedGroupSearchResult? _searchResult;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _lookup() async {
    final String number = _controller.text.trim();
    if (!isValidGroupNumber(number)) {
      setState(() => _error = '请输入 8 位群号');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final FederatedGroupSearchResult result = await widget.groups
          .searchFederatedGroups(number);
      if (!mounted) {
        return;
      }
      if (result.match == FederatedGroupSearchMatch.none) {
        setState(() {
          _busy = false;
          _searchResult = null;
          _error = '未找到群号为 $number 的群';
        });
        return;
      }
      if (result.match == FederatedGroupSearchMatch.unique &&
          result.profile != null) {
        final FederatedLocatedGroup unique = result.profile!;
        if (unique.origin.instanceId == result.localInstanceId) {
          Navigator.of(context)
              .pop(_FindGroupOutcome.localNumber(unique.groupNumber));
        } else {
          Navigator.of(context).pop(
            _FindGroupOutcome.remote(
              remoteGroup: unique.group,
              localInstanceId: result.localInstanceId,
              initialRemoteProfile: unique,
            ),
          );
        }
        return;
      }
      setState(() {
        _busy = false;
        _searchResult = result;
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
        await _lookupLocalFallback(number);
        return;
      }
      setState(() {
        _busy = false;
        _error = failure.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = '查找群失败，请重试';
      });
    }
  }

  Future<void> _lookupLocalFallback(String number) async {
    try {
      final GroupProfile profile = await widget.groups.findGroup(number);
      if (!mounted) {
        return;
      }
      Navigator.of(context).pop(_FindGroupOutcome.local(profile));
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _busy = false;
        _error = failure.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _error = '查找群失败，请重试';
      });
    }
  }

  void _selectHit(FederatedGroupHit hit, String localInstanceId) {
    if (hit.origin.instanceId == localInstanceId) {
      Navigator.of(context).pop(_FindGroupOutcome.localNumber(hit.groupNumber));
      return;
    }
    Navigator.of(context).pop(
      _FindGroupOutcome.remote(
        remoteGroup: hit.group,
        localInstanceId: localInstanceId,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final FederatedGroupSearchResult? result = _searchResult;
    if (result != null) {
      return Material(
        color: AppColors.paper,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            AppBar(
              title: Text('群号 ${_controller.text.trim()}'),
              leading: IconButton(
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: _busy
                    ? null
                    : () => setState(() => _searchResult = null),
              ),
            ),
            if (result.unavailable.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.md,
                  AppSpacing.sm,
                  AppSpacing.md,
                  0,
                ),
                child: FederationUnavailableBanner(
                  unavailable: result.unavailable,
                  localInstanceId: result.localInstanceId,
                  subject: '群查找结果',
                  onRetry: _busy ? null : _lookup,
                ),
              ),
            Expanded(
              child: result.matches.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(AppSpacing.lg),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            const Text(
                              '当前可达服务器中未找到该群号',
                              style: TextStyle(color: AppColors.inkMuted),
                            ),
                            const SizedBox(height: AppSpacing.md),
                            OutlinedButton(
                              onPressed: _busy ? null : _lookup,
                              child: const Text('重试查找'),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.all(AppSpacing.md),
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                          child: Text(
                            result.matches.length > 1
                                ? '多个服务器命中了群号 ${result.matches.first.groupNumber}，请选择具体群查看资料：'
                                : '已找到以下可达候选群，点击进入资料页再申请：',
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: AppColors.inkMuted,
                            ),
                          ),
                        ),
                        for (final FederatedGroupHit hit in result.matches)
                          Card(
                            key: ValueKey<String>(
                              'group-hit-${hit.group.stableKey}',
                            ),
                            margin: const EdgeInsets.only(
                              bottom: AppSpacing.sm,
                            ),
                            elevation: 0,
                            color: AppColors.surface,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(
                                AppRadius.card,
                              ),
                              side: const BorderSide(color: AppColors.border),
                            ),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(
                                AppRadius.card,
                              ),
                              onTap: () =>
                                  _selectHit(hit, result.localInstanceId),
                              child: Padding(
                                padding: const EdgeInsets.all(AppSpacing.md),
                                child: Row(
                                  children: <Widget>[
                                    FederatedGroupAvatarBadge(
                                      groups: widget.groups,
                                      group: hit.group,
                                      avatarVersion: hit.avatarVersion,
                                      name: hit.name,
                                      size: 46,
                                    ),
                                    const SizedBox(width: AppSpacing.md),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Wrap(
                                            spacing: 6,
                                            runSpacing: 4,
                                            crossAxisAlignment:
                                                WrapCrossAlignment.center,
                                            children: <Widget>[
                                              Text(
                                                hit.name,
                                                style: const TextStyle(
                                                  fontSize: 15.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: AppColors.ink,
                                                ),
                                              ),
                                              OriginBadgeChip(
                                                origin: hit.origin,
                                                localInstanceId:
                                                    result.localInstanceId,
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            '群号 ${hit.groupNumber}',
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
                          ),
                      ],
                    ),
            ),
          ],
        ),
      );
    }
    return Material(
      color: AppColors.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppBar(
            title: const Text('申请加入群'),
            leading: CloseButton(onPressed: () => Navigator.of(context).pop()),
          ),
          Padding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const Text(
                  '只按完整 8 位群号查找（本服及直连服），群名不参与搜索。',
                  style: TextStyle(fontSize: 12.5, color: AppColors.inkMuted),
                ),
                const SizedBox(height: AppSpacing.sm),
                TextField(
                  key: const Key('find-group-number-input'),
                  controller: _controller,
                  enabled: !_busy,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '8 位群号'),
                  onSubmitted: (_) => unawaited(_lookup()),
                ),
                if (_error != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    _error!,
                    style: const TextStyle(color: AppColors.danger),
                  ),
                ],
                const SizedBox(height: AppSpacing.lg),
                FilledButton(
                  key: const Key('find-group-submit'),
                  onPressed: _busy ? null : _lookup,
                  child: Text(_busy ? '正在查找…' : '查找群资料'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

enum _ProfileSubPage { details, edit, members }

class _GroupProfileHost extends StatefulWidget {
  const _GroupProfileHost({
    required this.groupNumber,
    required this.groups,
    required this.avatarPicker,
    this.initialProfile,
    this.chat,
    this.profile,
    this.onOpenDirectChat,
    this.onGroupsChanged,
    this.onSessionExpired,
  });

  final String groupNumber;
  final GroupProfile? initialProfile;
  final GroupService groups;
  final AvatarImagePicker avatarPicker;
  final ChatService? chat;
  final ProfileGateway? profile;
  final Future<void> Function(ChatUser user)? onOpenDirectChat;
  final VoidCallback? onGroupsChanged;
  final VoidCallback? onSessionExpired;

  @override
  State<_GroupProfileHost> createState() => _GroupProfileHostState();
}

class _GroupProfileHostState extends State<_GroupProfileHost> {
  GroupProfile? _group;
  Uint8List? _avatar;
  List<GroupMember> _members = <GroupMember>[];
  GroupMemberCounts? _memberCounts;
  bool _loading = true;
  bool _membersLoading = false;
  String? _membersError;
  bool _membersFullyLoaded = false;
  bool _busy = false;
  String? _error;
  String? _editError;
  AvatarPick? _editAvatar;
  bool _editResetAvatar = false;
  _ProfileSubPage _page = _ProfileSubPage.details;
  int _profileLoadTicket = 0;
  int _avatarLoadTicket = 0;
  int _membersLoadTicket = 0;
  int _membersSubpageOpenEpoch = 0;
  String? _removingAccount;
  Timer? _removeCollapseTimer;

  @override
  void initState() {
    super.initState();
    _group = widget.initialProfile;
    unawaited(_load());
  }

  @override
  void dispose() {
    _removeCollapseTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final int profileTicket = ++_profileLoadTicket;
    final int avatarTicket = ++_avatarLoadTicket;
    setState(() {
      _loading = _group == null;
      _error = null;
    });
    try {
      final GroupProfile loaded = await widget.groups.findGroup(
        widget.groupNumber,
      );
      if (!mounted || _profileLoadTicket != profileTicket) {
        return;
      }
      if (loaded.role != null && !loaded.isDissolved) {
        unawaited(_preloadMembersSummary(loaded.conversation));
      } else {
        _membersLoadTicket += 1;
        _members = <GroupMember>[];
        _memberCounts = null;
        _membersLoading = false;
        _membersError = null;
        _membersFullyLoaded = false;
      }
      Uint8List? avatarBytes = _avatar;
      if (loaded.avatarUrl.isNotEmpty) {
        try {
          final GroupAvatarImage image = await widget.groups.loadGroupAvatar(
            groupNumber: loaded.groupNumber,
            avatarUrl: loaded.avatarUrl,
            thumb: true,
          );
          if (_avatarLoadTicket == avatarTicket) {
            avatarBytes = Uint8List.fromList(image.bytes);
          }
        } catch (_) {
          // Avatar load failures leave initials/placeholder cleanly.
        }
      }
      if (!mounted || _profileLoadTicket != profileTicket) {
        return;
      }
      setState(() {
        _group = loaded;
        if (_avatarLoadTicket == avatarTicket) {
          _avatar = avatarBytes;
        }
        _loading = false;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || _profileLoadTicket != profileTicket) {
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
        _error = '群资料加载失败，请重试';
      });
    }
  }

  Future<void> _preloadMembersSummary(ConversationRef conv) async {
    final int ticket = ++_membersLoadTicket;
    if (mounted) {
      setState(() {
        _membersLoading = _members.isEmpty;
        _membersError = null;
      });
    }
    try {
      final GroupMemberPage page = await widget.groups.listGroupMembers(
        conversation: conv,
        limit: 100,
        includeCounts: true,
      );
      if (!mounted || ticket != _membersLoadTicket) {
        return;
      }
      setState(() {
        _members = page.items;
        _memberCounts = page.counts ?? _memberCounts;
        _membersFullyLoaded = page.nextCursor == null;
        _membersLoading = false;
        _membersError = null;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || ticket != _membersLoadTicket) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _membersLoading = false;
        _membersError = failure.message;
      });
    } catch (_) {
      if (!mounted || ticket != _membersLoadTicket) {
        return;
      }
      setState(() {
        _membersLoading = false;
        _membersError = '成员状态加载失败';
      });
    }
  }

  Future<void> _apply() async {
    final GroupProfile? current = _group;
    if (current == null || _busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.groups.applyToGroup(conversation: current.conversation);
      if (!mounted) {
        return;
      }
      _snack('已发送入群申请');
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('申请失败，请重试');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _openMembers() async {
    final GroupProfile? current = _group;
    if (current == null || _busy) {
      return;
    }
    if (_membersFullyLoaded && _members.isNotEmpty) {
      setState(() {
        _membersSubpageOpenEpoch += 1;
        _page = _ProfileSubPage.members;
      });
      unawaited(_refreshAllMembersQuietly(current.conversation));
      return;
    }
    setState(() => _busy = true);
    try {
      final ({List<GroupMember> items, GroupMemberCounts? counts}) all =
          await _fetchAllMembersWithCounts(current.conversation);
      if (!mounted) {
        return;
      }
      _membersLoadTicket += 1;
      setState(() {
        _members = all.items;
        _memberCounts = all.counts ?? _memberCounts;
        _membersFullyLoaded = true;
        _membersLoading = false;
        _membersError = null;
        _busy = false;
        _membersSubpageOpenEpoch += 1;
        _page = _ProfileSubPage.members;
      });
    } on AuthFailure catch (failure) {
      if (mounted) {
        setState(() => _busy = false);
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _busy = false);
      }
      _snack('成员名单加载失败');
    }
  }

  Future<void> _refreshAllMembersQuietly(ConversationRef conv) async {
    final int ticket = ++_membersLoadTicket;
    try {
      final ({List<GroupMember> items, GroupMemberCounts? counts}) all =
          await _fetchAllMembersWithCounts(conv);
      if (!mounted || ticket != _membersLoadTicket) {
        return;
      }
      setState(() {
        _members = all.items;
        _memberCounts = all.counts ?? _memberCounts;
        _membersFullyLoaded = true;
        _membersLoading = false;
        _membersError = null;
      });
    } on AuthFailure catch (failure) {
      if (mounted && ticket == _membersLoadTicket && failure.status == 401) {
        widget.onSessionExpired?.call();
      }
    } catch (_) {
      // Quiet refresh preserves already loaded members.
    }
  }

  Future<({List<GroupMember> items, GroupMemberCounts? counts})>
  _fetchAllMembersWithCounts(ConversationRef conv) async {
    final List<GroupMember> members = <GroupMember>[];
    GroupMemberCounts? counts;
    String after = '';
    while (true) {
      final GroupMemberPage page = await widget.groups.listGroupMembers(
        conversation: conv,
        afterAccount: after,
        limit: 100,
        includeCounts: after.isEmpty,
      );
      counts ??= page.counts;
      members.addAll(page.items);
      if (page.nextCursor == null || page.nextCursor!.compareTo(after) <= 0) {
        return (items: members, counts: counts);
      }
      after = page.nextCursor!;
    }
  }

  Future<List<GroupMember>> _fetchAllMembers(ConversationRef conv) async =>
      (await _fetchAllMembersWithCounts(conv)).items;

  Future<void> _invite() async {
    final GroupProfile? current = _group;
    final ChatService? chat = widget.chat;
    final ProfileGateway? profile = widget.profile;
    if (current == null || chat == null || profile == null || _busy) {
      return;
    }
    Set<String> existingAccounts = <String>{
      for (final GroupMember m in _members) m.account,
    };
    if (existingAccounts.isEmpty || !_membersFullyLoaded) {
      try {
        final List<GroupMember> loaded = await _fetchAllMembers(
          current.conversation,
        );
        existingAccounts = <String>{
          for (final GroupMember m in loaded) m.account,
        };
      } catch (_) {
        // Proceed with server validation if preload fails.
      }
    }
    if (!mounted) {
      return;
    }
    final GroupInviteSelection? picked = await openGroupInvitePicker(
      context,
      chat: chat,
      groups: widget.groups,
      profile: profile,
      excludedAccounts: existingAccounts,
      onSessionExpired: widget.onSessionExpired,
    );
    if (picked == null || picked.isEmpty || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      if (picked.localUsers.isNotEmpty) {
        await widget.groups.inviteToGroup(
          conversation: current.conversation,
          accounts: picked.localUsers
              .map((ChatUser u) => u.account)
              .toList(growable: false),
        );
      }
      for (final FederatedInviteTarget remote in picked.remoteUsers) {
        await widget.groups.inviteFederatedUser(
          group: FederatedGroupRef(
            instanceId: remote.localInstanceId,
            groupId: current.conversation.id,
          ),
          user: remote.card.user,
        );
      }
      _snack('已向 ${picked.totalCount} 人发送邀请');
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('邀请失败，请重试');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _removeMember(GroupMember member) async {
    final GroupProfile? current = _group;
    if (current == null || _busy) {
      return;
    }
    final bool? confirmed = await _confirm(
      title: '移除成员',
      content: '确认将 ${member.username}（${member.account}）移出群聊吗？',
      confirmLabel: '移除',
      destructive: true,
    );
    if (confirmed != true || !mounted) {
      return;
    }
    final bool reducedMotion = MediaQuery.disableAnimationsOf(context);
    setState(() => _busy = true);
    try {
      final GroupProfile updated = await widget.groups.removeGroupMember(
        conversation: current.conversation,
        account: member.account,
      );
      _profileLoadTicket += 1;
      _membersLoadTicket += 1;
      final ({List<GroupMember> items, GroupMemberCounts? counts}) reloaded =
          await _fetchAllMembersWithCounts(updated.conversation);
      if (!mounted) {
        return;
      }
      if (!reducedMotion &&
          _members.any((GroupMember m) => m.account == member.account)) {
        final Completer<void> collapsed = Completer<void>();
        _removeCollapseTimer?.cancel();
        _removeCollapseTimer = Timer(const Duration(milliseconds: 260), () {
          if (!collapsed.isCompleted) {
            collapsed.complete();
          }
        });
        setState(() => _removingAccount = member.account);
        await collapsed.future;
        if (!mounted) {
          return;
        }
      }
      setState(() {
        _removingAccount = null;
        _group = updated;
        _members = reloaded.items;
        _memberCounts = reloaded.counts;
        _membersFullyLoaded = true;
      });
      widget.onGroupsChanged?.call();
      _snack('已移除 ${member.username}');
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('移除失败，请重试');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _removingAccount = null;
        });
      }
    }
  }

  Future<void> _toggleAllowInvites(bool allow) async {
    final GroupProfile? current = _group;
    if (current == null || _busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      final GroupProfile updated = await widget.groups.updateGroup(
        conversation: current.conversation,
        allowMemberInvites: allow,
      );
      if (!mounted) {
        return;
      }
      _profileLoadTicket += 1;
      setState(() => _group = updated);
      _snack(allow ? '已允许所有成员邀请' : '已关闭成员邀请');
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('更新设置失败');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _saveEdit(String name, String? description) async {
    final GroupProfile? current = _group;
    if (current == null || _busy) {
      return;
    }
    setState(() {
      _busy = true;
      _editError = null;
    });
    try {
      final MediaSource? avatarSource = _editAvatar == null
          ? null
          : MediaSource(bytes: _editAvatar!.bytes, path: _editAvatar!.path);
      final GroupProfile updated = await widget.groups.updateGroup(
        conversation: current.conversation,
        name: name,
        description: description ?? '',
        avatar: _editResetAvatar ? null : avatarSource,
        resetAvatar: _editResetAvatar,
      );
      if (!mounted) {
        return;
      }
      final bool avatarChanged = _editAvatar != null || _editResetAvatar;
      _profileLoadTicket += 1;
      if (avatarChanged) {
        _avatarLoadTicket += 1;
      }
      setState(() {
        _group = updated;
        if (_editResetAvatar) {
          _avatar = null;
        } else if (_editAvatar != null) {
          _avatar = _editAvatar!.bytes;
        }
        _editAvatar = null;
        _editResetAvatar = false;
        _page = _ProfileSubPage.details;
      });
      unawaited(_load());
      widget.onGroupsChanged?.call();
      _snack('已保存群资料');
    } on AuthFailure catch (failure) {
      if (!mounted) {
        return;
      }
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
        return;
      }
      setState(() => _editError = failure.message);
    } catch (_) {
      if (mounted) {
        setState(() => _editError = '保存失败，请重试');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _leave() async {
    final GroupProfile? current = _group;
    if (current == null || _busy) {
      return;
    }
    final bool? confirmed = await _confirm(
      title: '退出群聊',
      content: '退出后群会话将从列表移除，且无法再接收消息。确定退出吗？',
      confirmLabel: '退出',
      destructive: true,
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.groups.leaveGroup(conversation: current.conversation);
      widget.onGroupsChanged?.call();
      if (mounted) {
        Navigator.of(context).pop();
      }
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('退出群聊失败');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _disband() async {
    final GroupProfile? current = _group;
    if (current == null || _busy) {
      return;
    }
    final bool? confirmed = await _confirm(
      title: '解散群聊',
      content: '解散后所有成员将无法再收发消息且不可恢复。确定解散吗？',
      confirmLabel: '解散',
      destructive: true,
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      final GroupProfile dissolved = await widget.groups.dissolveGroup(
        conversation: current.conversation,
      );
      _profileLoadTicket += 1;
      _membersLoadTicket += 1;
      widget.onGroupsChanged?.call();
      if (mounted) {
        setState(() {
          _group = dissolved;
          _members = <GroupMember>[];
          _memberCounts = null;
          _membersFullyLoaded = false;
          _page = _ProfileSubPage.details;
        });
        _snack('群聊已解散');
      }
    } on AuthFailure catch (failure) {
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('解散群聊失败');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<bool?> _confirm({
    required String title,
    required String content,
    required String confirmLabel,
    bool destructive = false,
  }) => showDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      title: Text(title),
      content: Text(content),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        TextButton(
          style: destructive
              ? TextButton.styleFrom(foregroundColor: AppColors.danger)
              : null,
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );

  void _snack(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  GroupProfileRole _mapRole(GroupRole? role) => switch (role) {
    GroupRole.owner => GroupProfileRole.owner,
    GroupRole.member => GroupProfileRole.member,
    null => GroupProfileRole.visitor,
  };

  @override
  Widget build(BuildContext context) {
    if (_loading && _group == null) {
      return Material(
        color: AppColors.paper,
        child: Column(
          children: <Widget>[
            AppBar(
              title: const Text('群资料'),
              centerTitle: true,
              backgroundColor: AppColors.paper,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              leading: const CloseButton(),
            ),
            const Expanded(child: Center(child: CircularProgressIndicator())),
          ],
        ),
      );
    }
    if (_error != null && _group == null) {
      return Material(
        color: AppColors.paper,
        child: Column(
          children: <Widget>[
            AppBar(
              title: const Text('群资料'),
              centerTitle: true,
              backgroundColor: AppColors.paper,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              leading: const CloseButton(),
            ),
            Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(_error!, textAlign: TextAlign.center),
                    TextButton(onPressed: _load, child: const Text('重试')),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }
    final GroupProfile group = _group!;
    final bool reducedMotion = MediaQuery.disableAnimationsOf(context);
    if (_page == _ProfileSubPage.edit) {
      final Uint8List? previewAvatar = _editResetAvatar
          ? null
          : (_editAvatar?.bytes ?? _avatar);
      return Material(
        color: AppColors.paper,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            AppBar(
              toolbarHeight: 56,
              title: const Text(
                '编辑群资料',
                style: TextStyle(
                  fontSize: 16.5,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.1,
                  color: AppColors.ink,
                ),
              ),
              centerTitle: true,
              backgroundColor: AppColors.paper,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              leading: IconButton(
                icon: const Icon(
                  Icons.arrow_back_rounded,
                  color: AppColors.ink,
                ),
                onPressed: () =>
                    setState(() => _page = _ProfileSubPage.details),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.sm,
                AppSpacing.lg,
                0,
              ),
              child: Container(
                padding: const EdgeInsets.only(bottom: AppSpacing.md),
                decoration: const BoxDecoration(
                  border: Border(bottom: BorderSide(color: Color(0xFFECE7DE))),
                ),
                child: SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: AppSpacing.sm,
                    runSpacing: AppSpacing.sm,
                    children: <Widget>[
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          GroupAvatarBadge(bytes: previewAvatar, size: 52),
                          const SizedBox(width: 13),
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                const Text(
                                  '群头像',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.ink,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  _editResetAvatar
                                      ? '将恢复为默认群头像'
                                      : (_editAvatar != null
                                            ? '已选 ${_editAvatar!.name}'
                                            : '沿用现有头像入口'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    color: Color(0xFF66716E),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      Wrap(
                        spacing: AppSpacing.xs,
                        runSpacing: AppSpacing.xs,
                        children: <Widget>[
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(0, 44),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 13,
                              ),
                            ),
                            onPressed: _busy
                                ? null
                                : () async {
                                    final AvatarPick? picked = await widget
                                        .avatarPicker
                                        .pickImage();
                                    if (!mounted || picked == null) return;
                                    setState(() {
                                      _editAvatar = picked;
                                      _editResetAvatar = false;
                                    });
                                  },
                            child: const Text('更换群头像'),
                          ),
                          TextButton(
                            key: const Key('group-edit-avatar-reset'),
                            onPressed: _busy
                                ? null
                                : () => setState(() {
                                    _editAvatar = null;
                                    _editResetAvatar = true;
                                  }),
                            child: const Text('恢复默认头像'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              child: GroupDetailsForm(
                initialName: group.name,
                initialDescription: group.description,
                busy: _busy,
                error: _editError,
                onSubmit: _saveEdit,
              ),
            ),
          ],
        ),
      );
    }
    if (_page == _ProfileSubPage.members) {
      final bool isOwner = group.role == GroupRole.owner;
      final ProfileGateway? profileGateway = widget.profile;
      final int totalCount = _memberCounts?.total ?? _members.length;
      final int onlineCount =
          _memberCounts?.online ??
          _members
              .where((GroupMember m) => m.presence == Presence.online)
              .length;
      String ownerName = '';
      for (final GroupMember m in _members) {
        if (m.role == GroupRole.owner) {
          ownerName = m.username;
          break;
        }
      }
      return Material(
        color: AppColors.paper,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            AppBar(
              toolbarHeight: 56,
              title: Text(
                '群成员（$totalCount）',
                style: const TextStyle(
                  fontSize: 16.5,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.1,
                  color: AppColors.ink,
                ),
              ),
              centerTitle: true,
              backgroundColor: AppColors.paper,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              leading: IconButton(
                icon: const Icon(
                  Icons.arrow_back_rounded,
                  color: AppColors.ink,
                ),
                onPressed: () =>
                    setState(() => _page = _ProfileSubPage.details),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 6, 24, 8),
              child: SizedBox(
                width: double.infinity,
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 4,
                  children: <Widget>[
                    Text(
                      '$totalCount 位成员 · $onlineCount 人在线',
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.inkMuted,
                      ),
                    ),
                    if (ownerName.isNotEmpty)
                      Text(
                        '群主 · $ownerName',
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppColors.inkMuted,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: profileGateway == null
                  ? const Center(child: Text('无法加载成员资料'))
                  : ListView.builder(
                      key: const Key('group-members-list'),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      itemCount: _members.length,
                      itemBuilder: (BuildContext context, int index) {
                        final GroupMember member = _members[index];
                        final ChatUser user = ChatUser(
                          account: member.account,
                          username: member.username,
                          avatarUrl: member.avatarUrl,
                          avatarVersion: member.avatarVersion,
                          presence: member.presence,
                        );
                        final String? self = widget.chat?.selfAccount;
                        final bool isSelf =
                            self != null && self == member.account;
                        final bool canRemove =
                            isOwner &&
                            !isSelf &&
                            member.role != GroupRole.owner;
                        final bool removing =
                            _removingAccount == member.account;
                        final Widget row = Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            UserIdentityRow(
                              user: user,
                              profile: profileGateway,
                              onOpenChat:
                                  !isSelf && widget.onOpenDirectChat != null
                                  ? () async {
                                      Navigator.of(context).pop();
                                      await widget.onOpenDirectChat!(user);
                                    }
                                  : null,
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  if (member.role == GroupRole.owner)
                                    const _MemberRoleBadge(
                                      label: '群主',
                                      highlight: true,
                                    ),
                                  if (isSelf) ...<Widget>[
                                    if (member.role == GroupRole.owner)
                                      const SizedBox(width: 4),
                                    const _MemberRoleBadge(
                                      label: '你',
                                      highlight: false,
                                    ),
                                  ],
                                  if (canRemove)
                                    IconButton(
                                      key: ValueKey<String>(
                                        'remove-member-${member.account}',
                                      ),
                                      tooltip: '移除成员',
                                      icon: const Icon(
                                        Icons.person_remove_outlined,
                                      ),
                                      onPressed: _busy
                                          ? null
                                          : () => unawaited(
                                              _removeMember(member),
                                            ),
                                    )
                                  else
                                    const SizedBox(width: AppSpacing.md),
                                ],
                              ),
                            ),
                            if (index < _members.length - 1)
                              const Divider(
                                height: 1,
                                thickness: 1,
                                indent: 16,
                                endIndent: 16,
                                color: Color(0xFFECE7DE),
                              ),
                          ],
                        );

                        return _MemberAnimatedItem(
                          key: ValueKey<String>(
                            'member-row-${member.account}-$_membersSubpageOpenEpoch',
                          ),
                          index: index,
                          removing: removing,
                          reducedMotion: reducedMotion,
                          child: row,
                        );
                      },
                    ),
            ),
          ],
        ),
      );
    }
    return GroupProfilePanel(
      number: group.groupNumber,
      name: group.name,
      description: group.description,
      avatar: _avatar,
      role: _mapRole(group.role),
      dissolved: group.isDissolved,
      canInvite: group.canInvite,
      allowMemberInvites: group.allowMemberInvites ?? false,
      members: _members,
      memberCounts: _memberCounts,
      membersLoading: _membersLoading,
      membersError: _membersError,
      profileGateway: widget.profile,
      onApply: _busy ? null : _apply,
      onMembers: _busy ? null : _openMembers,
      onInvite: _busy ? null : _invite,
      onEdit: _busy
          ? null
          : () => setState(() {
              _editError = null;
              _editAvatar = null;
              _editResetAvatar = false;
              _page = _ProfileSubPage.edit;
            }),
      onLeave: _busy ? null : _leave,
      onDisband: _busy ? null : _disband,
      onAllowMemberInvitesChanged: _busy ? null : _toggleAllowInvites,
      onRetryMembers: _busy
          ? null
          : () => unawaited(_preloadMembersSummary(group.conversation)),
    );
  }
}

class _MemberRoleBadge extends StatelessWidget {
  const _MemberRoleBadge({required this.label, required this.highlight});

  final String label;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minHeight: 18),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: highlight ? AppColors.accentSoft : const Color(0xFFEFEAE0),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.2,
          color: highlight ? AppColors.accentDeep : const Color(0xFF6D6659),
        ),
      ),
    );
  }
}

class _MemberAnimatedItem extends StatefulWidget {
  const _MemberAnimatedItem({
    super.key,
    required this.index,
    required this.removing,
    required this.reducedMotion,
    required this.child,
  });

  final int index;
  final bool removing;
  final bool reducedMotion;
  final Widget child;

  @override
  State<_MemberAnimatedItem> createState() => _MemberAnimatedItemState();
}

class _MemberAnimatedItemState extends State<_MemberAnimatedItem>
    with SingleTickerProviderStateMixin {
  AnimationController? _enter;
  Timer? _delayTimer;
  bool _entered = false;

  @override
  void initState() {
    super.initState();
    if (!widget.reducedMotion) {
      _enter = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 340),
      );
      final int clampedIndex = math.min(widget.index, 8);
      final Duration delay = Duration(milliseconds: 20 + clampedIndex * 30);
      _delayTimer = Timer(delay, () {
        if (mounted) {
          _entered = true;
          unawaited(_enter!.forward());
        }
      });
    } else {
      _entered = true;
    }
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    _enter?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget content = widget.child;
    if (!widget.reducedMotion && _enter != null) {
      final Animation<double> curved = CurvedAnimation(
        parent: _enter!,
        curve: const Cubic(0.16, 1, 0.3, 1),
      );
      content = AnimatedBuilder(
        animation: curved,
        builder: (BuildContext context, Widget? child) {
          final double t = _entered ? curved.value : 0.0;
          return Opacity(
            opacity: t,
            child: Transform.translate(
              offset: Offset((1 - t) * 12, 0),
              child: child,
            ),
          );
        },
        child: content,
      );
    }

    if (widget.reducedMotion) {
      return widget.removing ? const SizedBox.shrink() : content;
    }

    return AnimatedSize(
      duration: const Duration(milliseconds: 260),
      curve: const Cubic(0.22, 0.8, 0.24, 1),
      alignment: Alignment.topCenter,
      child: widget.removing
          ? const SizedBox(width: double.infinity, height: 0)
          : content,
    );
  }
}
