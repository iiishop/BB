import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show listEquals, precisionErrorTolerance;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../widgets/app_status.dart';
import '../widgets/anchored_focus_menu.dart';
import '../widgets/anchored_menu_actions.dart';
import '../notifications/os_notification_settings.dart';
import '../profile/group_profile_host.dart';
import '../profile/profile_details.dart';
import 'voice_call_view.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/mention_models.dart';
import '../../services/chat_service.dart';
import '../../services/http_transport.dart';
import '../../services/group_mention_controller.dart';
import '../../services/group_service.dart';
import '../../services/avatar_reads.dart';
import '../../services/presence_directory.dart';
import '../../services/notification_preferences.dart';
import '../../services/profile_service.dart';
import '../widgets/app_list_row.dart';
import '../widgets/profile_avatar.dart';
import 'chat_format.dart';
import 'directory_name.dart';
import 'conversation_order.dart';
import 'mention_widgets.dart';
import 'user_identity_row.dart';

/// Width of the little speech tail that points from the current conversation's
/// note back towards its avatar. It is always reserved so names start on the
/// same vertical line whether the row is the current conversation or not.
const double _noteTailWidth = AppSpacing.smPlus;
const double _conversationAvatarSize = 40;

typedef _ConversationRowDetails = ({
  String name,
  String number,
  FederationRef? source,
  String? identityLabel,
  String timeLabel,
  int unread,
  AlertCounts alerts,
  String? conversationId,
});

typedef _ConversationActions = ({
  ConversationRef? ref,
  NotificationPreferences? preferences,
  VoidCallback? profile,
  VoidCallback? voice,
});

/// Default signed-in home: every registered user on the connected server,
/// including people this account has never chatted with.
///
/// The same widget is the whole phone list page and the left column of the
/// wide/folded two-pane shell. It must not grow a platform-specific variant:
/// the pane width only changes gutters and density, never the row content.
class UsersListView extends StatefulWidget {
  const UsersListView({
    super.key,
    required this.chat,
    required this.profile,
    required this.onOpenChat,
    this.shared,
    this.groups,
    this.alerts,
    this.selectedConversationId,
    this.onOpenGroup,
    this.onSelectGroup,
    this.onGroupsLoaded,
    this.onRefreshGroups,
    this.refreshTrigger,
    this.presence,
    this.onSessionExpired,
    this.selectedAccount,
    this.onSelect,
    this.onDirectoryLoaded,
    this.onlineFilter,
    this.active = true,
  });

  final ChatService chat;
  final bool active;
  final ProfileGateway profile;
  final SharedConversationService? shared;
  final GroupService? groups;
  final MentionRecipientController? alerts;
  final String? selectedConversationId;
  final Future<void> Function(GroupConversationItem group)? onOpenGroup;
  final void Function(GroupConversationItem group)? onSelectGroup;
  final void Function(List<GroupConversationItem> groups)? onGroupsLoaded;
  final Listenable? refreshTrigger;
  final VoidCallback? onRefreshGroups;

  /// Last-confirmed presence shared with the open conversation; when absent
  /// the page falls back to the presence each list page carried.
  final PresenceDirectory? presence;

  /// Opens the conversation. The returned future completes when the chat page
  /// pops, so the list can re-read the server's new last-message time instead
  /// of showing the old order until the next 30s tick.
  final Future<void> Function(ChatUser user) onOpenChat;
  final VoidCallback? onSessionExpired;

  /// Account of the conversation currently shown next to this list in the
  /// wide/folded two-pane shell. Selection is stored by account, never by row
  /// index, so a reorder or refresh keeps the note on the same contact.
  ///
  /// A standalone phone list passes null until a shell has a conversation to
  /// show beside it; the phone list sets its last-opened conversation through
  /// [HomeView] so the note never invents a conversation that is not there.
  final String? selectedAccount;

  /// Split-layout row action: switch the chat pane without pushing a route.
  /// Null keeps the phone behaviour (open the conversation page).
  final void Function(ChatUser user)? onSelect;

  /// Called after each successful directory read, before any highlight is
  /// applied by the parent. Used once by the split surface to pick a first
  /// conversation; it must not loop.
  final void Function(List<ChatUser> users)? onDirectoryLoaded;

  /// Optional shared "only online" state. The phone and split surfaces both
  /// read and write this one value, so resizing the window cannot silently
  /// reset the filter.
  final ValueNotifier<bool>? onlineFilter;

  static const Key listKey = Key('users-list');
  static const Key emptyKey = Key('users-empty');
  static const Key errorKey = Key('users-error');
  static const Key refreshKey = Key('users-refresh');
  static const Key onlineOnlyKey = Key('users-online-only');
  static const Key onlineEmptyKey = Key('users-online-empty');
  static Key rowKey(String account) => Key('user-row-$account');
  static Key groupRowKey(String conversationId) =>
      Key('group-row-$conversationId');
  static Key unreadKey(String account) => Key('user-unread-$account');
  static Key selectedKey(String account) => Key('user-selected-$account');

  /// The light-teal note around the current conversation. It exists only for
  /// the selected account, which makes tests and visual review unambiguous.
  static Key noteKey(String account) => Key('user-note-$account');

  /// The round avatar; it stays outside the note and its tail.
  static Key avatarKey(String account) => Key('user-avatar-$account');

  /// The online dot on the avatar. Absent while the peer is offline: presence
  /// is shown by the dot, the filter and the row semantics, not a text label.
  static Key presenceDotKey(String account) => Key('user-presence-$account');

  @override
  State<UsersListView> createState() => _UsersListViewState();
}

class _UsersListViewState extends State<UsersListView>
    with WidgetsBindingObserver {
  final List<ChatUser> _users = <ChatUser>[];
  final List<GroupConversationItem> _groups = <GroupConversationItem>[];
  final GlobalKey _rowsKey = GlobalKey();
  List<Key> _rowOrder = const [];

  /// Server-derived incoming unread per conversation, absent when zero.
  Map<String, int> _unread = <String, int>{};
  bool _loading = true;
  String? _selfUserId;
  String? _error;
  Timer? _refreshTimer;
  StreamSubscription<void>? _displayedSub;
  StreamSubscription<bool>? _summarySub;

  void _listenToSummaries() {
    _summarySub = widget.chat.conversationSummaryChanges.listen((reload) {
      if (!mounted) return;
      setState(() {});
      if (reload) unawaited(_load(silent: true, invalidate: true));
    });
  }

  MentionRecipientController? _ownedAlerts;
  Future<void>? _directoryRead;
  RequestCancellation? _directoryCancellation;
  bool _directoryLoaded = false;
  bool get _canLoad =>
      mounted &&
      widget.active &&
      (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
          AppLifecycleState.resumed;

  void _cancelDirectory() {
    _directoryCancellation?.cancel();
    _directoryCancellation = null;
    _directoryRead = null;
    _reloadQueued = false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_load(silent: _directoryLoaded));
    } else {
      _cancelDirectory();
    }
  }

  MentionRecipientController? get _effectiveAlerts =>
      widget.alerts ?? _ownedAlerts;

  /// Set when a refresh is requested while a directory read is still running
  /// (for example, returning from a chat whose send committed meanwhile).
  /// The in-flight snapshot may predate that send, so it is discarded and the
  /// directory is read again before anything is applied.
  bool _reloadQueued = false;

  /// Last-seen directory preview per account (presence = account was seen,
  /// value = its last message id or null).
  ///
  /// The 30s poll already fetches this page, so a preview that differs from
  /// the last successfully counted snapshot is the lightweight "recount
  /// needed" signal. It only triggers the shared unread derivation, never a
  /// locally guessed count and never a full-history scan on every tick.
  Map<String, String?> _knownPreviews = <String, String?>{};

  /// Previews covered by the last successful unread derivation, captured when
  /// that derivation started. A row/preview that is not in here may postdate
  /// the counts on screen — including the first row after an empty directory —
  /// so it triggers a recount.
  Map<String, String?> _coveredPreviews = <String, String?>{};

  /// Counts may be stale and the next list trigger must recompute them.
  ///
  /// A failed derivation keeps this set, so the next poll retries instead of
  /// waiting for another preview change; a successful one clears it.
  bool _unreadDirty = false;
  bool _unreadRefreshInFlight = false;

  /// A trigger arrived while a derivation was running: run once more when it
  /// finishes so the counts cover that newer change.
  bool _unreadRetryNow = false;

  /// "Only show online" is a view filter: it never rewrites [_users] or clears
  /// the server-derived unread counts, so turning it off restores the complete
  /// list in the same sorted order.
  bool _localOnlineOnly = false;

  bool get _onlineOnly => widget.onlineFilter?.value ?? _localOnlineOnly;

  /// The same last-confirmed presence the row badge renders, so a row cannot
  /// say 在线 while the filter hides it (or the other way round).
  Presence _presenceOf(ChatUser user) => widget.presence == null
      ? user.observablePresence
      : widget.presence!.valueFor(user.identityKey) ?? Presence.unknown;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.presence?.addListener(_onPresenceChanged);
    widget.onlineFilter?.addListener(_onFilterChanged);
    widget.shared?.access.addListener(_onAccessOrRefreshTriggered);
    _displayedSub = widget.shared?.displayedChanges.listen((_) {
      _onDisplayedChanged();
    });
    widget.refreshTrigger?.addListener(_onAccessOrRefreshTriggered);
    _attachAlerts();
    _listenToSummaries();
    unawaited(_load());
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_canLoad && _directoryRead == null) {
        unawaited(_load(silent: true));
      }
    });
  }

  void _attachAlerts() {
    if (widget.alerts == null && widget.shared != null) {
      _ownedAlerts ??= MentionRecipientController(shared: widget.shared!);
    } else if (widget.alerts != null || widget.shared == null) {
      _ownedAlerts?.dispose();
      _ownedAlerts = null;
    }
    _effectiveAlerts?.addListener(_onAlertsChanged);
    if (_effectiveAlerts != null) {
      unawaited(_effectiveAlerts!.refreshSummary().catchError((Object _) {}));
    }
  }

  @override
  void didUpdateWidget(covariant UsersListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chat != widget.chat) {
      _cancelDirectory();
      _directoryLoaded = false;
      _users.clear();
      _groups.clear();
      _unread = {};
      _knownPreviews = {};
      _coveredPreviews = {};
      _selfUserId = null;
      unawaited(_summarySub?.cancel());
      _listenToSummaries();
    }
    if (!widget.active) {
      _cancelDirectory();
    } else if (!oldWidget.active || oldWidget.chat != widget.chat) {
      unawaited(_load(silent: _directoryLoaded));
    }
    if (oldWidget.onlineFilter != widget.onlineFilter) {
      oldWidget.onlineFilter?.removeListener(_onFilterChanged);
      widget.onlineFilter?.addListener(_onFilterChanged);
    }
    if (oldWidget.shared?.access != widget.shared?.access) {
      oldWidget.shared?.access.removeListener(_onAccessOrRefreshTriggered);
      widget.shared?.access.addListener(_onAccessOrRefreshTriggered);
    }
    if (oldWidget.shared != widget.shared) {
      unawaited(_displayedSub?.cancel());
      _displayedSub = widget.shared?.displayedChanges.listen((_) {
        _onDisplayedChanged();
      });
    }
    if (oldWidget.refreshTrigger != widget.refreshTrigger) {
      oldWidget.refreshTrigger?.removeListener(_onAccessOrRefreshTriggered);
      widget.refreshTrigger?.addListener(_onAccessOrRefreshTriggered);
    }
    if (oldWidget.alerts != widget.alerts ||
        oldWidget.shared != widget.shared) {
      final MentionRecipientController? oldEffective =
          oldWidget.alerts ?? _ownedAlerts;
      oldEffective?.removeListener(_onAlertsChanged);
      if (oldWidget.shared != widget.shared) {
        _ownedAlerts?.dispose();
        _ownedAlerts = null;
      }
      _attachAlerts();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelDirectory();
    widget.presence?.removeListener(_onPresenceChanged);
    widget.onlineFilter?.removeListener(_onFilterChanged);
    widget.shared?.access.removeListener(_onAccessOrRefreshTriggered);
    unawaited(_displayedSub?.cancel());
    _displayedSub = null;
    unawaited(_summarySub?.cancel());
    widget.refreshTrigger?.removeListener(_onAccessOrRefreshTriggered);
    _effectiveAlerts?.removeListener(_onAlertsChanged);
    _ownedAlerts?.dispose();
    _ownedAlerts = null;
    _refreshTimer?.cancel();
    super.dispose();
  }

  void _onAlertsChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _onDisplayedChanged() {
    if (!mounted) {
      return;
    }
    _unreadDirty = true;
    unawaited(_refreshUnread());
  }

  void _onAccessOrRefreshTriggered() {
    if (mounted) {
      unawaited(_load(silent: true, invalidate: true));
    }
  }

  void _onPresenceChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _onFilterChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _setOnlineOnly(bool value) {
    final ValueNotifier<bool>? shared = widget.onlineFilter;
    if (shared != null) {
      shared.value = value;
    } else {
      setState(() => _localOnlineOnly = value);
    }
  }

  /// Recomputes the badges from the shared account-level unread derivation.
  ///
  /// Runs are coalesced: a trigger arriving while one is in flight schedules a
  /// single follow-up. On success the previews seen at the start become the
  /// covered snapshot, so a message arriving mid-flight is still detected by
  /// the next directory load, while unchanged previews never trigger a repeat
  /// scan. A failed attempt keeps the last confirmed badges and stays dirty so
  /// the next poll retries instead of waiting for another preview change.
  Future<void> _refreshUnread() async {
    if (!_canLoad) return;
    if (_unreadRefreshInFlight) {
      _unreadRetryNow = true;
      return;
    }
    _unreadRefreshInFlight = true;
    _unreadDirty = false;
    final Map<String, String?> covered = _knownPreviews;
    final chat = widget.chat;
    final identity = chat.session.identity;
    try {
      final Map<String, int> unread = Map<String, int>.from(
        widget.chat.api.application
            ? await widget.chat.incomingUnreadByApplicationPeer(
                List<ChatUser>.of(_users),
              )
            : await widget.chat.incomingUnreadByPeer(),
      );
      if (!_canLoad ||
          chat != widget.chat ||
          (identity != null && !chat.session.isCurrent(identity))) {
        return;
      }
      if (widget.shared != null && _groups.isNotEmpty) {
        unread.addAll(
          await widget.shared!.incomingUnreadByGroup(
            groups: List<GroupConversationItem>.of(_groups),
            ledger: widget.chat.ledger,
          ),
        );
      }
      if (!_canLoad ||
          chat != widget.chat ||
          (identity != null && !chat.session.isCurrent(identity))) {
        return;
      }
      setState(() {
        _unread = Map<String, int>.unmodifiable(unread);
        _coveredPreviews = covered;
      });
      if (_effectiveAlerts != null) {
        unawaited(_effectiveAlerts!.refreshSummary().catchError((Object _) {}));
      }
      _unreadRetryNow = _unreadRetryNow || _previewsDifferFromCovered();
    } catch (_) {
      // Keep the last confirmed badges; the next list trigger retries.
      _unreadDirty = true;
      _unreadRetryNow = false;
      return;
    } finally {
      _unreadRefreshInFlight = false;
      if (_unreadRetryNow && mounted) {
        _unreadRetryNow = false;
        unawaited(_refreshUnread());
      }
    }
  }

  /// Whether the directory shows a preview the counts on screen do not cover.
  bool _previewsDifferFromCovered() {
    if (_knownPreviews.length != _coveredPreviews.length) {
      return true;
    }
    for (final MapEntry<String, String?> entry in _knownPreviews.entries) {
      if (!_coveredPreviews.containsKey(entry.key) ||
          _coveredPreviews[entry.key] != entry.value) {
        return true;
      }
    }
    return false;
  }

  /// Walks the whole account-keyset directory.
  ///
  /// `GET /users` paginates by account, so one page cannot be globally ordered
  /// by message time: a later account may hold the newest conversation. The
  /// list therefore reads every page before ordering, exactly as the live
  /// chat test does, and refuses a cursor that does not advance instead of
  /// looping forever.
  Future<List<ChatUser>> _loadDirectory(
    ChatService chat,
    RequestCancellation cancel,
  ) async {
    final List<ChatUser> users = <ChatUser>[];
    final Set<String> seen = <String>{};
    String after = '';
    final Set<String> cursors = <String>{};
    while (true) {
      final UserPage page = await chat.listUsers(
        afterAccount: after,
        limit: 100,
      );
      if (cancel.isCancelled) throw upstreamUnavailable;
      for (final ChatUser user in page.items) {
        if ((!chat.api.application || user.conversation != null) &&
            seen.add(user.identityKey)) {
          users.add(user);
        }
      }
      final String? next = page.nextCursor;
      if (next == null) {
        return users;
      }
      if (!cursors.add(next)) {
        throw const FormatException('user cursor did not advance');
      }
      after = next;
    }
  }

  Future<List<GroupConversationItem>> _loadSharedGroups(
    SharedConversationService? shared,
    String self,
    RequestCancellation cancel,
  ) async {
    if (shared == null) {
      return const <GroupConversationItem>[];
    }
    final List<GroupConversationItem> groups = <GroupConversationItem>[];
    final Set<String> seen = <String>{};
    String afterId = '';
    while (true) {
      final SharedConversationPage page = await shared.listSharedConversations(
        afterId: afterId,
        limit: 100,
      );
      if (cancel.isCancelled) throw upstreamUnavailable;
      for (final SharedConversation item in page.items) {
        if (item is GroupConversationItem &&
            seen.add(item.conversation.id) &&
            !shared.access.isRevoked(self, item.conversation.id)) {
          groups.add(item);
        }
      }
      final String? next = page.nextCursor;
      if (next == null || next.compareTo(afterId) <= 0) {
        groups.sort(
          (GroupConversationItem a, GroupConversationItem b) =>
              b.lastActivityAt.compareTo(a.lastActivityAt),
        );
        return groups;
      }
      afterId = next;
    }
  }

  Future<void> _load({bool silent = false, bool invalidate = false}) {
    if (!_canLoad) return Future<void>.value();
    if (_directoryRead case final running?) {
      _reloadQueued |= invalidate;
      return running;
    }
    final cancel = RequestCancellation();
    _directoryCancellation = cancel;
    return _directoryRead = _readDirectory(cancel, silent: silent).whenComplete(
      () {
        if (identical(_directoryCancellation, cancel)) {
          _directoryRead = null;
          _directoryCancellation = null;
          if (_reloadQueued) unawaited(_load(silent: true));
        }
      },
    );
  }

  Future<void> _readDirectory(
    RequestCancellation cancel, {
    required bool silent,
  }) async {
    final chat = widget.chat;
    final shared = widget.shared;
    final identity = chat.session.identity;
    final self = chat.selfAccount;
    bool current() =>
        _canLoad &&
        !cancel.isCancelled &&
        widget.chat == chat &&
        widget.shared == shared &&
        (identity == null || chat.session.isCurrent(identity));
    if (!silent && !_directoryLoaded) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    final presence = widget.presence;
    try {
      while (current()) {
        _reloadQueued = false;
        final observation = presence?.beginObservation();
        // Both branches keep their last confirmed data when the other fails.
        Object? directoryError;
        Object? groupsError;
        String? selfUserId = _selfUserId;
        List<ChatUser>? directory;
        List<GroupConversationItem>? groups;
        await Future.wait([
          cancel.run(() async {
            try {
              selfUserId = chat.api.application
                  ? await chat.applicationUserId()
                  : null;
              directory = await _loadDirectory(chat, cancel);
            } catch (failure) {
              directoryError = failure;
            }
          }),
          cancel.run(() async {
            try {
              groups = await _loadSharedGroups(shared, self, cancel);
            } catch (failure) {
              groupsError = failure;
            }
          }),
        ]);
        if (!current()) return;
        if (_reloadQueued) continue;
        for (final error in [directoryError, groupsError]) {
          if (error is AuthFailure && error.status == 401) throw error;
        }
        if (directory == null && groups == null) {
          throw directoryError ?? groupsError ?? upstreamUnavailable;
        }
        if (directory == null && _users.isEmpty && (groups?.isEmpty ?? true)) {
          throw directoryError ?? upstreamUnavailable;
        }
        final users = directory == null
            ? _users.toList()
            : sortChatUsersByLastMessage(directory!);
        setState(() {
          _users
            ..clear()
            ..addAll(users);
          if (groups != null) {
            _groups
              ..clear()
              ..addAll(groups!);
          }
          _selfUserId = selfUserId;
          _directoryLoaded = true;
          _loading = false;
          _error = null;
        });
        if (directory != null) {
          widget.onDirectoryLoaded?.call(List<ChatUser>.unmodifiable(_users));
          presence?.seed(users, observation: observation);
        }
        if (groups != null) {
          widget.onGroupsLoaded?.call(
            List<GroupConversationItem>.unmodifiable(_groups),
          );
        }
        _knownPreviews = <String, String?>{
          for (final ChatUser user in users)
            user.identityKey: '${user.lastContactAt}:${user.lastMessage?.id}',
          for (final GroupConversationItem group in _groups)
            'group:${group.conversation.id}:${group.membershipRevision}':
                '${group.latestPosition}:${group.historyThrough}',
        };
        if (_unreadDirty || _previewsDifferFromCovered()) {
          unawaited(_refreshUnread());
        }
        break;
      }
    } on AuthFailure catch (failure) {
      if (!current()) {
        return;
      }
      if (failure.status == 401) {
        _reloadQueued = false;
        setState(() {
          _loading = false;
        });
        widget.onSessionExpired?.call();
        return;
      }
      setState(() {
        _loading = false;
        if (_users.isEmpty && _groups.isEmpty) {
          _error = failure.message;
        }
      });
    } catch (_) {
      if (!current()) {
        return;
      }
      setState(() {
        _loading = false;
        if (_users.isEmpty && _groups.isEmpty) {
          _error = '用户列表加载失败，请检查网络后重试';
        }
      });
    }
  }

  // Explicit refreshes must recount even if viewing changed no preview id.
  Future<void> _refresh({bool silent = false}) async {
    await Future.wait([
      _load(silent: silent, invalidate: silent),
      _refreshUnread(),
    ]);
  }

  Future<void> _open(ChatUser user) async {
    await widget.onOpenChat(user);
    if (mounted) {
      await _refresh(silent: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    // The same directory and selection drive every placement: the phone list
    // page, the wide shell's left column and an unfolded foldable's left pane.
    // Narrow panes only tighten gutters; the note and its tail stay identical.
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool compact = constraints.maxWidth < 520;
        final double gutter = compact ? AppSpacing.md : AppSpacing.lg;
        final bool filtering = _onlineOnly;
        final List<ChatUser> visible = filtering
            ? _users
                  .where(
                    (ChatUser user) => _presenceOf(user) == Presence.online,
                  )
                  .toList(growable: false)
            : _users;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // The switch stays outside the list body so it is still operable
            // while the filtered result is empty (or loading/erroring).
            // During a fold transition the pane can be shorter than the filter.
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: constraints.maxHeight),
              child: SingleChildScrollView(
                primary: false,
                child: _filterBar(context, gutter),
              ),
            ),
            Expanded(
              child: _content(
                context,
                visible,
                filtering: filtering,
                gutter: gutter,
                compact: compact,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _filterBar(BuildContext context, double gutter) {
    final TextTheme text = Theme.of(context).textTheme;
    // Match the list's centered 760 max width so the label does not sit at the
    // window edge while the rows are centered on wide layouts.
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Padding(
          padding: EdgeInsets.fromLTRB(gutter, AppSpacing.xs, gutter, 0),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '只看在线',
                  style: text.labelLarge?.copyWith(
                    color: AppColors.inkMuted,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Semantics(
                label: '只看在线',
                child: Switch(
                  key: UsersListView.onlineOnlyKey,
                  value: _onlineOnly,
                  onChanged: _setOnlineOnly,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _directoryStatus(List<Widget> children) {
    return Center(
      child: SingleChildScrollView(
        primary: false,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Column(mainAxisSize: MainAxisSize.min, children: children),
        ),
      ),
    );
  }

  Widget _content(
    BuildContext context,
    List<ChatUser> visible, {
    required bool filtering,
    required double gutter,
    required bool compact,
  }) {
    if (widget.active && _loading && _users.isEmpty && _groups.isEmpty) {
      return const Center(
        child: AppBusyIndicator(size: null, semanticLabel: '正在加载'),
      );
    }
    if (_error != null && _users.isEmpty && _groups.isEmpty) {
      return _directoryStatus(<Widget>[
        const Icon(
          Icons.cloud_off_rounded,
          size: 36,
          color: AppColors.inkMuted,
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          _error!,
          key: UsersListView.errorKey,
          textAlign: TextAlign.center,
          style: const TextStyle(color: AppColors.inkMuted),
        ),
        const SizedBox(height: AppSpacing.md),
        OutlinedButton(
          key: UsersListView.refreshKey,
          onPressed: _refresh,
          child: const Text('重新加载'),
        ),
      ]);
    }
    // Filter precedence: with the phone switch on, an empty result is the
    // online-empty state even when the directory itself has no other users.
    if (filtering && visible.isEmpty) {
      return _directoryStatus(<Widget>[
        const Icon(
          Icons.people_outline_rounded,
          size: 36,
          color: AppColors.inkMuted,
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          '暂无在线联系人',
          key: UsersListView.onlineEmptyKey,
          style: const TextStyle(color: AppColors.inkMuted),
        ),
        const SizedBox(height: AppSpacing.sm),
        TextButton(onPressed: _refresh, child: const Text('刷新')),
      ]);
    }
    if (_users.isEmpty && _groups.isEmpty) {
      return _directoryStatus(<Widget>[
        const Icon(Icons.group_outlined, size: 36, color: AppColors.inkMuted),
        const SizedBox(height: AppSpacing.md),
        Text(
          '服务器上还没有其他注册用户',
          key: UsersListView.emptyKey,
          style: const TextStyle(color: AppColors.inkMuted),
        ),
        const SizedBox(height: AppSpacing.sm),
        TextButton(onPressed: _refresh, child: const Text('刷新')),
      ]);
    }
    final List<GroupConversationItem> visibleGroups = filtering
        ? const <GroupConversationItem>[]
        : _groups;
    final List<Object> rows = _mergedRows(visible, visibleGroups);
    final List<Key> rowOrder = rows.map(_rowKey).toList(growable: false);
    final Map<Key, int> rowIndices = {
      for (var index = 0; index < rowOrder.length; index++)
        rowOrder[index]: index,
    };
    final RenderObject? rendered = _rowsKey.currentContext?.findRenderObject();
    if (rendered is _RenderConversationSliver &&
        !listEquals(_rowOrder, rowOrder)) {
      rendered.keepVisibleRow(_rowOrder, rowIndices);
    }
    _rowOrder = rowOrder;
    final DateTime now = DateTime.now();
    final details = List<_ConversationRowDetails?>.filled(rows.length, null);
    _ConversationRowDetails detailsAt(int index) =>
        details[index] ??= _rowDetails(rows[index], now);

    return RefreshIndicator(
      onRefresh: _refresh,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: CustomScrollView(
            key: UsersListView.listKey,
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  gutter,
                  AppSpacing.xs,
                  gutter,
                  120,
                ),
                sliver: _ConversationSliver(
                  key: _rowsKey,
                  rowOrder: rowOrder,
                  compact: compact,
                  layoutSignatureAt: (index) {
                    final row = detailsAt(index);
                    // Both time and badge text can affect metadata wrapping in
                    // a narrow pane. Presence and the single-line preview
                    // are deliberately excluded.
                    return (
                      name: row.name,
                      identityLabel: row.identityLabel,
                      timeLabel: row.timeLabel,
                      unreadLabel: unreadBadgeLabel(row.unread),
                      mentions: row.alerts.unreadMentionCount,
                      replies: row.alerts.unreadReplyCount,
                    );
                  },
                  delegate: SliverChildBuilderDelegate(
                    childCount: rows.length + 1,
                    findChildIndexCallback: (key) => rowIndices[key],
                    (context, index) => index == rows.length
                        ? _footer(filtering)
                        : _buildRow(
                            rows[index],
                            detailsAt(index),
                            compact: compact,
                          ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  _ConversationRowDetails _rowDetails(Object entry, DateTime now) {
    const noAlerts = AlertCounts(unreadMentionCount: 0, unreadReplyCount: 0);
    if (entry is GroupConversationItem) {
      final String id = entry.conversation.id;
      return (
        name: entry.displayName,
        number: entry.groupNumber,
        source: entry.groupRef,
        identityLabel: '群聊',
        timeLabel: formatContactTime(entry.lastActivityAt, now: now),
        unread: _unread[id] ?? 0,
        alerts: _effectiveAlerts?.countsFor(id) ?? noAlerts,
        conversationId: id,
      );
    }
    final ChatUser user = entry as ChatUser;
    final String self = widget.chat.selfAccount;
    final String? id = _conversationFor(user)?.id;
    return (
      name: user.username,
      number: user.account,
      source: user.userRef,
      identityLabel:
          (_selfUserId != null && user.userId != null
              ? _selfUserId == user.userId
              : user.account == self)
          ? '本人'
          : null,
      timeLabel: formatContactTime(user.lastContactAt, now: now),
      unread: _unread[user.identityKey] ?? 0,
      alerts: id == null
          ? noAlerts
          : _effectiveAlerts?.countsFor(id) ?? noAlerts,
      conversationId: id,
    );
  }

  ConversationRef? _conversationFor(ChatUser user) {
    if (user.conversation != null) return user.conversation;
    final self = widget.chat.selfAccount;
    if (user.account == self ||
        !isValidAccount(self) ||
        !isValidAccount(user.account)) {
      return null;
    }
    return ConversationRef.direct(self, user.account);
  }

  Widget _buildRow(
    Object entry,
    _ConversationRowDetails details, {
    required bool compact,
  }) {
    final preferences = NotificationScope.of(context)?.preferences;
    if (entry is GroupConversationItem) {
      final groups = widget.groups;
      return _GroupRow(
        actions: (
          ref: entry.conversation,
          preferences: preferences,
          voice: null,
          profile: groups == null
              ? null
              : () => unawaited(
                  openGroupProfileByNumber(
                    context,
                    groupNumber: entry.groupNumber,
                    conversation: entry.conversation,
                    groups: groups,
                    chat: widget.chat,
                    profile: widget.profile,
                    onOpenDirectChat: widget.onOpenChat,
                    onGroupsChanged:
                        widget.onRefreshGroups ??
                        () => unawaited(_refresh(silent: true)),
                    onSessionExpired: widget.onSessionExpired,
                  ),
                ),
        ),
        key: _rowKey(entry),
        group: entry,
        details: details,
        chat: widget.chat,
        groups: widget.groups,
        selfAccount: widget.chat.selfAccount,
        selfUserId: _selfUserId,
        current: entry.conversation.id == widget.selectedConversationId,
        compact: compact,
        onTap: widget.onSelectGroup != null
            ? () => widget.onSelectGroup!(entry)
            : () => _openGroup(entry),
      );
    }
    final ChatUser user = entry as ChatUser;
    final ref =
        user.conversation ??
        (widget.chat.api.application ? null : _conversationFor(user));
    final voice = VoiceCallScope.of(context);
    final userId = user.userId;
    return _UserRow(
      actions: (
        ref: ref,
        preferences: preferences,
        profile: () => unawaited(
          openPersonProfile(
            context,
            account: user.account,
            gateway: widget.profile,
            directoryUser: userId == null ? null : user,
            conversationPreference: preferences == null || ref == null
                ? null
                : ConversationMuteControl(
                    preferences: preferences,
                    conversation: ref,
                  ),
          ),
        ),
        voice:
            voice == null ||
                userId == null ||
                userId == _selfUserId ||
                voice.call != null ||
                voice.inviting
            ? null
            : () => unawaited(voice.inviteUser(userId, ref, user.username)),
      ),
      key: _rowKey(user),
      user: user,
      presence: _presenceOf(user),
      details: details,
      chat: widget.chat,
      profile: widget.profile,
      selfAccount: widget.chat.selfAccount,
      selfUserId: _selfUserId,
      current:
          widget.selectedConversationId == null &&
          user.identityKey == widget.selectedAccount,
      compact: compact,
      onTap: widget.onSelect == null
          ? () => _open(user)
          : () => widget.onSelect!(user),
    );
  }

  Key _rowKey(Object entry) => entry is GroupConversationItem
      ? UsersListView.groupRowKey(entry.conversation.id)
      : UsersListView.rowKey((entry as ChatUser).identityKey);

  List<Object> _mergedRows(
    List<ChatUser> users,
    List<GroupConversationItem> groups,
  ) {
    if (groups.isEmpty) {
      return users;
    }
    final List<Object> combined = <Object>[...groups, ...users];
    DateTime activityOf(Object item) {
      if (item is GroupConversationItem) {
        return item.lastActivityAt;
      }
      final ChatUser u = item as ChatUser;
      return u.lastContactAt ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    }

    combined.sort(
      (Object a, Object b) => activityOf(b).compareTo(activityOf(a)),
    );
    return combined;
  }

  Future<void> _openGroup(GroupConversationItem group) async {
    if (widget.onOpenGroup != null) {
      await widget.onOpenGroup!(group);
      if (mounted) {
        await _refresh(silent: true);
      }
    }
  }

  Widget _footer(bool filtering) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Center(
        child: Text(
          filtering ? '以上是当前在线的联系人' : '以上是当前服务器的全部注册用户',
          style: const TextStyle(fontSize: 12, color: AppColors.inkMuted),
        ),
      ),
    );
  }
}

/// Correct the viewport in the same layout pass when a refreshed row moves
/// past it. Using the sliver's correction preserves an active drag and avoids
/// painting a frame at the old pixel offset.
class _ConversationSliver extends SliverList {
  const _ConversationSliver({
    super.key,
    required super.delegate,
    required this.rowOrder,
    required this.compact,
    required this.layoutSignatureAt,
  });

  final List<Key> rowOrder;
  final bool compact;
  final Object Function(int) layoutSignatureAt;

  @override
  _RenderConversationSliver createRenderObject(BuildContext context) =>
      _RenderConversationSliver(
        childManager: context as SliverMultiBoxAdaptorElement,
      )..updateRows(rowOrder, _textLayout(context), layoutSignatureAt);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderConversationSliver renderObject,
  ) {
    renderObject.updateRows(rowOrder, _textLayout(context), layoutSignatureAt);
  }

  Object _textLayout(BuildContext context) {
    final DefaultTextStyle inherited = DefaultTextStyle.of(context);
    return (
      compact: compact,
      scaler: MediaQuery.textScalerOf(context),
      bold: MediaQuery.boldTextOf(context),
      theme: Theme.of(context).textTheme,
      style: inherited.style,
      widthBasis: inherited.textWidthBasis,
      heightBehavior: inherited.textHeightBehavior,
      direction: Directionality.of(context),
      locale: Localizations.maybeLocaleOf(context),
    );
  }
}

class _RenderConversationSliver extends RenderSliverList {
  _RenderConversationSliver({required super.childManager});

  ({RenderBox row, int index, double viewportOffset})? _anchor;
  final _extents = <Key, ({double extent, Object signature})>{};
  late List<Key> _rowOrder;
  late Object Function(int) _layoutSignatureAt;
  Object? _textLayout;
  double? _cacheWidth;

  void updateRows(
    List<Key> rowOrder,
    Object textLayout,
    Object Function(int) layoutSignatureAt,
  ) {
    if (_textLayout != textLayout) _extents.clear();
    _textLayout = textLayout;
    _rowOrder = rowOrder;
    _layoutSignatureAt = layoutSignatureAt;
  }

  void keepVisibleRow(List<Key> oldOrder, Map<Key, int> newIndices) {
    _extents.removeWhere((key, _) => !newIndices.containsKey(key));
    _anchor = null;
    if (geometry == null || constraints.scrollOffset <= 0) return;
    final double viewportStart = constraints.scrollOffset;
    for (RenderBox? row = firstChild; row != null; row = childAfter(row)) {
      final int previous = indexOf(row);
      final double? offset = childScrollOffset(row);
      if (offset == null || previous >= oldOrder.length) continue;
      if (offset >= viewportStart + constraints.remainingPaintExtent) break;
      if (offset + row.size.height <= viewportStart) continue;
      final int? next = newIndices[oldOrder[previous]];
      if (next != null) {
        _anchor = (
          row: row,
          index: next,
          viewportOffset: offset - viewportStart,
        );
        return;
      }
    }
  }

  @override
  double paintExtentOf(RenderBox child) {
    final double extent = super.paintExtentOf(child);
    final int index = indexOf(child);
    // SliverList asks for the extent of each laid-out child, even those
    // collected before the end of a jump. The footer is outside rowOrder.
    if (index < _rowOrder.length) {
      _extents[_rowOrder[index]] = (
        extent: extent,
        signature: _layoutSignatureAt(index),
      );
    }
    return extent;
  }

  @override
  void performLayout() {
    if (_cacheWidth != constraints.crossAxisExtent) {
      _cacheWidth = constraints.crossAxisExtent;
      _extents.clear();
    }
    final anchor = _anchor;
    if (anchor == null || anchor.row.parent != this) {
      _anchor = null;
      super.performLayout();
      return;
    }
    final parentData =
        anchor.row.parentData! as SliverMultiBoxAdaptorParentData;
    final bool keepAlive = parentData.keepAlive;
    // Keep the keyed row mounted if the first layout leaves it outside the cache.
    parentData.keepAlive = true;
    try {
      super.performLayout();
      if (geometry!.scrollOffsetCorrection != null) return;
      final double? laidOutOffset = parentData.keptAlive
          ? null
          : childScrollOffset(anchor.row);
      final double? offset = laidOutOffset ?? _restoreAnchor(anchor.index);
      _anchor = null;
      if (offset != null) {
        final double desired = math.max(0, offset - anchor.viewportOffset);
        final double correction = desired - constraints.scrollOffset;
        if (correction.abs() > precisionErrorTolerance) {
          geometry = SliverGeometry(scrollOffsetCorrection: correction);
          return;
        }
      }
      if (laidOutOffset == null) super.performLayout();
    } finally {
      parentData.keepAlive = keepAlive;
    }
  }

  double? _restoreAnchor(int targetIndex) {
    childManager.didStartLayout();
    try {
      // Sparse measurement needs an empty active child list. The anchor
      // remains mounted in the keep-alive bucket while measuring misses.
      collectGarbage(childCount, 0);
      final BoxConstraints rowConstraints = constraints.asBoxConstraints();
      var offset = 0.0;
      for (var index = 0; index < targetIndex; index++) {
        final cached = _extents[_rowOrder[index]];
        if (cached != null && cached.signature == _layoutSignatureAt(index)) {
          offset += cached.extent;
          continue;
        }
        if (!addInitialChild(index: index)) return null;
        final RenderBox row = firstChild!;
        row.layout(rowConstraints, parentUsesSize: true);
        offset += paintExtentOf(row);
        collectGarbage(1, 0);
      }
      // Let the corrected layout start at the mounted anchor. Starting from
      // an empty sliver would make SliverList build the skipped prefix again.
      return addInitialChild(index: targetIndex, layoutOffset: offset)
          ? offset
          : null;
    } finally {
      childManager.didFinishLayout();
    }
  }
}

class _UserRow extends StatelessWidget {
  const _UserRow({
    super.key,
    required this.user,
    required this.presence,
    required this.details,
    required this.chat,
    required this.profile,
    required this.selfAccount,
    this.selfUserId,
    required this.current,
    required this.compact,
    required this.onTap,
    required this.actions,
  });

  final ChatUser user;
  final ChatService chat;
  final Presence presence;
  final _ConversationRowDetails details;
  final ProfileGateway profile;
  final String selfAccount;
  final String? selfUserId;

  /// Whether this is the conversation shown on the right of the wide shell.
  final bool current;
  final bool compact;
  final VoidCallback onTap;
  final _ConversationActions actions;

  @override
  Widget build(BuildContext context) {
    final viewed = chat.hasViewedMissedCall(user);
    final missedCall = user.missedCallPosition != null && !viewed;
    UserPreview? preview = user.displayPreview;
    if (viewed && preview != null) {
      final missedMessageId = user.missedCallMessageId;
      // Older servers only provide the position and the preview caption.
      final previewIsMissedCall = missedMessageId == null
          ? const {'未接听', '语音通话 未接听'}.contains(preview.previewBody.trim())
          : preview.id == missedMessageId;
      if (previewIsMissedCall) {
        preview = user.hasFallbackPreview ? user.fallbackPreview : null;
      }
    }
    final String senderName = preview == null
        ? ''
        : ((selfUserId != null && preview.senderId != null
                  ? preview.senderId == selfUserId
                  : preview.senderAccount == selfAccount)
              ? '我'
              : preview.senderUsername);
    final body = preview?.previewBody.trim() ?? '';
    final previewText = missedCall
        ? '未接来电'
        : body.isEmpty
        ? '暂无消息'
        : (senderName.isEmpty ? body : '$senderName：$body');
    return _ConversationRow(
      identity: user.account,
      details: details,
      chat: chat,
      preview: previewText,
      missedCall: missedCall,
      current: current,
      compact: compact,
      onTap: onTap,
      actions: actions,
      avatar: UserIdentityAvatar(
        user: user,
        profile: profile,
        online: presence == Presence.online,
        size: _conversationAvatarSize,
        avatarKey: UsersListView.avatarKey(user.account),
        presenceKey: UsersListView.presenceDotKey(user.account),
      ),
    );
  }
}

class _ConversationRow extends StatelessWidget {
  const _ConversationRow({
    required this.identity,
    required this.details,
    required this.chat,
    required this.preview,
    this.missedCall = false,
    required this.current,
    required this.compact,
    required this.onTap,
    required this.actions,
    required this.avatar,
  });

  final String identity;
  final _ConversationRowDetails details;
  final ChatService chat;
  final String preview;
  final bool missedCall;
  final bool current;
  final bool compact;
  final VoidCallback onTap;
  final _ConversationActions actions;
  final Widget avatar;

  @override
  Widget build(BuildContext context) {
    final (
      :name,
      :number,
      :source,
      :identityLabel,
      :timeLabel,
      :unread,
      :alerts,
      :conversationId,
    ) = details;
    final TextTheme text = Theme.of(context).textTheme;
    final Color secondary = current
        ? AppColors.inkMutedOnTint
        : AppColors.inkMuted;
    final String? unreadLabel = unreadBadgeLabel(unread);
    final double inset = compact ? AppSpacing.smPlus : AppSpacing.md;

    final Widget content = Padding(
      key: current ? UsersListView.selectedKey(identity) : null,
      padding: EdgeInsets.fromLTRB(_noteTailWidth + inset, inset, inset, inset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final TextScaler scaler = MediaQuery.textScalerOf(context);
              // An asymmetric fold can leave less room than the combined
              // title and metadata. Let the metadata wrap below the preview.
              final bool stackMetadata =
                  constraints.maxWidth <
                  scaler.scale(text.titleSmall?.fontSize ?? 14) * 6;
              final Widget title = DirectoryName(
                name: name,
                number: number,
                reference: source,
                chat: chat,
                maxLines: stackMetadata ? 2 : 1,
                style: text.titleSmall?.copyWith(
                  fontWeight: unread > 0 ? FontWeight.w700 : FontWeight.w600,
                ),
              );
              final Widget? tag = identityLabel == null
                  ? null
                  : Text(
                      identityLabel,
                      style: text.labelSmall?.copyWith(color: secondary),
                    );
              final Widget summary = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (tag == null || stackMetadata) ...[
                    title,
                    ?tag,
                  ] else
                    Row(
                      children: [
                        Flexible(child: title),
                        const SizedBox(width: AppSpacing.xs),
                        tag,
                      ],
                    ),
                  const SizedBox(height: AppSpacing.xs),
                  TweenAnimationBuilder<Color?>(
                    key: ValueKey((AppMotion.isReduced(context), missedCall)),
                    tween: ColorTween(
                      end: missedCall
                          ? AppColors.danger
                          : (unread > 0 ? AppColors.ink : secondary),
                    ),
                    duration: AppMotion.duration(context, AppMotion.micro),
                    builder: (context, color, child) => DefaultTextStyle(
                      style: text.bodySmall!.copyWith(color: color),
                      child: child!,
                    ),
                    child: missedCall
                        ? Row(
                            children: [
                              const Icon(
                                Icons.call_missed_rounded,
                                size: AppSpacing.md,
                                color: AppColors.danger,
                              ),
                              const SizedBox(width: AppSpacing.xs),
                              Flexible(
                                child: Text(
                                  preview,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          )
                        : Text(
                            preview,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                  ),
                ],
              );
              final Widget time = Text(
                timeLabel,
                textAlign: TextAlign.right,
                style: text.labelMedium?.copyWith(
                  color: current
                      ? AppColors.inkMutedOnTint
                      : AppColors.chatTime,
                ),
              );
              final Widget timestamp = _timestamp(time);
              final Widget? badge = unreadLabel == null
                  ? null
                  : _UnreadBadge(
                      count: unread,
                      label: unreadLabel,
                      account: identity,
                      horizontalPadding: stackMetadata
                          ? AppSpacing.micro
                          : AppSpacing.sm,
                    );
              if (stackMetadata) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    summary,
                    const SizedBox(height: AppSpacing.xs),
                    Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: AppSpacing.sm,
                      runSpacing: AppSpacing.xs,
                      children: [timestamp, ?badge],
                    ),
                  ],
                );
              }
              return AppListRow(
                main: Padding(
                  padding: const EdgeInsets.only(right: AppSpacing.sm),
                  child: summary,
                ),
                trailing: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth / 2,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      timestamp,
                      const SizedBox(height: AppSpacing.xs),
                      badge ??
                          SizedBox(
                            height: math.max(
                              AppSpacing.lgPlus,
                              scaler.scale(text.labelSmall?.fontSize ?? 11) +
                                  AppSpacing.sm,
                            ),
                          ),
                    ],
                  ),
                ),
              );
            },
          ),
          if (alerts.hasAny && conversationId != null) ...[
            const SizedBox(height: AppSpacing.xs),
            if (MediaQuery.textScalerOf(context).scale(12) > 18)
              Wrap(
                spacing: AppSpacing.xs,
                runSpacing: AppSpacing.xs,
                children: [
                  if (alerts.unreadMentionCount > 0)
                    Text(
                      '有人 @ 你 · ${alerts.unreadMentionCount}',
                      style: text.labelSmall,
                    ),
                  if (alerts.unreadReplyCount > 0)
                    Text(
                      '有人回复你 · ${alerts.unreadReplyCount}',
                      style: text.labelSmall,
                    ),
                ],
              )
            else
              ConversationAlertNote(
                conversationId: conversationId,
                counts: alerts,
                compact: compact,
              ),
          ],
        ],
      ),
    );
    final row = Semantics(
      selected: current,
      child: Material(
        type: MaterialType.transparency,
        child: AppListRow(
          leading: avatar,
          gap: AppSpacing.sm,
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          onTap: onTap,
          main: current
              ? Ink(
                  key: UsersListView.noteKey(identity),
                  decoration: const _ConversationNoteDecoration(
                    color: AppColors.accentSoft,
                    tailWidth: _noteTailWidth,
                    radius: AppRadius.card,
                  ),
                  child: content,
                )
              : content,
        ),
      ),
    );
    final ref = actions.ref;
    final preferences = actions.preferences;
    final hasMute = ref != null && preferences != null;
    if (!hasMute && actions.profile == null && actions.voice == null) {
      return row;
    }
    return AnchoredFocusMenu<String>.gesture(
      label: '会话管理',
      focusRadius: BorderRadius.circular(AppRadius.card),
      focusColor: AppColors.surface,
      gestureBuilder: (_, focus, menu) {
        void open() {
          menu.open();
          if (ref != null && preferences != null) {
            unawaited(preferences.load(ref));
          }
        }

        return Focus(
          focusNode: focus,
          skipTraversal: true,
          onKeyEvent: (node, event) {
            if (isAnchoredMenuKey(event)) {
              open();
              return KeyEventResult.handled;
            }
            if (node.hasPrimaryFocus &&
                event is KeyDownEvent &&
                (event.logicalKey == LogicalKeyboardKey.enter ||
                    event.logicalKey == LogicalKeyboardKey.space)) {
              onTap();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: GestureDetector(
            onLongPress: open,
            onSecondaryTap: open,
            child: row,
          ),
        );
      },
      panelBuilder: (_, _, menu) => Padding(
        padding: const EdgeInsets.all(AppSpacing.xs),
        child: Column(
          children: [
            if (ref != null && preferences != null)
              ListenableBuilder(
                listenable: preferences,
                builder: (context, _) {
                  final error = preferences.error(ref);
                  final loaded = preferences.loaded(ref);
                  final muted = preferences.muted(ref);
                  return Column(
                    children: [
                      AnchoredMenuAction(
                        label: muted ? '取消免打扰' : '消息免打扰',
                        icon: Icons.notifications_off_outlined,
                        onPressed: !loaded || preferences.loading(ref)
                            ? null
                            : () {
                                menu.dismiss();
                                unawaited(
                                  _setMuted(context, preferences, ref, !muted),
                                );
                              },
                      ),
                      if (!loaded && error != null)
                        AnchoredMenuAction(
                          label: '重试读取免打扰设置',
                          onPressed: () => unawaited(preferences.load(ref)),
                        ),
                    ],
                  );
                },
              ),
            if (actions.voice case final voice?)
              AnchoredMenuAction(
                label: '发起语音',
                icon: Icons.call_outlined,
                onPressed: () {
                  menu.dismiss();
                  voice();
                },
              ),
            if (actions.profile case final profile?)
              AnchoredMenuAction(
                label: '查看资料',
                icon: Icons.person_outline,
                onPressed: () {
                  menu.dismiss(restoreFocus: false);
                  profile();
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _timestamp(Widget time) {
    final ref = actions.ref;
    final preferences = actions.preferences;
    if (ref == null || preferences == null) return time;
    return ListenableBuilder(
      listenable: preferences,
      builder: (context, _) => Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          AnimatedSwitcher(
            duration: AppMotion.duration(
              context,
              AppMotion.micro,
              allowReducedFade: true,
            ),
            child: preferences.muted(ref)
                ? const Padding(
                    padding: EdgeInsetsDirectional.only(end: AppSpacing.xs),
                    child: Icon(
                      Icons.notifications_off_outlined,
                      size: 14,
                      color: AppColors.inkMuted,
                      semanticLabel: '消息免打扰',
                    ),
                  )
                : const SizedBox.shrink(),
          ),
          Flexible(child: time),
        ],
      ),
    );
  }

  Future<void> _setMuted(
    BuildContext context,
    NotificationPreferences preferences,
    ConversationRef ref,
    bool value,
  ) async {
    // The overlay can disappear before the preference completes; keep the
    // messenger from the active conversation surface for the result.
    final messenger = ScaffoldMessenger.maybeOf(context);
    await preferences.setMuted(ref, value);
    final error = preferences.error(ref);
    if (error != null && messenger != null && messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(error)));
    }
  }
}

/// A left-pointing rounded note with a short speech tail.
///
/// It paints the same shape for the wide shell's left column as for any other
/// placement. The tail lives entirely inside the widget's box, so it cannot
/// overlap the avatar that sits outside the note.
class _ConversationNoteDecoration extends Decoration {
  const _ConversationNoteDecoration({
    required this.color,
    required this.tailWidth,
    required this.radius,
  });

  final Color color;
  final double tailWidth;
  final double radius;

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) {
    return _ConversationNotePainter(this);
  }

  @override
  bool operator ==(Object other) {
    return other is _ConversationNoteDecoration &&
        other.color == color &&
        other.tailWidth == tailWidth &&
        other.radius == radius;
  }

  @override
  int get hashCode => Object.hash(color, tailWidth, radius);
}

class _ConversationNotePainter extends BoxPainter {
  _ConversationNotePainter(this.decoration);

  final _ConversationNoteDecoration decoration;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final Size? size = configuration.size;
    if (size == null || size.isEmpty) {
      return;
    }
    final double tail = math.min(decoration.tailWidth, size.width / 4);
    final double radius = math.min(
      decoration.radius,
      math.min(size.height, size.width - tail) / 2,
    );
    final double right = size.width;
    final double bottom = size.height;
    final Path path = Path()
      ..moveTo(tail + radius, 0)
      ..lineTo(right - radius, 0)
      ..arcToPoint(Offset(right, radius), radius: Radius.circular(radius))
      ..lineTo(right, bottom - radius)
      ..arcToPoint(
        Offset(right - radius, bottom),
        radius: Radius.circular(radius),
      )
      ..lineTo(tail + radius, bottom)
      ..arcToPoint(
        Offset(tail, bottom - radius),
        radius: Radius.circular(radius),
      )
      // The short arc points at the avatar, then returns to the left edge.
      ..lineTo(tail, bottom * 0.62)
      ..quadraticBezierTo(tail * 0.42, bottom * 0.565, 0, bottom * 0.46)
      ..quadraticBezierTo(tail * 0.42, bottom * 0.355, tail, bottom * 0.30)
      ..lineTo(tail, radius)
      ..arcToPoint(Offset(tail + radius, 0), radius: Radius.circular(radius))
      ..close();
    canvas.drawPath(path.shift(offset), Paint()..color = decoration.color);
  }
}

class _GroupRow extends StatefulWidget {
  const _GroupRow({
    super.key,
    required this.group,
    required this.details,
    required this.chat,
    required this.selfAccount,
    this.selfUserId,
    required this.current,
    required this.compact,
    required this.onTap,
    required this.actions,
    this.groups,
  });

  final GroupConversationItem group;
  final _ConversationRowDetails details;
  final ChatService chat;
  final GroupService? groups;
  final String selfAccount;
  final String? selfUserId;
  final bool current;
  final bool compact;
  final VoidCallback onTap;
  final _ConversationActions actions;

  @override
  State<_GroupRow> createState() => _GroupRowState();
}

class _GroupRowState extends State<_GroupRow> {
  Uint8List? _avatar;
  AvatarObservation? _avatarObservation;

  @override
  void initState() {
    super.initState();
    unawaited(_loadAvatar());
  }

  @override
  void didUpdateWidget(covariant _GroupRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changedTarget =
        oldWidget.group.conversation != widget.group.conversation ||
        oldWidget.groups != widget.groups;
    if (changedTarget) _avatar = null;
    if (changedTarget ||
        oldWidget.group.avatarUrl != widget.group.avatarUrl ||
        oldWidget.group.avatarVersion != widget.group.avatarVersion) {
      unawaited(_loadAvatar());
    }
  }

  @override
  void dispose() {
    _avatarObservation?.cancel();
    super.dispose();
  }

  Future<void> _loadAvatar() async {
    _avatarObservation?.cancel();
    final group = widget.group;
    final groups = widget.groups;
    if (groups == null || group.avatarUrl.isEmpty) {
      _avatar = null;
      return;
    }
    final observation = groups.observeGroupAvatar(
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
    try {
      await observation.settled;
    } catch (_) {
      // Keep the authorized cached avatar or the group emblem.
    }
  }

  String _previewLabel(ChatMessage? last) {
    if (widget.group.previewPending) return '正在同步消息';
    if (last == null || last.isRecalled) return '暂无消息';
    if (last.isSystem) {
      final text = last.systemText?.trim() ?? '';
      return text.isEmpty ? '暂无消息' : text;
    }
    final String sender =
        last.isMine(widget.selfAccount, selfUserId: widget.selfUserId)
        ? '我'
        : ((last.senderUsername?.isNotEmpty ?? false)
              ? last.senderUsername!
              : last.senderAccount);
    final String body;
    if (last.attachment != null) {
      body = switch (last.attachment!.kind) {
        AttachmentKind.video => '[视频]',
        AttachmentKind.audio => '[语音]',
        AttachmentKind.image => '[图片]',
        _ => '[文件] ${last.attachment!.filename}',
      };
    } else if (last.parts.isEmpty) {
      body = '';
    } else {
      body = last.parts
          .map((MessagePart p) => p is TextPart ? p.text : '[图片]')
          .join(' ');
    }
    if (body.trim().isEmpty) return '暂无消息';
    return sender.isEmpty ? body : '$sender：$body';
  }

  @override
  Widget build(BuildContext context) {
    return _ConversationRow(
      identity: widget.group.conversation.id,
      details: widget.details,
      chat: widget.chat,
      preview: _previewLabel(widget.group.displayPreview),
      current: widget.current,
      compact: widget.compact,
      onTap: widget.onTap,
      actions: widget.actions,
      avatar: ProfileAvatar(
        bytes: _avatar,
        size: _conversationAvatarSize,
        semanticLabel: '${widget.group.displayName} 群头像',
      ),
    );
  }
}

class _UnreadBadge extends StatelessWidget {
  const _UnreadBadge({
    required this.count,
    required this.label,
    required this.account,
    required this.horizontalPadding,
  });

  final int count;
  final String label;
  final String account;
  final double horizontalPadding;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: '$count 条未读',
      excludeSemantics: true,
      // 不要把 `alignment` 交给 Container：那会让它撑满父级给的 maxWidth，
      // 未读胶囊就会被拉成整行宽（2026-11-28 现场）。靠对称 padding + minWidth
      // 撑出胶囊，宽度只跟着标签走，被外层限宽时收紧而不是溢出。
      child: Container(
        constraints: const BoxConstraints(
          minWidth: AppSpacing.lgPlus,
          minHeight: AppSpacing.lgPlus,
        ),
        padding: EdgeInsets.symmetric(
          horizontal: horizontalPadding,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: AppColors.accentDeep,
          borderRadius: BorderRadius.circular(AppRadius.compact),
        ),
        child: Text(
          label,
          key: UsersListView.unreadKey(account),
          maxLines: 1,
          overflow: TextOverflow.clip,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: AppColors.surface,
            height: 1,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}
