import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:video_player/video_player.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/send_capability.dart';
import '../../models/chat_media.dart';
import '../../models/chat_models.dart';
import '../../models/group_models.dart';
import '../../models/mention_models.dart';
import '../../services/client_identity.dart';
import '../../services/auth_session.dart';
import '../../services/http_transport.dart';
import '../../services/chat_api_client.dart' show ServerEvent;
import '../../services/chat_query.dart';
import '../../services/chat_service.dart';
import '../../services/avatar_reads.dart';
import '../../services/conversation_access.dart';
import '../../services/group_mention_controller.dart';
import '../../services/group_service.dart';
import '../../services/media_stream_proxy.dart';
import '../../services/presence_directory.dart';
import '../../services/private_cache_scope.dart';
import '../../services/profile_service.dart';
import '../profile/group_profile_host.dart';
import '../notifications/os_notification_settings.dart';
import '../../services/notification_runtime.dart';
import '../profile/profile_details.dart';
import '../widgets/app_status.dart';
import '../media/photo_transition.dart';
import 'chat_avatars.dart';
import 'chat_composer.dart';
import 'chat_format.dart';
import 'voice_call_view.dart';
import 'chat_header.dart';
import 'chat_recall_entry.dart';
import 'chat_reply_helpers.dart';
import 'chat_system_entry.dart';
import 'group_announcements.dart';
import 'clipboard_paste.dart';
import 'media_actions.dart';
import 'media_save.dart';
import 'media_viewer.dart';
import 'mention_widgets.dart';
import 'message_bubble.dart';
import 'pending_send.dart';

/// Shared direct or group chat view with ordered content, attachments, and
/// live group membership revocation handling.
class ChatPage extends StatefulWidget {
  const ChatPage({
    super.key,
    ChatUser? peer,
    this.group,
    required this.chat,
    required this.profile,
    this.shared,
    this.groups,
    this.alerts,
    this.presence,
    this.openExternalStream,
    this.onMessagesChanged,
    this.onOpenDirectChat,
    this.onGroupRevoked,
    this.onGroupsChanged,
    this.saveService,
    this.clipboard = const PlatformClipboardMediaReader(),
    this.coverExtractor = defaultVideoCoverExtractor,
    this.viewerInlineVideoSupported,
    this.embedded = false,
    this.desktopLayout = false,
    this.leading,
    this.active = true,
    this.confirmMissedCalls = true,
  }) : _peer = peer,
       assert(peer != null || group != null);

  final ChatUser? _peer;
  final bool confirmMissedCalls;

  /// Effective peer snapshot (synthesized cleanly from [group] when in group mode
  /// so callers inspecting `peer` keep compatibility).
  ChatUser get peer =>
      _peer ??
      ChatUser(
        account: group!.groupNumber,
        username: group!.displayName,
        avatarUrl: group!.avatarUrl,
        avatarVersion: group!.avatarVersion,
        presence: Presence.offline,
      );

  /// Active group conversation item when viewing a group chat.
  final GroupConversationItem? group;

  final ChatService chat;
  final SharedConversationService? shared;
  final GroupService? groups;

  /// Shared account-level unread `@` / reply alert coordinator.
  final MentionRecipientController? alerts;

  /// Navigates to a 1:1 direct chat when tapping a member in group profile.
  final Future<void> Function(ChatUser user)? onOpenDirectChat;

  /// Notified immediately when membership is revoked (leave/remove/dissolve).
  final ValueChanged<ConversationRef>? onGroupRevoked;

  /// Notified when group metadata/membership changes from profile actions.
  final VoidCallback? onGroupsChanged;

  /// Shared with the user list; null keeps the snapshot (tests and any surface
  /// that has no directory).
  final PresenceDirectory? presence;

  /// Avatar source shared with the Profile surfaces; the chat page never draws
  /// its own initials.
  final ProfileGateway profile;

  /// Injected by tests; production builds the platform save service lazily.
  final MediaSaveService? saveService;

  /// Clipboard/images seam for tests that exercise the real composer.
  final ClipboardMediaReader clipboard;

  /// Product default is the real ffmpeg/platform extractor; the seam lets
  /// widget tests exercise the partial-success window with a synthetic cover.
  final VideoCoverExtractorFn coverExtractor;

  /// Test seam: force the viewer's external-player path on unsupported hosts.
  final bool? viewerInlineVideoSupported;

  /// Test seam for the desktop streaming hand-off. Production uses the
  /// platform opener on the authenticated loopback stream URL.
  final Future<void> Function(Uri uri)? openExternalStream;

  /// Test/inspection seam: emitted after every ordered merge.
  final void Function(List<ChatMessage> messages)? onMessagesChanged;

  /// Embedded in the split (desktop / unfolded foldable) right pane instead of
  /// being pushed as its own route. The conversation header and the composer
  /// are the same widgets; only the back affordance is dropped.
  final bool embedded;

  /// Reading layout for the flat desktop split pane.
  final bool desktopLayout;

  /// Optional leading control for an embedded pane (the foldable toggle when
  /// the chat is full screen). It occupies the AppBar slot instead of floating
  /// over a message.
  final Widget? leading;

  /// Whether this conversation pane is the one the reader can actually see.
  ///
  /// The split surface keeps opened conversations mounted so drafts, carets
  /// and scroll positions survive a switch. A hidden page may still poll for
  /// data, but it must not report those arrivals as displayed: the account
  /// unread is only cleared when this conversation becomes active again.
  final bool active;

  static const Key listKey = Key('chat-message-list');
  static const Key errorKey = Key('chat-error');
  static const Key emptyKey = Key('chat-empty');
  static const Key refreshKey = ChatHeader.refreshKey;
  static const Key newMessagesKey = Key('chat-new-messages');
  static const Key groupTimeKey = Key('chat-group-time');
  static const Key headerNameKey = ChatHeader.headerNameKey;
  static const Key headerStatusKey = ChatHeader.headerStatusKey;
  static const Key headerProfileKey = ChatHeader.headerProfileKey;
  static const Key headerGroupCountKey = ChatHeader.headerGroupCountKey;

  /// Header metrics taken from the annotated reference: a 48 px avatar with
  /// the name over the live presence, inside a 72 px tall bar.
  static const double headerHeight = ChatHeader.headerHeight;
  static const double headerAvatarSize = ChatHeader.headerAvatarSize;
  static const Key keyboardBodyKey = Key('chat-keyboard-body');
  static const Key sendDisabledReasonKey = Key('chat-send-disabled-reason');
  static const Key mediaTransitionKey = Key('chat-media-transition');
  static const Key alertJumpKey = FloatingAlertJumpButton.buttonKey;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> with WidgetsBindingObserver {
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _listViewportKey = GlobalKey();
  final GlobalKey _timelineSliverKey = GlobalKey();
  final Map<String, GlobalKey> _rowKeys = <String, GlobalKey>{};
  final List<ChatMessage> _messages = <ChatMessage>[];
  final _recallStamps = <String, ({ChatRecallInfo info, bool pending})>{};
  final _recallEvents = <int>{};
  final _recallVersion = <String, int>{};
  final _recalling = <String>{};
  final _reedit = <String, ({String text, DateTime deadline})>{};
  StreamSubscription<ServerEvent>? _chatChanges;
  Timer? _reeditExpiry;
  GroupAnnouncement? _latestAnnouncement;
  int _announcementLoadId = 0;
  // A checkpoint per inspected page boundary, without retaining its bubbles.
  final Map<int, _TimeLabelSeed> _timeLabelSeeds = <int, _TimeLabelSeed>{};
  final Set<String> _busyMedia = <String>{};
  final Set<String> _coldAttachments = <String>{};
  final List<MediaStreamHandle> _streamHandles = <MediaStreamHandle>[];
  final Map<String, Uint8List> _localPreviews = <String, Uint8List>{};
  final List<String> _localPreviewOrder = <String>[];
  String? _localPreviewAccount;
  final ChatComposerController _composerController = ChatComposerController();
  List<PendingSend> _pending = <PendingSend>[];
  final Map<String, String> _operationByMessage = <String, String>{};
  String? _composingReplyTargetId;
  String? _highlightedMessageId;
  MessageHighlightKind? _highlightedKind;
  Timer? _highlightTimer;
  Timer? _viewportAlertTimer;
  Timer? _quoteSuppressTimer;
  bool _jumpingToMessage = false;
  bool _suppressViewportAlerts = false;

  /// Immutable page-level keys for the media thumbnails, so the viewer route
  /// can capture the tapped tile and expand it from its real position.
  final Map<String, GlobalKey> _mediaOriginKeys = <String, GlobalKey>{};
  final _photoOrigins = <String, PhotoOrigin>{};

  /// New server messages that arrived while the reader was parked in history.
  /// They are announced by the pill instead of moving the list.
  int _unseenNew = 0;

  /// Last reported keyboard inset, used to re-pin the bottom only when the
  /// keyboard opens while the reader is already at the end.
  double _lastKeyboardInset = 0;

  /// True while a keyboard opening should keep the newest message pinned even
  /// as the viewport height changes across the inset animation.
  bool _pinBottomOnKeyboard = false;
  (Size, TextScaler)? _transcriptLayout;

  /// Display facts staged while this pane was hidden. They are sent only when
  /// [ChatPage.active] turns true and no covering route sits above this page,
  /// so a background poll cannot consume the other conversation's unread badge.
  final Map<String, ChatMessage> _pendingDisplayed = <String, ChatMessage>{};
  ModalRoute<dynamic>? _modalRoute;
  NotificationRuntime? _notifications;
  late AuthIdentity? _viewIdentity;
  bool _missedCallCheckScheduled = false;

  void _scheduleMissedCallView() {
    if (_missedCallCheckScheduled || widget._peer?.missedCallPosition == null) {
      return;
    }
    _missedCallCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _missedCallCheckScheduled = false;
      final identity = _viewIdentity;
      final peer = widget._peer;
      if (_canConfirmDisplayed &&
          widget.confirmMissedCalls &&
          identity != null &&
          widget.chat.session.isCurrent(identity) &&
          peer != null) {
        widget.chat.viewMissedCall(peer);
      }
    });
  }

  bool _routeCurrent = true;
  int _modalCovers = 0;

  /// Identities that were not on screen at the previous build. Only these get
  /// the entrance animation; history, scroll rebuilds and refresh do not.
  final Set<String> _animateIdentities = <String>{};

  /// Pending operation ids whose one entrance already played. Scrolling an
  /// unfinished bubble out and back in must not replay it.
  final Set<String> _pendingEntered = <String>{};

  /// Operations whose committed message is already in `_messages`. A local
  /// pending row with the same operation is hidden; other self messages are
  /// never hidden and render immediately.
  final Set<String> _committedOperations = <String>{};

  /// Failed operations the server authoritatively reported as not committed.
  /// Before that (pending/uncertain/error) the row is shown as unconfirmed.
  final Set<String> _confirmedFailedOperations = <String>{};

  /// Failed operations whose verification is not terminal yet. Used only to
  /// schedule another lookup on a later poll; it never hides messages.
  final Set<String> _unresolvedOperations = <String>{};

  /// Monotonic request ticket per operation; an older lookup completion cannot
  /// mutate a newer one.
  final Map<String, int> _lookupGeneration = <String, int>{};
  final Map<String, int> _lookupInFlight = <String, int>{};

  /// Invalidates callbacks captured for a previous peer on this widget.
  int _pageEpoch = 0;

  /// Owns the shared history-fetch gate. A peer switch abandons the old ticket
  /// so its finally cannot clear a newer request's _fetching flag.
  int _historyTicket = 0;
  int? _activeHistoryTicket;
  RequestCancellation? _historyCancellation;
  bool _historyLoaded = false;

  void _cancelHistory() {
    _historyCancellation?.cancel();
    _historyCancellation = null;
    _groupCountsCancellation?.cancel();
    _groupCountsCancellation = null;
    _groupCountsInFlight = false;
    _groupCountsLoading = false;
    _groupCountsTicket++;
    _activeHistoryTicket = null;
    _fetching = false;
    _loadingOlder = false;
  }

  void _resumeHistory() {
    if (!_canConfirmDisplayed) return;
    if (_historyLoaded) {
      unawaited(_pollNew());
    } else {
      unawaited(_loadInitial());
    }
  }

  static const int _maxLocalPreviewEntries = 8;
  static const int _maxLocalPreviewBytes = 24 * 1024 * 1024;
  bool _loading = true;
  String? _error;
  bool _revoked = false;
  SendCapability? _sendCapability;
  int _sendCapabilityGeneration = 0;
  String? _selfUserId;
  Map<String, String?> _mentionedUserIds = const <String, String?>{};

  SendCapability? get _effectiveSendCapability =>
      _sendCapability ?? widget.group?.sendCapability;
  bool get _canSend =>
      !_revoked &&
      (_effectiveSendCapability?.canSend ?? !widget.chat.api.application);

  bool _isMine(ChatMessage message) =>
      message.isMine(_selfAccount ?? '', selfUserId: _selfUserId);

  void _onSendFailure(AuthFailure failure) {
    final SendCapability? capability = failure.sendCapability;
    if (!mounted || capability == null) return;
    setState(() {
      _sendCapabilityGeneration += 1;
      _sendCapability = capability;
    });
  }

  int? _capturedEpoch;
  GroupProfile? _liveGroupProfile;
  GroupMemberCounts? _groupCounts;
  int _groupCountsTicket = 0;
  bool _groupCountsLoading = false;
  bool _groupCountsInFlight = false;
  int _mentionRosterTicket = 0;
  final Set<String> _mentionedAccounts = <String>{};
  Map<String, String> _duplicateMentionNames = const <String, String>{};
  static final RegExp _displayNameLineBreak = RegExp(
    r'\r\n|[\r\n\u000B\u000C\u001C-\u001E\u0085\u2028\u2029]',
  );
  StreamSubscription<GroupProfile>? _groupUpdatesSub;
  AvatarObservation? _groupAvatarObservation;
  Uint8List? _groupAvatarBytes;
  Timer? _pollTimer;
  MentionRecipientController? _ownedAlerts;
  late final ChatAvatarController _avatars;

  /// Highest contiguous server position whose page has been fetched.
  int _fetchedThrough = 0;

  /// True while older messages can be added to the displayed history.
  bool _hasOlder = false;
  bool _loadingOlder = false;

  /// One page per fetch. The server caps `limit` at 100.
  static const int _historyWindow = 100;

  /// Server upper bound for `before_position` (contract: le=9007199254740991).
  /// Used as the "newest page" ceiling: omitting both boundaries means "from
  /// the beginning", not "from the end".
  static const int _historyCeiling = 9007199254740991;

  /// Highest position currently rendered (may be a local send beyond the
  /// fetched window). It must never advance the fetch cursor by itself.
  int _displayedMax = 0;
  bool _fetching = false;

  /// Bumped when the user grabs the list; queued/settling programmatic scrolls
  /// from before that gesture are abandoned instead of fighting the drag.
  int _scrollEpoch = 0;

  /// Maximum reading-column width inside the full-width transcript viewport.
  /// It keeps the old 860px centred column (860 minus the list's 2x16 padding)
  /// while the scroll viewport itself stays as wide as the chat pane.
  static const double _readingColumnMaxWidth = 860 - AppSpacing.md * 2;
  static const double _desktopTranscriptInset = AppSpacing.md * 2;
  // The desktop reading rule reserves 38px + 8px for the avatar side.
  static const double _desktopAvatarAllowance = 46;

  bool get _isGroup => widget.group != null;

  String get _scopeId => _conversation?.id ?? widget._peer!.account;

  String get _displayName =>
      _liveGroupProfile?.name ??
      widget.group?.displayName ??
      widget._peer!.username;

  String get _groupAvatarUrl =>
      _liveGroupProfile?.avatarUrl ?? widget.group?.avatarUrl ?? '';

  String get _groupAvatarVersion =>
      _liveGroupProfile?.avatarVersion ?? widget.group?.avatarVersion ?? '';

  ConversationRef? get _conversation =>
      widget.group?.conversation ?? widget._peer?.conversation;

  ConversationRef? get _alertConversation => _alertConversationFor(widget);

  ConversationRef? _alertConversationFor(ChatPage page) {
    if (page.group != null) {
      return page.group!.conversation;
    }
    if (page._peer?.conversation case final ConversationRef address) {
      return address;
    }
    final String self = page.chat.selfAccount;
    final String peer = page._peer?.account ?? '';
    if (peer.isEmpty ||
        peer == self ||
        !isValidAccount(self) ||
        !isValidAccount(peer)) {
      return null;
    }
    return ConversationRef.direct(self, peer);
  }

  GlobalKey _rowKeyFor(String identity) =>
      _rowKeys.putIfAbsent(identity, () => GlobalKey());
  MentionRecipientController? get _effectiveAlerts =>
      widget.alerts ?? _ownedAlerts;

  ConversationAccessController? get _access => widget.shared?.access;

  String get _consumerSession => 'ui:${widget.chat.selfAccount}:$_scopeId';

  late final MediaSaveService _saveService =
      widget.saveService ?? MediaSaveService(chat: widget.chat);

  @override
  void initState() {
    super.initState();
    _viewIdentity = widget.chat.session.identity;
    WidgetsBinding.instance.addObserver(this);
    // Both sides are requested once when the conversation opens. The AppBar and
    // every bubble read this same controller, so scrolling cannot add requests.
    final Iterable<String> initialAccounts = <String>[widget.chat.selfAccount];
    _avatars = ChatAvatarController(
      profile: widget.profile,
      accounts: initialAccounts,
    )..addListener(_onAvatarsChanged);
    _scrollController.addListener(_onScrolled);
    _chatChanges = widget.chat.chatChanges.listen(_onChatChange);
    if (!_isGroup) {
      unawaited(_avatars.ensureContact(widget._peer!));
      widget.presence?.addListener(_onPresenceChanged);
      widget.presence?.watch(widget._peer!.identityKey, peer: widget._peer);
    } else {
      _attachGroupAccess();
      _subscribeGroupUpdates();
      unawaited(_loadRecallRole());
      unawaited(_loadLatestAnnouncement());
      unawaited(_loadGroupAvatar());
    }
    _attachAlerts();
    if (widget.active) unawaited(_loadInitial());
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_canConfirmDisplayed && !_fetching) _resumeHistory();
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
    _syncConversationAlerts();
  }

  void _onAlertsChanged() {
    if (mounted) {
      setState(() {});
      _syncConversationAlerts(refreshSummaryIfNeeded: false);
      _scheduleViewportAlertCheck();
    }
  }

  void _syncConversationAlerts({bool refreshSummaryIfNeeded = true}) {
    final MentionRecipientController? alerts = _effectiveAlerts;
    final ConversationRef? conv = _alertConversation;
    if (alerts == null || conv == null || _revoked) {
      return;
    }
    if (refreshSummaryIfNeeded && widget.active) {
      unawaited(
        alerts.refreshSummary().then<void>(
          (_) => _maybeRefreshDistinctCounts(),
          onError: (_) {},
        ),
      );
    } else {
      _maybeRefreshDistinctCounts();
    }
  }

  void _maybeRefreshDistinctCounts() {
    final MentionRecipientController? alerts = _effectiveAlerts;
    final ConversationRef? conv = _alertConversation;
    if (!mounted ||
        alerts == null ||
        conv == null ||
        !widget.active ||
        _revoked) {
      return;
    }
    final AlertCounts counts = alerts.countsFor(conv.id);
    if (!counts.hasAny) {
      return;
    }
    if (!alerts.hasConversationAlertSnapshot(conv.id)) {
      unawaited(alerts.refreshConversationAlerts(conv).catchError((_) => 0));
    }
  }

  void _attachGroupAccess() {
    final GroupConversationItem? group = widget.group;
    final ConversationAccessController? access = _access;
    final String? self = _selfAccount;
    if (group == null || access == null || self == null) {
      return;
    }
    if (access.stateFor(self, group.conversation.id) == null) {
      access.grant(
        self,
        group.conversation.id,
        membershipRevision: group.membershipRevision,
        historyThrough: group.historyThrough,
      );
    }
    _capturedEpoch = access.epochFor(self, group.conversation.id);
    access.addListener(_onGroupAccessChanged);
    if (access.isRevoked(self, group.conversation.id)) {
      _handleAccessRevoked(popRoute: false);
    }
  }

  void _detachGroupAccess([ConversationAccessController? access]) {
    (access ?? _access)?.removeListener(_onGroupAccessChanged);
  }

  void _onGroupAccessChanged() {
    final GroupConversationItem? group = widget.group;
    final ConversationAccessController? access = _access;
    final String? self = _selfAccount;
    if (!mounted ||
        _revoked ||
        group == null ||
        access == null ||
        self == null) {
      return;
    }
    if (access.isRevoked(self, group.conversation.id) ||
        (_capturedEpoch != null &&
            access.isStale(self, group.conversation.id, _capturedEpoch!))) {
      _handleAccessRevoked(popRoute: !widget.embedded);
    }
  }

  void _handleAccessRevoked({required bool popRoute}) {
    final GroupConversationItem? group = widget.group;
    if (_revoked || group == null) {
      return;
    }
    _revoked = true;
    _groupCountsTicket += 1;
    _groupCountsLoading = false;
    _groupCountsInFlight = false;
    _mentionRosterTicket += 1;
    _mentionedAccounts.clear();
    _mentionedUserIds = const <String, String?>{};
    _duplicateMentionNames = const <String, String>{};
    _pollTimer?.cancel();
    for (final MediaStreamHandle handle in List<MediaStreamHandle>.of(
      _streamHandles,
    )) {
      unawaited(_closeStream(handle));
    }
    _localPreviews.clear();
    _localPreviewOrder.clear();
    _reedit.clear();
    _reeditExpiry?.cancel();
    if (mounted) {
      setState(() {
        _messages.clear();
        _timeLabelSeeds.clear();
        _pending = <PendingSend>[];
        _loading = false;
        _error = '已离开或无权访问该群会话';
      });
    }
    widget.onGroupRevoked?.call(group.conversation);
    if (popRoute && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(Navigator.of(context).maybePop());
        }
      });
    }
  }

  void _subscribeGroupUpdates() {
    unawaited(_groupUpdatesSub?.cancel());
    _groupUpdatesSub = _isGroup
        ? widget.groups?.groupUpdates.listen(_onGroupProfileUpdated)
        : null;
  }

  Future<void> _loadRecallRole() async {
    final group = widget.group;
    final groups = widget.groups;
    if (group == null || groups == null || !groups.api.application) return;
    try {
      await groups.groupProfile(
        group.conversation,
        groupNumber: group.groupNumber,
      );
    } on AuthFailure {
      // The authority will still validate a sender's request.
    }
  }

  bool _canRecall(ChatMessage message) {
    if (_revoked ||
        message.isSystem ||
        message.isRecalled ||
        _recalling.contains(message.id) ||
        _alertConversation == null) {
      return false;
    }
    final deadline = _recallDeadline(message);
    return deadline == null ||
        (_isMine(message) && DateTime.now().isBefore(deadline));
  }

  DateTime? _recallDeadline(ChatMessage message) =>
      _liveGroupProfile?.role == GroupRole.owner
      ? null
      : message.createdAt.add(const Duration(minutes: 2));

  void _scheduleReeditExpiry() {
    _reeditExpiry?.cancel();
    if (_reedit.isEmpty) return;
    final now = DateTime.now();
    final first = _reedit.values
        .map((value) => value.deadline)
        .reduce((a, b) => a.isBefore(b) ? a : b);
    _reeditExpiry = Timer(first.difference(now), () {
      if (!mounted) return;
      setState(
        () => _reedit.removeWhere(
          (_, value) => !DateTime.now().isBefore(value.deadline),
        ),
      );
      _scheduleReeditExpiry();
    });
  }

  Future<void> _recall(ChatMessage message) async {
    final identity = widget.chat.session.identity;
    final conversation = _alertConversation;
    if (identity == null || conversation == null || !_canRecall(message)) {
      return;
    }
    _recalling.add(message.id);
    final epoch = _pageEpoch;
    try {
      final result = await widget.chat.recallMessage(
        identity,
        conversation,
        message.id,
      );
      if (!mounted ||
          _pageEpoch != epoch ||
          !widget.chat.session.isCurrent(identity)) {
        return;
      }
      final info = ChatRecallInfo.fromJson(result['recall']);
      final pending = result['pending'] == true;
      if (pending && _recallStamps[message.id]?.pending == false) return;
      final rawDeadline = result['reedit_until'];
      final deadline = rawDeadline is String
          ? DateTime.tryParse(rawDeadline)
          : null;
      final text =
          _isMine(message) &&
              message.attachment == null &&
              message.parts.isNotEmpty &&
              message.parts.every((part) => part is TextPart)
          ? message.parts.cast<TextPart>().map((part) => part.text).join()
          : null;
      if (!pending &&
          text != null &&
          deadline != null &&
          DateTime.now().isBefore(deadline)) {
        _reedit[message.id] = (text: text, deadline: deadline);
        _scheduleReeditExpiry();
      }
      _applyRecallStamp(message.id, info, pending);
    } on AuthFailure catch (failure) {
      if (mounted &&
          _pageEpoch == epoch &&
          widget.chat.session.isCurrent(identity)) {
        _showRecallFeedback(
          failure.code == 'recall_window_elapsed' ? '已超过撤回时限' : '撤回失败',
        );
      }
    } finally {
      _recalling.remove(message.id);
    }
  }

  void _showRecallFeedback(String text) {
    if (widget.active) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(text)));
    }
  }

  void _applyRecallStamp(String id, ChatRecallInfo info, bool pending) {
    _recallStamps[id] = (info: info, pending: pending);
    if (_composerController.replyTarget?.messageId == id) {
      _composerController.clearReplyTarget();
    }
    setState(() {
      for (var i = 0; i < _messages.length; i++) {
        _messages[i] = _withRecallProjection(_messages[i]);
      }
      _pendingDisplayed.removeWhere(
        (_, message) => message.id == id || message.replyTo?.messageId == id,
      );
    });
    widget.onMessagesChanged?.call(List.unmodifiable(_messages));
    widget.onGroupsChanged?.call();
  }

  ChatMessage _withRecallProjection(ChatMessage message) {
    final stamp = _recallStamps[message.id];
    if (stamp != null && !message.isRecalled) {
      return message.recalledCopy(stamp.info, pending: stamp.pending);
    }
    if (_recallStamps.containsKey(message.replyTo?.messageId)) {
      return message.withoutRecalledQuote();
    }
    return message;
  }

  void _onChatChange(ServerEvent event) {
    if (!mounted ||
        _revoked ||
        event.conversation != _alertConversation ||
        !_recallEvents.add(event.eventId)) {
      return;
    }
    if (_recallEvents.length > 256) _recallEvents.remove(_recallEvents.first);
    if (event.type == 'federation.message_available') {
      unawaited(_pollNew());
      return;
    }
    if (_isGroup &&
        (event.type == 'group.announcement_changed' || event.isAccessChanged)) {
      if (event.type == 'group.announcement_changed' &&
          event.action == 'publish') {
        widget.chat.dismissedGroupAnnouncements.remove(_scopeId);
      }
      if (event.isAccessChanged ||
          event.action == 'delete' &&
              event.announcementId == _latestAnnouncement?.id) {
        setState(() => _latestAnnouncement = null);
      }
      unawaited(_loadLatestAnnouncement());
    }
    if (event.type == 'message.recalled' || event.isRecallAttempt) {
      if (event.eventId < (_recallVersion[event.messageId] ?? 0)) return;
      _recallVersion[event.messageId] = event.eventId;
      unawaited(_refreshRecall(event));
    }
  }

  Future<void> _loadLatestAnnouncement() async {
    final group = widget.group;
    if (group == null || _revoked || !widget.chat.api.application) return;
    final turn = ++_announcementLoadId;
    try {
      final value = await latestGroupAnnouncement(
        widget.chat,
        group.conversation,
      );
      if (!mounted || _revoked || turn != _announcementLoadId) return;
      setState(() => _latestAnnouncement = value);
    } on AuthFailure catch (failure) {
      if (mounted && turn == _announcementLoadId && failure.deniesAccess) {
        setState(() => _latestAnnouncement = null);
      }
    }
  }

  Future<void> _openAnnouncements([String? id]) async {
    final group = widget.group;
    if (group == null || _revoked) return;
    await _runCoveringRoute(
      () => openGroupAnnouncements(
        context,
        chat: widget.chat,
        conversation: group.conversation,
        owner: _liveGroupProfile?.role == GroupRole.owner,
        announcementId: id,
      ),
    );
    if (mounted) unawaited(_loadLatestAnnouncement());
  }

  Widget _announcementStrip(GroupAnnouncement item) => Material(
    color: AppColors.accentSoft,
    child: SizedBox(
      height: 40,
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: () => _openAnnouncements(item.id),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
                child: Row(
                  children: [
                    const Icon(Icons.campaign_outlined, size: 18),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(child: GroupAnnouncementText(item.title)),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 48),
        ],
      ),
    ),
  );

  Future<void> _refreshRecall(ServerEvent event) async {
    final identity = widget.chat.session.identity;
    if (identity == null) return;
    final epoch = _pageEpoch;
    final id = event.messageId;
    final failed = event.type == 'message.recall_failed';
    if (!failed) {
      final info =
          _recallStamps[id]?.info ??
          ChatRecallInfo(by: '', byName: '', at: event.occurredAt);
      _applyRecallStamp(id, info, event.type == 'message.recall_pending');
    }
    final ids = <String>{id};
    if (failed) {
      for (final message in _messages) {
        if (message.replyTo?.messageId == id) ids.add(message.id);
      }
    }
    try {
      final results = await Future.wait(
        ids.map(
          (id) =>
              widget.chat.api.messageById(token: identity.token, messageId: id),
        ),
      );
      if (!mounted ||
          _pageEpoch != epoch ||
          !widget.chat.session.isCurrent(identity) ||
          _recallVersion[event.messageId] != event.eventId) {
        return;
      }
      final loaded = {
        for (final message in results.whereType<ChatMessage>())
          message.id: message,
      };
      if (failed && loaded[id]?.isRecalled == false) {
        _recallStamps.remove(id);
        if (loaded[id]?.recallError != null) _showRecallFeedback('撤回失败');
      } else if (loaded[id]?.recall case final ChatRecallInfo recall) {
        _recallStamps[id] = (
          info: recall,
          pending: loaded[id]?.recallState == 'pending',
        );
      }
      setState(() {
        for (var i = 0; i < _messages.length; i++) {
          final message = _messages[i];
          final replacement = loaded[message.id];
          if (replacement != null) {
            _messages[i] = _withRecallProjection(replacement);
          }
        }
      });
    } on AuthFailure {
      // Reconnect and explicit refresh continue to use the authoritative read.
    }
  }

  void _onGroupProfileUpdated(GroupProfile profile) {
    final GroupConversationItem? group = widget.group;
    if (!mounted ||
        _revoked ||
        group == null ||
        profile.conversation != group.conversation) {
      return;
    }
    final String previousUrl = _groupAvatarUrl;
    final String previousVersion = _groupAvatarVersion;
    setState(() {
      _liveGroupProfile = profile;
    });
    if (profile.name != group.displayName ||
        profile.avatarVersion != group.avatarVersion) {
      widget.onGroupsChanged?.call();
    }
    if (profile.avatarUrl != previousUrl ||
        profile.avatarVersion != previousVersion) {
      unawaited(_loadGroupAvatar());
    }
    unawaited(_refreshGroupCounts(showLoading: false));
    unawaited(_refreshMentionRoster());
  }

  Future<void> _loadGroupAvatar() async {
    _groupAvatarObservation?.cancel();
    final group = widget.group;
    final groups = widget.groups;
    final avatarUrl = _groupAvatarUrl;
    if (group == null || groups == null || avatarUrl.isEmpty) {
      if (mounted && _groupAvatarBytes != null) {
        setState(() => _groupAvatarBytes = null);
      }
      return;
    }
    final observation = groups.observeGroupAvatar(
      groupNumber: group.groupNumber,
      conversation: group.conversation,
      avatarUrl: avatarUrl,
      thumb: true,
      changed: (bytes) {
        if (mounted &&
            !_revoked &&
            _scopeId == group.conversation.id &&
            !identical(_groupAvatarBytes, bytes)) {
          setState(() => _groupAvatarBytes = bytes);
        }
      },
    );
    _groupAvatarObservation = observation;
    try {
      await observation.settled;
    } catch (_) {
      // The avatar can stay available during a transient connection failure.
    }
  }

  void _onPresenceChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settleReducedTimelineMotion();
    _modalRoute = ModalRoute.of(context);
    final notifications = NotificationScope.of(context);
    if (_notifications != notifications) {
      _notifications?.viewport(this, null);
      _notifications = notifications;
      notifications?.viewport(
        this,
        () => _canConfirmDisplayed ? _alertConversation : null,
      );
    }
    _scheduleMissedCallView();
    final bool current = _modalRoute?.isCurrent ?? true;
    if (current != _routeCurrent) {
      _routeCurrent = current;
      if (current) {
        _resumeHistory();
        _flushDisplayed();
        _scheduleViewportAlertCheck();
      } else {
        _cancelHistory();
        _clearAlertViewport();
      }
    }
  }

  @override
  void didUpdateWidget(covariant ChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chat != widget.chat) {
      _viewIdentity = widget.chat.session.identity;
    }
    _scheduleMissedCallView();
    final String oldScope =
        oldWidget.group?.conversation.id ??
        oldWidget._peer?.conversation?.id ??
        oldWidget._peer!.account;
    final String newScope = _scopeId;
    if (oldWidget.chat != widget.chat) {
      unawaited(_chatChanges?.cancel());
      _chatChanges = widget.chat.chatChanges.listen(_onChatChange);
    }
    if (oldScope != newScope ||
        oldWidget.alerts != widget.alerts ||
        oldWidget.shared != widget.shared) {
      final ConversationRef? oldConversation = _alertConversationFor(oldWidget);
      if (oldConversation != null) {
        (oldWidget.alerts ?? _ownedAlerts)?.clearVisibleMessages(
          oldConversation.id,
        );
      }
    }
    if (oldWidget.shared?.access != widget.shared?.access) {
      _detachGroupAccess(oldWidget.shared?.access);
      if (_isGroup) {
        _attachGroupAccess();
      }
    }
    if (oldWidget.presence != widget.presence ||
        (oldScope != newScope) ||
        (oldWidget.group != null) != _isGroup) {
      final ChatUser? oldPeer = oldWidget._peer;
      if (oldPeer != null) {
        oldWidget.presence
          ?..removeListener(_onPresenceChanged)
          ..unwatch(oldPeer.identityKey);
      }
      if (!_isGroup) {
        widget.presence
          ?..addListener(_onPresenceChanged)
          ..watch(widget._peer!.identityKey, peer: widget._peer);
      }
    }
    if (oldWidget.groups != widget.groups ||
        (oldWidget.group != null) != _isGroup) {
      _subscribeGroupUpdates();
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
    if (oldScope != newScope || oldWidget.chat != widget.chat) {
      _cancelHistory();
      _historyLoaded = false;
      // Requests captured for the previous conversation must never write into
      // this page. A real navigation creates a new state; this guard also
      // covers a parent that reuses the widget with another target.
      _pageEpoch += 1;
      _announcementLoadId++;
      _latestAnnouncement = null;
      _recallStamps.clear();
      _recallEvents.clear();
      _recallVersion.clear();
      _reedit.clear();
      _reeditExpiry?.cancel();
      _revoked = false;
      _sendCapability = null;
      _sendCapabilityGeneration += 1;
      _selfUserId = null;
      _highlightTimer?.cancel();
      _liveGroupProfile = null;
      _groupCounts = null;
      _groupCountsTicket += 1;
      _groupCountsLoading = false;
      _groupCountsInFlight = false;
      _mentionRosterTicket += 1;
      _mentionedAccounts.clear();
      _mentionedUserIds = const <String, String?>{};
      _duplicateMentionNames = const <String, String>{};
      _groupAvatarObservation?.cancel();
      _groupAvatarBytes = null;
      _lookupGeneration.clear();
      _lookupInFlight.clear();
      _messages.clear();
      _timeLabelSeeds.clear();
      _pending = <PendingSend>[];
      _operationByMessage.clear();
      _committedOperations.clear();
      _confirmedFailedOperations.clear();
      _unresolvedOperations.clear();
      _pendingEntered.clear();
      _transcriptLayout = null;
      _animateIdentities.clear();
      _pendingDisplayed.clear();
      _fetchedThrough = 0;
      _displayedMax = 0;
      _hasOlder = false;
      _loadingOlder = false;
      _fetching = false;
      _activeHistoryTicket = null;
      _historyTicket += 1;
      _error = null;
      _loading = true;
      _rowKeys.clear();
      _composingReplyTargetId = null;
      _highlightedMessageId = null;
      _highlightedKind = null;
      _highlightTimer?.cancel();
      _viewportAlertTimer?.cancel();
      _quoteSuppressTimer?.cancel();
      _jumpingToMessage = false;
      _suppressViewportAlerts = false;
      if (_isGroup) {
        _attachGroupAccess();
        unawaited(_loadRecallRole());
        unawaited(_loadLatestAnnouncement());
        unawaited(_loadGroupAvatar());
      }
      _syncConversationAlerts();
      unawaited(_loadInitial());
    } else {
      final GroupConversationItem? oldGroup = oldWidget.group;
      final GroupConversationItem? newGroup = widget.group;
      if (oldGroup != null &&
          newGroup != null &&
          (oldGroup.displayName != newGroup.displayName ||
              oldGroup.avatarUrl != newGroup.avatarUrl ||
              oldGroup.avatarVersion != newGroup.avatarVersion)) {
        final String previousUrl = _groupAvatarUrl;
        final String previousVersion = _groupAvatarVersion;
        _liveGroupProfile = null;
        if (newGroup.avatarUrl != previousUrl ||
            newGroup.avatarVersion != previousVersion) {
          unawaited(_loadGroupAvatar());
        }
      }
      final bool becameActive = !oldWidget.active && widget.active;
      final bool membershipChanged =
          oldGroup != null &&
          newGroup != null &&
          oldGroup.membershipRevision != newGroup.membershipRevision;
      final bool groupsServiceChanged = oldWidget.groups != widget.groups;
      if (becameActive) {
        _resumeHistory();
        // The pane just became visible again: only now do the arrivals that
        // were staged while it was hidden become display facts.
        _flushDisplayed();
        _syncConversationAlerts();
        _scheduleViewportAlertCheck();
      } else if (oldWidget.active && !widget.active) {
        _cancelHistory();
        _clearAlertViewport();
      }
      if (_isGroup &&
          (becameActive || membershipChanged || groupsServiceChanged)) {
        unawaited(_refreshGroupCounts(showLoading: false));
        if (membershipChanged || groupsServiceChanged) {
          _duplicateMentionNames = const <String, String>{};
        }
        unawaited(_refreshMentionRoster());
      }
    }
  }

  @override
  void dispose() {
    _notifications?.viewport(this, null);
    _cancelHistory();
    _groupAvatarObservation?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _clearAlertViewport();
    _viewportAlertTimer?.cancel();
    _reeditExpiry?.cancel();
    unawaited(_chatChanges?.cancel());
    _quoteSuppressTimer?.cancel();
    unawaited(_groupUpdatesSub?.cancel());
    _groupUpdatesSub = null;
    if (widget._peer != null) {
      widget.presence
        ?..removeListener(_onPresenceChanged)
        ..unwatch(widget._peer!.identityKey);
    }
    _detachGroupAccess();
    _effectiveAlerts?.removeListener(_onAlertsChanged);
    _ownedAlerts?.dispose();
    _ownedAlerts = null;
    _highlightTimer?.cancel();
    _pollTimer?.cancel();
    _avatars
      ..removeListener(_onAvatarsChanged)
      ..dispose();
    for (final MediaStreamHandle handle in _streamHandles) {
      unawaited(handle.close());
    }
    _streamHandles.clear();
    _scrollController
      ..removeListener(_onScrolled)
      ..dispose();
    super.dispose();
  }

  void _onAvatarsChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  int _beginHistoryRequest() {
    final int ticket = ++_historyTicket;
    _activeHistoryTicket = ticket;
    _historyCancellation = RequestCancellation();
    _fetching = true;
    return ticket;
  }

  bool _historyRequestCurrent(int ticket, int epoch, String scope) {
    return mounted &&
        !_revoked &&
        _activeHistoryTicket == ticket &&
        (_viewIdentity == null ||
            widget.chat.session.isCurrent(_viewIdentity!)) &&
        _pageEpoch == epoch &&
        _scopeId == scope;
  }

  Future<MessagePage> _fetchHistory({
    int? afterPosition,
    int? beforePosition,
    int limit = _historyWindow,
    bool resolveViewer = true,
  }) {
    final cancellation = _historyCancellation;
    Future<MessagePage> read() => _readHistory(
      afterPosition: afterPosition,
      beforePosition: beforePosition,
      limit: limit,
      resolveViewer: resolveViewer,
    );
    return cancellation == null ? read() : cancellation.run(read);
  }

  Future<MessagePage> _readHistory({
    required int? afterPosition,
    required int? beforePosition,
    required int limit,
    required bool resolveViewer,
  }) async {
    final ConversationRef? conversation = _conversation;
    if (resolveViewer && widget.chat.api.application) {
      final int epoch = _pageEpoch;
      final String id = await widget.chat.applicationUserId();
      if (!mounted || epoch != _pageEpoch) throw staleIdentity;
      _selfUserId = id;
    }
    if (conversation != null) {
      final SharedConversationService? shared =
          widget.shared ??
          (widget.chat.api.application
              ? widget.chat.sharedConversations
              : null);
      if (shared == null) {
        return Future<MessagePage>.error(upstreamMalformed);
      }
      return shared.loadConversationHistory(
        conversation: conversation,
        afterPosition: afterPosition,
        beforePosition: beforePosition,
        limit: limit,
      );
    }
    return widget.chat.loadConversation(
      peerAccount: widget._peer!.account,
      afterPosition: afterPosition,
      beforePosition: beforePosition,
      limit: limit,
    );
  }

  static const int _timeLabelInterval = 21;

  bool _hasTimeGap(
    DateTime? previousTime,
    String? previousSender,
    ChatMessage message,
  ) {
    return shouldShowGapLabel(
      previousTime,
      message.createdAt,
      sameSender: previousSender == message.senderKey,
    );
  }

  /// Resolve the count before a displayed page without adding older rows to it.
  /// Number-based labels depend on the nearest date/gap label or history start.
  Future<void> _prepareTimeLabelSeed(
    MessagePage page, {
    required int epoch,
    required String scope,
  }) async {
    final chat = widget.chat;
    final identity = chat.session.identity;
    bool isCurrent() =>
        mounted &&
        !_revoked &&
        _pageEpoch == epoch &&
        _scopeId == scope &&
        widget.chat == chat &&
        chat.session.isCurrent(identity);
    if (!isCurrent() || page.items.isEmpty) {
      return;
    }
    int before = page.items.first.position;
    if (_timeLabelSeeds.containsKey(before)) {
      return;
    }
    final List<int> startsWithoutPreviousBubble = <int>[];
    final Map<int, ({ChatMessage previous, int scanned})> starts =
        <int, ({ChatMessage previous, int scanned})>{};
    ChatMessage? newer = page.items
        .where((message) => !message.isSystem)
        .firstOrNull;
    int scanned = 0;
    bool hasMore = page.hasMore;
    lookBack:
    while (true) {
      startsWithoutPreviousBubble.add(before);
      if (!hasMore) {
        break;
      }
      final MessagePage older;
      try {
        older = await _fetchHistory(
          beforePosition: before,
          resolveViewer: false,
        );
      } catch (_) {
        // The already-authorized page remains usable without its time seed.
        return;
      }
      if (!isCurrent()) {
        return;
      }
      hasMore = older.hasMore;
      if (older.items.isEmpty && !hasMore) {
        break;
      }
      if (older.items.isEmpty || older.items.last.position >= before) {
        return;
      }
      for (final ChatMessage earlier in older.items.reversed) {
        if (earlier.isSystem) {
          continue;
        }
        for (final int start in startsWithoutPreviousBubble) {
          starts[start] = (previous: earlier, scanned: scanned);
        }
        startsWithoutPreviousBubble.clear();
        if (newer != null &&
            (shouldShowDaySeparator(earlier.createdAt, newer.createdAt) ||
                _hasTimeGap(earlier.createdAt, earlier.senderAccount, newer))) {
          break lookBack;
        }
        newer = earlier;
        scanned += 1;
      }
      before = older.items.first.position;
    }
    final bool followEnd =
        _scrollController.hasClients &&
        _scrollController.position.extentAfter < 1;
    setState(() {
      for (final int start in startsWithoutPreviousBubble) {
        _timeLabelSeeds[start] = (
          previousTime: null,
          previousSender: null,
          count: 0,
        );
      }
      for (final MapEntry(key: start, value: entry) in starts.entries) {
        _timeLabelSeeds[start] = (
          previousTime: entry.previous.createdAt,
          previousSender: entry.previous.senderKey,
          // Count only the bubbles after the anchor and before this page.
          count: math.max(0, scanned - entry.scanned - 1) % _timeLabelInterval,
        );
      }
    });
    if (followEnd && !_loading) {
      _scrollToBottom(force: true);
    }
  }

  void _endHistoryRequest(int ticket) {
    if (_activeHistoryTicket == ticket) {
      _historyCancellation = null;
      _fetching = false;
      _activeHistoryTicket = null;
    }
  }

  bool _groupCountsRequestCurrent(int ticket, int epoch, String scope) {
    return mounted &&
        !_revoked &&
        _isGroup &&
        _pageEpoch == epoch &&
        _scopeId == scope &&
        _groupCountsTicket == ticket;
  }

  RequestCancellation? _groupCountsCancellation;
  bool _manualGroupCount = false;

  Future<void> _refreshGroupCounts({required bool showLoading}) async {
    final GroupConversationItem? group = widget.group;
    final GroupService? groups = widget.groups;
    if (!_isGroup || group == null || groups == null || _revoked) {
      return;
    }
    if (!widget.active ||
        (_groupCountsInFlight && (!showLoading || _manualGroupCount))) {
      return;
    }
    // An explicit refresh supersedes a background snapshot. Cancel the older
    // read and keep the confirmed count visible while its replacement runs.
    _groupCountsCancellation?.cancel();
    final cancel = RequestCancellation();
    _groupCountsCancellation = cancel;
    _manualGroupCount = showLoading;
    final int epoch = _pageEpoch;
    final String scope = _scopeId;
    final int ticket = ++_groupCountsTicket;
    _groupCountsInFlight = true;
    if (showLoading && mounted && !_groupCountsLoading) {
      setState(() => _groupCountsLoading = true);
    }
    try {
      final GroupMemberPage page = await cancel.run(
        () => groups.listGroupMembers(
          conversation: group.conversation,
          limit: 1,
          includeCounts: true,
        ),
      );
      if (!_groupCountsRequestCurrent(ticket, epoch, scope)) {
        return;
      }
      final GroupMemberCounts? next = page.counts;
      if (next != null) {
        setState(() {
          _groupCounts = next;
          _groupCountsLoading = false;
        });
      } else if (_groupCountsLoading) {
        setState(() => _groupCountsLoading = false);
      }
    } catch (_) {
      // Preserve last confirmed counts (or unknown on first load) when refresh
      // fails or an older server rejects include_counts.
      if (_groupCountsRequestCurrent(ticket, epoch, scope) &&
          _groupCountsLoading) {
        setState(() => _groupCountsLoading = false);
      }
    } finally {
      if (_groupCountsTicket == ticket) {
        _groupCountsCancellation = null;
        _groupCountsInFlight = false;
        if (mounted && _groupCountsLoading) {
          setState(() => _groupCountsLoading = false);
        }
      }
    }
  }

  void _refreshFromHeader() {
    if (_revoked) {
      return;
    }
    if (_isGroup) {
      unawaited(_refreshGroupCounts(showLoading: true));
      unawaited(_refreshMentionRoster());
      unawaited(_loadLatestAnnouncement());
    }
    unawaited(
      _loadInitial(refreshGroupCounts: false, keepReadingPosition: true),
    );
  }

  Future<void> _refreshMentionRoster() async {
    final GroupService? groups = widget.groups;
    final ConversationRef? conversation = widget.group?.conversation;
    if (groups == null ||
        conversation == null ||
        _revoked ||
        _mentionedAccounts.isEmpty) {
      return;
    }
    final int ticket = ++_mentionRosterTicket;

    final Map<String, String> namesByAccount = <String, String>{};
    final Map<String, String?> idsByAccount = <String, String?>{};
    String after = '';
    try {
      while (true) {
        final GroupMemberPage page = await groups.listGroupMembers(
          conversation: conversation,
          afterAccount: after,
          limit: 100,
        );
        if (!mounted ||
            _mentionRosterTicket != ticket ||
            widget.groups != groups) {
          return;
        }
        for (final GroupMember member in page.items) {
          if (idsByAccount.containsKey(member.account) &&
              idsByAccount[member.account] != member.userId) {
            idsByAccount[member.account] = null;
          } else {
            idsByAccount[member.account] = member.userId;
          }
          // Match the send-time display snapshot's line-break handling.
          namesByAccount[member.account] = member.username.replaceAll(
            _displayNameLineBreak,
            ' ',
          );
        }
        final String? next = page.nextCursor;
        if (next == null) {
          break;
        }
        if (next == after) {
          namesByAccount.clear();
          idsByAccount.clear();
          break;
        }
        after = next;
      }
    } catch (_) {
      namesByAccount.clear();
      idsByAccount.clear();
    }
    if (!mounted || _mentionRosterTicket != ticket || widget.groups != groups) {
      return;
    }
    final Map<String, int> countsByName = <String, int>{};
    for (final String name in namesByAccount.values) {
      countsByName.update(name, (int count) => count + 1, ifAbsent: () => 1);
    }
    setState(() {
      _mentionedUserIds = idsByAccount;
      _duplicateMentionNames = <String, String>{
        for (final MapEntry<String, String> entry in namesByAccount.entries)
          if (countsByName[entry.value]! > 1) entry.key: entry.value,
      };
    });
    _avatars.ensureAccounts(
      _mentionedAccounts.where(_duplicateMentionNames.containsKey),
    );
  }

  Future<void> _loadInitial({
    bool refreshGroupCounts = true,
    bool keepReadingPosition = false,
  }) async {
    if (_fetching || _revoked || !widget.active) {
      return;
    }
    if (refreshGroupCounts && _isGroup) {
      unawaited(_refreshGroupCounts(showLoading: false));
    }
    final int epoch = _pageEpoch;
    final String scope = _scopeId;
    final int ticket = _beginHistoryRequest();
    final int capabilityGeneration = _sendCapabilityGeneration;
    if (mounted) {
      setState(() {
        _loading = !_historyLoaded && _error == null;
        if (_historyLoaded) _error = null;
      });
    }
    try {
      // Only the newest window becomes visible on open.
      final MessagePage page = await _fetchHistory(
        beforePosition: _historyCeiling,
        limit: _historyWindow,
      );
      if (!_historyRequestCurrent(ticket, epoch, scope)) {
        return;
      }
      _avatars.ensureAccounts(
        page.items.map((ChatMessage m) => m.senderAccount),
      );
      final bool followEnd = !keepReadingPosition || _isNearBottom;
      final int newPeerMessages = followEnd
          ? 0
          : page.items
                .where(
                  (message) =>
                      message.position > _displayedMax &&
                      !message.isSystem &&
                      !_isMine(message),
                )
                .length;
      _suppressViewportAlerts = followEnd;
      setState(() {
        if (capabilityGeneration == _sendCapabilityGeneration) {
          _sendCapability = page.sendCapability ?? _sendCapability;
        }
        _mergeMessages(page.items);
        _fetchedThrough = page.items.isEmpty ? 0 : page.items.last.position;
        _hasOlder = page.hasMore;
        _loadingOlder = false;
        _historyLoaded = true;
        _loading = false;
        _error = null;
        _animateIdentities.clear();
        _unseenNew = followEnd ? 0 : _unseenNew + newPeerMessages;
      });
      _stageDisplayed(page.items);
      unawaited(_prepareTimeLabelSeed(page, epoch: epoch, scope: scope));
      _forgetCommittedPending();
      widget.onMessagesChanged?.call(List<ChatMessage>.unmodifiable(_messages));
      _retryUnresolvedLookups();
      if (followEnd) {
        _scrollToBottom(
          force: true,
          onSettled: () {
            if (mounted) {
              _suppressViewportAlerts = false;
              _scheduleViewportAlertCheck();
            }
          },
        );
      } else {
        _scheduleViewportAlertCheck();
      }
    } on AuthFailure catch (failure) {
      if (!_historyRequestCurrent(ticket, epoch, scope)) {
        return;
      }
      if (_closeDeletedConversation(failure)) return;
      setState(() {
        _loading = false;
        _error = failure.message;
      });
    } catch (_) {
      if (!_historyRequestCurrent(ticket, epoch, scope)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = '消息加载失败，请稍后重试';
      });
    } finally {
      _endHistoryRequest(ticket);
    }
  }

  /// Pulls one older page when the reader reaches the top.
  ///
  /// The viewport is anchored: prepending a page would otherwise shift the
  /// bubbles the reader is looking at, so the scroll offset is advanced by
  /// exactly the height that was added.
  Future<void> _loadOlder() async {
    if (_loadingOlder ||
        !_hasOlder ||
        _messages.isEmpty ||
        _fetching ||
        _revoked) {
      return;
    }
    final int epoch = _pageEpoch;
    final String scope = _scopeId;
    final int ticket = _beginHistoryRequest();
    final bool hadClients = _scrollController.hasClients;
    final double beforePixels = hadClients
        ? _scrollController.position.pixels
        : 0;
    final double beforeMax = hadClients
        ? _scrollController.position.maxScrollExtent
        : 0;
    setState(() => _loadingOlder = true);
    try {
      final MessagePage page = await _fetchHistory(
        beforePosition: _messages.first.position,
        limit: _historyWindow,
      );
      if (!_historyRequestCurrent(ticket, epoch, scope)) {
        return;
      }
      _avatars.ensureAccounts(
        page.items.map((ChatMessage m) => m.senderAccount),
      );
      setState(() {
        _mergeMessages(page.items);
        _hasOlder = page.hasMore;
        _loadingOlder = false;
      });
      _stageDisplayed(page.items);
      unawaited(_prepareTimeLabelSeed(page, epoch: epoch, scope: scope));
      if (hadClients) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scrollController.hasClients) {
            return;
          }
          final double added =
              _scrollController.position.maxScrollExtent - beforeMax;
          if (added > 0) {
            _scrollController.jumpTo(beforePixels + added);
          }
          _scheduleViewportAlertCheck();
        });
      } else {
        _scheduleViewportAlertCheck();
      }
    } catch (_) {
      if (_historyRequestCurrent(ticket, epoch, scope)) {
        setState(() => _loadingOlder = false);
      }
    } finally {
      _endHistoryRequest(ticket);
    }
  }

  Future<void> _pollNew() async {
    if (_fetching || !_canConfirmDisplayed) {
      return;
    }
    if (_isGroup && widget.active) {
      unawaited(_refreshGroupCounts(showLoading: false));
    }
    final int epoch = _pageEpoch;
    final String scope = _scopeId;
    final int ticket = _beginHistoryRequest();
    final int capabilityGeneration = _sendCapabilityGeneration;
    try {
      final List<ChatMessage> loaded = <ChatMessage>[];
      SendCapability? capability;
      int cursor = _fetchedThrough;
      bool hasMore = true;
      int pages = 0;
      while (hasMore && pages < 1000) {
        final MessagePage page = await _fetchHistory(
          afterPosition: cursor,
          limit: 100,
        );
        if (!_historyRequestCurrent(ticket, epoch, scope)) return;
        capability = page.sendCapability;
        loaded.addAll(page.items);
        final int next = page.nextPosition > cursor
            ? page.nextPosition
            : cursor;
        final bool progressed = page.items.isNotEmpty || next > cursor;
        cursor = next;
        hasMore = page.hasMore && progressed;
        pages += 1;
        if (!progressed) {
          break;
        }
      }
      if (!_historyRequestCurrent(ticket, epoch, scope)) {
        return;
      }
      _avatars.ensureAccounts(loaded.map((ChatMessage m) => m.senderAccount));
      final bool wasNearBottom = _isNearBottom;
      final Set<String> known = _messages
          .map((ChatMessage message) => message.identity)
          .toSet();
      final Set<String> arrived = <String>{
        for (final ChatMessage message in loaded)
          if (!known.contains(message.identity)) message.identity,
      };
      final int arrivedCount = loaded
          .where(
            (ChatMessage message) =>
                !known.contains(message.identity) &&
                !message.isSystem &&
                !_isMine(message),
          )
          .length;
      setState(() {
        if (capabilityGeneration == _sendCapabilityGeneration) {
          _sendCapability = capability ?? _sendCapability;
        }
        _mergeMessages(loaded);
        // Only a contiguous server read advances the fetch cursor. Local
        // sends in _onSent never touch this value.
        _fetchedThrough = cursor;
        if (wasNearBottom) {
          _unseenNew = 0;
        } else if (arrivedCount > 0) {
          // A reader parked in history keeps the exact reading position and
          // gets a count instead of being yanked to the newest message.
          _unseenNew += arrivedCount;
        }
      });
      _stageDisplayed(loaded);
      _forgetCommittedPending();
      widget.onMessagesChanged?.call(List<ChatMessage>.unmodifiable(_messages));
      _retryUnresolvedLookups();
      if (_isGroup &&
          loaded.any(
            (ChatMessage message) =>
                arrived.contains(message.identity) && message.isSystem,
          )) {
        unawaited(
          widget.groups
              ?.findGroupForConversationItem(widget.group!)
              .then<void>((_) {}, onError: (Object _) {}),
        );
      }
      if (arrived.isNotEmpty && wasNearBottom) {
        _scrollToBottom(
          force: true,
          onSettled: () {
            if (mounted && !_suppressViewportAlerts) {
              _scheduleViewportAlertCheck();
            }
          },
        );
      } else if (arrived.isNotEmpty) {
        _scheduleViewportAlertCheck();
      }
      if (arrived.isNotEmpty) {
        _syncConversationAlerts();
      }
    } on AuthFailure catch (failure) {
      if (_historyRequestCurrent(ticket, epoch, scope)) {
        _closeDeletedConversation(failure);
      }
    } catch (_) {
      // Polling is best effort; the explicit refresh keeps the error visible.
    } finally {
      _endHistoryRequest(ticket);
    }
  }

  bool _closeDeletedConversation(AuthFailure failure) {
    if (!widget.chat.api.application || _isGroup || failure.status != 404) {
      return false;
    }
    _composerController.discardConversationDraft();
    _pollTimer?.cancel();
    setState(() {
      _revoked = true;
      _messages.clear();
      _pending.clear();
      _pendingDisplayed.clear();
      _loading = false;
      _error = failure.message;
    });
    widget.onGroupsChanged?.call();
    return true;
  }

  String? get _selfAccount {
    try {
      return widget.chat.selfAccount;
    } on AuthFailure {
      return null;
    }
  }

  void _invalidateLookup(String operationId) {
    _lookupGeneration[operationId] = (_lookupGeneration[operationId] ?? 0) + 1;
  }

  bool _lookupApplies(
    String operationId,
    int generation,
    String account,
    String scope,
    int pageEpoch,
  ) {
    return mounted &&
        !_revoked &&
        _pageEpoch == pageEpoch &&
        _scopeId == scope &&
        _selfAccount == account &&
        _lookupGeneration[operationId] == generation &&
        !_committedOperations.contains(operationId) &&
        _isFailedPendingLive(operationId);
  }

  /// Registers an association that is valid for this page's account and
  /// conversation. The service already enforces scope; this is the display
  /// scope fence, and it also invalidates any in-flight lookup for the same
  /// operation because the commit is now definitive.
  void _recordAssociation(ChatMessage message, String operationId) {
    final String? self = _selfAccount;
    if (self == null ||
        !_isMine(message) ||
        !message.matchesSendTarget(_scopeId)) {
      return;
    }
    if (message.operationId != null && message.operationId != operationId) {
      return;
    }
    _operationByMessage[message.identity] = operationId;
    if (_committedOperations.add(operationId)) {
      _unresolvedOperations.remove(operationId);
      _confirmedFailedOperations.remove(operationId);
      _invalidateLookup(operationId);
    }
  }

  bool _isFailedPendingLive(String operationId) {
    return _pending.any(
      (PendingSend item) =>
          item.operationId == operationId &&
          item.state == SendFeedbackState.failed,
    );
  }

  void _retryUnresolvedLookups() {
    if (_unresolvedOperations.isEmpty) {
      return;
    }
    for (final String operationId in Set<String>.of(_unresolvedOperations)) {
      if (_lookupInFlight.containsKey(operationId) ||
          _committedOperations.contains(operationId) ||
          !_isFailedPendingLive(operationId)) {
        continue;
      }
      unawaited(_resolveFailedOperation(operationId));
    }
  }

  /// A client-observed failure is not proof the server rejected the operation.
  /// Only `GET /operations/{id}` can name the committed message for this exact
  /// operation; if it can, the local failure row is replaced by that message.
  /// Every request owns a generation; a completion is only allowed to write
  /// while its generation, page, account and peer all still match.
  Future<void> _resolveFailedOperation(String operationId) async {
    if (!_isFailedPendingLive(operationId) ||
        _committedOperations.contains(operationId)) {
      return;
    }
    final String? account = _selfAccount;
    if (account == null) {
      return;
    }
    final String scope = _scopeId;
    final int pageEpoch = _pageEpoch;
    final int generation = (_lookupGeneration[operationId] ?? 0) + 1;
    _lookupGeneration[operationId] = generation;
    _lookupInFlight[operationId] = generation;
    try {
      final OperationResult? result = await widget.chat.getOperation(
        operationId,
      );
      if (!_lookupApplies(operationId, generation, account, scope, pageEpoch)) {
        return;
      }
      final ChatMessage? message = result?.message;
      if (result?.status == OperationStatus.succeeded && message != null) {
        if (!_isMine(message) ||
            !message.matchesSendTarget(scope) ||
            (message.operationId != null &&
                message.operationId != operationId)) {
          return;
        }
        setState(() {
          _recordAssociation(message, operationId);
          _mergeMessages(<ChatMessage>[message]);
          _animateIdentities.remove(message.identity);
        });
        widget.onMessagesChanged?.call(
          List<ChatMessage>.unmodifiable(_messages),
        );
        _composerController.forgetCommittedOperation(operationId);
        _hideFailureSnackBarIfClear();
      } else if (result == null || result.status == OperationStatus.failed) {
        // Authoritative "not committed": keep the local failure row, now
        // labelled as a definite failure rather than an unknown state.
        setState(() {
          _unresolvedOperations.remove(operationId);
          _confirmedFailedOperations.add(operationId);
        });
      } else {
        // pending/uncertain/succeeded-without-message: still unknown, keep the
        // retry entry and retry the lookup on a later poll.
        setState(() {
          _unresolvedOperations.add(operationId);
          _confirmedFailedOperations.remove(operationId);
        });
      }
    } on AuthFailure {
      if (_lookupApplies(operationId, generation, account, scope, pageEpoch)) {
        setState(() {
          _unresolvedOperations.add(operationId);
          _confirmedFailedOperations.remove(operationId);
        });
      }
    } catch (_) {
      if (_lookupApplies(operationId, generation, account, scope, pageEpoch)) {
        setState(() {
          _unresolvedOperations.add(operationId);
          _confirmedFailedOperations.remove(operationId);
        });
      }
    } finally {
      // Only this request's ticket is cleared. A newer request for the same
      // operation keeps its own in-flight marker.
      if (_lookupInFlight[operationId] == generation) {
        _lookupInFlight.remove(operationId);
      }
    }
  }

  /// Stages messages this page has rendered as exact display facts.
  ///
  /// While the pane is hidden the batch is held; a background poll must never
  /// clear the unread badge of the conversation the reader cannot see. The
  /// batch is flushed when [ChatPage.active] turns true (or immediately when
  /// this page is the active one).
  void _stageDisplayed(Iterable<ChatMessage> messages) {
    for (final ChatMessage message in messages) {
      _pendingDisplayed[message.identity] = message;
    }
    _flushDisplayed();
  }

  bool get _canConfirmDisplayed {
    final AppLifecycleState? lifecycle = WidgetsBinding.instance.lifecycleState;
    if (!mounted || !widget.active || _revoked || _modalCovers > 0) {
      return false;
    }
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      return false;
    }
    return _modalRoute?.isCurrent ?? true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _resumeHistory();
      _syncConversationAlerts();
      _flushDisplayed();
      _scheduleViewportAlertCheck();
    } else {
      _cancelHistory();
      _clearAlertViewport();
    }
  }

  void _clearAlertViewport() {
    _viewportAlertTimer?.cancel();
    final MentionRecipientController? alerts = _effectiveAlerts;
    final ConversationRef? conversation = _alertConversation;
    if (alerts != null && conversation != null) {
      alerts.clearVisibleMessages(conversation.id);
    }
  }

  Future<T> _runCoveringRoute<T>(Future<T> Function() action) async {
    _modalCovers += 1;
    _clearAlertViewport();
    try {
      return await action();
    } finally {
      if (mounted) {
        _modalCovers = math.max(0, _modalCovers - 1);
        _flushDisplayed();
        _scheduleViewportAlertCheck();
      }
    }
  }

  /// Sends staged display facts. Bookkeeping for account incoming unread only:
  /// it reuses confirmed display receipts, never the consumption ACK, and
  /// never an outbound read receipt.
  void _flushDisplayed() {
    _scheduleMissedCallView();
    if (!_canConfirmDisplayed || _pendingDisplayed.isEmpty) {
      return;
    }
    final List<ChatMessage> batch = List<ChatMessage>.of(
      _pendingDisplayed.values,
    );
    _pendingDisplayed.clear();
    if (_isGroup) {
      final GroupConversationItem? group = widget.group;
      final SharedConversationService? shared = widget.shared;
      if (group == null || shared == null) {
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_canConfirmDisplayed) {
          for (final ChatMessage message in batch) {
            _pendingDisplayed[message.identity] = message;
          }
          return;
        }
        unawaited(
          shared
              .recordGroupDisplayedIncoming(
                group: group,
                ledger: widget.chat.ledger,
                messages: batch,
              )
              .then<void>((int confirmed) {
                if (confirmed > 0 && mounted) {
                  widget.onGroupsChanged?.call();
                }
              })
              .catchError((Object _) {
                if (mounted) {
                  for (final ChatMessage message in batch) {
                    _pendingDisplayed.putIfAbsent(
                      message.identity,
                      () => message,
                    );
                  }
                }
              }),
        );
      });
      return;
    }
    final ConversationRef? conversation = _conversation;
    final Future<int> displayed =
        widget.chat.api.application && conversation != null
        ? widget.chat.recordApplicationDisplay(
            conversation: conversation,
            messages: batch,
          )
        : widget.chat.recordDisplayedIncoming(
            peerAccount: widget._peer!.account,
            messages: batch,
          );
    unawaited(
      displayed
          .then<void>((int confirmed) {
            if (confirmed > 0 && mounted) widget.onGroupsChanged?.call();
          })
          .catchError((Object _) {
            // Keep the facts for the next activation; the service is
            // idempotent, so retrying cannot double-count.
            if (mounted) {
              for (final ChatMessage message in batch) {
                _pendingDisplayed[message.identity] = message;
              }
            }
          }),
    );
  }

  /// Merge by stable message identity and keep the displayed order. Existing
  /// local sends are preserved when an in-flight history page arrives.
  void _mergeMessages(Iterable<ChatMessage> incoming) {
    final Map<String, ChatMessage> byIdentity = <String, ChatMessage>{
      for (final ChatMessage message in _messages) message.identity: message,
    };
    final bool hadMentions = _mentionedAccounts.isNotEmpty;
    final Set<String> newMentionAccounts = <String>{};
    for (final ChatMessage item in incoming) {
      final message = _withRecallProjection(item);
      byIdentity.putIfAbsent(message.identity, () => message);
      if (_isGroup) {
        for (final MessagePart part in message.parts) {
          if (part is MentionPart) {
            newMentionAccounts.add(part.account);
          } else if (part is TextPart) {
            newMentionAccounts.addAll(
              part.mentions.map((MessageMention mention) => mention.account),
            );
          }
        }
      }
    }
    _mentionedAccounts.addAll(newMentionAccounts);
    if (!hadMentions && newMentionAccounts.isNotEmpty) {
      unawaited(_refreshMentionRoster());
    } else if (newMentionAccounts.isNotEmpty) {
      _avatars.ensureAccounts(
        newMentionAccounts.where(_duplicateMentionNames.containsKey),
      );
    }
    _messages
      ..clear()
      ..addAll(byIdentity.values)
      ..sort(
        (ChatMessage a, ChatMessage b) => a.position.compareTo(b.position),
      );
    _displayedMax = _messages.isEmpty ? 0 : _messages.last.position;
    for (final ChatMessage message in _messages) {
      final String? operationId = message.operationId;
      if (operationId != null) {
        _recordAssociation(message, operationId);
      }
    }
  }

  void _onSent(
    List<ChatMessage> messages,
    Map<String, Uint8List> localPreviews,
  ) {
    _rememberLocalPreviews(localPreviews);
    final Set<String> known = _messages
        .map((ChatMessage message) => message.identity)
        .toSet();
    final List<ChatMessage> added = <ChatMessage>[
      for (final ChatMessage message in messages)
        if (known.add(message.identity)) message,
    ];
    if (added.isEmpty) {
      return;
    }
    final int before = _displayedMax;
    setState(() {
      _mergeMessages(added);
      // The committed bubble keeps the pending element (same operation id) and
      // continues its single entrance. Adding the identities also covers a
      // send that settled before its first frame was painted.
      _animateIdentities.addAll(
        added.map((ChatMessage message) => message.identity),
      );
      // The sender's own message always reveals the end of the list, so the
      // history announcement no longer applies.
      _unseenNew = 0;
    });
    _forgetCommittedPending();
    widget.onMessagesChanged?.call(List<ChatMessage>.unmodifiable(_messages));
    if (_displayedMax > before) {
      // A settle is not a new user action: follow only when already near the
      // end, so a reader who scrolled up meanwhile is not pulled down.
      _scrollToBottom();
    }
  }

  void _onSentOperations(List<SentOperation> operations) {
    if (!mounted) {
      return;
    }
    setState(() {
      for (final SentOperation operation in operations) {
        final ChatMessage message = operation.message;
        if (message.operationId != null &&
            message.operationId != operation.operationId) {
          continue;
        }
        _recordAssociation(message, operation.operationId);
      }
    });
  }

  void _onPendingChanged(List<PendingSend> pending) {
    if (!mounted) {
      return;
    }
    final Map<String, SendFeedbackState> previousState =
        <String, SendFeedbackState>{
          for (final PendingSend item in _pending) item.operationId: item.state,
        };
    final Set<String> live = <String>{
      for (final PendingSend item in pending) item.operationId,
    };
    final Set<String> failedLive = <String>{
      for (final PendingSend item in pending)
        if (item.state == SendFeedbackState.failed) item.operationId,
    };
    final bool startedSend = pending.any(
      (PendingSend item) =>
          item.state == SendFeedbackState.sending &&
          !previousState.containsKey(item.operationId),
    );
    final List<String> retried = <String>[
      for (final PendingSend item in pending)
        if (item.state == SendFeedbackState.sending &&
            previousState[item.operationId] == SendFeedbackState.failed)
          item.operationId,
    ];
    final List<String> newlyFailed = <String>[
      for (final PendingSend item in pending)
        if (item.state == SendFeedbackState.failed &&
            previousState[item.operationId] != SendFeedbackState.failed &&
            !_committedOperations.contains(item.operationId))
          item.operationId,
    ];
    final List<String> alreadyCommitted = <String>[
      for (final PendingSend item in pending)
        if (_committedOperations.contains(item.operationId)) item.operationId,
    ];
    setState(() {
      _pending = List<PendingSend>.of(pending);
      for (final String operationId in retried) {
        _invalidateLookup(operationId);
        _unresolvedOperations.remove(operationId);
        _confirmedFailedOperations.remove(operationId);
      }
      for (final String operationId in live) {
        if (!failedLive.contains(operationId)) {
          _confirmedFailedOperations.remove(operationId);
        }
      }
      _pendingEntered.removeWhere(
        (String operationId) => !live.contains(operationId),
      );
      _unresolvedOperations.removeWhere(
        (String operationId) => !failedLive.contains(operationId),
      );
      _confirmedFailedOperations.removeWhere(
        (String operationId) => !live.contains(operationId),
      );
      _lookupGeneration.removeWhere(
        (String operationId, int _) =>
            !live.contains(operationId) &&
            !_committedOperations.contains(operationId),
      );
    });
    if (startedSend) {
      // A new explicit send reveals its bubble immediately; a failed/retrying
      // update does not move a reader who is parked in history. No long
      // animation here, so the user can grab the list without a fight.
      _scrollToBottom(animate: false, force: true);
    }
    if (alreadyCommitted.isNotEmpty) {
      for (final String operationId in alreadyCommitted.toSet()) {
        _composerController.forgetCommittedOperation(operationId);
      }
      _hideFailureSnackBarIfClear();
    }
    if (newlyFailed.isNotEmpty) {
      for (final String operationId in newlyFailed) {
        unawaited(_resolveFailedOperation(operationId));
      }
    }
  }

  void _forgetCommittedPending() {
    final Set<String> operationIds = <String>{
      for (final PendingSend item in _pending)
        if (_committedOperations.contains(item.operationId)) item.operationId,
    };
    for (final String operationId in operationIds) {
      _composerController.forgetCommittedOperation(operationId);
    }
    if (operationIds.isNotEmpty) {
      _hideFailureSnackBarIfClear();
    }
  }

  void _hideFailureSnackBarIfClear() {
    if (mounted && !_composerController.canRetry) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
    }
  }

  Uint8List? _previewFor(String mediaId) {
    for (final PendingSend pending in _pending) {
      final Uint8List? bytes = pending.imageBytes[mediaId];
      if (bytes != null) {
        return bytes;
      }
    }
    return _localPreviewFor(mediaId);
  }

  /// True when the viewport is close enough to the end that new content may
  /// follow it. A reader parked in history is never pulled down.
  bool get _isNearBottom {
    if (!_scrollController.hasClients) {
      return true;
    }
    final ScrollPosition position = _scrollController.position;
    return position.maxScrollExtent - position.pixels <= 96;
  }

  /// Reading the end clears the pending "new messages" announcement.
  void _onScrolled() {
    if (!_isNearBottom) {
      // Wheel / keyboard scrolling away from the end takes over from the
      // keyboard pin; a later new message must not drag the reader down.
      _pinBottomOnKeyboard = false;
    }
    if (_unseenNew > 0 && _isNearBottom) {
      setState(() => _unseenNew = 0);
    }
    _scheduleViewportAlertCheck();
  }

  void _scrollToBottom({
    bool animate = false,
    bool force = false,
    VoidCallback? onSettled,
  }) {
    if (!force && !_isNearBottom) {
      onSettled?.call();
      return;
    }
    final int epoch = _scrollEpoch;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _applyBottomScroll(
        animate: animate,
        attempt: 0,
        epoch: epoch,
        onSettled: onSettled,
      );
    });
  }

  void _goToLatest() {
    setState(() => _unseenNew = 0);
    _scrollToBottom(
      animate: true,
      force: true,
      onSettled: _scheduleViewportAlertCheck,
    );
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth == 0 &&
        (notification is ScrollStartNotification &&
                notification.dragDetails != null ||
            notification is UserScrollNotification &&
                notification.direction != ScrollDirection.idle)) {
      _scrollEpoch += 1;
      // The reader took over: stop following the keyboard and allow normal
      // viewport alert confirmation as the reader scrolls manually.
      _pinBottomOnKeyboard = false;
      _quoteSuppressTimer?.cancel();
      _suppressViewportAlerts = false;
    }
    // The list is chronological, so the top edge is where the past lives.
    // `_loadOlder` guards itself against repeat entry.
    if (notification is ScrollUpdateNotification &&
        !_jumpingToMessage &&
        notification.depth == 0 &&
        notification.metrics.pixels <= 240) {
      unawaited(_loadOlder());
    }
    if (notification.depth == 0 &&
        !_suppressViewportAlerts &&
        (notification is ScrollEndNotification ||
            notification is ScrollUpdateNotification)) {
      _scheduleViewportAlertCheck();
    }
    return false;
  }

  /// The list is lazy, so its reported max extent can grow while scrolling
  /// toward the end. Animate once, then correct any remaining distance with
  /// cheap jumps so a send really lands on its own bubble.
  void _applyBottomScroll({
    required bool animate,
    required int attempt,
    required int epoch,
    VoidCallback? onSettled,
  }) {
    if (!mounted || !_scrollController.hasClients || epoch != _scrollEpoch) {
      onSettled?.call();
      return;
    }
    final ScrollPosition position = _scrollController.position;
    final double target = position.maxScrollExtent;
    final double remaining = target - position.pixels;
    if (remaining.abs() <= 1) {
      onSettled?.call();
      return;
    }
    if (animate &&
        attempt == 0 &&
        remaining.abs() <= position.viewportDimension &&
        !AppMotion.isReduced(context)) {
      _animateTimelineTo(
        position,
        target,
        epoch,
        AppMotion.local,
      ).whenComplete(() {
        if (mounted && _scrollController.hasClients && epoch == _scrollEpoch) {
          _applyBottomScroll(
            animate: false,
            attempt: 1,
            epoch: epoch,
            onSettled: onSettled,
          );
        } else {
          onSettled?.call();
        }
      });
      return;
    }
    // A body photo reserves 4:3 until its real ratio arrives and then settles
    // over ~160ms; a short attempt budget would stop short of the bottom and
    // leave the newest message a few pixels below the fold.
    if (attempt >= 12) {
      onSettled?.call();
      return;
    }
    _scrollController.jumpTo(target);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _applyBottomScroll(
        animate: false,
        attempt: attempt + 1,
        epoch: epoch,
        onSettled: onSettled,
      );
    });
  }

  ({ScrollPosition position, double target, int epoch})? _timelineMotion;

  Future<void> _animateTimelineTo(
    ScrollPosition position,
    double target,
    int epoch,
    Duration duration,
  ) async {
    final motion = (position: position, target: target, epoch: epoch);
    _timelineMotion = motion;
    try {
      await position.animateTo(
        target,
        duration: duration,
        curve: AppMotion.out,
      );
    } finally {
      if (_timelineMotion == motion) _timelineMotion = null;
    }
  }

  void _settleReducedTimelineMotion() {
    final bool reduced = AppMotion.isReduced(context);
    final motion = _timelineMotion;
    if (reduced && motion != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            AppMotion.isReduced(context) &&
            _timelineMotion == motion &&
            _scrollEpoch == motion.epoch &&
            _scrollController.hasClients &&
            _scrollController.position == motion.position) {
          final position = motion.position;
          position.jumpTo(
            motion.target.clamp(
              position.minScrollExtent,
              position.maxScrollExtent,
            ),
          );
        }
      });
    }
  }

  void _enterReply(ChatMessage message) {
    if (!_canSend || message.id.isEmpty) {
      return;
    }
    final String fallback = (message.senderUsername?.isNotEmpty ?? false)
        ? message.senderUsername!
        : _displayName;
    final ReplyQuote quote = replyQuoteFromMessage(
      message,
      fallbackAuthor: fallback,
    );
    _composerController.setReplyTarget(quote);
  }

  void _setMessageHighlight(String messageId, MessageHighlightKind kind) {
    _highlightTimer?.cancel();
    setState(() {
      _highlightedMessageId = messageId;
      _highlightedKind = kind;
    });
    _highlightTimer = Timer(const Duration(milliseconds: 1400), () {
      if (!mounted) {
        return;
      }
      setState(() {
        if (_highlightedMessageId == messageId) {
          _highlightedMessageId = null;
          _highlightedKind = null;
        }
      });
    });
  }

  Future<void> _nextFrame() {
    final Completer<void> completer = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
    return completer.future;
  }

  Future<bool> _scrollToMessage(
    String messageId, {
    required MessageHighlightKind highlightKind,
  }) async {
    final int epoch = _pageEpoch;
    final int scrollEpoch = ++_scrollEpoch;
    _pinBottomOnKeyboard = false;
    final double? previousOffset = _scrollController.hasClients
        ? _scrollController.offset
        : null;
    bool jumpIsCurrent() =>
        mounted &&
        _pageEpoch == epoch &&
        _scrollEpoch == scrollEpoch &&
        !_revoked;
    bool restoreAfterFailure() {
      if (jumpIsCurrent() &&
          previousOffset != null &&
          _scrollController.hasClients) {
        final ScrollPosition position = _scrollController.position;
        _scrollController.jumpTo(
          previousOffset.clamp(
            position.minScrollExtent,
            position.maxScrollExtent,
          ),
        );
      }
      return false;
    }

    final ChatMessage? target = _messages.cast<ChatMessage?>().firstWhere(
      (ChatMessage? m) => m?.id == messageId,
      orElse: () => null,
    );
    if (target == null) {
      return false;
    }
    final GlobalKey key = _rowKeyFor(target.identity);
    final Key columnKey = _messageColumnKey(
      target.operationId ??
          _operationByMessage[target.identity] ??
          target.identity,
    );
    await _nextFrame();
    int? previousDistance;
    while (jumpIsCurrent() && _scrollController.hasClients) {
      final BuildContext? sliverContext = _timelineSliverKey.currentContext;
      final RenderSliverList? sliver =
          sliverContext?.findRenderObject() as RenderSliverList?;
      final int? index = (sliverContext?.widget as SliverList?)?.delegate
          .findIndexByKey(columnKey);
      final RenderBox? first = sliver?.firstChild;
      final RenderBox? last = sliver?.lastChild;
      if (sliver == null || index == null || first == null || last == null) {
        return restoreAfterFailure();
      }
      final int firstIndex = sliver.indexOf(first);
      final int lastIndex = sliver.indexOf(last);
      if (index >= firstIndex && index <= lastIndex) {
        break;
      }
      final bool earlier = index < firstIndex;
      final int distance = earlier ? firstIndex - index : index - lastIndex;
      if (previousDistance != null && distance >= previousDistance) {
        return restoreAfterFailure();
      }
      previousDistance = distance;

      // Move past the measured edge of the lazy list so the next layout
      // reaches new rows even when a single message spans multiple screens.
      final RenderBox edge = earlier ? first : last;
      final ScrollPosition position = _scrollController.position;
      final double start = RenderAbstractViewport.of(edge)
          .getOffsetToReveal(edge, 0)
          .offset;
      final double offset =
          start + (earlier ? -position.viewportDimension : edge.size.height);
      position.jumpTo(
        offset.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
      await _nextFrame();
    }
    if (!jumpIsCurrent() || !_scrollController.hasClients) {
      return false;
    }
    final BuildContext? rowContext = key.currentContext;
    if (rowContext == null || !rowContext.mounted) {
      return restoreAfterFailure();
    }
    final RenderObject? row = rowContext.findRenderObject();
    if (row == null || !row.attached) return restoreAfterFailure();
    final ScrollPosition position = _scrollController.position;
    final double destination = RenderAbstractViewport.of(row)
        .getOffsetToReveal(row, 0.35)
        .offset
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    if (!mounted) return false;
    if (AppMotion.isReduced(context) ||
        (destination - position.pixels).abs() > position.viewportDimension) {
      position.jumpTo(destination);
    } else if (destination != position.pixels) {
      await _animateTimelineTo(
        position,
        destination,
        scrollEpoch,
        AppMotion.local,
      );
    }
    if (!jumpIsCurrent()) {
      return false;
    }
    await _nextFrame();
    if (!jumpIsCurrent()) {
      return false;
    }
    if (!_isMessageInForegroundViewport(target)) {
      return restoreAfterFailure();
    }
    _setMessageHighlight(target.id, highlightKind);
    return true;
  }

  Key _messageColumnKey(String bubbleKey) =>
      ValueKey<String>('chat-column-$bubbleKey');

  bool _isMessageInForegroundViewport(ChatMessage message) {
    final RenderBox? viewportBox =
        _listViewportKey.currentContext?.findRenderObject() as RenderBox?;
    final RenderBox? itemBox =
        _rowKeys[message.identity]?.currentContext?.findRenderObject()
            as RenderBox?;
    if (viewportBox == null ||
        itemBox == null ||
        !viewportBox.hasSize ||
        !itemBox.hasSize ||
        !viewportBox.attached ||
        !itemBox.attached) {
      return false;
    }
    final Offset topLeft = itemBox.localToGlobal(
      Offset.zero,
      ancestor: viewportBox,
    );
    final double top = topLeft.dy;
    final double bottom = top + itemBox.size.height;
    final double height = viewportBox.size.height;
    return bottom > 8 && top < height - 8;
  }

  void _scheduleViewportAlertCheck() {
    if (!mounted ||
        _suppressViewportAlerts ||
        _effectiveAlerts == null ||
        _alertConversation == null) {
      return;
    }
    _viewportAlertTimer?.cancel();
    _viewportAlertTimer = Timer(const Duration(milliseconds: 80), () {
      if (mounted) {
        unawaited(_reportViewportVisibleAlerts());
      }
    });
  }

  Future<void> _reportViewportVisibleAlerts() async {
    final MentionRecipientController? alerts = _effectiveAlerts;
    final ConversationRef? conversation = _alertConversation;
    if (alerts == null ||
        conversation == null ||
        !_canConfirmDisplayed ||
        _suppressViewportAlerts ||
        _loading) {
      return;
    }
    if (alerts.summaryLoadedOnce && !alerts.hasUnreadAlerts(conversation.id)) {
      return;
    }
    final List<ChatMessage> visible = <ChatMessage>[
      for (final ChatMessage message in _messages)
        if (_isMessageInForegroundViewport(message)) message,
    ];
    if (visible.isEmpty) {
      alerts.clearVisibleMessages(conversation.id);
      return;
    }
    try {
      await alerts.reportVisibleMessages(
        conversation: conversation,
        visibleMessages: visible,
        isForegroundActive: _canConfirmDisplayed,
      );
    } catch (_) {
      // Unacknowledged alerts stay visible and retryable on subsequent view checks.
    }
  }

  Future<List<ChatMessage>?> _fetchContextWindow(String messageId) async {
    final ConversationRef? groupConv = _conversation;
    if (groupConv != null && widget.shared != null) {
      final MessageContextRecord? record = await widget.shared!
          .loadMessageContext(
            conversation: groupConv,
            messageId: messageId,
            peerUserId: widget._peer?.userId,
          );
      return record?.items;
    }
    final ContextResult? result = await widget.chat.query.getContext(
      messageId: messageId,
      beforeLimit: 25,
      afterLimit: 25,
    );
    if (result == null) {
      return null;
    }
    if (_isGroup) {
      if (result.conversation != groupConv) {
        return null;
      }
    } else if (result.peerAccount.isNotEmpty &&
        result.peerAccount != widget._peer?.account) {
      return null;
    }
    return result.items;
  }

  Future<void> _jumpToQuotedOriginal(String originalId) async {
    if (_jumpingToMessage || _revoked) {
      return;
    }
    final int epoch = _pageEpoch;
    final String scope = _scopeId;
    _jumpingToMessage = true;
    _suppressViewportAlerts = true;
    _quoteSuppressTimer?.cancel();
    try {
      final bool loaded = _messages.any((ChatMessage m) => m.id == originalId);
      if (!loaded) {
        final List<ChatMessage>? contextItems = await _fetchContextWindow(
          originalId,
        );
        if (!mounted || epoch != _pageEpoch || scope != _scopeId) {
          return;
        }
        if (contextItems == null ||
            !contextItems.any((ChatMessage m) => m.id == originalId)) {
          _showJumpError('原消息定位失败，未标记已读');
          return;
        }
        _avatars.ensureAccounts(
          contextItems.map((ChatMessage m) => m.senderAccount),
        );
        // Contract: quote context jumps inspect history without updating
        // unread or alert confirmation watermarks.
        setState(() {
          _mergeMessages(contextItems);
        });
        widget.onMessagesChanged?.call(
          List<ChatMessage>.unmodifiable(_messages),
        );
      }
      final bool landed = await _scrollToMessage(
        originalId,
        highlightKind: MessageHighlightKind.quote,
      );
      if (!mounted) {
        return;
      }
      if (!landed) {
        _showJumpError('原消息定位失败，未标记已读');
        return;
      }
      _quoteSuppressTimer = Timer(const Duration(milliseconds: 600), () {
        if (mounted) {
          _suppressViewportAlerts = false;
        }
      });
    } on AuthFailure catch (failure) {
      if (mounted) {
        _showJumpError(failure.message);
      }
    } catch (_) {
      if (mounted) {
        _showJumpError('原消息定位失败，未标记已读');
      }
    } finally {
      if (mounted && epoch == _pageEpoch && scope == _scopeId) {
        _jumpingToMessage = false;
        if (!(_quoteSuppressTimer?.isActive ?? false)) {
          _suppressViewportAlerts = false;
        }
      }
    }
  }

  Future<void> _jumpToNextAlert() async {
    final MentionRecipientController? alerts = _effectiveAlerts;
    final ConversationRef? conversation = _alertConversation;
    if (alerts == null ||
        conversation == null ||
        _jumpingToMessage ||
        _revoked) {
      return;
    }
    final int epoch = _pageEpoch;
    final String scope = _scopeId;
    setState(() => _jumpingToMessage = true);
    _suppressViewportAlerts = true;
    _quoteSuppressTimer?.cancel();
    try {
      final Set<String> loadedIds = <String>{
        for (final ChatMessage m in _messages)
          if (m.id.isNotEmpty) m.id,
      };
      final AlertJumpResolution? resolution = await alerts
          .resolveNextJumpTarget(
            conversation: conversation,
            loadedMessageIds: loadedIds,
            resetCursor: true,
          );
      if (!mounted || epoch != _pageEpoch || scope != _scopeId) {
        return;
      }
      if (resolution == null) {
        _showJumpError('本会话没有未读提醒了');
        return;
      }
      final MessageContextRecord? contextRecord = resolution.context;
      if (contextRecord != null) {
        _avatars.ensureAccounts(
          contextRecord.items.map((ChatMessage m) => m.senderAccount),
        );
        setState(() {
          _mergeMessages(contextRecord.items);
        });
        widget.onMessagesChanged?.call(
          List<ChatMessage>.unmodifiable(_messages),
        );
      }
      final bool landed = await _scrollToMessage(
        resolution.alert.messageId,
        highlightKind: MessageHighlightKind.alert,
      );
      if (!mounted || epoch != _pageEpoch || scope != _scopeId) {
        return;
      }
      if (!landed) {
        _showJumpError('定位失败 · 未标记已读');
        return;
      }
      _suppressViewportAlerts = false;
      await _reportViewportVisibleAlerts();
    } on AuthFailure catch (failure) {
      if (mounted) {
        _showJumpError(failure.message);
      }
    } catch (_) {
      if (mounted) {
        _showJumpError('定位失败 · 未标记已读');
      }
    } finally {
      if (mounted && epoch == _pageEpoch && scope == _scopeId) {
        setState(() => _jumpingToMessage = false);
        _suppressViewportAlerts = false;
      }
    }
  }

  void _showJumpError(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  ChatMediaAccess _attachmentAccess(ChatMessage message) => ChatMediaAccess(
    chat: widget.chat,
    mediaId: message.attachment!.mediaId,
    messageId: message.id,
    conversation: message.conversation ?? _alertConversation,
    access: _access,
  );

  Future<void> _saveAs(ChatMessage message) async {
    final attachment = message.attachment!;
    final access = _attachmentAccess(message);
    if (_saveService.usesAndroidAttachmentStorage) {
      await _saveAndroidAttachment(attachment, access, chooseLocation: true);
      return;
    }
    try {
      final String? path = await MediaActions.pickSaveLocation(
        attachment.filename,
      );
      if (path == null) {
        return;
      }
      _setBusy(attachment.mediaId, true);
      final String saved = await widget.chat.saveAs(
        mediaId: attachment.mediaId,
        targetPath: path,
        access: access,
      );
      _snack('已保存到 $saved');
    } on AuthFailure catch (failure) {
      _snack(failure.message);
    } catch (_) {
      _snack('保存失败');
    } finally {
      _setBusy(attachment.mediaId, false);
    }
  }

  Future<void> _download(ChatMessage message) async {
    final attachment = message.attachment!;
    final access = _attachmentAccess(message);
    if (_saveService.usesAndroidAttachmentStorage) {
      await _saveAndroidAttachment(attachment, access, chooseLocation: false);
      return;
    }
    if (_busyMedia.contains(attachment.mediaId)) {
      return;
    }
    final epoch = _pageEpoch;
    _setBusy(attachment.mediaId, true);
    try {
      final String operationId = _coldAttachments.contains(message.id)
          ? newOperationId('ui-dl')
          : 'ui-dl-${cachePathToken('$_scopeId|${attachment.mediaId}')}';
      Future<DownloadTask> start(String id) => widget.chat.downloads.start(
        operationId: id,
        consumerSession: _consumerSession,
        mediaId: attachment.mediaId,
        attachment: attachment,
        loadOriginal: access.loadOriginal,
        requireAccess: access.requireAccess,
      );
      DownloadTask done = await _waitForDownload(await start(operationId));
      final path = done.actualPath;
      final generation = widget.chat.session.authGeneration;
      if (done.status == DownloadStatus.succeeded &&
          path != null &&
          generation != null &&
          !await File(path).exists()) {
        // The original task still records success after its cache is purged.
        final retryId = cachePathToken('$operationId|$generation');
        done = await _waitForDownload(await start('ui-dl-$retryId'));
      }
      if (done.status == DownloadStatus.succeeded) {
        if (mounted && epoch == _pageEpoch) {
          setState(() => _coldAttachments.remove(message.id));
        }
        _snack('已下载到 ${done.actualPath}');
      } else if (done.errorCode == 'sender_server_offline') {
        if (mounted && epoch == _pageEpoch) {
          setState(() => _coldAttachments.add(message.id));
        }
      } else {
        _snack('下载失败（${done.errorCode ?? '未知原因'}）');
      }
    } on AuthFailure catch (failure) {
      if (failure.code == 'sender_server_offline' &&
          mounted &&
          epoch == _pageEpoch) {
        setState(() => _coldAttachments.add(message.id));
      } else {
        _snack(failure.message);
      }
    } catch (_) {
      _snack('下载失败');
    } finally {
      _setBusy(attachment.mediaId, false);
    }
  }

  Future<void> _saveAndroidAttachment(
    Attachment attachment,
    ChatMediaAccess access, {
    required bool chooseLocation,
  }) async {
    if (_busyMedia.contains(attachment.mediaId)) {
      return;
    }
    _setBusy(attachment.mediaId, true);
    try {
      final MediaSaveResult result = await _saveService.saveAndroidAttachment(
        attachment,
        chooseLocation: chooseLocation,
        access: access,
      );
      if (result.status == MediaSaveStatus.cancelled) {
        return;
      }
      final Uri? uri = result.contentUri;
      _snack(
        result.message,
        action: uri == null
            ? null
            : SnackBarAction(
                label: '打开',
                onPressed: () async {
                  final String? message = await _saveService
                      .openAndroidAttachment(uri, attachment.mimeType);
                  if (message != null) {
                    _snack(message);
                  }
                },
              ),
      );
    } finally {
      _setBusy(attachment.mediaId, false);
    }
  }

  /// Local bytes are bound to the account that sent them. A different login
  /// cannot reuse them, and the short LRU keeps a burst of large sends bounded.
  void _rememberLocalPreviews(Map<String, Uint8List> previews) {
    if (previews.isEmpty) {
      return;
    }
    final String account;
    try {
      account = widget.chat.selfAccount;
    } on AuthFailure {
      return;
    }
    if (_localPreviewAccount != account) {
      _localPreviews.clear();
      _localPreviewOrder.clear();
      _localPreviewAccount = account;
    }
    previews.forEach((String mediaId, Uint8List bytes) {
      _localPreviews[mediaId] = bytes;
      _localPreviewOrder
        ..remove(mediaId)
        ..add(mediaId);
    });
    int totalBytes = _localPreviews.values.fold<int>(
      0,
      (int sum, Uint8List bytes) => sum + bytes.length,
    );
    while (_localPreviewOrder.length > _maxLocalPreviewEntries ||
        (totalBytes > _maxLocalPreviewBytes && _localPreviewOrder.isNotEmpty)) {
      final String evicted = _localPreviewOrder.removeAt(0);
      final Uint8List? bytes = _localPreviews.remove(evicted);
      if (bytes != null) {
        totalBytes -= bytes.length;
      }
    }
  }

  Uint8List? _localPreviewFor(String mediaId) {
    final String? account = _localPreviewAccount;
    if (account == null) {
      return null;
    }
    try {
      if (widget.chat.selfAccount != account) {
        return null;
      }
    } on AuthFailure {
      return null;
    }
    return _localPreviews[mediaId];
  }

  List<ChatMediaItem> _buildMediaItems() {
    return buildConversationMedia(
      messages: _messages,
      selfAccount: widget.chat.selfAccount,
      selfUserId: _selfUserId,
      selfName: '我',
      peerName: _displayName,
    );
  }

  /// The thumbnail token the bubble and the viewer route both use.
  ///
  /// It identifies the *occurrence* — this message, this content slot — not
  /// just the media. One image can legitimately appear in several messages
  /// (the same picture sent twice); the painted id alone would give two live
  /// `RepaintBoundary` tiles the same `GlobalKey`, and the transition would
  /// start from whichever one the framework last moved.
  String _mediaOriginToken(ChatMessage message, int? partIndex) {
    return 'media:${message.id}:${partIndex ?? 'attachment'}';
  }

  PhotoOrigin _photoOrigin(ChatMessage message, int partIndex) {
    final token = _mediaOriginToken(message, partIndex);
    return _photoOrigins.putIfAbsent(token, () => PhotoOrigin('chat:$token'));
  }

  GlobalKey _mediaOriginKey(String token) => _mediaOriginKeys.putIfAbsent(
    token,
    () => GlobalKey(debugLabel: 'chat-media-origin-$token'),
  );

  RenderRepaintBoundary? _visibleMediaOrigin(String token) {
    final RenderObject? origin = _mediaOriginKeys[token]?.currentContext
        ?.findRenderObject();
    final RenderObject? viewport = _listViewportKey.currentContext
        ?.findRenderObject();
    if (origin is! RenderRepaintBoundary ||
        !origin.attached ||
        !origin.hasSize ||
        origin.size.isEmpty ||
        viewport is! RenderBox ||
        !viewport.attached ||
        !viewport.hasSize) {
      return null;
    }
    final Rect originRect = origin.localToGlobal(Offset.zero) & origin.size;
    final Rect viewportRect =
        viewport.localToGlobal(Offset.zero) & viewport.size;
    return originRect.overlaps(viewportRect) ? origin : null;
  }

  Future<({Rect rect, ui.Image image})?> _captureOrigin(String token) async {
    final RenderRepaintBoundary? origin = _visibleMediaOrigin(token);
    if (origin == null) return null;
    final Rect rect = origin.localToGlobal(Offset.zero) & origin.size;
    try {
      final image = await origin.toImage(
        pixelRatio: MediaQuery.devicePixelRatioOf(context),
      );
      return (rect: rect, image: image);
    } catch (_) {
      // An origin that is painting or detached can still open with a fade.
      return null;
    }
  }

  bool _openingMedia = false;

  Future<void> _openMedia(ChatMessage message, int? partIndex) async {
    final Attachment? attachment = message.attachment;
    if (partIndex == null && attachment != null && attachment.opensExternally) {
      await _openAttachment(message);
      return;
    }
    final List<ChatMediaItem> items = _buildMediaItems();
    final int index = findConversationMediaIndex(
      items,
      messageId: message.id,
      partIndex: partIndex,
    );
    if (index < 0 || !mounted || _openingMedia || _revoked) return;
    final int epoch = _pageEpoch;
    final originAccess = ChatMediaAccess(
      chat: widget.chat,
      mediaId: items[index].mediaId,
      messageId: message.id,
      conversation: _alertConversation,
      access: _access,
    );
    if (originAccess.invalidated) return;
    final String token = _mediaOriginToken(message, partIndex);
    _openingMedia = true;
    try {
      final bool reduced = AppMotion.isReduced(context);
      final bool video = items[index].isVideo;
      final captured = !video || reduced ? null : await _captureOrigin(token);
      if (!mounted ||
          _revoked ||
          originAccess.invalidated ||
          epoch != _pageEpoch ||
          !_routeCurrent ||
          !widget.active) {
        captured?.image.dispose();
        return;
      }
      final String initialKey = items[index].key;
      String currentKey = initialKey;
      final Widget viewer = MediaViewer(
        items: items,
        initialIndex: index,
        chat: widget.chat,
        saveService: _saveService,
        sequenceComplete: _error == null,
        onPlayVideo: _playViewerVideo,
        onReload: _reloadMediaSequence,
        localPreviewFor: _localPreviewFor,
        inlineVideoSupported: widget.viewerInlineVideoSupported,
        conversation: _alertConversation,
        access: _access,
        onItemChanged: (item) => currentKey = item.key,
        originFor: (item) {
          final part = item.partIndex;
          return part == null || _revoked || epoch != _pageEpoch
              ? null
              : _photoOrigins[_mediaOriginToken(item.message, part)];
        },
      );
      await _runCoveringRoute(
        () => Navigator.of(context).push<void>(
          !video
              ? PhotoViewerRoute(
                  reduced: reduced,
                  pageBuilder: (_, _, _) => viewer,
                )
              : _ChatMediaRoute(
                  viewer: viewer,
                  captured: captured,
                  reduced: AppMotion.isReduced(context),
                  originValid: () {
                    if (!mounted ||
                        _revoked ||
                        originAccess.invalidated ||
                        epoch != _pageEpoch ||
                        currentKey != initialKey ||
                        !_messages.any(
                          (item) => item.identity == message.identity,
                        )) {
                      return false;
                    }
                    final RenderBox? origin = _visibleMediaOrigin(token);
                    return origin != null &&
                        (origin.localToGlobal(Offset.zero) & origin.size) ==
                            captured?.rect;
                  },
                ),
        ),
      );
    } finally {
      _openingMedia = false;
    }
  }

  Future<void> _openAttachment(ChatMessage message) async {
    final attachment = message.attachment!;
    final access = _attachmentAccess(message);
    final String mediaId = attachment.mediaId;
    if (_busyMedia.contains(mediaId)) {
      return;
    }
    final int pageEpoch = _pageEpoch;
    final String label = attachment.isPdf ? ' PDF' : '附件';
    void showFailure(String message) {
      if (pageEpoch == _pageEpoch) {
        _snack(message);
      }
    }

    _setBusy(mediaId, true);
    try {
      final bytes = await access.loadOriginal();
      if (mounted && pageEpoch == _pageEpoch) {
        await MediaActions.openAttachment(
          attachment,
          bytes,
          directory: await access.stagingDirectory(),
          requireAccess: access.requireAccess,
        );
      }
    } on AuthFailure catch (failure) {
      if (failure.code == 'sender_server_offline' &&
          mounted &&
          pageEpoch == _pageEpoch) {
        setState(() => _coldAttachments.add(message.id));
        return;
      }
      showFailure('无法打开$label。${failure.message}');
    } on PlatformException catch (error) {
      if (error.code == 'no_attachment_handler') {
        showFailure(
          attachment.isPdf
              ? '无法打开 PDF，请检查系统是否已安装 PDF 阅读器'
              : '无法打开附件，系统没有可处理此文件的应用',
        );
      } else {
        showFailure('无法打开$label，请重试');
      }
    } catch (_) {
      showFailure('无法打开$label，请重试');
    } finally {
      _setBusy(mediaId, false);
    }
  }

  Future<void> _playViewerVideo(ChatMediaItem item) async {
    final Attachment? attachment = item.message.attachment;
    if (attachment == null) {
      return;
    }
    await _play(attachment);
  }

  Future<({List<ChatMediaItem> items, bool complete})>
  _reloadMediaSequence() async {
    await _loadInitial(keepReadingPosition: true);
    return (items: _buildMediaItems(), complete: _error == null);
  }

  Future<DownloadTask> _waitForDownload(DownloadTask initial) async {
    DownloadTask task = initial;
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 120));
    while (!task.status.terminal && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final DownloadTask? next = await widget.chat.downloads.get(
        taskId: task.taskId,
        consumerSession: _consumerSession,
      );
      if (next == null) {
        break;
      }
      task = next;
    }
    return task;
  }

  Future<void> _play(Attachment attachment) async {
    if (_busyMedia.contains(attachment.mediaId)) {
      return;
    }
    _setBusy(attachment.mediaId, true);
    MediaStreamHandle? handle;
    try {
      // Opening the stream is the click action. Nothing is requested for the
      // original video before this method runs.
      handle = _isGroup && _access != null
          ? await widget.chat.mediaStreams.open(
              attachment.mediaId,
              conversation: _conversation,
              access: _access,
            )
          : await widget.chat.openMediaStream(attachment.mediaId);
      _streamHandles.add(handle);
      if (!mounted) {
        return;
      }
      if (attachment.kind == AttachmentKind.video &&
          (Platform.isAndroid || Platform.isIOS)) {
        await showDialog<void>(
          context: context,
          builder: (BuildContext context) => _VideoDialog(
            uri: handle!.uri,
            mediaId: attachment.mediaId,
            onClose: () => _closeStream(handle!),
          ),
        );
      } else {
        await (widget.openExternalStream ?? MediaActions.openUrl)(handle.uri);
        if (!mounted) {
          return;
        }
        final bool? stop = await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => _StreamingDialog(
            kind: attachment.kind,
            filename: attachment.filename,
          ),
        );
        if (stop ?? true) {
          await _closeStream(handle);
        }
      }
    } on AuthFailure catch (failure) {
      _snack(failure.message);
      if (handle != null) {
        await _closeStream(handle);
      }
    } catch (_) {
      _snack('无法打开在线播放流');
      if (handle != null) {
        await _closeStream(handle);
      }
    } finally {
      _setBusy(attachment.mediaId, false);
    }
  }

  Future<void> _closeStream(MediaStreamHandle handle) async {
    _streamHandles.remove(handle);
    await handle.close();
  }

  void _setBusy(String mediaId, bool value) {
    if (!mounted) {
      return;
    }
    setState(() {
      if (value) {
        _busyMedia.add(mediaId);
      } else {
        _busyMedia.remove(mediaId);
      }
    });
  }

  void _snack(String message, {SnackBarAction? action}) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message), action: action));
  }

  Presence get _presenceOfPeer => widget.presence == null
      ? widget._peer!.observablePresence
      : widget.presence!.valueFor(widget._peer!.identityKey) ??
            Presence.unknown;

  Future<void> _openHeaderProfile() async {
    final GroupConversationItem? group = widget.group;
    if (group != null) {
      final GroupService? groups = widget.groups;
      if (groups == null) {
        return;
      }
      await _runCoveringRoute(
        () => openGroupProfileByNumber(
          context,
          groupNumber: group.groupNumber,
          conversation: group.conversation,
          initialProfile: _liveGroupProfile,
          groups: groups,
          chat: widget.chat,
          profile: widget.profile,
          onOpenDirectChat: widget.onOpenDirectChat,
          onGroupsChanged: widget.onGroupsChanged,
        ),
      );
      return;
    }
    final ChatUser peer = widget._peer!;
    await _runCoveringRoute(
      () => openPersonProfile(
        context,
        account: peer.account,
        gateway: widget.profile,
        directoryUser: peer.userId == null ? null : peer,
        conversationPreference: switch ((_notifications, _alertConversation)) {
          (final runtime?, final ref?) => ConversationMuteControl(
            key: ValueKey(ref),
            preferences: runtime.preferences,
            conversation: ref,
          ),
          _ => null,
        },
      ),
    );
  }

  Future<void> _openChatPersonProfile(String account, {String? userId}) async {
    if (_modalCovers > 0 || _revoked || account.isEmpty) return;
    ChatUser? contact;
    final int epoch = _pageEpoch;
    if (widget.chat.api.application) {
      final String? id = userId ?? _mentionedUserIds[account];
      if (id == null) return;
      try {
        contact = await widget.chat.resolveDirectoryContact(
          ChatUser(
            account: account,
            userId: id,
            username: '',
            avatarUrl: '',
            avatarVersion: '',
            presence: Presence.offline,
          ),
        );
      } on AuthFailure catch (failure) {
        if (mounted) _snack(failure.message);
        return;
      }
      if (!mounted || _revoked || epoch != _pageEpoch || contact == null) {
        return;
      }
    }
    await _runCoveringRoute(
      () => openPersonProfile(
        context,
        account: account,
        gateway: widget.profile,
        directoryUser: contact,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final voice = VoiceCallScope.of(context);
    final voiceUser = widget._peer?.userId;
    final double keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    // Opening the keyboard while the reader is already at the end keeps the
    // newest message above the composer; opening it in history only shrinks
    // the viewport and leaves the reading position untouched.
    if (keyboardInset != _lastKeyboardInset) {
      final bool opening = keyboardInset > _lastKeyboardInset;
      _lastKeyboardInset = keyboardInset;
      // Re-pin on every metrics change while the inset animates, otherwise the
      // first frame would target the old height and the bubble would drift.
      _pinBottomOnKeyboard = opening && _isNearBottom;
      if (opening && _isNearBottom) {
        _scrollToBottom(animate: false, force: true);
      }
    }
    final MentionRecipientController? alerts = _effectiveAlerts;
    final ConversationRef? alertConv = _alertConversation;
    final UnreadAlert? latestAlert =
        (alerts != null && alertConv != null && !_revoked)
        ? alerts.latestAlertFor(alertConv.id)
        : null;
    final int alertJumpCount =
        (alerts != null && alertConv != null && !_revoked)
        ? alerts.unreadAlertMessageCountFor(alertConv.id)
        : 0;
    final String? readOnlyMessage = switch (_effectiveSendCapability) {
      SendCapability(canSend: false, :final message) => message,
      _ => null,
    };
    final announcement = _latestAnnouncement;
    final showAnnouncement =
        announcement != null &&
        !_revoked &&
        widget.chat.dismissedGroupAnnouncements[_scopeId] != announcement.id;
    final preferences = _notifications?.preferences;
    return Scaffold(
      backgroundColor: AppColors.chatPaper,
      // The inset is applied to the whole chat column below, not by resizing
      // only the composer: the transcript and the input rise together while
      // the AppBar stays where it is.
      resizeToAvoidBottomInset: false,
      appBar: ChatHeader(
        displayName: _displayName,
        chat: widget.chat,
        sourceRef: widget.group?.groupRef ?? widget._peer?.userRef,
        peerNumber: widget._peer?.account,
        toolbarHeight: ChatHeader.heightFor(context),
        isGroup: _isGroup,
        avatarBytes: _isGroup
            ? _groupAvatarBytes
            : _avatars.bytesFor(widget._peer!.identityKey),
        avatarLoading:
            !_isGroup && _avatars.isLoading(widget._peer!.identityKey),
        avatarSemanticLabel: _isGroup
            ? '查看群 $_displayName 的资料'
            : '查看 $_displayName 的资料',
        onAvatarTap: _openHeaderProfile,
        onRefresh: _revoked ? null : _refreshFromHeader,
        showVoiceActions: !_isGroup && voice != null,
        onVoiceCall:
            voice == null ||
                voiceUser == null ||
                _revoked ||
                voice.call != null ||
                voice.inviting
            ? null
            : () {
                final messages = _messages.reversed.where(
                  (message) => !message.isSystem && message.callRecord == null,
                );
                final latest = messages.firstOrNull;
                final text = latest?.parts
                    .whereType<TextPart>()
                    .map((part) => part.text)
                    .join()
                    .trim();
                unawaited(
                  voice.inviteUser(
                    voiceUser,
                    _alertConversation,
                    _displayName,
                    recentMessage: text == null || text.isEmpty ? null : text,
                  ),
                );
              },
        onAnnouncements: _isGroup && !_revoked && widget.chat.api.application
            ? _openAnnouncements
            : null,
        groupNumber: widget.group?.groupNumber,
        groupCounts: _groupCounts,
        groupCountsLoading: _groupCountsLoading,
        peerPresence: _isGroup ? null : _presenceOfPeer,
        statusTrailing: preferences == null || alertConv == null
            ? null
            : ListenableBuilder(
                listenable: preferences,
                builder: (context, child) => preferences.muted(alertConv)
                    ? child!
                    : const SizedBox.shrink(),
                child: const Padding(
                  padding: EdgeInsetsDirectional.only(start: AppSpacing.xs),
                  child: Icon(
                    Icons.notifications_off_outlined,
                    color: AppColors.inkMuted,
                    size: AppSpacing.md,
                    semanticLabel: '消息免打扰',
                  ),
                ),
              ),
        embedded: widget.embedded,
        leading: widget.leading,
      ),
      body: Padding(
        key: ChatPage.keyboardBodyKey,
        padding: EdgeInsets.only(bottom: keyboardInset),
        child: Stack(
          children: [
            Column(
              children: [
                if (showAnnouncement) _announcementStrip(announcement),
                if (_isGroup && readOnlyMessage != null)
                  Semantics(
                    key: ChatPage.sendDisabledReasonKey,
                    liveRegion: true,
                    child: Container(
                      decoration: const BoxDecoration(
                        color: AppColors.warningSurface,
                        border: Border(
                          bottom: BorderSide(color: AppColors.warningBorder),
                        ),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.md,
                        vertical: AppSpacing.sm,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          const Icon(
                            Icons.lock_outline_rounded,
                            size: 16,
                            color: AppColors.warning,
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: Text(
                              readOnlyMessage,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: AppColors.warning),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints box) {
                      final bool compactJump =
                          MediaQuery.sizeOf(context).width < 600;
                      final double jumpTop = (box.maxHeight * 0.30).clamp(
                        12.0,
                        math.max(12.0, box.maxHeight - 56.0),
                      );
                      return Stack(
                        children: <Widget>[
                          Positioned.fill(
                            child: KeyedSubtree(
                              key: _listViewportKey,
                              child: _buildBody(),
                            ),
                          ),
                          if (latestAlert != null && alertJumpCount > 0)
                            Positioned(
                              right: compactJump ? 12 : 18,
                              top: jumpTop,
                              child: FloatingAlertJumpButton(
                                latestAlert: latestAlert,
                                unreadMessageCount: alertJumpCount,
                                compact: compactJump,
                                loading: _jumpingToMessage,
                                onTap: _jumpToNextAlert,
                              ),
                            ),
                          if (_unseenNew > 0)
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: AppSpacing.sm,
                              child: Center(
                                child: _NewMessagesPill(
                                  count: _unseenNew,
                                  onTap: _goToLatest,
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ),
                if (!_isGroup && readOnlyMessage != null)
                  Semantics(
                    liveRegion: true,
                    child: ChatSystemEntry(
                      key: ChatPage.sendDisabledReasonKey,
                      text: readOnlyMessage,
                    ),
                  ),
                ChatComposer(
                  key: ValueKey<String>('chat-composer-$_scopeId'),
                  chat: widget.chat,
                  peerAccount: widget._peer?.account ?? '',
                  conversation: _conversation,
                  shared: widget.shared,
                  groups: widget.groups,
                  profile: widget.profile,
                  draftKey: _scopeId,
                  conversationName: _displayName,
                  latestMessage: () => _messages.lastOrNull,
                  coverTranscript: _runCoveringRoute<void>,
                  enabled: _canSend,
                  onSendFailure: _onSendFailure,
                  selfUserId: _selfUserId,
                  clipboard: widget.clipboard,
                  coverExtractor: widget.coverExtractor,
                  controller: _composerController,
                  onSent: _onSent,
                  onSentOperations: _onSentOperations,
                  onPendingChanged: _onPendingChanged,
                  onReplyTargetChanged: (ReplyQuote? target) {
                    if (mounted) {
                      setState(() {
                        _composingReplyTargetId = target?.messageId;
                      });
                    }
                  },
                ),
              ],
            ),
            if (showAnnouncement)
              Positioned(
                top: 0,
                right: 0,
                child: SizedBox.square(
                  dimension: 48,
                  child: IconButton(
                    tooltip: '收起群公告',
                    onPressed: () => setState(() {
                      widget.chat.dismissedGroupAnnouncements[_scopeId] =
                          announcement.id;
                    }),
                    icon: const Padding(
                      padding: EdgeInsets.only(bottom: 8),
                      child: Icon(Icons.close_rounded, size: 18),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_canConfirmDisplayed && _loading && _messages.isEmpty) {
      return const Center(
        child: AppBusyIndicator(size: null, semanticLabel: '正在加载'),
      );
    }
    if (_error != null && _messages.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(
                Icons.chat_bubble_outline_rounded,
                size: 36,
                color: AppColors.inkMuted,
              ),
              const SizedBox(height: AppSpacing.md),
              Text(
                _error!,
                key: ChatPage.errorKey,
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppColors.inkMuted),
              ),
              const SizedBox(height: AppSpacing.md),
              OutlinedButton(
                onPressed: _refreshFromHeader,
                child: const Text('重新加载'),
              ),
            ],
          ),
        ),
      );
    }
    final bool hasVisiblePending = _pending.any(
      (PendingSend item) => !_committedOperations.contains(item.operationId),
    );
    if (_messages.isEmpty && !hasVisiblePending) {
      return AppEmptyState(
        icon: Icons.chat_bubble_outline_rounded,
        title: _isGroup ? '$_displayName 还没有消息' : '和 $_displayName 还没有消息',
        titleKey: ChatPage.emptyKey,
        message: _canSend ? '发一条消息，开始聊天。' : null,
      );
    }
    final List<_TimelineEntry> entries = <_TimelineEntry>[
      for (final ChatMessage message in _messages)
        _TimelineEntry(
          message: message,
          operationId:
              message.operationId ?? _operationByMessage[message.identity],
        ),
      for (final PendingSend pending in _pending)
        if (!_committedOperations.contains(pending.operationId))
          _TimelineEntry(
            message: pending.message,
            operationId: pending.operationId,
            pending: pending,
          ),
    ];
    final quoteSenderIds = {
      for (final message in _messages)
        if (!message.isSystem && !message.isRecalled)
          message.id: message.senderId,
    };
    bool sameRun(int left, int right) {
      if (entries[left].message.isSystem || entries[right].message.isSystem) {
        return false;
      }
      return continuesMessageRun(
        entries[left].message.senderKey,
        entries[left].message.createdAt,
        entries[right].message.senderKey,
        entries[right].message.createdAt,
      );
    }

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final layout = (constraints.biggest, MediaQuery.textScalerOf(context));
        if (_transcriptLayout != null &&
            _transcriptLayout != layout &&
            !_jumpingToMessage &&
            _isNearBottom) {
          _scrollToBottom(force: true);
        }
        _transcriptLayout = layout;
        final bool desktop = widget.desktopLayout;
        final double inset = desktop ? _desktopTranscriptInset : AppSpacing.md;
        final double messageArea = constraints.maxWidth - 2 * inset;
        final double desktopContentWidth = math.max(
          0,
          messageArea - _desktopAvatarAllowance,
        );
        final double mediaMaxWidth = desktop
            ? math.min(420, desktopContentWidth)
            : math.max(
                120,
                math.min(
                  420,
                  math.min(messageArea, _readingColumnMaxWidth) * 0.66,
                ),
              );
        final List<Widget> timeline = <Widget>[
          // Older pages land above the first bubble; without a row here the
          // list looks frozen at the top while the request is in flight.
          if (_loadingOlder)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: AppBusyIndicator(),
                ),
              ),
            ),
        ];
        final ConversationRef? alertConv = _alertConversation;
        final Map<String, UnreadAlert> alertsById =
            (_effectiveAlerts != null && alertConv != null && !_revoked)
            ? _effectiveAlerts!.alertsByMessageFor(alertConv.id)
            : const <String, UnreadAlert>{};
        DateTime? previousTime;
        String? previousSender;
        // Count across the merged history, before the sliver lays out any rows.
        int messagesSinceTimeLabel = 0;
        for (int index = 0; index < entries.length; index += 1) {
          final _TimelineEntry entry = entries[index];
          final ChatMessage message = entry.message;
          final _TimeLabelSeed? seed = entry.pending == null
              ? _timeLabelSeeds[message.position]
              : null;
          if (seed != null) {
            previousTime = seed.previousTime;
            previousSender = seed.previousSender;
            messagesSinceTimeLabel = seed.count;
          }
          final String rowId = entry.operationId ?? message.identity;
          final bool highlighted = _highlightedMessageId == message.id;
          if (message.isSystem) {
            timeline.add(
              _readingColumn(
                key: _messageColumnKey(rowId),
                child: KeyedSubtree(
                  key: _rowKeyFor(message.identity),
                  child: ChatSystemEntry(
                    key: ValueKey<String>('chat-system-${message.identity}'),
                    text: message.systemText ?? '',
                    highlighted: highlighted,
                  ),
                ),
              ),
            );
            continue;
          }
          if (message.isRecalled) {
            final info = message.recall!;
            final reedit = _reedit[message.id];
            final sender = message.senderUsername ?? _displayName;
            final actorIsSender = info.by == message.senderId;
            final actorIsSelf = info.by == _selfUserId;
            final label = message.recallState == 'pending'
                ? '撤回待确认'
                : info.byName.isEmpty
                ? '消息已撤回'
                : actorIsSender && actorIsSelf
                ? '你撤回了一条消息'
                : actorIsSender
                ? '$sender 刚才撤回了一条消息'
                : '$sender 的消息被 ${info.byName} 撤回了';
            timeline.add(
              _readingColumn(
                key: _messageColumnKey(rowId),
                child: KeyedSubtree(
                  key: _rowKeyFor(message.identity),
                  child: ChatRecallEntry(
                    label: label,
                    deadline: reedit?.deadline,
                    onReedit: reedit == null
                        ? null
                        : () {
                            if (!_canSend ||
                                !DateTime.now().isBefore(reedit.deadline)) {
                              return;
                            }
                            _composerController.reedit(reedit.text);
                            setState(() => _reedit.remove(message.id));
                            _scheduleReeditExpiry();
                          },
                  ),
                ),
              ),
            );
            continue;
          }
          final bool committed = entry.pending == null;
          final bool runStart = index == 0 || !sameRun(index - 1, index);
          final bool runEnd =
              index == entries.length - 1 || !sameRun(index, index + 1);
          if (committed) {
            messagesSinceTimeLabel += 1;
            final bool firstOfDay = shouldShowDaySeparator(
              previousTime,
              message.createdAt,
            );
            if (firstOfDay ||
                messagesSinceTimeLabel == _timeLabelInterval ||
                _hasTimeGap(previousTime, previousSender, message)) {
              messagesSinceTimeLabel = 0;
              final String label = firstOfDay
                  ? '${formatDaySeparator(message.createdAt)} '
                        '${formatClockTime(message.createdAt)}'
                  : formatClockTime(message.createdAt);
              timeline.add(
                _readingColumn(
                  key: ValueKey<String>('chat-time-column-${message.identity}'),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.only(
                        top: AppSpacing.smPlus,
                        bottom: AppSpacing.xs,
                      ),
                      child: Text(
                        label,
                        textAlign: TextAlign.center,
                        key: ChatPage.groupTimeKey,
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(color: AppColors.chatTime),
                      ),
                    ),
                  ),
                ),
              );
            }
            previousTime = message.createdAt;
            previousSender = message.senderKey;
          }
          final Attachment? attachment = message.attachment;
          final bool pendingFirstFrame =
              entry.pending != null &&
              !_pendingEntered.contains(entry.operationId);
          final SendFeedbackState? displayedSendState = entry.pending?.state;
          final bool statusUnconfirmed =
              entry.pending?.state == SendFeedbackState.failed &&
              !_confirmedFailedOperations.contains(entry.operationId);
          final voice = VoiceCallScope.of(context);
          final record = message.callRecord;
          final Widget bubble = record != null
              ? VoiceRecordBubble(
                  key: ValueKey<String>('chat-bubble-$rowId'),
                  record: record,
                  time: formatClockTime(message.createdAt),
                  onCall:
                      voice == null ||
                          voice.call != null ||
                          voice.inviting ||
                          _revoked
                      ? null
                      : () => voice.redial(
                          record,
                          _alertConversation,
                          _displayName,
                        ),
                )
              : MessageBubble(
                  key: ValueKey<String>('chat-bubble-$rowId'),
                  message: message,
                  selfAccount: widget.chat.selfAccount,
                  selfUserId: _selfUserId,
                  peerUsername: (message.senderUsername?.isNotEmpty ?? false)
                      ? message.senderUsername!
                      : _displayName,
                  chat: widget.chat,
                  mediaConversation: _alertConversation,
                  mediaAccess: _access,
                  avatars: _avatars,
                  senderAvatarKey: !_isGroup && !_isMine(message)
                      ? widget._peer?.identityKey
                      : null,
                  showSenderName: _isGroup,
                  loadedQuoteSenderId:
                      quoteSenderIds[message.replyTo?.messageId],
                  busy:
                      committed &&
                      attachment != null &&
                      _busyMedia.contains(attachment.mediaId),
                  sendState: displayedSendState,
                  waitingForNetwork: entry.pending?.waitingForNetwork ?? false,
                  senderOffline: _coldAttachments.contains(message.id),
                  statusUnconfirmed: statusUnconfirmed,
                  onRetry:
                      _canSend &&
                          entry.pending?.state == SendFeedbackState.failed
                      ? () =>
                            _composerController.retryFailed(entry.operationId!)
                      : null,
                  onReply: committed && _canSend
                      ? () => _enterReply(message)
                      : null,
                  onRecall: committed
                      ? () => unawaited(_recall(message))
                      : null,
                  canRecall: committed ? () => _canRecall(message) : null,
                  recallDeadline: _recallDeadline(message),
                  onTapQuote: committed ? _jumpToQuotedOriginal : null,
                  highlightKind: committed && highlighted
                      ? _highlightedKind
                      : null,
                  composingReplyTarget:
                      committed && _composingReplyTargetId == message.id,
                  showAvatar: runStart,
                  isRunEnd: runEnd,
                  originKeyFor: (ChatMessage message, int? partIndex) =>
                      partIndex == null
                      ? _mediaOriginKey(_mediaOriginToken(message, partIndex))
                      : null,
                  photoOriginFor: committed ? _photoOrigin : null,
                  onSaveAs: committed && attachment != null
                      ? () => _saveAs(message)
                      : null,
                  onDownload: committed && attachment != null
                      ? () => _download(message)
                      : null,
                  onPlay:
                      committed &&
                          attachment != null &&
                          attachment.kind != AttachmentKind.other
                      ? () => _play(attachment)
                      : null,
                  onOpenMedia: committed ? _openMedia : null,
                  onAvatarTap: !_isGroup && !_isMine(message)
                      ? _openHeaderProfile
                      : !message.isSystem &&
                            message.senderAccount.isNotEmpty &&
                            !_isMine(message)
                      ? () => _openChatPersonProfile(
                          message.senderAccount,
                          userId: message.senderId,
                        )
                      : null,
                  prepareAvatarMention:
                      committed && _isGroup && _canSend && !_isMine(message)
                      ? () => _composerController.prepareAvatarMention(message)
                      : null,
                  onMentionTap: committed && _isGroup && !_revoked
                      ? _openChatPersonProfile
                      : null,
                  duplicateMentionNames: _duplicateMentionNames,
                  localMediaPreview: _previewFor,
                  mediaMaxWidth: mediaMaxWidth,
                  bubbleMaxWidth: desktop
                      ? math.min(640, desktopContentWidth)
                      : null,
                  unreadAlert: committed ? alertsById[message.id] : null,
                );
          timeline.add(
            _readingColumn(
              // The keyed wrapper (not the inner row) is the ListView child, so a
              // day separator inserted above must not recreate the message element
              // and reset its entrance/feedback state.
              key: _messageColumnKey(rowId),
              child: Padding(
                key: ValueKey<String>('chat-row-$rowId'),
                padding: EdgeInsets.only(
                  top: runStart ? AppSpacing.smPlus : AppSpacing.xs,
                ),
                child: MessageEntrance(
                  key: ValueKey<String>('chat-entrance-$rowId'),
                  animate: entry.pending != null
                      ? pendingFirstFrame
                      : _animateIdentities.contains(message.identity),
                  child: KeyedSubtree(
                    key: committed ? _rowKeyFor(message.identity) : null,
                    child: bubble,
                  ),
                ),
              ),
            ),
          );
        }
        final Set<String> consumedIdentities = Set<String>.of(
          _animateIdentities,
        );
        final Set<String> consumedPending = <String>{
          for (final _TimelineEntry entry in entries)
            if (entry.pending != null &&
                !_pendingEntered.contains(entry.operationId))
              entry.operationId!,
        };
        if (consumedIdentities.isNotEmpty || consumedPending.isNotEmpty) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _animateIdentities.removeAll(consumedIdentities);
            _pendingEntered.addAll(consumedPending);
          });
        }
        // The transcript scrolls as the full-width chat pane. Constraining the
        // ListView itself to the reading column made the desktop scrollbar sit at
        // the column edge and dropped wheel input over the side gutters (DEA-478);
        // the column cap now applies to each row instead.
        return NotificationListener<ScrollMetricsNotification>(
          onNotification: (ScrollMetricsNotification notification) {
            if (_pinBottomOnKeyboard) {
              _scrollToBottom(animate: false, force: true);
            }
            return false;
          },
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: _ChatTimeline(
              key: ChatPage.listKey,
              sliverKey: _timelineSliverKey,
              controller: _scrollController,
              padding: EdgeInsets.fromLTRB(
                inset,
                AppSpacing.md,
                inset,
                AppSpacing.lg,
              ),
              children: timeline,
            ),
          ),
        );
      },
    );
  }

  /// Keeps each row inside its reading column and the scroll viewport full width.
  Widget _readingColumn({Key? key, required Widget child}) {
    return Center(
      key: key,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: widget.desktopLayout
              ? double.infinity
              : _readingColumnMaxWidth,
        ),
        child: child,
      ),
    );
  }
}

/// Floating announcement for messages that arrived while the reader was in
/// history. It deliberately sits above the composer instead of moving the list.
class _NewMessagesPill extends StatelessWidget {
  const _NewMessagesPill({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.accentDeep,
      borderRadius: BorderRadius.circular(999),
      elevation: 3,
      child: InkWell(
        key: ChatPage.newMessagesKey,
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(
                Icons.arrow_downward_rounded,
                size: 16,
                color: AppColors.surface,
              ),
              const SizedBox(width: 4),
              Text(
                '$count 条新消息',
                style: const TextStyle(
                  color: AppColors.surface,
                  fontSize: AppFontSize.meta,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One row in the visible timeline: a committed message or a local pending one.
/// Keeps the exact tapped thumbnail alive through the transition.
class _ChatMediaRoute extends PageRouteBuilder<void> {
  _ChatMediaRoute({
    required Widget viewer,
    required this.captured,
    required this.originValid,
    required bool reduced,
  }) : super(
         fullscreenDialog: true,
         transitionDuration: reduced
             ? AppMotion.instant
             : AppMotion.sharedMedia,
         reverseTransitionDuration: reduced
             ? AppMotion.instant
             : AppMotion.sharedMediaExit,
         pageBuilder: (_, _, _) => viewer,
       );

  final ({Rect rect, ui.Image image})? captured;
  final bool Function() originValid;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final bool reduced = AppMotion.isReduced(context);
    final AnimationController motion = controller!;
    motion.duration = reduced ? AppMotion.instant : AppMotion.sharedMedia;
    motion.reverseDuration = reduced
        ? AppMotion.instant
        : AppMotion.sharedMediaExit;
    if (reduced && motion.isAnimating) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted &&
            AppMotion.isReduced(context) &&
            motion.isAnimating) {
          motion.value = motion.status == AnimationStatus.reverse ? 0 : 1;
        }
      });
    }
    final Animation<double> eased = animation.drive(
      CurveTween(curve: AppMotion.out),
    );
    final source = captured;
    if (source == null) {
      return FadeTransition(
        opacity: reduced ? const AlwaysStoppedAnimation<double>(1) : eased,
        child: child,
      );
    }
    final Size screen = MediaQuery.sizeOf(context);
    final Size fitted = applyBoxFit(
      BoxFit.contain,
      source.rect.size,
      screen,
    ).destination;
    final Rect destination = Alignment.center.inscribe(
      fitted,
      Offset.zero & screen,
    );
    return AnimatedBuilder(
      key: ChatPage.mediaTransitionKey,
      animation: eased,
      child: child,
      builder: (context, child) {
        final double progress = reduced ? 1 : eased.value;
        final bool fly = progress < 1 && originValid();
        final double reveal = fly
            ? ((progress - 0.45) / 0.55).clamp(0, 1)
            : progress;
        return Stack(
          children: [
            Positioned.fill(
              child: ColoredBox(
                color: fly
                    ? Colors.black.withValues(alpha: progress)
                    : Colors.transparent,
              ),
            ),
            Positioned.fill(
              child: Opacity(opacity: reveal, child: child),
            ),
            if (fly)
              Positioned.fromRect(
                rect: Rect.lerp(source.rect, destination, progress)!,
                child: IgnorePointer(
                  child: RawImage(image: source.image, fit: BoxFit.contain),
                ),
              ),
          ],
        );
      },
    );
  }

  @override
  void dispose() {
    captured?.image.dispose();
    super.dispose();
  }
}

class _ChatTimeline extends ListView {
  _ChatTimeline({
    super.key,
    super.controller,
    super.padding,
    required super.children,
    required this.sliverKey,
  }) : super(physics: const _ChatViewportPhysics());

  final GlobalKey sliverKey;

  @override
  Widget buildChildLayout(BuildContext context) =>
      SliverList(key: sliverKey, delegate: childrenDelegate);
}

/// A composer/IME resize keeps the end pinned only when it was the anchor.
class _ChatViewportPhysics extends ScrollPhysics {
  const _ChatViewportPhysics({super.parent});

  @override
  _ChatViewportPhysics applyTo(ScrollPhysics? ancestor) =>
      _ChatViewportPhysics(parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    if (!isScrolling &&
        oldPosition.viewportDimension != newPosition.viewportDimension &&
        oldPosition.extentAfter <= 0.5 &&
        !oldPosition.outOfRange) {
      return newPosition.maxScrollExtent;
    }
    return super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
  }
}

typedef _TimeLabelSeed = ({
  DateTime? previousTime,
  String? previousSender,
  int count,
});

class _TimelineEntry {
  const _TimelineEntry({required this.message, this.operationId, this.pending});

  final ChatMessage message;
  final String? operationId;
  final PendingSend? pending;
}

class _VideoDialog extends StatefulWidget {
  const _VideoDialog({
    required this.uri,
    required this.mediaId,
    required this.onClose,
  });

  final Uri uri;
  final String mediaId;
  final Future<void> Function() onClose;

  @override
  State<_VideoDialog> createState() => _VideoDialogState();
}

class _VideoDialogState extends State<_VideoDialog> {
  VideoPlayerController? _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    final VideoPlayerController controller = VideoPlayerController.networkUrl(
      widget.uri,
    );
    _controller = controller;
    try {
      await controller.initialize();
      if (!mounted) {
        return;
      }
      await controller.play();
      setState(() {
        _error = null;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = '在线播放初始化失败，请重试';
      });
    }
  }

  Future<void> _retry() async {
    await _controller?.dispose();
    _controller = null;
    setState(() {
      _error = null;
    });
    await _initialize();
  }

  Future<void> _cancel() async {
    await widget.onClose();
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    unawaited(widget.onClose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final VideoPlayerController? controller = _controller;
    return Dialog(
      child: AspectRatio(
        aspectRatio: controller != null && controller.value.isInitialized
            ? controller.value.aspectRatio
            : 16 / 9,
        child: Stack(
          children: <Widget>[
            Positioned.fill(
              child: _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(AppSpacing.lg),
                        child: Text(
                          _error!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: AppColors.inkMuted),
                        ),
                      ),
                    )
                  : controller != null && controller.value.isInitialized
                  ? GestureDetector(
                      onTap: () {
                        if (controller.value.isPlaying) {
                          controller.pause();
                        } else {
                          controller.play();
                        }
                        setState(() {});
                      },
                      child: Stack(
                        alignment: Alignment.center,
                        children: <Widget>[
                          VideoPlayer(controller),
                          if (!controller.value.isPlaying)
                            const Icon(
                              Icons.play_circle_fill,
                              size: 56,
                              color: Colors.white70,
                            ),
                        ],
                      ),
                    )
                  : const Center(
                      child: AppBusyIndicator(
                        size: null,
                        semanticLabel: '正在加载',
                      ),
                    ),
            ),
            Positioned(
              top: 4,
              right: 4,
              child: IconButton(
                tooltip: '取消',
                onPressed: _cancel,
                icon: const Icon(Icons.close_rounded),
              ),
            ),
            if (_error != null)
              Positioned(
                bottom: 8,
                left: 8,
                child: TextButton(onPressed: _retry, child: const Text('重试')),
              ),
          ],
        ),
      ),
    );
  }
}

class _StreamingDialog extends StatelessWidget {
  const _StreamingDialog({required this.kind, required this.filename});

  final AttachmentKind kind;
  final String filename;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('在线播放'),
      content: Text(
        kind == AttachmentKind.video
            ? '正在通过本机回环流播放 $filename。视频原始文件不会被预先下载。'
            : '正在使用系统播放器打开 $filename 的在线流。',
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('继续播放'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('停止'),
        ),
      ],
    );
  }
}
