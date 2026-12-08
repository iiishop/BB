import '../notifications/os_notification_settings.dart';

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/group_models.dart';
import '../../services/chat_service.dart';
import '../../services/group_service.dart';
import '../../services/avatar_reads.dart';
import '../../services/media_source.dart';
import '../../services/profile_service.dart';
import '../chat/chat_format.dart';
import '../chat/group_announcements.dart';
import '../chat/user_directory_picker.dart';
import '../chat/user_identity_row.dart';
import '../chat/directory_name.dart';
import '../notifications/notification_center.dart';
import '../widgets/app_overlays.dart';
import '../widgets/anchored_focus_menu.dart';
import '../widgets/anchored_menu_actions.dart';
import '../widgets/app_status.dart';
import 'avatar_picker.dart';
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
      invitees: picked
          .map((ChatUser u) => u.identityKey)
          .toList(growable: false),
      avatarPicker: avatarPicker ?? const FileSelectorAvatarImagePicker(),
      onSessionExpired: onSessionExpired,
    ),
  );
}

/// Opens a group profile selected by its conversation address.
Future<void> openFindGroupDialog(
  BuildContext context, {
  required GroupService groups,
  ChatService? chat,
  ProfileGateway? profile,
  Future<void> Function(ChatUser user)? onOpenDirectChat,
  VoidCallback? onGroupsChanged,
  VoidCallback? onSessionExpired,
}) async {
  final GroupProfile? found = await openProfileSurface<GroupProfile>(
    context,
    label: '申请加入群',
    builder: (_) => _FindGroupSheet(
      groups: groups,
      chat: chat,
      onSessionExpired: onSessionExpired,
    ),
  );
  if (found == null || !context.mounted) return;
  await openGroupProfileByNumber(
    context,
    groupNumber: found.groupNumber,
    conversation: found.conversation,
    initialProfile: found,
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
  ConversationRef? conversation,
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
      ? AppColors.ink.withAlpha(66)
      : Colors.transparent,
  builder: (_) => _GroupProfileHost(
    groupNumber: groupNumber,
    conversation: conversation,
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

  StreamSubscription<void>? _noticeChanges;

  void _listenToNoticeChanges() {
    unawaited(_noticeChanges?.cancel());
    _noticeChanges = widget.groups.noticeChanges.listen(
      (_) => _onRefreshSignal(),
    );
  }

  void _onRefreshSignal() {
    if (mounted) {
      final minimumPages = _feed.pagesLoaded + (_loadingMore ? 1 : 0);
      _loadMoreGeneration++;
      _inFlightLoadMoreCursor = null;
      unawaited(reload(silent: true, minimumPages: minimumPages));
    }
  }

  @override
  void initState() {
    super.initState();
    widget.refreshTrigger?.addListener(_manualRefresh);
    _listenToNoticeChanges();
    unawaited(reload());
  }

  @override
  void dispose() {
    widget.refreshTrigger?.removeListener(_manualRefresh);
    unawaited(_noticeChanges?.cancel());
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant NotificationCenterHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshTrigger != widget.refreshTrigger) {
      oldWidget.refreshTrigger?.removeListener(_manualRefresh);
      widget.refreshTrigger?.addListener(_manualRefresh);
    }
    if (oldWidget.groups != widget.groups) {
      _feed = const _NoticeFeed();
      _listenToNoticeChanges();
      unawaited(reload());
    } else if (!oldWidget.active && widget.active) {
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

  void _manualRefresh() => widget.groups.invalidateNotices();

  Future<void> reload({bool silent = false, int minimumPages = 1}) async {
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
          limit: GroupService.noticeFeedPageSize,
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
          math.max(minimumPages, previous.pagesLoaded),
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
          limit: GroupService.noticeFeedPageSize,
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
    final ConversationRef? conversation = link.conversation;
    if (link.isGroup || conversation != null) {
      await openGroupProfileByNumber(
        context,
        groupNumber: link.isGroup ? link.id : '',
        conversation: conversation,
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
      onRetry: _manualRefresh,
      hasMore: feed.nextCursor != null,
      loadingMore: _loadingMore,
      loadMoreError: _loadMoreError,
      onLoadMore: loadMore,
      pendingCount: feed.loaded ? feed.pendingCount : null,
      unreadCount: feed.loaded ? feed.unreadCount : null,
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
      final bool app = widget.groups.api.application;
      final GroupProfile created = await widget.groups.createGroup(
        operationId: _operationId,
        name: name,
        description: description ?? '',
        invitees: app ? const <String>[] : widget.invitees,
        avatar: avatarSource,
      );
      if (!mounted) {
        return;
      }
      String? invitationError;
      if (app && widget.invitees.isNotEmpty) {
        try {
          await widget.groups.inviteToGroup(
            conversation: created.conversation,
            accounts: widget.invitees,
          );
        } catch (error) {
          invitationError = error is AuthFailure ? error.message : '请重试邀请';
        }
      }
      if (!mounted) return;
      if (invitationError != null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('群已创建，邀请发送失败：$invitationError')));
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
  const _FindGroupSheet({
    required this.groups,
    this.chat,
    this.onSessionExpired,
  });

  final GroupService groups;
  final ChatService? chat;
  final VoidCallback? onSessionExpired;

  @override
  State<_FindGroupSheet> createState() => _FindGroupSheetState();
}

class _FindGroupSheetState extends State<_FindGroupSheet> {
  final TextEditingController _controller = TextEditingController();
  bool _busy = false;
  String? _error;
  List<GroupProfile> _results = const <GroupProfile>[];
  Map<ConversationRef, FederationRef> _references = const {};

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
      _results = const <GroupProfile>[];
    });
    try {
      DirectoryResolution? resolution;
      if (widget.chat?.api.application == true) {
        try {
          resolution = await widget.chat!.directorySources(
            number,
            ConversationType.group,
          );
        } on AuthFailure catch (failure) {
          if (failure.status != 404) rethrow;
        }
      }
      final List<GroupProfile> results = await widget.groups.searchGroups(
        number,
      );
      if (!mounted) return;
      if (results.length == 1 &&
          resolution?.incomplete != true &&
          (resolution?.labels.isEmpty ?? true)) {
        Navigator.of(context).pop(results.single);
        return;
      }
      setState(() {
        _busy = false;
        _results = results;
        _references = resolution?.conversationRefs ?? const {};
        if (resolution?.incomplete == true) {
          _error = '部分群目录暂不可用，可重试查找';
        } else if (results.isEmpty) {
          _error = '未找到群号为 $number 的群';
        }
      });
    } catch (error) {
      if (!mounted) return;
      if (error is AuthFailure && error.status == 401) {
        widget.onSessionExpired?.call();
      }
      setState(() {
        _busy = false;
        _error = error is AuthFailure ? error.message : '查找群失败，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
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
                  '请输入完整的 8 位群号。',
                  style: TextStyle(
                    fontSize: AppFontSize.secondary,
                    color: AppColors.inkMuted,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                TextField(
                  key: const Key('find-group-number-input'),
                  controller: _controller,
                  enabled: !_busy,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '8 位群号'),
                  onChanged: (_) {
                    if (_results.isNotEmpty) {
                      setState(() => _results = const []);
                    }
                  },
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
          if (_results.isNotEmpty)
            Expanded(
              child: ListView(
                children: <Widget>[
                  for (final GroupProfile result in _results)
                    ListTile(
                      key: ValueKey<String>(result.conversation.id),
                      title: DirectoryName(
                        name: result.name,
                        number: result.groupNumber,
                        style: Theme.of(context).textTheme.titleMedium,
                        chat: widget.chat,
                        reference: _references[result.conversation],
                      ),
                      subtitle: Text(
                        result.description.isEmpty
                            ? '群号 ${result.groupNumber}'
                            : result.description,
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => Navigator.of(context).pop(result),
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
    this.conversation,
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
  final ConversationRef? conversation;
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
  String? _viewerUserId;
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
  AvatarObservation? _avatarObservation;
  (String, String, String)? _avatarTarget;
  int _membersLoadTicket = 0;
  @override
  void initState() {
    super.initState();
    _group = widget.initialProfile;
    if (_group case final group?) _observeAvatar(group);
    unawaited(_load());
  }

  @override
  void dispose() {
    _avatarObservation?.cancel();
    super.dispose();
  }

  void _observeAvatar(GroupProfile group) {
    final target = (
      group.conversation.id,
      group.avatarUrl,
      group.avatarVersion,
    );
    if (target == _avatarTarget) return;
    _avatarObservation?.cancel();
    _avatarTarget = target;
    if (group.avatarUrl.isEmpty || group.isDissolved) {
      if (_avatar != null) setState(() => _avatar = null);
      return;
    }
    final observation = widget.groups.observeGroupAvatar(
      groupNumber: group.groupNumber,
      conversation: group.conversation,
      avatarUrl: group.avatarUrl,
      thumb: true,
      changed: (bytes) {
        if (mounted && !identical(_avatar, bytes)) {
          setState(() => _avatar = bytes);
        }
      },
    );
    _avatarObservation = observation;
    unawaited(
      observation.settled.catchError((Object _) {
        if (identical(_avatarObservation, observation)) _avatarTarget = null;
      }),
    );
  }

  Future<void> _load() async {
    final int profileTicket = ++_profileLoadTicket;
    setState(() {
      _loading = _group == null;
      _error = null;
    });
    try {
      final ChatService? chat = widget.chat;
      final String? viewerUserId = chat?.api.application == true
          ? await chat!.applicationUserId()
          : null;
      final ConversationRef? address =
          widget.conversation ?? _group?.conversation;
      final GroupProfile loaded = address == null
          ? await widget.groups.findGroup(widget.groupNumber)
          : await widget.groups.groupProfile(
              address,
              groupNumber: widget.groupNumber,
            );
      if (!mounted || _profileLoadTicket != profileTicket) {
        return;
      }
      final bool canViewMembers = loaded.role != null && !loaded.isDissolved;
      setState(() {
        _group = loaded;
        _viewerUserId = viewerUserId;
        _loading = false;
        if (!canViewMembers) {
          _membersLoadTicket += 1;
          _members = <GroupMember>[];
          _memberCounts = null;
          _membersLoading = false;
          _membersError = null;
          _membersFullyLoaded = false;
          _page = _ProfileSubPage.details;
        } else if (loaded.role != GroupRole.owner &&
            _page == _ProfileSubPage.edit) {
          _page = _ProfileSubPage.details;
        }
      });
      if (canViewMembers) {
        unawaited(_preloadMembersSummary(loaded.conversation));
      }
      _observeAvatar(loaded);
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
      if (!mounted || _profileLoadTicket != profileTicket) {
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

  bool _canViewMembers(ConversationRef conversation) {
    final GroupProfile? group = _group;
    return group != null &&
        group.conversation == conversation &&
        group.role != null &&
        !group.isDissolved;
  }

  Future<void> _openMembers() async {
    final GroupProfile? current = _group;
    if (current == null || _busy || !_canViewMembers(current.conversation)) {
      return;
    }
    if (_membersFullyLoaded && _members.isNotEmpty) {
      setState(() {
        _page = _ProfileSubPage.members;
      });
      unawaited(_refreshAllMembersQuietly(current.conversation));
      return;
    }
    setState(() => _busy = true);
    try {
      final ({List<GroupMember> items, GroupMemberCounts? counts}) all =
          await _fetchAllMembersWithCounts(current.conversation);
      if (!mounted || !_canViewMembers(current.conversation)) return;
      _membersLoadTicket += 1;
      setState(() {
        _members = all.items;
        _memberCounts = all.counts ?? _memberCounts;
        _membersFullyLoaded = true;
        _membersLoading = false;
        _membersError = null;
        _page = _ProfileSubPage.members;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || !_canViewMembers(current.conversation)) return;
      if (failure.status == 401) {
        widget.onSessionExpired?.call();
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      if (mounted && _canViewMembers(current.conversation)) {
        _snack('成员名单加载失败');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _refreshAllMembersQuietly(ConversationRef conv) async {
    final int ticket = ++_membersLoadTicket;
    try {
      final ({List<GroupMember> items, GroupMemberCounts? counts}) all =
          await _fetchAllMembersWithCounts(conv);
      if (!mounted || ticket != _membersLoadTicket || !_canViewMembers(conv)) {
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
      if (page.nextCursor == null || page.nextCursor == after) {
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
      for (final GroupMember m in _members) m.identityKey,
    };
    if (existingAccounts.isEmpty || !_membersFullyLoaded) {
      try {
        final List<GroupMember> loaded = await _fetchAllMembers(
          current.conversation,
        );
        existingAccounts = <String>{
          for (final GroupMember m in loaded) m.identityKey,
        };
      } catch (_) {
        // Proceed with server validation if preload fails.
      }
    }
    if (!mounted) {
      return;
    }
    final List<ChatUser>? picked = await openUserDirectoryPicker(
      context,
      chat: chat,
      allowEmpty: false,
      profile: profile,
      excludedAccounts: existingAccounts,
      onSessionExpired: widget.onSessionExpired,
    );
    if (picked == null || picked.isEmpty || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.groups.inviteToGroup(
        conversation: current.conversation,
        accounts: picked.map((ChatUser user) => user.identityKey).toList(),
      );
      _snack('已向 ${picked.length} 人发送邀请');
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
    setState(() => _busy = true);
    try {
      final GroupProfile updated = await widget.groups.removeGroupMember(
        conversation: current.conversation,
        account: member.identityKey,
      );
      if (!mounted) return;
      _profileLoadTicket += 1;
      setState(() {
        _group = updated;
        _members = _members
            .where((entry) => entry.identityKey != member.identityKey)
            .toList();
        _memberCounts = null;
      });
      widget.onGroupsChanged?.call();
      _snack('已移除 ${member.username}');
      await _refreshAllMembersQuietly(updated.conversation);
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
        setState(() => _busy = false);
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
        _avatarObservation?.cancel();
        _avatarTarget = null;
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
      _observeAvatar(updated);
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
  }) => showAppDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      title: Text(title),
      content: Text(content),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        if (destructive)
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.danger,
              foregroundColor: AppColors.onAccent,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(confirmLabel),
          )
        else
          TextButton(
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
            const Expanded(
              child: AppStatusView(message: '正在加载群资料…', loading: true),
            ),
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
              child: AppStatusView(
                message: _error!,
                action: TextButton(onPressed: _load, child: const Text('重试')),
              ),
            ),
          ],
        ),
      );
    }
    final GroupProfile group = _group!;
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
                  fontSize: AppFontSize.section,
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
                  border: Border(bottom: BorderSide(color: AppColors.border)),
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
                                    fontSize: AppFontSize.meta,
                                    color: AppColors.inkMuted,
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
                  fontSize: AppFontSize.section,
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
                AppSpacing.xs,
                AppSpacing.lg,
                AppSpacing.sm,
              ),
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
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.sm,
                      ),
                      itemCount: _members.length,
                      findChildIndexCallback: (Key key) {
                        final String identity = (key as ValueKey<String>).value;
                        final int index = _members.indexWhere(
                          (member) => member.identityKey == identity,
                        );
                        return index < 0 ? null : index;
                      },
                      itemBuilder: (BuildContext context, int index) {
                        final GroupMember member = _members[index];
                        final ChatUser user = ChatUser(
                          account: member.account,
                          userId: member.userId,
                          userRef: member.userRef,
                          conversation: member.conversation,
                          username: member.username,
                          avatarUrl: member.avatarUrl,
                          avatarVersion: member.avatarVersion,
                          presence: member.presence,
                        );
                        final String? self = widget.chat?.selfAccount;
                        final bool isSelf = member.userId != null
                            ? _viewerUserId == member.userId
                            : self != null && self == member.account;
                        final bool canRemove =
                            isOwner &&
                            !isSelf &&
                            member.role != GroupRole.owner;
                        Widget row(Widget? trigger) => UserIdentityRow(
                          user: user,
                          chat: widget.chat,
                          profile: profileGateway,
                          onOpenChat: !isSelf && widget.onOpenDirectChat != null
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
                              if (trigger != null)
                                trigger
                              else
                                const SizedBox(width: AppSpacing.md),
                            ],
                          ),
                        );
                        return Column(
                          key: ValueKey<String>(member.identityKey),
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            if (!canRemove)
                              row(null)
                            else
                              AnchoredFocusMenu<_MemberPanel>(
                                label: '成员管理',
                                focusRadius: BorderRadius.circular(
                                  AppRadius.card,
                                ),
                                focusColor: AppColors.surface,
                                dangerPanel: _MemberPanel.remove,
                                objectBuilder: (_, trigger, _) => row(trigger),
                                triggerBuilder: (_, focus, menu) => IconButton(
                                  key: ValueKey<String>(
                                    'remove-member-${member.identityKey}',
                                  ),
                                  tooltip: '移除成员',
                                  icon: const Icon(
                                    Icons.person_remove_outlined,
                                  ),
                                  focusNode: focus,
                                  onPressed: _busy
                                      ? null
                                      : () => menu.open(
                                          panel: _MemberPanel.remove,
                                        ),
                                ),
                                panelBuilder: (_, panel, menu) => panel == null
                                    ? AnchoredMenuAction(
                                        label: '移除成员',
                                        icon: Icons.person_remove_outlined,
                                        danger: true,
                                        onPressed: _busy
                                            ? null
                                            : () => menu.showPanel(
                                                _MemberPanel.remove,
                                              ),
                                      )
                                    : AnchoredMenuConfirmation(
                                        title: '移除成员',
                                        message:
                                            '确认将 ${member.username}（${member.account}）移出群聊吗？',
                                        confirmLabel: '移除',
                                        danger: true,
                                        onBack: menu.back,
                                        onConfirm: _busy
                                            ? null
                                            : () {
                                                menu.dismiss();
                                                unawaited(
                                                  _removeMember(member),
                                                );
                                              },
                                      ),
                              ),
                            if (index < _members.length - 1)
                              const Divider(
                                height: 1,
                                thickness: 1,
                                indent: 16,
                                endIndent: 16,
                                color: AppColors.border,
                              ),
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      );
    }
    final notifications = NotificationScope.of(context);
    return GroupProfilePanel(
      conversationPreference:
          notifications == null || group.isDissolved || group.role == null
          ? null
          : ConversationMuteControl(
              key: ValueKey(group.conversation),
              preferences: notifications.preferences,
              conversation: group.conversation,
            ),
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
      announcementSummary:
          widget.chat != null &&
              widget.chat!.api.application &&
              !group.isDissolved &&
              group.role != null
          ? GroupAnnouncementSummary(
              key: ValueKey(group.conversation.id),
              chat: widget.chat!,
              conversation: group.conversation,
              owner: group.role == GroupRole.owner,
            )
          : null,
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

enum _MemberPanel { remove }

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
        color: highlight ? AppColors.accentSoft : AppColors.paper,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: AppFontSize.badge,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.2,
          color: highlight ? AppColors.accentDeep : AppColors.inkMuted,
        ),
      ),
    );
  }
}
