import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show
        LogicalKeyboardKey,
        MethodChannel,
        MissingPluginException,
        PlatformException,
        Uint8List;

import '../app.dart';
import '../models/auth_models.dart';
import '../models/group_models.dart';
import '../models/os_notification.dart';
import '../models/space_models.dart';
import '../services/notification_runtime.dart';
import '../models/profile_models.dart';
import '../services/auth_service.dart';
import '../services/auth_session.dart';
import '../services/avatar_reads.dart';
import '../services/chat_api_client.dart';
import '../services/chat_service.dart';
import '../services/group_mention_controller.dart';
import '../services/group_service.dart';
import '../services/heartbeat_controller.dart';
import '../services/presence_directory.dart';
import '../services/profile_service.dart';
import '../models/chat_models.dart';
import 'display_features.dart';
import 'home_navigation.dart';
import 'notifications/notification_center.dart';
import 'notifications/pending_notice_count.dart';
import 'notifications/os_notification_settings.dart';
import 'chat/voice_call_view.dart';
import 'chat/chat_page.dart';
import 'chat/chat_workspace.dart';
import 'chat/users_view.dart';
import 'chat/user_directory_picker.dart';
import 'updates/update_scope.dart';
import 'updates/update_settings_host.dart';
import 'profile/avatar_picker.dart';
import 'profile/group_profile_host.dart';
import 'profile/profile_panel.dart';
import 'space/space_follow_store.dart';
import 'space/space_gateway.dart';
import 'space/space_image_viewer.dart';
import 'space/space_local_store.dart';
import 'space/space_page.dart';
import 'space/profile/space_profile_adapter.dart';
import 'space/profile/space_profile_gateway.dart';
import 'space/profile/space_profile_page.dart';
import 'widgets/app_menu_button.dart';
import 'widgets/app_status.dart';
import 'widgets/app_tooltip.dart';
import 'widgets/profile_avatar.dart';

/// Signed-in shell. General notifications remain available independently of
/// Space; hidden chat panes keep their existing display-confirmation rules.
class HomeView extends StatefulWidget {
  const HomeView({
    super.key,
    required this.user,
    required this.profile,
    required this.auth,
    required this.heartbeat,
    required this.onSignedOut,
    required this.onSessionExpired,
    this.chat,
    this.groups,
    this.shared,
    this.avatarPicker,
    this.space,
    this.notificationBuilder,
    this.onCreateGroup,
    this.onFindGroup,
    this.onFindUser,
  });

  final AuthUser user;
  final ProfileGateway profile;
  final AuthGateway auth;
  final HeartbeatController heartbeat;

  /// STEP-3 chat service. When present the signed-in home is the registered
  /// user list; when null the STEP-2 profile-only home is kept.
  final ChatService? chat;
  final GroupService? groups;
  final SharedConversationService? shared;
  final AvatarImagePicker? avatarPicker;
  final SpaceGateway? space;
  final Widget Function(BuildContext context, bool active)? notificationBuilder;
  final VoidCallback? onCreateGroup;
  final VoidCallback? onFindGroup;
  final VoidCallback? onFindUser;
  final void Function(LogoutResult? result) onSignedOut;
  final void Function() onSessionExpired;

  static const Key avatarEntryKey = Key('home-avatar-entry');
  static const Key reconnectingBannerKey = Key('home-reconnecting-banner');
  static const Key greetingKey = Key('home-greeting');
  static const Key signatureKey = Key('home-signature');
  static const Key errorKey = Key('home-profile-error');
  static const Key navChatKey = HomeNavItem.chatKey;
  static const Key navSpaceKey = HomeNavItem.spaceKey;
  static const Key navNotificationsKey = HomeNavItem.notificationsKey;
  static const Key bottomNavKey = Key('home-bottom-nav');
  static const Key findUserKey = Key('home-find-users');
  static const Key groupMenuKey = Key('home-group-menu');
  static const Key railAvatarKey = Key('home-rail-avatar');
  static const double railWidth = 92;

  @override
  State<HomeView> createState() => _HomeViewState();
}

class _HomeViewState extends State<HomeView>
    with SingleTickerProviderStateMixin {
  int _section = 0;
  bool _spaceDetailOpen = false;
  Profile? _profile;
  Uint8List? _avatar;
  AvatarObservation? _avatarObservation;
  bool _loading = true;
  String? _error;
  bool _foldResetScheduled = false;

  /// One fold transition for the shell: the chat pane grows over the rail and
  /// the rail slides out from under it on the same progress, so the chat's left
  /// edge reaches physical screen x = 0 without a second animation to drift.
  late final AnimationController _foldController = AnimationController(
    vsync: this,
    duration: ChatWorkspace.foldDuration,
  );

  /// Shared by the user list and every conversation opened from it, so both
  /// surfaces read the same last-confirmed presence instead of each keeping a
  /// snapshot or its own poll.
  PresenceDirectory? _presence;
  MentionRecipientController? _mentionAlerts;

  /// Conversation the list marks with its message note. On the phone list the
  /// chat itself is a pushed page, so the note is what remains after coming
  /// back; a wide two-pane shell passes the conversation shown on the right.
  String? _selectedAccount;
  String? _selectedConversationId;
  final ValueNotifier<int> _groupsRefresh = ValueNotifier<int>(0);
  static const MethodChannel _desktopBadge = MethodChannel('bb/desktop_badge');
  PendingNoticeCount? _pendingNoticeCount;
  bool _railCollapsed = false;

  void _toggleRail() => setState(() => _railCollapsed = !_railCollapsed);
  Timer? _groupEventsTimer;
  WebSocket? _groupEventsSocket;
  StreamSubscription<dynamic>? _groupEventsSub;
  StreamSubscription<(AuthIdentity, ServerEvent)>? _notificationEvents;
  StreamSubscription<NotifyEvent>? _notificationClicks;
  NotificationRuntime? _notifications;
  NotifyEvent? _spaceNotificationTarget;
  SpaceNotification? _validatedSpaceTarget;
  bool _groupSocketConnecting = false;
  int _lastGroupEventId = 0;
  bool _groupEventsInFlight = false;

  /// One relationship owner for the signed-in account's feed cards and the
  /// author home page. Recreated when the server/account scope changes.
  SpaceFollowStore? _followStore;
  SpaceLocalStore? _spaceStore;

  /// One "only online" state shared by the phone and split lists: growing the
  /// window swaps the arrangement, never the user's filter.
  final ValueNotifier<bool> _onlineFilter = ValueNotifier<bool>(false);

  @override
  void initState() {
    super.initState();
    widget.heartbeat.addListener(_onHeartbeatChanged);
    final ChatService? chat = widget.chat;
    if (chat != null) {
      _presence = PresenceDirectory(chat: chat);
    }
    _followStore = _buildFollowStore();
    _startPendingNoticeCount();
    if (widget.shared != null) {
      _mentionAlerts = MentionRecipientController(shared: widget.shared!);
      unawaited(_mentionAlerts!.refreshSummary().catchError((Object _) {}));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_pollGroupEvents());
        unawaited(_ensureGroupEventSocket());
      });
    }
    _groupEventsTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(_pendingNoticeCount?.retry());
      unawaited(_pollGroupEvents());
      unawaited(_ensureGroupEventSocket());
    });
    unawaited(_load());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final runtime = NotificationScope.of(context);
    if (identical(_notifications, runtime)) return;
    _notifications?.validateNotice = null;
    unawaited(_notificationEvents?.cancel());
    unawaited(_notificationClicks?.cancel());
    _notifications = runtime;
    if (runtime == null) return;
    _notificationEvents = runtime.events
        .asyncMap((entry) async {
          final shared = widget.shared;
          if (shared != null && _eventSessionIsCurrent(shared, entry.$1)) {
            await _applySharedEvent(
              shared,
              entry.$1,
              entry.$2,
            ).catchError((Object _) {});
          }
          return entry;
        })
        .listen((_) {});
    _notificationClicks = runtime.activations.listen(
      (event) => unawaited(_openNotification(event).catchError((Object _) {})),
    );
    runtime.validateNotice = _validateNotification;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _notifications == runtime) runtime.openPending();
    });
  }

  Future<bool> _validateNotification(NotifyEvent event) async {
    final id = event.targetId;
    if (id == null) return false;
    if (!event.category.isSpace) {
      final notice = await widget.groups?.findNoticeById(id);
      return notice != null && !notice.isInvalidated;
    }
    final gateway = widget.space;
    if (gateway == null) return false;
    if (event.category == NotifyCategory.spaceFollow) return true;
    _validatedSpaceTarget = null;
    String? cursor;
    while (mounted) {
      final page = await gateway.listNotifications(cursor: cursor, limit: 100);
      for (final item in page.items) {
        if (item.notificationId == id && item.accessible && !item.deleted) {
          _validatedSpaceTarget = item;
          return true;
        }
      }
      if (page.nextCursor == null || page.nextCursor == cursor) break;
      cursor = page.nextCursor;
    }
    final post = event.spacePostKey;
    if (!mounted || post == null) return false;
    await gateway.getPost(post);
    return mounted;
  }

  Future<void> _openNotification(NotifyEvent event) async {
    if (!mounted) return;
    if (event.category == NotifyCategory.enrollment) {
      _selectSectionFromDetail(2);
      return;
    }
    if (event.category.isSpace) {
      _selectSectionFromDetail(1);
      setState(() => _spaceNotificationTarget = event);
      return;
    }
    if (event.category == NotifyCategory.call) {
      final calls = VoiceCallScope.of(context);
      if (calls?.call?.id == event.targetId) {
        _selectSectionFromDetail(0);
        calls?.setCollapsed(false);
      }
      return;
    }
    final chat = widget.chat;
    final owner = chat?.session.identity;
    final ref = event.conversation;
    if (chat == null || owner == null || ref == null) return;
    String cursor = '';
    while (mounted && chat.session.isCurrent(owner)) {
      final page = await chat.api.sharedConversations(
        token: owner.token,
        afterId: cursor,
      );
      if (!mounted || !chat.session.isCurrent(owner)) return;
      for (final item in page.items) {
        if (item.conversation != ref) continue;
        _selectSectionFromDetail(0);
        if (item is GroupConversationItem) {
          await _openGroup(item);
        } else if (item is DirectConversationItem) {
          await _openChat(
            ChatUser(
              account: item.peerAccount,
              username: item.displayName,
              avatarUrl: '',
              avatarVersion: '',
              presence: Presence.offline,
              userId: item.peerUserId,
              userRef: item.peerRef,
              conversation: ref,
            ),
          );
        }
        return;
      }
      if (page.nextCursor == null || page.nextCursor == cursor) return;
      cursor = page.nextCursor!;
    }
  }

  @override
  void didUpdateWidget(HomeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profile != widget.profile ||
        oldWidget.user.account != widget.user.account) {
      _avatarObservation?.cancel();
      _avatar = null;
      _profileRead = null;
      _profile = null;
      unawaited(_load());
    }
    if (oldWidget.groups != widget.groups) {
      _startPendingNoticeCount();
    }
    if (oldWidget.shared != widget.shared) {
      _mentionAlerts?.dispose();
      _mentionAlerts = widget.shared == null
          ? null
          : MentionRecipientController(shared: widget.shared!);
      if (_mentionAlerts != null) {
        unawaited(_mentionAlerts!.refreshSummary().catchError((Object _) {}));
      }
    }
    if (oldWidget.space?.scopeKey != widget.space?.scopeKey) {
      _followStore?.dispose();
      _followStore = _buildFollowStore();
      _spaceStore = null;
      _spaceDetailOpen = false;
    }
  }

  @override
  void dispose() {
    _avatarObservation?.cancel();
    widget.heartbeat.removeListener(_onHeartbeatChanged);
    _groupEventsTimer?.cancel();
    unawaited(_groupEventsSub?.cancel());
    unawaited(_notificationEvents?.cancel());
    unawaited(_notificationClicks?.cancel());
    _notifications?.validateNotice = null;
    unawaited(_groupEventsSocket?.close());
    _groupEventsSub = null;
    _groupEventsSocket = null;
    _mentionAlerts?.dispose();
    _presence?.dispose();
    _followStore?.dispose();
    _onlineFilter.dispose();
    _groupsRefresh.dispose();
    _pendingNoticeCount?.dispose();
    unawaited(_setDesktopBadge(0));
    _foldController.dispose();
    super.dispose();
  }

  void _bumpGroupsRefresh() {
    if (mounted) {
      _groupsRefresh.value += 1;
    }
  }

  void _startPendingNoticeCount() {
    _pendingNoticeCount?.dispose();
    unawaited(_setDesktopBadge(0));
    final GroupService? groups = widget.groups;
    _pendingNoticeCount = groups == null ? null : PendingNoticeCount(groups);
    _pendingNoticeCount?.addListener(() {
      unawaited(_setDesktopBadge(_pendingNoticeCount?.value ?? 0));
    });
    unawaited(_pendingNoticeCount?.retry());
  }

  Future<void> _setDesktopBadge(int count) async {
    if (defaultTargetPlatform != TargetPlatform.windows &&
        defaultTargetPlatform != TargetPlatform.macOS) {
      return;
    }
    try {
      await _desktopBadge.invokeMethod<void>('setCount', count);
    } on MissingPluginException {
      // The in-app count also works without a registered desktop runner.
    } on PlatformException catch (error) {
      debugPrint('Desktop notification badge update failed: ${error.code}');
    }
  }

  Future<void> _applySharedEvent(
    SharedConversationService shared,
    AuthIdentity identity,
    ServerEvent event,
  ) async {
    final ServerEventDisposition disposition = await shared.applyServerEvent(
      identity.account,
      event,
    );
    if (!_eventSessionIsCurrent(shared, identity)) {
      return;
    }
    if (event.type == 'federation.message_available') {
      if (event.isDirectMessage ||
          disposition == ServerEventDisposition.groupCurrentMessage) {
        shared.durableChat?.publishChatChange(event);
        _bumpGroupsRefresh();
      }
    }
    if (event.resource != null) {
      if (event.type == 'media.revoked') {
        final media = MediaResourceRef.fromJson(event.resource);
        await shared.durableChat?.invalidateMessageMedia(
          identity,
          media.conversation,
          media.messageId,
        );
      }
      shared.durableChat?.publishChatChange(event);
      if (event.type.startsWith('profile.')) _bumpGroupsRefresh();
    }
    switch (disposition) {
      case ServerEventDisposition.notificationAvailable:
      case ServerEventDisposition.notificationChanged:
        // The shared service invalidates the application notice snapshot.
        if (widget.groups != shared.durableChat?.groups) {
          widget.groups?.applyNoticeEvent(event);
        }
      case ServerEventDisposition.groupAccessGranted:
      case ServerEventDisposition.groupAccessRevoked:
      case ServerEventDisposition.groupCurrentMessage:
        _bumpGroupsRefresh();
        if (_mentionAlerts != null) {
          unawaited(_mentionAlerts!.refreshSummary().catchError((Object _) {}));
        }
      case ServerEventDisposition.directMessage:
        if (_mentionAlerts != null) {
          unawaited(_mentionAlerts!.refreshSummary().catchError((Object _) {}));
        }
      case ServerEventDisposition.staleGroupMessage:
      case ServerEventDisposition.revokedGroupMessage:
      case ServerEventDisposition.staleAccessEvent:
        break;
    }
  }

  bool _eventSessionIsCurrent(
    SharedConversationService shared,
    AuthIdentity identity,
  ) => mounted && widget.shared == shared && shared.session.isCurrent(identity);

  Future<void> _ensureGroupEventSocket() async {
    if (_notifications != null) return;
    final SharedConversationService? shared = widget.shared;
    final AuthIdentity? identity = shared?.session.identity;
    if (shared == null ||
        identity == null ||
        _groupSocketConnecting ||
        _groupEventsSocket != null ||
        !mounted) {
      return;
    }
    _groupSocketConnecting = true;
    try {
      final WebSocket socket = await shared.api.connectAllEvents(
        identity.token,
        includeGroups: true,
        includeNoticeChanges: true,
        includeFederation: shared.api.application,
      );
      if (!_eventSessionIsCurrent(shared, identity)) {
        await socket.close();
        return;
      }
      _groupEventsSocket = socket;
      _groupEventsSub = socket.listen(
        (dynamic raw) {
          if (!_eventSessionIsCurrent(shared, identity)) {
            return;
          }
          if (raw is String) {
            try {
              final ServerEvent event = ServerEvent.fromJson(jsonDecode(raw));
              if (event.eventId <= _lastGroupEventId) {
                return;
              }
              if (event.isNoticeEvent ||
                  event.invalidatesMessageMedia ||
                  (event.isAccessChanged && event.active == false)) {
                unawaited(
                  _applySharedEvent(
                    shared,
                    identity,
                    event,
                  ).catchError((Object _) {}),
                );
              }
            } catch (_) {
              // Replay also handles unrecognized hint payloads.
            }
          }
          // Only HTTP replay advances the cursor. A hint may arrive first.
          unawaited(_pollGroupEvents());
        },
        onError: (_) {
          _groupEventsSub = null;
          _groupEventsSocket = null;
        },
        onDone: () {
          _groupEventsSub = null;
          _groupEventsSocket = null;
        },
        cancelOnError: true,
      );
    } catch (_) {
      // HTTP polling stays active when the hint socket is unavailable.
    } finally {
      _groupSocketConnecting = false;
    }
  }

  Future<void> _pollGroupEvents() async {
    if (_notifications != null) return;
    final SharedConversationService? shared = widget.shared;
    if (shared == null || _groupEventsInFlight) {
      return;
    }
    final AuthIdentity? identity = shared.session.identity;
    if (identity == null) {
      return;
    }
    _groupEventsInFlight = true;
    try {
      while (_eventSessionIsCurrent(shared, identity)) {
        final int after = _lastGroupEventId;
        final ServerEventPage page = await shared.api.events(
          token: identity.token,
          afterEventId: after,
          includeGroups: true,
          includeNoticeChanges: true,
          includeFederation: shared.api.application,
        );
        for (final ServerEvent event in page.items) {
          if (event.eventId > _lastGroupEventId) {
            if (!_eventSessionIsCurrent(shared, identity)) {
              return;
            }
            await _applySharedEvent(shared, identity, event);
            if (!_eventSessionIsCurrent(shared, identity)) {
              return;
            }
            _lastGroupEventId = event.eventId;
          }
        }
        if (!_eventSessionIsCurrent(shared, identity)) {
          return;
        }
        if (page.nextEventId > _lastGroupEventId) {
          _lastGroupEventId = page.nextEventId;
        }
        if (!page.hasMore || _lastGroupEventId <= after) {
          break;
        }
      }
    } catch (_) {
      // Background event polling is best effort and resumes on next tick.
    } finally {
      _groupEventsInFlight = false;
    }
  }

  SpaceFollowStore? _buildFollowStore() {
    final SpaceGateway? space = widget.space;
    if (space == null) {
      return null;
    }
    return SpaceFollowStore(gateway: space, viewerAccount: space.account);
  }

  void _onHeartbeatChanged() {
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  Future<void>? _profileRead;

  Future<void> _load() {
    final profile = widget.profile;
    final account = widget.user.account;
    return _profileRead ??= _readProfile(profile, account).whenComplete(() {
      if (mounted &&
          widget.profile == profile &&
          widget.user.account == account) {
        _profileRead = null;
      }
    });
  }

  Future<void> _readProfile(ProfileGateway gateway, String account) async {
    bool current() =>
        mounted && widget.profile == gateway && widget.user.account == account;
    setState(() {
      _loading = _profile == null;
      _error = null;
    });
    try {
      final Profile profile = await gateway.loadProfile();
      if (!current()) return;
      setState(() {
        _profile = profile;
        _loading = false;
      });
      _avatarObservation?.cancel();
      final observation = gateway.watchAvatar(
        thumb: true,
        changed: (bytes) {
          if (current() && !identical(_avatar, bytes)) {
            setState(() => _avatar = bytes);
          }
        },
      );
      _avatarObservation = observation;
      unawaited(
        observation.settled.catchError((Object failure) {
          if (current() &&
              identical(_avatarObservation, observation) &&
              failure is AuthFailure &&
              failure.status == 401) {
            widget.onSessionExpired();
          }
        }),
      );
    } on AuthFailure catch (failure) {
      if (!current()) {
        return;
      }
      if (failure.status == 401) {
        setState(() => _loading = false);
        widget.onSessionExpired();
        return;
      }
      setState(() {
        _loading = false;
        _error = failure.message;
      });
    } catch (_) {
      if (!current()) {
        return;
      }
      setState(() {
        _loading = false;
        _error = '资料加载失败，请稍后重试';
      });
    }
  }

  Future<void> _openProfile() async {
    final ProfilePanelResult? result = await openProfilePanel(
      context,
      gateway: widget.profile,
      user: widget.user,
      initialProfile: _profile,
      initialAvatar: _avatar,
      onLogout: widget.auth.logout,
    );
    if (!mounted) {
      return;
    }
    if (result?.signedOut ?? false) {
      widget.onSignedOut(result!.logout);
      return;
    }
    if (result?.openSettings ?? false) {
      await _openSettings();
      if (!mounted) {
        return;
      }
    }
    final String? homeAccount = result?.openHomeAccount;
    if (homeAccount != null) {
      await _openAuthorHome(homeAccount);
      if (!mounted) {
        return;
      }
    }
    // A barrier dismissal also returns null; reload anyway so edits made just
    // before closing can never leave the home surface stale.
    await _load();
  }

  /// Opens the shared author home page through the same page the Space surface
  /// uses. The production adapter uses the existing author-scoped Space page
  /// and the existing authorized Profile entry; no second transport is added.
  Future<void> _openAuthorHome(String account) async {
    final SpaceGateway? space = widget.space;
    if (space == null) {
      return;
    }
    final Profile? me = _profile;
    final SpaceProfileIdentity? identity = me != null && me.account == account
        ? SpaceProfileIdentity(
            account: me.account,
            username: me.username,
            signature: me.signature,
            avatarUrl: me.avatarUrl,
          )
        : null;
    final SpaceFollowStore? follows = _followStore;
    if (follows == null) {
      return;
    }
    _spaceStore ??= SpaceLocalStore.shared(scopeKey: space.scopeKey);
    await openSpaceProfile(
      context,
      gateway: SpaceProfileAdapter(space: space, profile: widget.profile),
      space: space,
      followStore: follows,
      userId: account,
      viewerAccount: space.account,
      images: SpaceImageLoader(space),
      displayOffsetMinutes: DateTime.now().timeZoneOffset.inMinutes.clamp(
        -840,
        840,
      ),
      initialIdentity: identity,
      profile: widget.profile,
      localStore: _spaceStore,
      detailNavigation: _detailNavigation,
    );
  }

  Future<void> _openSettings() async {
    final notifications = _notifications;
    final UpdateScopeData? updates = UpdateScope.maybeOf(context);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) {
          Widget updatePage() =>
              updates?.buildSettingsPage() ??
              const UpdateSettingsHost.unsupported();
          if (notifications == null) return updatePage();
          return Scaffold(
            appBar: AppBar(title: const Text('设置')),
            body: SafeArea(
              child: ListView(
                children: [
                  ListTile(
                    leading: const Icon(Icons.notifications_outlined),
                    title: const Text('通知设置'),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            OsNotificationSettingsPage(runtime: notifications),
                      ),
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.system_update_outlined),
                    title: const Text('软件更新'),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(builder: (_) => updatePage()),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// Opens [user]'s conversation and records the entry as a view fact.
  ///
  /// The recording starts before the route is pushed so navigation never waits
  /// on a long history, but it is awaited when the conversation closes: the
  /// list refresh then reads confirmed display facts instead of racing them.
  /// It is display bookkeeping only — not a consumption ACK and not an
  /// outbound read receipt.
  Future<void> _openChat(ChatUser user) async {
    final ChatService? chat = widget.chat;
    if (chat == null) {
      return;
    }
    final ChatUser? contact = await chat.resolveDirectoryContact(user);
    if (!mounted || contact == null) return;
    final Future<void> viewed = contact.conversation != null
        ? Future<void>.value()
        : chat
              .markConversationViewed(
                user.account,
                throughPosition: chat.observedConversationPosition(
                  user.account,
                ),
              )
              .then<void>((int _) {})
              // A failed view record must not block opening or later refreshes; the
              // next refresh retries the derivation from the same server facts.
              .catchError((Object _) {});
    // Selection is stored by account, not row index: after a reorder or a
    // refresh the note still marks this contact. The wide shell reuses the
    // field it passes to UsersListView when it opens the right-hand pane.
    if (mounted &&
        (_selectedAccount != contact.identityKey ||
            _selectedConversationId != null)) {
      setState(() {
        _selectedAccount = contact.identityKey;
        _selectedConversationId = null;
      });
    }
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => ChatPage(
          peer: contact,
          onGroupsChanged: _bumpGroupsRefresh,
          chat: chat,
          profile: widget.profile,
          shared: widget.shared,
          alerts: _mentionAlerts,
          presence: _presence,
        ),
      ),
    );
    await viewed;
  }

  Future<void> _openGroup(GroupConversationItem group) async {
    final ChatService? chat = widget.chat;
    if (chat == null) {
      return;
    }
    if (mounted && _selectedConversationId != group.conversation.id) {
      setState(() {
        _selectedConversationId = group.conversation.id;
        _selectedAccount = null;
      });
    }
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => ChatPage(
          group: group,
          chat: chat,
          profile: widget.profile,
          shared: widget.shared,
          groups: widget.groups,
          alerts: _mentionAlerts,
          onOpenDirectChat: _openChat,
          onGroupsChanged: _bumpGroupsRefresh,
          onGroupRevoked: (_) => _bumpGroupsRefresh(),
        ),
      ),
    );
    _bumpGroupsRefresh();
  }

  Future<void> _handleCreateGroup() async {
    if (widget.onCreateGroup != null) {
      widget.onCreateGroup!.call();
      return;
    }
    final GroupService? groups = widget.groups;
    final ChatService? chat = widget.chat;
    if (groups == null || chat == null) {
      return;
    }
    final GroupProfile? created = await openCreateGroupFlow(
      context,
      chat: chat,
      groups: groups,
      profile: widget.profile,
      avatarPicker: widget.avatarPicker,
      onSessionExpired: widget.onSessionExpired,
    );
    if (created == null || !mounted) {
      return;
    }
    _bumpGroupsRefresh();
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('已创建群聊 ${created.name}（群号 ${created.groupNumber}）'),
        ),
      );
  }

  Future<void> _handleFindGroup() async {
    if (widget.onFindGroup != null) {
      widget.onFindGroup!.call();
      return;
    }
    final GroupService? groups = widget.groups;
    if (groups == null) {
      return;
    }
    await openFindGroupDialog(
      context,
      groups: groups,
      chat: widget.chat,
      profile: widget.profile,
      onOpenDirectChat: _openChat,
      onGroupsChanged: _bumpGroupsRefresh,
      onSessionExpired: widget.onSessionExpired,
    );
  }

  Future<void> _handleFindUser() async {
    if (widget.onFindUser != null) {
      widget.onFindUser!.call();
      return;
    }
    final ChatService? chat = widget.chat;
    if (chat == null) {
      return;
    }
    await openFindUserDialog(
      context,
      chat: chat,
      profile: widget.profile,
      onOpenDirectChat: _openChat,
      onSessionExpired: widget.onSessionExpired,
    );
    if (mounted) {
      _bumpGroupsRefresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    return _appScaffold(context, widget.space);
  }

  /// The header entry that replaces the BB badge on narrow layouts.
  ///
  /// A phone opens Profile as a full-screen route, so the avatar is a Hero that
  /// flies to the cover edge; desktop/folded keep the dialog and stay plain.
  Widget _headerAvatar() {
    final Widget avatar = ProfileAvatar(
      key: HomeView.avatarEntryKey,
      bytes: _avatar,
      size: 44,
      loading: _loading && _avatar == null,
      onTap: _openProfile,
      semanticLabel: '打开个人资料',
    );
    if (MediaQuery.sizeOf(context).width >= 600 ||
        AppMotion.isReduced(context)) {
      // Removing the source Hero also clears any placeholder left by a
      // regular entrance followed by a reduced-motion return.
      return avatar;
    }
    return Hero(
      tag: ProfilePanel.avatarHeroTag,
      flightShuttleBuilder: ProfilePanel.avatarFlightShuttle,
      child: avatar,
    );
  }

  Widget _chatScaffold(
    BuildContext context, {
    required bool showHeaderAvatar,
    bool visible = true,
    double? displayWidth,
  }) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final ChatService? chat = widget.chat;
        if (chat != null &&
            ChatWorkspace.usesSplit(
              context,
              constraints.maxWidth,
              displayWidth: displayWidth,
            )) {
          return _splitChatScaffold(
            context,
            chat,
            showHeaderAvatar: showHeaderAvatar,
            visible: visible,
            displayWidth: displayWidth,
          );
        }
        return _singleChatScaffold(
          context,
          showHeaderAvatar: showHeaderAvatar,
          visible: visible,
        );
      },
    );
  }

  /// Desktop / unfolded foldable: the same conversation list and the same
  /// chat page mounted side by side. Only selection and layout live here.
  Widget _splitChatScaffold(
    BuildContext context,
    ChatService chat, {
    required bool showHeaderAvatar,
    bool visible = true,
    double? displayWidth,
  }) {
    final bool reconnecting =
        widget.heartbeat.phase == HeartbeatPhase.reconnecting;
    final MediaQueryData media = MediaQuery.of(context);
    final EdgeInsets padding = media.padding;
    return Scaffold(
      backgroundColor: AppColors.paper,
      // SafeArea moves the workspace again after the rail translation.
      body: MediaQuery(
        data: media.copyWith(
          displayFeatures: translateDisplayFeatures(
            media.displayFeatures,
            Offset(-padding.left, -padding.top),
          ),
        ),
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (visible)
                if (_notifications case final runtime?)
                  AndroidNotificationGuidance(runtime: runtime),
              reconnecting
                  ? const _ReconnectBanner(key: HomeView.reconnectingBannerKey)
                  : const SizedBox.shrink(),
              Expanded(
                child: ChatWorkspace(
                  chat: chat,
                  profile: widget.profile,
                  shared: widget.shared,
                  groups: widget.groups,
                  alerts: _mentionAlerts,
                  refreshTrigger: _groupsRefresh,
                  onGroupsChanged: _bumpGroupsRefresh,
                  presence: _presence,
                  onlineFilter: _onlineFilter,
                  onSessionExpired: widget.onSessionExpired,
                  // The shell can cover this whole surface with Space; then the
                  // reader cannot see arrivals and the panes must not confirm
                  // display facts.
                  visible: visible,
                  foldController: _foldController,
                  // The unfolded breakpoint is a device width; this shell keeps
                  // 92 px for its rail, so an 800 px foldable must still split.
                  displayWidth: displayWidth,
                  listHeader: _chatHeader(
                    context,
                    showHeaderAvatar: showHeaderAvatar,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The account toolbar shared by the phone list and the split list pane.
  Widget _chatHeader(BuildContext context, {required bool showHeaderAvatar}) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.lg,
            AppSpacing.sm,
            AppSpacing.lg,
            AppSpacing.xs,
          ),
          child: _BrandRow(
            account: widget.user.account,
            avatarEntry: showHeaderAvatar ? _headerAvatar() : null,
            trailing: AppTooltipGroup(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (widget.onFindUser != null || widget.groups != null)
                    AppTooltip(
                      message: '找用户',
                      child: IconButton(
                        key: HomeView.findUserKey,
                        icon: const Icon(Icons.search_rounded),
                        onPressed: () => unawaited(_handleFindUser()),
                      ),
                    ),
                  AppTooltip(
                    message: '添加',
                    child: AppMenuButton(
                      key: HomeView.groupMenuKey,
                      icon: Icons.add_rounded,
                      actions: [
                        (
                          label: '创建群',
                          onPressed:
                              widget.onCreateGroup != null ||
                                  (widget.groups != null && widget.chat != null)
                              ? () => unawaited(_handleCreateGroup())
                              : null,
                        ),
                        (
                          label: '申请加入群',
                          onPressed:
                              widget.onFindGroup != null ||
                                  widget.groups != null
                              ? () => unawaited(_handleFindGroup())
                              : null,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _singleChatScaffold(
    BuildContext context, {
    required bool showHeaderAvatar,
    required bool visible,
  }) {
    final TextTheme text = Theme.of(context).textTheme;
    final bool reconnecting =
        widget.heartbeat.phase == HeartbeatPhase.reconnecting;
    final String nickname = _profile?.username ?? widget.user.username;

    return Scaffold(
      backgroundColor: AppColors.paper,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (visible)
              if (_notifications case final runtime?)
                AndroidNotificationGuidance(runtime: runtime),
            reconnecting
                ? const _ReconnectBanner(key: HomeView.reconnectingBannerKey)
                : const SizedBox.shrink(),
            if (widget.chat != null)
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _chatHeader(context, showHeaderAvatar: showHeaderAvatar),
                    Expanded(
                      child: UsersListView(
                        chat: widget.chat!,
                        active: visible,
                        profile: widget.profile,
                        shared: widget.shared,
                        groups: widget.groups,
                        alerts: _mentionAlerts,
                        refreshTrigger: _groupsRefresh,
                        presence: _presence,
                        onlineFilter: _onlineFilter,
                        selectedAccount: _selectedAccount,
                        selectedConversationId: _selectedConversationId,
                        onOpenChat: _openChat,
                        onOpenGroup: _openGroup,
                        onRefreshGroups: _bumpGroupsRefresh,
                        onSessionExpired: widget.onSessionExpired,
                      ),
                    ),
                  ],
                ),
              )
            else
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.lg,
                    AppSpacing.xl,
                    AppSpacing.lg,
                    120,
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          _BrandRow(
                            account: widget.user.account,
                            avatarEntry: showHeaderAvatar
                                ? _headerAvatar()
                                : null,
                          ),
                          const SizedBox(height: AppSpacing.xl),
                          Text(
                            '你好，$nickname',
                            key: HomeView.greetingKey,
                            style: text.headlineMedium?.copyWith(
                              fontSize: 30,
                              letterSpacing: -0.6,
                            ),
                          ),
                          const SizedBox(height: AppSpacing.sm),
                          Text(
                            (_profile?.signature?.isNotEmpty ?? false)
                                ? _profile!.signature!
                                : '还没有签名。点左上角头像，写下第一句自我介绍。',
                            key: HomeView.signatureKey,
                            style: text.bodyLarge?.copyWith(
                              color: (_profile?.signature?.isNotEmpty ?? false)
                                  ? AppColors.ink
                                  : AppColors.inkMuted,
                              fontStyle:
                                  (_profile?.signature?.isNotEmpty ?? false)
                                  ? null
                                  : FontStyle.italic,
                            ),
                          ),
                          const SizedBox(height: AppSpacing.xxl),
                          const _ComingSoonCard(),
                          if (_error != null) ...<Widget>[
                            const SizedBox(height: AppSpacing.lg),
                            Text(
                              _error!,
                              key: HomeView.errorKey,
                              style: text.bodySmall?.copyWith(
                                color: AppColors.danger,
                              ),
                            ),
                            const SizedBox(height: AppSpacing.sm),
                            TextButton(
                              onPressed: _load,
                              child: const Text('重新加载资料'),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Signed-in shell. Chat keeps its existing surface;
  /// Space is a sibling tab, so switching never rebuilds either state tree.
  ///
  /// The rail is painted beneath the page stack and the stack sits at the
  /// rail's right edge. A full-screen chat has to reach physical screen x = 0,
  /// so the fold transition slides the rail out from under the pages instead
  /// of leaving 92 px reserved; both share one controller so they never drift.
  Widget _appScaffold(BuildContext context, SpaceGateway? space) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool compact = constraints.maxWidth < 720;
        final bool hasSplitFeature =
            ChatWorkspace.splitFeatureOf(context) != null;
        final bool desktopSidebar =
            constraints.maxWidth >=
                ChatWorkspace.splitMinWidth + HomeRailFrame.expandedWidth &&
            !hasSplitFeature;
        final bool foldCapable =
            !compact &&
            hasSplitFeature &&
            // Device width, not the pane width: the 92 px rail must not push
            // an 800 px unfolded screen below the 720 px split breakpoint.
            constraints.maxWidth >= ChatWorkspace.foldedSplitMinWidth;
        return AnimatedBuilder(
          animation: _foldController,
          builder: (BuildContext context, Widget? child) {
            if (!foldCapable && _foldController.value != 0) {
              // The divider went away (resize/rotation): never leave the rail
              // hidden by a transition that can no longer be reversed.
              _scheduleFoldReset();
            }
            final double foldProgress = AppMotion.isReduced(context)
                ? (_foldController.status.isForwardOrCompleted ? 1.0 : 0.0)
                : _foldController.value;
            final double cover = compact || _section != 0 || !foldCapable
                ? 0.0
                : foldProgress;
            final bool spaceDetail = _section == 1 && _spaceDetailOpen;
            final double defaultRailWidth = desktopSidebar
                ? (_railCollapsed
                      ? HomeRailFrame.collapsedWidth
                      : HomeRailFrame.expandedWidth)
                : HomeView.railWidth;
            final double railWidth = spaceDetail
                ? HomeRailFrame.spaceDetailWidth
                : defaultRailWidth;
            final bool collapsible = desktopSidebar && !spaceDetail;
            final Widget pages = Builder(
              builder: (BuildContext context) => IndexedStack(
                index: _section,
                children: <Widget>[
                  // Wide layouts have the rail, which already carries the
                  // profile entry; only narrow layouts put the avatar in the
                  // message header.
                  _chatScaffold(
                    context,
                    showHeaderAvatar: compact,
                    visible: _section == 0,
                    displayWidth: constraints.maxWidth,
                  ),
                  space == null
                      ? const Scaffold(
                          body: SafeArea(
                            child: Center(child: Text('BB空间暂不可用')),
                          ),
                        )
                      : _spacePage(
                          space,
                          active: _section == 1,
                          sourceLeadingInset: compact
                              ? 0
                              : math.max(0, defaultRailWidth - railWidth),
                        ),
                  widget.notificationBuilder?.call(context, _section == 2) ??
                      (widget.groups != null
                          ? NotificationCenterHost(
                              groups: widget.groups!,
                              chat: widget.chat,
                              profile: widget.profile,
                              active: _section == 2,
                              onOpenDirectChat: _openChat,
                              onGroupsChanged: _bumpGroupsRefresh,
                              onSessionExpired: widget.onSessionExpired,
                            )
                          : const NotificationCenter(available: false)),
                ],
              ),
            );
            final PendingNoticeCount? count = _pendingNoticeCount;

            Widget frame(double? expansion, Widget pages, int pendingCount) =>
                HomeRailFrame(
                  width: compact
                      ? 0
                      : expansion == null
                      ? railWidth
                      : HomeRailFrame.collapsedWidth +
                            (HomeRailFrame.expandedWidth -
                                    HomeRailFrame.collapsedWidth) *
                                expansion,
                  cover: cover,
                  media: MediaQuery.of(context),
                  expansion: expansion,
                  collapsed: _railCollapsed,
                  onToggle: collapsible ? _toggleRail : null,
                  items: HomeNavItem.primary(pendingCount),
                  selectedIndex: _section,
                  onSelected: _selectSection,
                  footer: _railFooter(),
                  child: pages,
                );

            final Widget scaffold = Scaffold(
              backgroundColor: AppColors.paper,
              body: TweenAnimationBuilder<double>(
                tween: Tween(end: _railCollapsed ? 0.0 : 1.0),
                curve: AppMotion.out,
                duration: collapsible
                    ? AppMotion.duration(context, AppMotion.routeEnter)
                    : AppMotion.instant,
                child: pages,
                builder: (context, value, child) {
                  final double? expansion = collapsible
                      ? (AppMotion.isReduced(context)
                            ? (_railCollapsed ? 0 : 1)
                            : value)
                      : null;
                  return count == null
                      ? frame(expansion, child!, 0)
                      : ValueListenableBuilder<int?>(
                          valueListenable: count,
                          child: child,
                          builder: (context, pendingCount, pages) => frame(
                            expansion,
                            pages!,
                            desktopSidebar ? pendingCount ?? 0 : 0,
                          ),
                        );
                },
              ),
              bottomNavigationBar: compact ? _bottomNav() : null,
            );
            return CallbackShortcuts(
              bindings: collapsible
                  ? {
                      const SingleActivator(
                        LogicalKeyboardKey.keyB,
                        control: true,
                        includeRepeats: false,
                      ): _toggleRail,
                      const SingleActivator(
                        LogicalKeyboardKey.keyB,
                        meta: true,
                        includeRepeats: false,
                      ): _toggleRail,
                    }
                  : const {},
              child: Focus(
                autofocus: true,
                skipTraversal: true,
                child: scaffold,
              ),
            );
          },
        );
      },
    );
  }

  Widget _bottomNav() {
    Widget buildBar(int? pendingCount) => HomeBottomNavBar(
      key: HomeView.bottomNavKey,
      items: HomeNavItem.primary(pendingCount ?? 0),
      selectedIndex: _section,
      onSelected: _selectSection,
    );

    final PendingNoticeCount? count = _pendingNoticeCount;
    return count == null
        ? buildBar(null)
        : ValueListenableBuilder<int?>(
            valueListenable: count,
            builder: (context, value, child) => buildBar(value),
          );
  }

  void _scheduleFoldReset() {
    if (_foldResetScheduled) {
      return;
    }
    _foldResetScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _foldResetScheduled = false;
      if (mounted && _foldController.value != 0) {
        _foldController.value = 0;
      }
    });
  }

  void _selectSection(int index) {
    if (_section == index) {
      return;
    }
    setState(() {
      _section = index;
      _spaceDetailOpen = false;
    });
  }

  void _onSpaceDetailVisibilityChanged(bool open) {
    if (_section == 1 && _spaceDetailOpen != open) {
      setState(() => _spaceDetailOpen = open);
    }
  }

  Widget _spacePage(
    SpaceGateway space, {
    required bool active,
    required double sourceLeadingInset,
  }) {
    return SafeArea(
      child: SpacePage(
        key: ValueKey<String>('space-${space.scopeKey}'),
        gateway: space,
        store: _spaceStore ??= SpaceLocalStore.shared(scopeKey: space.scopeKey),
        followStore: _followStore!,
        active: active,
        sourceLeadingInset: sourceLeadingInset,
        onDetailVisibilityChanged: _onSpaceDetailVisibilityChanged,
        notificationTarget: _spaceNotificationTarget,
        localNotificationTarget:
            _validatedSpaceTarget?.notificationId ==
                _spaceNotificationTarget?.targetId
            ? _validatedSpaceTarget
            : null,
        detailNavigation: _detailNavigation,
        profile: widget.profile,
        onSessionExpired: widget.onSessionExpired,
      ),
    );
  }

  HomeNavigationActions get _detailNavigation =>
      (select: _selectSectionFromDetail, footer: _railFooter);

  void _selectSectionFromDetail(int index) {
    if (!mounted) {
      return;
    }
    final ModalRoute<Object?>? shell = ModalRoute.of(context);
    if (shell != null) {
      Navigator.of(context).popUntil((Route<dynamic> route) => route == shell);
    }
    _selectSection(index);
  }

  Widget _railFooter() => KeyedSubtree(
    key: widget.space == null ? HomeView.avatarEntryKey : null,
    child: ProfileAvatar(
      key: HomeView.railAvatarKey,
      bytes: _avatar,
      size: 48,
      loading: _loading && _avatar == null,
      onTap: _openProfile,
      semanticLabel: '打开个人资料',
    ),
  );
}

class _ReconnectBanner extends StatelessWidget {
  const _ReconnectBanner({super.key});

  @override
  Widget build(BuildContext context) =>
      const AppStatusBanner.offline(message: '连接已断开，正在重连');
}

class _BrandRow extends StatelessWidget {
  const _BrandRow({required this.account, this.avatarEntry, this.trailing});

  final String account;

  /// When present, the signed-in avatar replaces the BB badge on the same row
  /// as the account, above the "消息" title.
  final Widget? avatarEntry;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Row(
      children: <Widget>[
        avatarEntry ??
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm + 2,
                vertical: AppSpacing.xs,
              ),
              decoration: BoxDecoration(
                color: AppColors.accentSoft,
                borderRadius: BorderRadius.circular(AppRadius.brand),
              ),
              child: Text(
                'BB',
                style: text.labelLarge?.copyWith(
                  color: AppColors.accentDeep,
                  letterSpacing: 1.6,
                ),
              ),
            ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Text(
            account,
            textAlign: TextAlign.right,
            style: text.bodySmall?.copyWith(letterSpacing: 1),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

class _ComingSoonCard extends StatelessWidget {
  const _ComingSoonCard();

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.lg),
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
                Icons.auto_awesome_outlined,
                size: 20,
                color: AppColors.accent,
              ),
              const SizedBox(width: AppSpacing.sm),
              Text('下一步', style: text.titleMedium),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            'Profile 已接入真实服务端。Chat 与 Space 会在这里展开；'
            'AI Actor 会作为普通联系人出现，不会把底层会话直接暴露成消息。',
            style: text.bodyLarge,
          ),
        ],
      ),
    );
  }
}
