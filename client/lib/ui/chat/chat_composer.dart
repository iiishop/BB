import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/group_models.dart';
import '../../services/chat_service.dart';
import '../../services/chat_markdown_syntax.dart';
import '../../services/group_mention_controller.dart';
import '../../services/group_service.dart';
import '../../services/install_safety_gate.dart';
import '../../services/media_source.dart';
import '../../services/profile_service.dart';
import 'chat_drafts.dart';
import '../media/photo_format.dart';
import '../widgets/app_overlays.dart';
import 'chat_format.dart';
import 'chat_reply_helpers.dart';
import 'clipboard_paste.dart';
import 'media_actions.dart';
import 'mention_widgets.dart';
import 'markdown_focus_editor.dart';
import 'pending_send.dart';

/// Lets the chat page retry one failed item from its bubble or coordinate the
/// active reply quote target.
///
/// The composer still owns the operation plan so a retry reuses the exact same
/// operation id and cannot double-send.
class ChatComposerController {
  _ChatComposerState? _state;

  void _attach(_ChatComposerState state) {
    _state = state;
  }

  void _detach(_ChatComposerState state) {
    if (identical(_state, state)) {
      _state = null;
    }
  }

  bool get canRetry => _state?._failed.isNotEmpty ?? false;

  ReplyQuote? get replyTarget => _state?._replyTarget;

  void setReplyTarget(ReplyQuote target) {
    _state?._setReplyTarget(target);
  }

  void clearReplyTarget() {
    _state?._clearReplyTarget();
  }

  void reedit(String text) {
    final state = _state;
    if (state == null || !state.mounted || !state.widget.enabled) return;
    state._insertAtSelection(text);
    state._focus.requestFocus();
    state._persistDraft();
  }

  VoidCallback? prepareAvatarMention(ChatMessage message) =>
      _state?._prepareAvatarMention(message);

  void discardConversationDraft() {
    final _ChatComposerState? state = _state;
    if (state == null || !state.mounted) return;
    state._change(() {
      state._controller.clear();
      state._parts.clear();
      state._attachments.clear();
      state._pending.clear();
      state._failed.clear();
      state._replyTarget = null;
      state._mentionController.clear();
    });
    state._persistDraft();
  }

  Future<void> retryFailed(String operationId) async {
    final _ChatComposerState? state = _state;
    if (state == null || !state.mounted) {
      return;
    }
    await state._retryOne(operationId);
  }

  /// The server operation was verified as committed; the local failure entry
  /// and its retry affordance must disappear.
  void forgetCommittedOperation(String operationId) {
    _state?._forgetCommittedOperation(operationId);
  }
}

/// Ordered composer: text and images keep their insertion order; videos,
/// PDFs and other files are independent attachment messages.
class ChatComposer extends StatefulWidget {
  const ChatComposer({
    super.key,
    required this.chat,
    required this.peerAccount,
    required this.onSent,
    this.onSentOperations,
    this.onPendingChanged,
    this.onReplyTargetChanged,
    this.controller,
    this.enabled = true,
    this.onSendFailure,
    this.selfUserId,
    this.clipboard = const PlatformClipboardMediaReader(),
    this.coverExtractor = defaultVideoCoverExtractor,
    this.conversation,
    this.shared,
    this.groups,
    this.profile,
    this.draftKey,
    this.conversationName,
    this.latestMessage,
    this.coverTranscript,
  });

  final ChatService chat;
  final String peerAccount;
  final ConversationRef? conversation;
  final SharedConversationService? shared;
  final GroupService? groups;
  final ProfileGateway? profile;
  final String? draftKey;
  final String? conversationName;
  final ChatMessage? Function()? latestMessage;
  final Future<void> Function(Future<void> Function())? coverTranscript;

  /// Successful messages plus the local bytes already held for body images,
  /// keyed by the committed media id.
  final void Function(
    List<ChatMessage> messages,
    Map<String, Uint8List> localPreviews,
  )
  onSent;

  /// Successful operations paired with the committed messages, so the chat
  /// page can keep one bubble element from "sending" to "sent".
  final void Function(List<SentOperation> operations)? onSentOperations;

  /// Snapshot of local bubbles that have not settled yet (sending or failed).
  final void Function(List<PendingSend> pending)? onPendingChanged;

  /// Notified when the quoted reply target enters or clears.
  final ValueChanged<ReplyQuote?>? onReplyTargetChanged;

  final ChatComposerController? controller;
  final bool enabled;
  final ValueChanged<AuthFailure>? onSendFailure;
  final String? selfUserId;
  final ClipboardMediaReader clipboard;

  /// Product default is the real ffmpeg/platform extractor; the seam lets
  /// widget tests observe the picked path/bytes without replacing the UI flow.
  final VideoCoverExtractorFn coverExtractor;

  static const Key inputKey = Key('chat-composer-input');
  static const expandKey = Key('chat-composer-expand');
  static const collapseKey = Key('chat-composer-collapse');
  static const contextKey = Key('chat-composer-context');
  static const Key sendKey = Key('chat-composer-send');
  static const Key imageKey = Key('chat-composer-image');
  static const Key fileKey = Key('chat-composer-file');

  /// The round "+" that collects the existing image/attachment entries.
  static const Key attachMenuKey = Key('chat-composer-attach');
  static const Key attachSheetKey = Key('chat-composer-attach-sheet');

  /// Blocks editing while an update install transaction is admitted.
  static const Key safetyGateKey = Key('chat-composer-safety-gate');

  /// Option A reply quote preview bar above the composer input row.
  static const Key replyBarKey = Key('chat-composer-reply-bar');
  static const Key replyAuthorKey = Key('chat-composer-reply-author');
  static const Key replyPreviewKey = Key('chat-composer-reply-preview');
  static const Key replyCancelKey = Key('chat-composer-reply-cancel');

  @override
  State<ChatComposer> createState() => _ChatComposerState();
}

class _ChatComposerState extends State<ChatComposer>
    with WidgetsBindingObserver {
  late final _MentionTextEditingController _controller =
      _MentionTextEditingController(
        mentionsProvider: () => _mentionController,
        isGroupProvider: () => _isGroup,
      );
  final TextEditingController _disabledInput = TextEditingController();
  final FocusNode _focus = FocusNode();
  final ValueNotifier<double> _keyboard = ValueNotifier(0);
  bool _attachOpen = false;
  bool _restoreInput = false;
  bool _dockToKeyboard = false;
  bool _waitingForKeyboard = false;
  Timer? _keyboardHandoff;
  double _attachHeight = 0;
  final GroupMentionComposerController _mentionController =
      GroupMentionComposerController();
  final OverlayPortalController _pickerOverlay = OverlayPortalController();
  final LayerLink _pickerLink = LayerLink();
  final Object _mentionTapGroup = Object();
  final List<ChatDraftPart> _parts = <ChatDraftPart>[];
  final List<ChatDraftAttachment> _attachments = <ChatDraftAttachment>[];
  List<SendOutcome> _failed = <SendOutcome>[];
  final List<PendingSend> _pending = <PendingSend>[];
  ReplyQuote? _replyTarget;
  MaterialPageRoute<void>? _focusPage;
  BuildContext? _focusPageContext;
  final _focusPageRevision = ValueNotifier<int>(0);
  bool _showContext = false;
  BuildContext get _actionContext {
    final focusContext = _focusPageContext;
    return focusContext != null && focusContext.mounted
        ? focusContext
        : context;
  }

  bool get _expanded => _focusPage != null;

  bool _pasting = false;
  bool _hadText = false;
  bool _compactPreview = false;

  static final _richDraft = RegExp(r'\n\s*\n|[\x60*#_$~\[>|]');
  bool _showsCompactPreview(String text) =>
      text.contains('\n') && _richDraft.hasMatch(text);
  late final Object _draftSession;
  final Set<String> _ownedOperations = <String>{};
  TextEditingValue _lastControllerValue = TextEditingValue.empty;
  bool _applyingMentionSelection = false;
  bool _mobileSheetOpen = false;
  bool _wasPickerOpen = false;
  int _totalGroupMemberCount = 0;
  int _membersTicket = 0;
  bool _membersLoaded = false;
  StreamSubscription<GroupProfile>? _groupUpdatesSub;

  bool get _isGroup =>
      widget.conversation?.isGroup == true && widget.shared != null;

  bool get _canInsertMention =>
      mounted &&
      _isGroup &&
      widget.enabled &&
      !InstallSafetyGate.instance.installing;

  bool get _useDesktopInlinePicker {
    if (!_isDesktop || !mounted) {
      return false;
    }
    return MediaQuery.sizeOf(_actionContext).width >= 600;
  }

  bool get _isDesktopMentionPickerOpen =>
      _isGroup && _mentionController.pickerOpen && _useDesktopInlinePicker;

  String get _draftAccount =>
      widget.draftKey ?? widget.conversation?.id ?? widget.peerAccount;

  @override
  void initState() {
    super.initState();
    _draftSession = ChatDrafts.instance.key(widget.chat);
    _focus.onKeyEvent = _onKeyEvent;
    _focus.addListener(_onInputFocus);
    WidgetsBinding.instance.addObserver(this);
    widget.controller?._attach(this);
    _mentionController.addListener(_onMentionStateChanged);
    final ChatDraft? stored = ChatDrafts.instance.read(
      _draftSession,
      _draftAccount,
    );
    if (stored != null) {
      _controller.value = TextEditingValue(
        text: stored.text,
        selection:
            stored.selection ??
            TextSelection.collapsed(offset: stored.text.length),
      );
      _hadText = _controller.text.trim().isNotEmpty;
      _compactPreview = _showsCompactPreview(_controller.text);
      _parts.addAll(stored.parts);
      _attachments.addAll(stored.attachments);
      _replyTarget = stored.replyTarget;
      _pending.addAll(stored.pending);
      _failed.addAll(stored.failed);
      _ownedOperations.addAll(_pending.map((p) => p.operationId));
      _mentionController.restore(
        value: _controller.value,
        spans: stored.mentionSpans,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _emitPending();
          if (_replyTarget != null) {
            widget.onReplyTargetChanged?.call(_replyTarget);
          }
        }
      });
    }
    _lastControllerValue = _controller.value;
    _controller.addListener(_onControllerChanged);
    InstallSafetyGate.instance.addListener(_onSafetyGateChanged);
    _subscribeGroupMemberUpdates();
  }

  @override
  void didUpdateWidget(covariant ChatComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) {
      if (!widget.enabled) {
        _attachOpen = false;
        _waitingForKeyboard = false;
        _keyboardHandoff?.cancel();
        _focus.unfocus();
      }
      if (_expanded) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _expanded) _focusPageRevision.value++;
        });
      }
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller?._detach(this);
      widget.controller?._attach(this);
    }
    if (oldWidget.conversation != widget.conversation ||
        oldWidget.groups != widget.groups) {
      _membersLoaded = false;
      _totalGroupMemberCount = 0;
      _mentionController.setMembers(const <GroupMember>[]);
      _subscribeGroupMemberUpdates();
      if (!_isGroup) {
        _mentionController.clear();
      }
    }
  }

  @override
  void dispose() {
    final page = _focusPage;
    if (page != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (page.isActive) page.navigator?.removeRoute(page);
      });
    }
    _focusPageRevision.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _keyboardHandoff?.cancel();
    _keyboard.dispose();
    _focus.removeListener(_onInputFocus);
    _focus.onKeyEvent = null;
    widget.controller?._detach(this);
    InstallSafetyGate.instance.removeListener(_onSafetyGateChanged);
    _mentionController.removeListener(_onMentionStateChanged);
    unawaited(_groupUpdatesSub?.cancel());
    _groupUpdatesSub = null;
    // Route teardown keeps unsaved content: the draft store keeps the text and
    // staged media and the safety gate stays blocked until it is sent or
    // explicitly cleared. Never clear here just to leave the page.
    _persistDraft();
    _controller.removeListener(_onControllerChanged);
    _controller.dispose();
    _disabledInput.dispose();
    _mentionController.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _subscribeGroupMemberUpdates() {
    unawaited(_groupUpdatesSub?.cancel());
    _groupUpdatesSub = null;
    if (!_isGroup || widget.groups == null) {
      return;
    }
    _groupUpdatesSub = widget.groups!.groupUpdates.listen((
      GroupProfile profile,
    ) {
      if (mounted &&
          (_membersLoaded || _mentionController.pickerOpen) &&
          widget.conversation != null &&
          profile.conversation.id == widget.conversation!.id) {
        unawaited(_loadGroupMembers());
      }
    });
  }

  Future<void> _loadGroupMembers() async {
    final GroupService? groups = widget.groups;
    final ConversationRef? conv = widget.conversation;
    if (!_isGroup || groups == null || conv == null) {
      return;
    }
    final int ticket = ++_membersTicket;
    final String selfAccount = widget.chat.selfAccount;
    final List<GroupMember> allMembers = <GroupMember>[];
    String? afterAccount;
    int? totalCount;
    try {
      final String? selfUserId = widget.chat.api.application
          ? await widget.chat.applicationUserId()
          : null;
      while (true) {
        final GroupMemberPage page = await groups.listGroupMembers(
          conversation: conv,
          afterAccount: afterAccount ?? '',
          limit: 100,
          includeCounts: totalCount == null,
        );
        if (!mounted ||
            ticket != _membersTicket ||
            widget.conversation?.id != conv.id) {
          return;
        }
        totalCount ??= page.counts?.total;
        allMembers.addAll(page.items);
        final String? next = page.nextCursor;
        if (next == null || next == afterAccount) {
          break;
        }
        afterAccount = next;
      }
      final List<GroupMember> others = <GroupMember>[
        for (final GroupMember m in allMembers)
          if (m.userId == null
              ? m.account != selfAccount
              : m.userId != selfUserId)
            m,
      ];
      _totalGroupMemberCount = totalCount ?? allMembers.length;
      _membersLoaded = true;
      _mentionController.setMembers(others);
    } catch (_) {
      // Keep any previously loaded member list cleanly without crashing input.
    }
  }

  void _onControllerChanged() {
    final TextEditingValue current = _controller.value;
    if (!_isGroup || _applyingMentionSelection || !current.composing.isValid) {
      final TextEditingValue previous = _lastControllerValue;
      _lastControllerValue = current;
      if (_isGroup && !_applyingMentionSelection) {
        _mentionController.handleTextValueChanged(previous, current);
      }
    }
    _persistDraft();
  }

  void _onMentionStateChanged() {
    if (!mounted) {
      return;
    }
    final bool nowOpen = _mentionController.pickerOpen;
    final bool opened = nowOpen && !_wasPickerOpen;
    _wasPickerOpen = nowOpen;
    if (opened && _isGroup && _mentionController.members.isEmpty) {
      unawaited(_loadGroupMembers());
    }
    _syncMentionOverlayAndSheet(opened: opened);
    _change(() {});
  }

  void _syncMentionOverlayAndSheet({required bool opened}) {
    if (!mounted) {
      return;
    }
    if (!_isGroup || !_mentionController.pickerOpen) {
      if (_pickerOverlay.isShowing) {
        _pickerOverlay.hide();
      }
      return;
    }
    if (_useDesktopInlinePicker) {
      if (_expanded) return;
      if (!_pickerOverlay.isShowing && Overlay.maybeOf(context) != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              _isGroup &&
              _mentionController.pickerOpen &&
              _useDesktopInlinePicker &&
              !_pickerOverlay.isShowing &&
              Overlay.maybeOf(context) != null) {
            _pickerOverlay.show();
          }
        });
      }
      return;
    }
    if (_pickerOverlay.isShowing) {
      _pickerOverlay.hide();
    }
    if (opened && !_mobileSheetOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _isGroup &&
            _mentionController.pickerOpen &&
            !_useDesktopInlinePicker &&
            !_mobileSheetOpen) {
          unawaited(_openMobileMentionSheet());
        }
      });
    }
  }

  Future<void> _openMobileMentionSheet() async {
    if (_mobileSheetOpen || !mounted || !_isGroup) {
      return;
    }
    final TextEditingValue pickerValue = _controller.value;
    _mobileSheetOpen = true;
    try {
      final GroupMember? picked = await showMentionMemberSheet(
        context: _actionContext,
        mentionController: _mentionController,
        totalGroupMemberCount: () => _totalGroupMemberCount > 0
            ? _totalGroupMemberCount
            : _mentionController.members.length + 1,
        initialQuery: _mentionController.activeQuery?.query ?? '',
        profile: widget.profile,
        chat: widget.chat,
      );
      if (!mounted) {
        return;
      }
      if (picked != null) {
        _selectMentionMember(picked, pickerValue: pickerValue);
      } else {
        _mentionController.dismissPicker();
        _focus.requestFocus();
      }
    } finally {
      _mobileSheetOpen = false;
    }
  }

  void _selectMentionMember(
    GroupMember member, {
    TextEditingValue? pickerValue,
  }) {
    if (!_canInsertMention) return;
    _applyMention(
      (value) => _mentionController.selectMember(
        member,
        pickerValue?.text == value.text ? pickerValue! : value,
      ),
    );
  }

  VoidCallback? _prepareAvatarMention(ChatMessage message) {
    if (!_canInsertMention || !isValidAccount(message.senderAccount)) {
      return null;
    }
    final TextEditingValue beforeHold = _controller.value;
    final ChatService chat = widget.chat;
    final String? authGeneration = chat.session.authGeneration;
    final ConversationRef? conversation = widget.conversation;
    return () {
      if (!_canInsertMention ||
          widget.chat != chat ||
          chat.session.authGeneration != authGeneration ||
          widget.conversation != conversation) {
        return;
      }
      final GroupMember? member = _mentionController.members
          .where(
            (member) =>
                member.account == message.senderAccount &&
                (message.senderId == null || member.userId == message.senderId),
          )
          .firstOrNull;
      final String? senderName = member?.username ?? message.senderUsername;
      _applyMention(
        (value) => _mentionController.insertMember(
          account: message.senderAccount,
          username: senderName == null || senderName.isEmpty
              ? message.senderAccount
              : senderName,
          userId: message.senderId ?? member?.userId,
          value: beforeHold.text == value.text
              ? value.copyWith(selection: beforeHold.selection)
              : value,
        ),
      );
    };
  }

  void _applyMention(TextEditingValue Function(TextEditingValue) insert) {
    final TextEditingValue value = _controller.value;
    // Pending IME text can be newer than the value tracked by the spans.
    if (_lastControllerValue.text != value.text) {
      _mentionController.handleTextValueChanged(_lastControllerValue, value);
    }
    _applyingMentionSelection = true;
    try {
      final TextEditingValue nextValue = insert(value);
      _controller.value = nextValue;
      _lastControllerValue = nextValue;
    } finally {
      _applyingMentionSelection = false;
    }
    _persistDraft();
    _focus.requestFocus();
  }

  void _persistDraft() {
    final TextEditingValue editor = _controller.value;
    final bool hasText = editor.text.trim().isNotEmpty;
    final preview = _showsCompactPreview(editor.text);
    if (mounted && (hasText != _hadText || preview != _compactPreview)) {
      _hadText = hasText;
      if (preview != _compactPreview && _focus.hasFocus && !_expanded) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_expanded) _focus.requestFocus();
        });
      }
      _compactPreview = preview;
      // The send affordance follows "is there anything sendable" without a
      // separate text editing callback.
      _change(() {});
    }
    final stored = !mounted
        ? ChatDrafts.instance.read(_draftSession, _draftAccount)
        : null;
    ChatDrafts.instance.write(
      _draftSession,
      _draftAccount,
      ChatDraft(
        text: stored?.text ?? editor.text,
        selection: stored?.selection ?? editor.selection,
        parts: stored?.parts ?? List<ChatDraftPart>.of(_parts),
        attachments:
            stored?.attachments ?? List<ChatDraftAttachment>.of(_attachments),
        replyTarget: mounted ? _replyTarget : stored?.replyTarget,
        mentionSpans:
            stored?.mentionSpans ??
            List<MentionSpan>.of(_mentionSpansFor(editor)),
        pending: [
          if (stored != null)
            ...stored.pending.where(
              (p) => !_ownedOperations.contains(p.operationId),
            ),
          ..._pending,
        ],
        failed: [
          if (stored != null)
            ...stored.failed.where(
              (p) => !_ownedOperations.contains(p.operationId),
            ),
          ..._failed,
        ],
      ),
    );
  }

  void _setReplyTarget(ReplyQuote target) {
    _change(() {
      _replyTarget = target;
    });
    _persistDraft();
    widget.onReplyTargetChanged?.call(_replyTarget);
    if (mounted) {
      _focus.requestFocus();
    }
  }

  void _clearReplyTarget() {
    if (_replyTarget == null) {
      return;
    }
    _change(() {
      _replyTarget = null;
    });
    _persistDraft();
    widget.onReplyTargetChanged?.call(null);
  }

  void _change(VoidCallback action) {
    if (mounted) {
      setState(action);
      if (_expanded) _focusPageRevision.value++;
    } else {
      action();
    }
  }

  void _onSafetyGateChanged() {
    if (!mounted ||
        SchedulerBinding.instance.schedulerPhase ==
            SchedulerPhase.persistentCallbacks) {
      // The gate can change while the tree is locked (route teardown persisting
      // the draft); no rebuild is needed in that phase.
      return;
    }
    _change(() {});
  }

  double _viewKeyboardInset() {
    final view = View.of(context);
    return view.viewInsets.bottom / view.devicePixelRatio;
  }

  @override
  void didChangeMetrics() {
    if (!mounted || _attachHeight == 0) return;
    _keyboard.value = _viewKeyboardInset();
    if (!_waitingForKeyboard) return;
    if (_keyboard.value >= _attachHeight - 1) {
      _releaseKeyboardHandoff();
    } else {
      _scheduleKeyboardHandoff();
    }
  }

  void _scheduleKeyboardHandoff() {
    _keyboardHandoff?.cancel();
    // A hardware keyboard or a different IME height can leave part of the
    // reserved space unused. Release it after the platform stops resizing.
    _keyboardHandoff = Timer(AppMotion.local, _releaseKeyboardHandoff);
  }

  void _releaseKeyboardHandoff() {
    _keyboardHandoff?.cancel();
    if (mounted && _waitingForKeyboard) {
      _change(() => _waitingForKeyboard = false);
    }
  }

  void _onInputFocus() {
    if (_focus.hasFocus && _attachOpen) _closeAttachments(toKeyboard: true);
  }

  void _closeAttachments({bool restoreInput = false, bool toKeyboard = false}) {
    if (!_attachOpen) return;
    _change(() {
      _attachOpen = false;
      _waitingForKeyboard = _dockToKeyboard && (restoreInput || toKeyboard);
    });
    if (_waitingForKeyboard) _scheduleKeyboardHandoff();
    if (restoreInput && widget.enabled) _focus.requestFocus();
  }

  /// On touch platforms the panel occupies the space handed back by the IME.
  Future<void> _openAttachSheet() async {
    final BuildContext context = _actionContext;
    final platform = Theme.of(context).platform;
    if (platform == TargetPlatform.android || platform == TargetPlatform.iOS) {
      if (_attachOpen) {
        _closeAttachments(restoreInput: _restoreInput);
        return;
      }
      _keyboard.value = _viewKeyboardInset();
      final double available = MediaQuery.sizeOf(context).height;
      final double tileHeight = MediaQuery.textScalerOf(context).scale(16) + 40;
      _restoreInput = _focus.hasFocus;
      _keyboardHandoff?.cancel();
      _change(() {
        _waitingForKeyboard = false;
        _dockToKeyboard = _keyboard.value > 0;
        _attachHeight = math.min(
          math.max(tileHeight * 2, _keyboard.value),
          available * 0.44,
        );
        _attachOpen = true;
      });
      if (_restoreInput) _focus.unfocus();
      return;
    }
    await showAppSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.card),
        ),
      ),
      builder: (sheetContext) => SafeArea(
        key: ChatComposer.attachSheetKey,
        child: _attachmentActions(
          onChoose: () => Navigator.of(sheetContext).pop(),
        ),
      ),
    );
  }

  Widget _attachmentActions({required VoidCallback onChoose}) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      ListTile(
        key: ChatComposer.imageKey,
        leading: const Icon(Icons.image_outlined),
        title: const Text('图片'),
        onTap: () {
          onChoose();
          unawaited(_addImage());
        },
      ),
      ListTile(
        key: ChatComposer.fileKey,
        leading: const Icon(Icons.attach_file_rounded),
        title: const Text('附件'),
        onTap: () {
          onChoose();
          unawaited(_addFile());
        },
      ),
    ],
  );

  Widget _inlineAttachments(BuildContext context) {
    if (_attachHeight == 0) return const SizedBox.shrink();
    final bool reduced = AppMotion.isReduced(context);
    return PopScope(
      canPop: !_attachOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeAttachments(restoreInput: _restoreInput);
      },
      child: TweenAnimationBuilder<double>(
        tween: Tween(
          begin: 0,
          end: _attachOpen || _waitingForKeyboard ? _attachHeight : 0,
        ),
        duration: _attachOpen && _dockToKeyboard
            ? AppMotion.instant
            : AppMotion.duration(context, AppMotion.local),
        curve: AppMotion.standard,
        child: ExcludeFocus(
          excluding: !_attachOpen,
          child: IgnorePointer(
            ignoring: !_attachOpen,
            child: ExcludeSemantics(
              excluding: !_attachOpen,
              child: AnimatedOpacity(
                opacity: _attachOpen ? 1 : 0,
                duration: AppMotion.duration(
                  context,
                  AppMotion.micro,
                  allowReducedFade: true,
                ),
                child: Material(
                  type: MaterialType.transparency,
                  child: SingleChildScrollView(
                    key: ChatComposer.attachSheetKey,
                    child: _attachmentActions(onChoose: _closeAttachments),
                  ),
                ),
              ),
            ),
          ),
        ),
        builder: (context, height, child) => ValueListenableBuilder<double>(
          valueListenable: _keyboard,
          child: child,
          builder: (context, keyboard, child) {
            final visible = math.max(0.0, height - keyboard);
            if (visible == 0) return const SizedBox.shrink();
            return ClipRect(
              child: SizedBox(
                height: visible,
                child: OverflowBox(
                  alignment: Alignment.topCenter,
                  minHeight: _attachHeight,
                  maxHeight: _attachHeight,
                  child: Opacity(
                    opacity: reduced ? 1 : (height / _attachHeight).clamp(0, 1),
                    child: child,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _addImage() =>
      InstallSafetyGate.instance.protect(_addImagePrepared);

  Future<void> _addImagePrepared() async {
    try {
      final PickedMedia? picked = await MediaActions.pick(MediaPickKind.image);
      if (picked == null || !mounted) {
        return;
      }
      _addBodyImage(picked);
    } on FormatException catch (error) {
      _snack(error.message);
    } catch (_) {
      _snack('选择图片失败');
    }
  }

  Future<void> _addFile() =>
      InstallSafetyGate.instance.protect(_addFilePrepared);

  Future<void> _addFilePrepared() async {
    try {
      final PickedMedia? picked = await MediaActions.pick(MediaPickKind.file);
      if (picked == null || !mounted) {
        return;
      }
      if (picked.mimeType.startsWith('image/')) {
        _addBodyImage(picked);
        return;
      }
      final String? problem = await _addAttachment(picked);
      if (problem != null && mounted) {
        _snack(problem);
      }
    } on FormatException catch (error) {
      _snack(error.message);
    } catch (_) {
      _snack('选择文件失败');
    }
  }

  Future<String?> _addAttachment(PickedMedia picked) async {
    AttachmentKind kind = attachmentKindForMime(picked.mimeType);
    String mimeType = picked.mimeType;
    ResolvedMedia? cover;
    if (kind == AttachmentKind.video) {
      cover = await widget.coverExtractor(
        path: picked.path,
        bytes: picked.bytes,
        filename: picked.filename,
      );
      if (cover == null) {
        // A MIME that claims video but carries no video track (audio-only
        // webm/mp4) must stay sendable as the contract's generic file, not be
        // blocked by the server's video-cover requirement.
        if (hasVideoTrackInContainer(picked.bytes) == false) {
          kind = AttachmentKind.other;
          mimeType = 'application/octet-stream';
        } else {
          return _isDesktop
              ? '无法从 ${picked.filename} 提取视频封面（未找到可用的 ffmpeg）'
              : '无法从 ${picked.filename} 提取视频封面';
        }
      }
    }
    if (!mounted) {
      return null;
    }
    _change(() {
      _attachments.add(
        ChatDraftAttachment(
          attachment: OutgoingAttachment(
            source: MediaSource(
              bytes: picked.bytes,
              filename: picked.filename,
              mimeType: mimeType,
            ),
            cover: cover == null
                ? null
                : MediaSource(
                    bytes: cover.bytes,
                    filename: cover.filename,
                    mimeType: cover.mimeType,
                  ),
          ),
          filename: picked.filename,
          size: picked.bytes.length,
          kind: kind,
          coverBytes: cover?.bytes,
        ),
      );
    });
    _persistDraft();
    return null;
  }

  void _addBodyImage(PickedMedia picked) {
    _commitCurrentText();
    _change(() {
      _parts.add(
        ChatDraftPart(
          OutgoingImage(
            MediaSource(
              bytes: picked.bytes,
              filename: picked.filename,
              mimeType: picked.mimeType,
            ),
          ),
          bytes: picked.bytes,
        ),
      );
    });
    _persistDraft();
  }

  Future<void> _pasteFromClipboard({bool textOnly = false}) => InstallSafetyGate
      .instance
      .protect(() => _pasteFromClipboardPrepared(textOnly: textOnly));

  Future<void> _pasteFromClipboardPrepared({required bool textOnly}) async {
    if (!widget.enabled || _pasting) {
      return;
    }
    _pasting = true;
    try {
      final ClipboardPaste paste = textOnly
          ? const ClipboardPaste()
          : await widget.clipboard.read();
      if (!mounted || !widget.enabled) {
        return;
      }
      final List<String> problems = List<String>.of(paste.problems);
      if (paste.files.isEmpty) {
        if (problems.isEmpty) {
          final String? problem = await _pasteText();
          if (problem != null) problems.add(problem);
        }
      } else {
        for (final PickedMedia picked in paste.files) {
          // One bad file must not drop the rest of the same paste.
          try {
            final String? problem = await _addPasted(picked);
            if (problem != null) {
              problems.add(problem);
            }
          } on FormatException catch (error) {
            problems.add(error.message);
          } catch (_) {
            problems.add('已跳过 ${picked.filename}：添加失败');
          }
        }
      }
      if (!mounted) {
        return;
      }
      _reportPasteProblems(problems);
    } on FormatException catch (error) {
      _snack(error.message);
    } catch (_) {
      _snack('读取剪贴板失败');
    } finally {
      _pasting = false;
    }
  }

  /// One pasted file: images keep their place in the ordered body; videos and
  /// every other file type go through the same attachment preparation as the
  /// file picker. The returned problem is shown to the user, never swallowed.
  Future<String?> _addPasted(PickedMedia picked) async {
    if (picked.bytes.isEmpty) {
      return '已跳过空文件：${picked.filename}';
    }
    if (picked.bytes.length > chatMaxUploadBytes) {
      return '已跳过超过 32 MiB 的文件：${picked.filename}';
    }
    if (picked.mimeType.startsWith('image/')) {
      _addBodyImage(picked);
      return null;
    }
    return _addAttachment(picked);
  }

  Future<String?> _pasteText() async {
    final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
    final String? text = data?.text;
    if (!mounted || !widget.enabled || text == null || text.isEmpty) {
      return null;
    }
    final PickedMedia? attachment = attachmentForClipboardText(text);
    if (attachment != null) {
      return _addPasted(attachment);
    }
    _insertAtSelection(text);
    return null;
  }

  Widget _buildPasteMenu(BuildContext context, EditableTextState editor) {
    if (!_isDesktop) {
      return MarkdownFocusEditor.defaultContextMenu(context, editor);
    }
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editor.contextMenuAnchors,
      buttonItems: [
        for (final item in editor.contextMenuButtonItems)
          if (item.type == ContextMenuButtonType.paste)
            item.copyWith(
              onPressed: () {
                editor.hideToolbar();
                unawaited(_pasteFromClipboard(textOnly: true));
              },
            )
          else
            item,
      ],
    );
  }

  void _insertAtSelection(String text) {
    final TextEditingValue value = _controller.value;
    final TextSelection selection = value.selection;
    final int start = selection.isValid ? selection.start : value.text.length;
    final int end = selection.isValid ? selection.end : value.text.length;
    _controller.value = TextEditingValue(
      text: value.text.replaceRange(start, end, text),
      selection: TextSelection.collapsed(offset: start + text.length),
    );
  }

  void _reportPasteProblems(List<String> problems) {
    if (problems.isEmpty) {
      return;
    }
    _snack(problems.join('；'));
  }

  /// Enter sends; Ctrl+Enter inserts a newline; the IME owns Enter while a
  /// composition is active; held keys never submit twice.
  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final HardwareKeyboard keyboard = HardwareKeyboard.instance;
    final LogicalKeyboardKey key = event.logicalKey;
    final bool control = keyboard.isControlPressed;
    final bool alt = keyboard.isAltPressed;
    final bool meta = keyboard.isMetaPressed;
    final bool shift = keyboard.isShiftPressed;
    final bool platformTextPaste =
        _isDesktop &&
        !control &&
        !alt &&
        (Platform.isMacOS
            ? key == LogicalKeyboardKey.keyV && meta && !shift
            : key == LogicalKeyboardKey.insert && shift && !meta);
    if (event is KeyRepeatEvent) {
      if (_isDesktopMentionPickerOpen && !_controller.value.composing.isValid) {
        if (key == LogicalKeyboardKey.arrowDown) {
          _mentionController.moveHighlightDown();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowUp) {
          _mentionController.moveHighlightUp();
          return KeyEventResult.handled;
        }
      }
      final bool isSendKey =
          !_expanded &&
          (key == LogicalKeyboardKey.enter ||
              key == LogicalKeyboardKey.numpadEnter);
      final bool isPasteKey =
          (key == LogicalKeyboardKey.keyV && control) || platformTextPaste;
      return isSendKey || isPasteKey
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    if (_isDesktopMentionPickerOpen && !_controller.value.composing.isValid) {
      if (key == LogicalKeyboardKey.arrowDown) {
        _mentionController.moveHighlightDown();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp) {
        _mentionController.moveHighlightUp();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.escape) {
        _mentionController.dismissPicker();
        return KeyEventResult.handled;
      }
      if ((key == LogicalKeyboardKey.enter ||
              key == LogicalKeyboardKey.numpadEnter) &&
          !control &&
          !alt &&
          !meta &&
          !keyboard.isShiftPressed) {
        final GroupMember? hit = _mentionController.highlightedCandidate;
        if (hit != null) {
          _selectMentionMember(hit);
        }
        return KeyEventResult.handled;
      }
    }
    if (key == LogicalKeyboardKey.escape &&
        _expanded &&
        !_controller.value.composing.isValid) {
      _collapseFocusPage();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape &&
        event is KeyDownEvent &&
        !_controller.value.composing.isValid &&
        _replyTarget != null) {
      _clearReplyTarget();
      return KeyEventResult.handled;
    }
    if ((key == LogicalKeyboardKey.keyV &&
            control &&
            !alt &&
            !meta &&
            !shift) ||
        platformTextPaste) {
      unawaited(_pasteFromClipboard(textOnly: platformTextPaste));
      return KeyEventResult.handled;
    }
    if (_expanded &&
        control &&
        !alt &&
        !meta &&
        key == LogicalKeyboardKey.keyA) {
      _controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _controller.text.length,
      );
      return KeyEventResult.handled;
    }
    if (key != LogicalKeyboardKey.enter &&
        key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (_expanded) {
      if (_controller.value.composing.isValid || alt || meta) {
        return KeyEventResult.ignored;
      }
      _insertAtSelection('\n');
      return KeyEventResult.handled;
    }
    if (control && !alt && !meta) {
      _insertAtSelection('\n');
      return KeyEventResult.handled;
    }
    if (alt || meta || keyboard.isShiftPressed) {
      // Shift/Alt+Enter stay with the editor for newline insertion.
      return KeyEventResult.ignored;
    }
    if (_controller.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    unawaited(_send());
    return KeyEventResult.handled;
  }

  bool get _isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  bool get _usesSendShortcut => _isDesktop;

  List<OutgoingPart> _orderedBody(List<ChatDraftPart> parts) {
    final body = <OutgoingPart>[];
    for (final draft in parts) {
      final part = draft.part;
      if (part is! OutgoingText || draft.mentionSpans.isEmpty) {
        body.add(part);
        continue;
      }
      final literal = markdownElements(chatMarkdown().parse(part.text))
          .where(
            (node) => const {
              'codeSpan',
              'indentedCodeBlock',
              'fencedCodeBlock',
              'inlineMath',
              'displayMath',
              'link',
              'image',
            }.contains(node.type),
          )
          .toList();
      var start = 0;
      for (final span in draft.mentionSpans) {
        if (span.start < start || span.end > part.text.length) continue;
        // The picker inserts a trailing space as ordinary source text.
        final end = span.label.endsWith(' ') ? span.end - 1 : span.end;
        if (end <= span.start) continue;
        if (literal.any(
          (node) => node.start.offset < end && span.start < node.end.offset,
        )) {
          continue;
        }
        if (span.start > start) {
          body.add(OutgoingText(part.text.substring(start, span.start)));
        }
        body.add(
          OutgoingMention(
            span.account,
            userId: span.userId,
            displayText: part.text.substring(span.start, end),
          ),
        );
        start = end;
      }
      if (start < part.text.length) {
        body.add(OutgoingText(part.text.substring(start)));
      }
    }
    return body;
  }

  List<MentionSpan> _mentionSpansFor(TextEditingValue editor) =>
      GroupMentionComposerController.reconcileSpans(
        oldValue: _lastControllerValue,
        newValue: editor,
        spans: _mentionController.spans,
      );

  void _commitCurrentText() {
    final editor = _controller.value;
    final text = editor.text;
    if (text.trim().isNotEmpty) {
      _parts.add(
        ChatDraftPart(
          OutgoingText(text),
          mentionSpans: _isGroup ? List.of(_mentionSpansFor(editor)) : const [],
        ),
      );
    }
    _mentionController.clear();
    _controller.clear();
    _lastControllerValue = _controller.value;
  }

  Future<void> _send() async {
    if (!widget.enabled || InstallSafetyGate.instance.installing) {
      return;
    }
    _commitCurrentText();
    if (_parts.isEmpty && _attachments.isEmpty) {
      return;
    }
    final body = _orderedBody(_parts);
    final List<ChatDraftAttachment> attachments = List<ChatDraftAttachment>.of(
      _attachments,
    );
    _closeAttachments();
    final ReplyQuote? replyTarget = _replyTarget;
    final String? replyToMessageId = replyTarget?.messageId;
    final String seed = newOperationId('x');
    final List<PendingSend> pending;
    try {
      pending = _buildPending(
        seed,
        body,
        attachments,
        replyTarget: replyTarget,
      );
    } on AuthFailure catch (failure) {
      _snack(failure.message);
      return;
    }
    _change(() {
      _parts.clear();
      _attachments.clear();
      _replyTarget = null;
      _pending.addAll(pending);
    });
    widget.onReplyTargetChanged?.call(null);
    _ownedOperations.addAll(pending.map((p) => p.operationId));
    // Retain retryable content in the same draft owner until confirmed.
    _persistDraft();
    _emitPending();
    if (_expanded) _collapseFocusPage();
    final List<OutgoingAttachment> outgoingAttachments = <OutgoingAttachment>[
      for (final ChatDraftAttachment item in attachments) item.attachment,
    ];
    ComposedSendResult? result;
    try {
      result = _isGroup
          ? await widget.shared!.sendGroupComposed(
              conversation: widget.conversation!,
              body: body,
              markdown: true,
              attachments: outgoingAttachments,
              replyToMessageId: replyToMessageId,
              operationSeed: seed,
            )
          : await widget.chat.sendComposed(
              targetAccount: widget.conversation?.id ?? widget.peerAccount,
              body: body,
              markdown: true,
              attachments: outgoingAttachments,
              replyToMessageId: replyToMessageId,
              operationSeed: seed,
            );
    } on AuthFailure catch (failure) {
      if (mounted) widget.onSendFailure?.call(failure);
      _markSeedFailed(seed, body, attachments, failure);
      _snack(failure.message);
    } catch (_) {
      _markSeedFailed(
        seed,
        body,
        attachments,
        const AuthFailure(
          status: 0,
          code: 'send_failed',
          message: '发送失败，请稍后重试',
        ),
      );
      _snack('发送失败，请稍后重试');
    }
    if (result != null) _applyResult(result);
  }

  void _applyResult(ComposedSendResult result) {
    final List<SendOutcome> outcomes = <SendOutcome>[
      if (result.body != null) result.body!,
      ...result.attachments,
    ];
    final Set<String> succeededIds = <String>{};
    final List<ChatMessage> sent = <ChatMessage>[];
    final List<SendOutcome> failed = <SendOutcome>[];
    final List<SentOperation> operations = <SentOperation>[];
    for (final SendOutcome outcome in outcomes) {
      final ChatMessage? message = outcome.message;
      if (message != null) {
        succeededIds.add(outcome.operationId);
        sent.add(message);
        operations.add(
          SentOperation(operationId: outcome.operationId, message: message),
        );
      } else {
        if (mounted && outcome.failure != null) {
          widget.onSendFailure?.call(outcome.failure!);
        }
        failed.add(outcome);
      }
    }
    _change(() {
      _pending.removeWhere(
        (PendingSend pending) => succeededIds.contains(pending.operationId),
      );
      _markPendingFailed(failed);
      // Earlier failures stay retryable when a new message is sent.
      _failed.addAll(failed);
    });
    if (mounted && sent.isNotEmpty) {
      widget.onSent(sent, _bodyLocalPreviews(result.body));
      widget.onSentOperations?.call(operations);
    }
    _emitPending();
    if (failed.isNotEmpty) {
      _snack('有 ${failed.length} 项发送失败，可点按气泡重试');
    }
  }

  void _markSeedFailed(
    String seed,
    List<OutgoingPart> body,
    List<ChatDraftAttachment> attachments,
    AuthFailure failure,
  ) {
    final List<SendOutcome> failed = <SendOutcome>[
      if (body.isNotEmpty)
        SendOutcome(operationId: '$seed-b', failure: failure, part: body),
      for (int i = 0; i < attachments.length; i += 1)
        SendOutcome(
          operationId: '$seed-a$i',
          failure: failure,
          attachment: attachments[i].attachment,
        ),
    ];
    _change(() {
      _failed.addAll(failed);
      _markPendingFailed(failed);
    });
    _emitPending();
  }

  void _markPendingFailed(List<SendOutcome> outcomes) {
    for (final outcome in outcomes) {
      _setPendingState(
        outcome.operationId,
        SendFeedbackState.failed,
        failure: outcome.failure,
      );
    }
  }

  Future<void> _retryOne(String operationId) async {
    if (!widget.enabled || InstallSafetyGate.instance.installing) {
      return;
    }
    final int index = _failed.indexWhere(
      (SendOutcome outcome) => outcome.operationId == operationId,
    );
    if (index < 0) {
      return;
    }
    final SendOutcome outcome = _failed[index];
    String? replyToMessageId;
    for (final PendingSend pendingItem in _pending) {
      if (pendingItem.operationId == operationId) {
        replyToMessageId = pendingItem.message.replyTo?.messageId;
        break;
      }
    }
    _change(() {
      _failed = List<SendOutcome>.of(_failed)..removeAt(index);
      _setPendingState(operationId, SendFeedbackState.sending);
    });
    _emitPending();
    SendOutcome? retried;
    try {
      if (outcome.part != null) {
        retried = _isGroup
            ? await widget.shared!.sendGroupBodyOutcome(
                conversation: widget.conversation!,
                content: outcome.part!,
                markdown: true,
                replyToMessageId: replyToMessageId,
                operationId: operationId,
              )
            : await widget.chat.sendBody(
                targetAccount: widget.conversation?.id ?? widget.peerAccount,
                content: outcome.part!,
                markdown: true,
                replyToMessageId: replyToMessageId,
                operationId: operationId,
              );
      } else if (outcome.attachment != null) {
        retried = _isGroup
            ? await widget.shared!.sendGroupAttachmentOutcome(
                conversation: widget.conversation!,
                attachment: outcome.attachment!,
                replyToMessageId: replyToMessageId,
                operationId: operationId,
              )
            : await widget.chat.sendAttachment(
                targetAccount: widget.conversation?.id ?? widget.peerAccount,
                attachment: outcome.attachment!,
                replyToMessageId: replyToMessageId,
                operationId: operationId,
              );
      }
    } catch (error) {
      if (mounted && error is AuthFailure) widget.onSendFailure?.call(error);
      _change(() {
        _failed.add(
          error is AuthFailure
              ? SendOutcome(
                  operationId: operationId,
                  failure: error,
                  part: outcome.part,
                  attachment: outcome.attachment,
                  mentionedAccounts: outcome.mentionedAccounts,
                )
              : outcome,
        );
        _setPendingState(
          operationId,
          SendFeedbackState.failed,
          failure: _failed.last.failure,
        );
      });
      _emitPending();
      _snack(error is AuthFailure ? error.message : '重试失败，请稍后再试');
      return;
    }
    if (mounted && retried?.failure != null) {
      widget.onSendFailure?.call(retried!.failure!);
    }
    if (retried == null) {
      _change(() {
        _failed.add(outcome);
        _setPendingState(
          operationId,
          SendFeedbackState.failed,
          failure: outcome.failure,
        );
      });
      _emitPending();
      return;
    }
    final ChatMessage? message = retried.message;
    if (message == null) {
      _change(() {
        _failed.add(retried!);
        _setPendingState(
          operationId,
          SendFeedbackState.failed,
          failure: retried.failure,
        );
      });
      _emitPending();
      _snack('重试失败，请稍后再试');
      return;
    }
    _change(() {
      _pending.removeWhere(
        (PendingSend pending) => pending.operationId == operationId,
      );
    });
    if (mounted) {
      widget.onSent(<ChatMessage>[message], _bodyLocalPreviews(retried));
    }
    if (mounted) {
      widget.onSentOperations?.call(<SentOperation>[
        SentOperation(operationId: operationId, message: message),
      ]);
    }
    _emitPending();
  }

  Future<void> _discardFailed() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清除失败发送的本机内容？'),
        content: const Text('仅移除本机重试内容，不会撤回服务器可能已收到的消息。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('保留'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ids = _failed.map((f) => f.operationId).toSet();
    _change(() {
      _failed.clear();
      _pending.removeWhere((p) => ids.contains(p.operationId));
    });
    _emitPending();
  }

  void _forgetCommittedOperation(String operationId) {
    final bool hadFailed = _failed.any(
      (SendOutcome outcome) => outcome.operationId == operationId,
    );
    final bool hadPending = _pending.any(
      (PendingSend item) => item.operationId == operationId,
    );
    if (!hadFailed && !hadPending) {
      return;
    }
    _change(() {
      _failed.removeWhere(
        (SendOutcome outcome) => outcome.operationId == operationId,
      );
      _pending.removeWhere(
        (PendingSend item) => item.operationId == operationId,
      );
    });
    if (hadPending) {
      _emitPending();
    }
  }

  void _setPendingState(
    String operationId,
    SendFeedbackState state, {
    AuthFailure? failure,
  }) {
    for (int i = 0; i < _pending.length; i += 1) {
      if (_pending[i].operationId == operationId) {
        final message = _pending[i].message;
        _pending[i] = _pending[i].copyWith(
          state: state,
          waitingForNetwork:
              (message.attachment != null ||
                  message.parts.any((part) => part is ImagePart)) &&
              const {
                'network_error',
                'upstream_timeout',
                'upstream_unavailable',
                'federation_https_unverified',
                'federation_unavailable',
              }.contains(failure?.code),
        );
      }
    }
  }

  void _emitPending() {
    _persistDraft();
    if (!mounted) return;
    final void Function(List<PendingSend>)? callback = widget.onPendingChanged;
    if (callback == null) {
      return;
    }
    callback(List<PendingSend>.unmodifiable(_pending));
  }

  /// Builds one local bubble per outgoing item before any request is sent.
  /// Media ids are local-only, so a pending image can render from bytes the
  /// composer already holds without pretending it was uploaded.
  List<PendingSend> _buildPending(
    String seed,
    List<OutgoingPart> parts,
    List<ChatDraftAttachment> attachments, {
    ReplyQuote? replyTarget,
  }) {
    final String self = widget.chat.selfAccount;
    final DateTime now = DateTime.now().toUtc();
    final List<PendingSend> pending = <PendingSend>[];
    final List<MessagePart> bodyParts = <MessagePart>[];
    final Map<String, Uint8List> imageBytes = <String, Uint8List>{};
    for (int index = 0; index < parts.length; index += 1) {
      final OutgoingPart part = parts[index];
      if (part is OutgoingText) {
        bodyParts.add(TextPart(part.text));
      } else if (part is OutgoingMention) {
        bodyParts.add(
          MentionPart(part.account, part.displayText ?? '@${part.account}'),
        );
      } else if (part is OutgoingImage) {
        final String mediaId = 'pending:$seed:img$index';
        bodyParts.add(ImagePart(mediaId));
        final Uint8List? bytes = part.source.bytes;
        if (bytes != null && bytes.isNotEmpty) {
          imageBytes[mediaId] = bytes;
        }
      }
    }
    if (bodyParts.isNotEmpty) {
      pending.add(
        PendingSend(
          operationId: '$seed-b',
          message: ChatMessage(
            id: 'pending:$seed-b',
            position: 0,
            senderAccount: self,
            targetAccount: widget.conversation?.isGroup == true
                ? ''
                : widget.peerAccount,
            conversation: widget.conversation,
            createdAt: now,
            kind: ChatMessageKind.body,
            parts: bodyParts,
            bodyFormat: 'markdown',
            replyTo: replyTarget,
          ),
          state: SendFeedbackState.sending,
          imageBytes: imageBytes,
        ),
      );
    }
    for (int index = 0; index < attachments.length; index += 1) {
      final ChatDraftAttachment draft = attachments[index];
      final Uint8List? cover = draft.coverBytes;
      final String mediaId = 'pending:$seed:att$index';
      final String? coverId = cover == null
          ? null
          : 'pending:$seed:cover$index';
      pending.add(
        PendingSend(
          operationId: '$seed-a$index',
          message: ChatMessage(
            id: 'pending:$seed-a$index',
            position: 0,
            senderAccount: self,
            targetAccount: widget.conversation?.isGroup == true
                ? ''
                : widget.peerAccount,
            conversation: widget.conversation,
            createdAt: now,
            kind: ChatMessageKind.attachment,
            replyTo: bodyParts.isEmpty && index == 0 ? replyTarget : null,
            attachment: Attachment(
              mediaId: mediaId,
              kind: draft.kind,
              filename: draft.filename,
              mimeType:
                  draft.attachment.source.mimeType ??
                  'application/octet-stream',
              byteSize: draft.size,
              coverMediaId: coverId,
            ),
          ),
          state: SendFeedbackState.sending,
          imageBytes: coverId == null
              ? const <String, Uint8List>{}
              : <String, Uint8List>{coverId: cover!},
        ),
      );
    }
    return pending;
  }

  /// Maps committed image blocks back to the bytes the composer still holds.
  /// Only used when both sides report the same number of images; a mismatch
  /// means the server normalized the body and guessing would bind wrong bytes.
  Map<String, Uint8List> _bodyLocalPreviews(SendOutcome? outcome) {
    final ChatMessage? message = outcome?.message;
    final List<OutgoingPart>? parts = outcome?.part;
    if (message == null || parts == null) {
      return <String, Uint8List>{};
    }
    final List<ImagePart> images = message.parts
        .whereType<ImagePart>()
        .toList();
    final List<OutgoingImage> outgoing = parts
        .whereType<OutgoingImage>()
        .toList();
    if (images.length != outgoing.length) {
      return <String, Uint8List>{};
    }
    final Map<String, Uint8List> previews = <String, Uint8List>{};
    for (int index = 0; index < images.length; index += 1) {
      final Uint8List? bytes = outgoing[index].source.bytes;
      if (bytes != null && bytes.isNotEmpty) {
        previews[images[index].mediaId] = bytes;
      }
    }
    return previews;
  }

  void _snack(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _buildDesktopPickerOverlay(BuildContext overlayContext) {
    final int totalCount = _totalGroupMemberCount > 0
        ? _totalGroupMemberCount
        : _mentionController.members.length + 1;
    return Positioned.fill(
      child: IgnorePointer(
        ignoring: false,
        child: UnconstrainedBox(
          alignment: Alignment.topLeft,
          child: CompositedTransformFollower(
            link: _pickerLink,
            showWhenUnlinked: false,
            targetAnchor: Alignment.topLeft,
            followerAnchor: Alignment.bottomLeft,
            offset: const Offset(AppSpacing.md, -8),
            child: TapRegion(
              groupId: _mentionTapGroup,
              child: TextFieldTapRegion(
                child: MentionMemberPickerOverlay(
                  candidates: _mentionController.candidates,
                  totalGroupMemberCount: totalCount,
                  otherMemberCount: _mentionController.members.length,
                  query: _mentionController.activeQuery?.query ?? '',
                  highlightedIndex: _mentionController.highlightedIndex,
                  profile: widget.profile,
                  chat: widget.chat,
                  onSelect: _selectMentionMember,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _collapseFocusPage() {
    final page = _focusPage;
    if (page?.isCurrent == true) page!.navigator?.pop();
  }

  Future<void> _openFocusPage() async {
    if (_expanded || !widget.enabled) return;
    final navigator = Navigator.of(context, rootNavigator: true);
    final hadFocus = _focus.hasFocus;
    if (!_controller.selection.isValid) {
      _controller.selection = TextSelection.collapsed(
        offset: _controller.text.length,
      );
    }
    _mentionController.dismissPicker();
    _focus.unfocus();
    _showContext = false;
    final page = MaterialPageRoute<void>(
      builder: (routeContext) => ListenableBuilder(
        listenable: _focusPageRevision,
        builder: (context, _) {
          if (!mounted) return const SizedBox.shrink();
          _focusPageContext = context;
          return _buildFocusPage(context);
        },
      ),
    );
    setState(() => _focusPage = page);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.enabled && page.isCurrent) _focus.requestFocus();
    });
    Future<void> showPage() async {
      await navigator.push(page);
      _focusPageContext = null;
      await page.completed;
    }

    try {
      final cover = widget.coverTranscript;
      await (cover == null ? showPage() : cover(showPage));
    } finally {
      if (mounted) {
        setState(() => _focusPage = null);
        if (hadFocus) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && widget.enabled && !_expanded) _focus.requestFocus();
          });
        }
      }
    }
  }

  Widget _buildFocusPage(BuildContext context) {
    final canEdit = widget.enabled && !InstallSafetyGate.instance.installing;
    final hasDraft =
        _controller.text.trim().isNotEmpty ||
        _parts.isNotEmpty ||
        _attachments.isNotEmpty;
    final quote = _replyTarget;
    final latest = _showContext ? widget.latestMessage?.call() : null;
    final latestIsMine =
        latest?.isMine(
          widget.chat.session.user?.account ?? '',
          selfUserId: widget.selfUserId,
        ) ??
        false;
    final latestAuthor = latestIsMine
        ? '我'
        : latest?.senderUsername ?? widget.conversationName ?? '';

    return Scaffold(
      backgroundColor: AppColors.paper,
      appBar: AppBar(
        backgroundColor: AppColors.surface,
        leading: IconButton(
          key: ChatComposer.collapseKey,
          tooltip: '返回会话',
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: _collapseFocusPage,
        ),
        title: Text(
          '写给 ${widget.conversationName ?? widget.peerAccount}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        ),
        actions: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 8),
            child: Chip(
              label: Text('未发送', style: TextStyle(fontSize: 11)),
              visualDensity: VisualDensity.compact,
              backgroundColor: AppColors.warningSurface,
              side: BorderSide(color: AppColors.warningBorder),
            ),
          ),
          IconButton(
            key: ChatComposer.contextKey,
            tooltip: '查看上下文',
            icon: Icon(
              _showContext
                  ? Icons.keyboard_arrow_up
                  : Icons.keyboard_arrow_down,
              size: 20,
            ),
            onPressed: () => _change(() => _showContext = !_showContext),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Expanded(
              child: Stack(
                children: [
                  SingleChildScrollView(
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.manual,
                    padding: const EdgeInsets.fromLTRB(15, 16, 15, 8),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 760),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (_showContext)
                              Card(
                                margin: const EdgeInsets.only(bottom: 10),
                                color: AppColors.surface,
                                child: Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: Text(
                                    latest == null
                                        ? '暂无最近消息'
                                        : '$latestAuthor\n${messageQuotePreview(latest)}',
                                    maxLines: 4,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                            if (quote != null)
                              _ReplyComposerBar(
                                quote: quote,
                                author: replyQuoteAuthorLabel(
                                  quote,
                                  widget.chat.selfAccount,
                                  selfUserId: widget.selfUserId,
                                ),
                                onCancel: _clearReplyTarget,
                              ),
                            MarkdownFocusEditor(
                              draft: _controller,
                              focusNode: _focus,
                              mentions: _mentionController.spans,
                              enabled: canEdit,
                              contextMenuBuilder: _buildPasteMenu,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (_isDesktopMentionPickerOpen)
                    Positioned(
                      bottom: 4,
                      left: 16,
                      right: 16,
                      child: Center(
                        child: TextFieldTapRegion(
                          child: MentionMemberPickerOverlay(
                            candidates: _mentionController.candidates,
                            totalGroupMemberCount: _totalGroupMemberCount > 0
                                ? _totalGroupMemberCount
                                : _mentionController.members.length + 1,
                            otherMemberCount: _mentionController.members.length,
                            query: _mentionController.activeQuery?.query ?? '',
                            highlightedIndex:
                                _mentionController.highlightedIndex,
                            profile: widget.profile,
                            chat: widget.chat,
                            onSelect: _selectMentionMember,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              decoration: const BoxDecoration(
                color: AppColors.surface,
                border: Border(top: BorderSide(color: AppColors.border)),
              ),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _draftStrip(),
                      Row(
                        children: [
                          _CircleButton(
                            key: ChatComposer.attachMenuKey,
                            tooltip: '添加图片或文件',
                            icon: Icons.add_rounded,
                            iconColor: AppColors.accentDeep,
                            background: AppColors.accentSoft,
                            onTap: canEdit ? _openAttachSheet : null,
                          ),
                          const SizedBox(width: 10),
                          const Expanded(
                            child: Text(
                              'Enter 换行',
                              style: TextStyle(
                                color: AppColors.inkMuted,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 76,
                            child: FilledButton(
                              key: ChatComposer.sendKey,
                              onPressed: canEdit && hasDraft ? _send : null,
                              style: FilledButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                shape: const StadiumBorder(),
                              ),
                              child: const Text('发送', maxLines: 1),
                            ),
                          ),
                        ],
                      ),
                      _inlineAttachments(context),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_expanded) return const SizedBox(height: 54);
    // The send key is emphasised for any sendable content, including plain
    // text that still lives in the input. The staged strip, however, only
    // belongs to text/image parts and attachments; showing a duplicate text
    // chip for the field itself used to add a 64px band on every keystroke.
    final bool hasSendable =
        _controller.text.trim().isNotEmpty ||
        _parts.isNotEmpty ||
        _attachments.isNotEmpty;
    final bool spacious = MediaQuery.sizeOf(context).width >= 560;
    final bool staged = _parts.isNotEmpty || _attachments.isNotEmpty;
    final Radius fieldRadius = Radius.circular(
      spacious || staged ? AppRadius.button : 22,
    );
    final Color sendFill = spacious || staged
        ? AppColors.accent
        : AppColors.accentDeep;
    final ReplyQuote? replyTarget = _replyTarget;
    final String hint = !widget.enabled
        ? '无法发送消息'
        : replyTarget != null
        ? '回复 ${replyQuoteAuthorLabel(replyTarget, widget.chat.selfAccount, selfUserId: widget.selfUserId)}…'
        : _isGroup
        ? (_usesSendShortcut ? '输入消息… Enter 发送 · 输入 @ 点名' : '输入消息… 输入 @ 点名')
        : (_usesSendShortcut ? '输入消息… Enter 发送' : '输入消息…');
    return IgnorePointer(
      key: ChatComposer.safetyGateKey,
      ignoring: InstallSafetyGate.instance.installing,
      child: CompositedTransformTarget(
        link: _pickerLink,
        child: OverlayPortal(
          controller: _pickerOverlay,
          overlayChildBuilder: _buildDesktopPickerOverlay,
          child: TapRegion(
            groupId: _mentionTapGroup,
            consumeOutsideTaps: _attachOpen,
            onTapOutside: (_) {
              if (_attachOpen) _closeAttachments();
              if (_isDesktopMentionPickerOpen) {
                _mentionController.dismissPicker();
              }
            },
            child: Container(
              decoration: const BoxDecoration(
                color: AppColors.surface,
                border: Border(top: BorderSide(color: AppColors.border)),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    AppSpacing.md,
                    spacious ? AppSpacing.smPlus : AppSpacing.sm,
                    spacious ? AppSpacing.md : AppSpacing.sm,
                    spacious ? AppSpacing.smPlus : AppSpacing.sm,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (replyTarget != null)
                        _ReplyComposerBar(
                          quote: replyTarget,
                          author: replyQuoteAuthorLabel(
                            replyTarget,
                            widget.chat.selfAccount,
                            selfUserId: widget.selfUserId,
                          ),
                          onCancel: _clearReplyTarget,
                        ),
                      _draftStrip(),
                      if (_failed.isNotEmpty)
                        TextButton(
                          onPressed: _discardFailed,
                          child: const Text('清除失败项'),
                        ),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: <Widget>[
                          // One round "+" collects the existing image and file
                          // entries; there is no separate paperclip in the bar.
                          _CircleButton(
                            key: ChatComposer.attachMenuKey,
                            tooltip: '添加',
                            icon: Icons.add_rounded,
                            iconColor: AppColors.accentDeep,
                            background: AppColors.accentSoft,
                            onTap: widget.enabled ? _openAttachSheet : null,
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: Stack(
                              children: [
                                Container(
                                  constraints: const BoxConstraints(
                                    minHeight: 44,
                                  ),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: widget.enabled
                                        ? (spacious || staged
                                              ? AppColors.navShelf
                                              : AppColors.surface)
                                        : Theme.of(context).disabledColor
                                              .withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.all(fieldRadius),
                                    border: Border.all(
                                      color: Colors.transparent,
                                    ),
                                  ),
                                  padding: const EdgeInsets.only(
                                    left: AppSpacing.md,
                                    right: AppSpacing.md + 44,
                                  ),
                                  child: _compactPreview && widget.enabled
                                      ? MarkdownFocusEditor(
                                          draft: _controller,
                                          focusNode: _focus,
                                          compact: true,
                                          compactHint: hint,
                                          fieldKey: ChatComposer.inputKey,
                                          mentions: _mentionController.spans,
                                          contextMenuBuilder: _buildPasteMenu,
                                          enabled:
                                              widget.enabled &&
                                              !InstallSafetyGate
                                                  .instance
                                                  .installing,
                                        )
                                      : TextField(
                                          key: ChatComposer.inputKey,
                                          controller: widget.enabled
                                              ? _controller
                                              : _disabledInput,
                                          focusNode: _focus,
                                          contextMenuBuilder: _buildPasteMenu,
                                          enabled:
                                              widget.enabled &&
                                              !InstallSafetyGate
                                                  .instance
                                                  .installing,
                                          minLines: 1,
                                          maxLines: 5,
                                          textInputAction:
                                              TextInputAction.newline,
                                          // The outer pill paints both fill and outline.
                                          decoration: InputDecoration(
                                            hintText: hint,
                                            hintMaxLines: 1,
                                            isDense: true,
                                            filled: false,
                                            border: InputBorder.none,
                                            enabledBorder: InputBorder.none,
                                            focusedBorder: InputBorder.none,
                                            disabledBorder: InputBorder.none,
                                            contentPadding:
                                                const EdgeInsets.symmetric(
                                                  horizontal: AppSpacing.xs,
                                                ),
                                          ),
                                        ),
                                ),
                                Positioned(
                                  top: 0,
                                  right: AppSpacing.sm,
                                  width: 44,
                                  height: 44,
                                  child: IconButton(
                                    key: ChatComposer.expandKey,
                                    tooltip: '全屏编辑',
                                    padding: EdgeInsets.zero,
                                    icon: const Icon(
                                      Icons.open_in_full,
                                      size: 17,
                                    ),
                                    onPressed: widget.enabled
                                        ? _openFocusPage
                                        : null,
                                  ),
                                ),
                                Positioned.fill(
                                  child: IgnorePointer(
                                    child: ListenableBuilder(
                                      listenable: _focus,
                                      builder: (context, _) => DecoratedBox(
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.all(
                                            fieldRadius,
                                          ),
                                          border: Border.all(
                                            color: _focus.hasFocus
                                                ? AppColors.accent
                                                : widget.enabled
                                                ? AppColors.controlOutline
                                                : AppColors.border,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Tooltip(
                            message: _usesSendShortcut ? '发送（Enter）' : '发送',
                            child: _CircleButton(
                              key: ChatComposer.sendKey,
                              icon: Icons.arrow_forward_rounded,
                              iconColor: hasSendable
                                  ? AppColors.surface
                                  : AppColors.inkMuted,
                              background: hasSendable
                                  ? sendFill
                                  : AppColors.surface,
                              border: hasSendable ? sendFill : AppColors.border,
                              onTap: widget.enabled ? _send : null,
                            ),
                          ),
                        ],
                      ),
                      _inlineAttachments(context),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _draftStrip() => _DraftStrip(
    items: <Object>[..._parts, ..._attachments],
    chip: (item) => switch (item) {
      final ChatDraftPart part => _partChip(part),
      final ChatDraftAttachment attachment => _attachmentChip(attachment),
      _ => throw StateError('Unexpected draft item'),
    },
  );

  Widget _partChip(ChatDraftPart part) {
    final Widget content = part.bytes == null
        ? Container(
            constraints: const BoxConstraints(maxWidth: 180),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            alignment: Alignment.centerLeft,
            child: Text(
              (part.part as OutgoingText).text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: AppFontSize.secondary),
            ),
          )
        : ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.memory(
              part.bytes!,
              width: 56,
              height: 56,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder:
                  (BuildContext context, Object error, StackTrace? stack) {
                    return const SizedBox(width: 56, height: 56);
                  },
            ),
          );
    return Padding(
      padding: const EdgeInsets.only(right: AppSpacing.sm),
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          Container(
            height: 56,
            decoration: BoxDecoration(
              color: AppColors.paper,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.border),
            ),
            child: content,
          ),
          Positioned(
            right: -6,
            top: -6,
            child: InkWell(
              onTap: () {
                _change(() => _parts.remove(part));
                _persistDraft();
              },
              child: Container(
                width: 18,
                height: 18,
                decoration: const BoxDecoration(
                  color: AppColors.ink,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.close,
                  size: 12,
                  color: AppColors.surface,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _attachmentChip(ChatDraftAttachment attachment) {
    return Padding(
      padding: const EdgeInsets.only(right: AppSpacing.sm),
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          Container(
            height: 56,
            constraints: const BoxConstraints(maxWidth: 220),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: AppColors.paper,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (attachment.coverBytes != null)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: Image.memory(
                      attachment.coverBytes!,
                      width: 40,
                      height: 40,
                      fit: BoxFit.cover,
                    ),
                  )
                else
                  Icon(
                    Icons.insert_drive_file_outlined,
                    color: attachmentColor(
                      attachment.kind == AttachmentKind.document
                          ? 'application/pdf'
                          : 'application/octet-stream',
                    ),
                  ),
                const SizedBox(width: 6),
                Flexible(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        attachment.filename,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '${attachment.kind.previewLabel} · '
                        '${formatBytes(attachment.size)}',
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
          ),
          Positioned(
            right: -6,
            top: -6,
            child: InkWell(
              onTap: () {
                _change(() => _attachments.remove(attachment));
                _persistDraft();
              },
              child: Container(
                width: 18,
                height: 18,
                decoration: const BoxDecoration(
                  color: AppColors.ink,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.close,
                  size: 12,
                  color: AppColors.surface,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A round, thin-outlined icon button used by the composer bar.
class _CircleButton extends StatelessWidget {
  const _CircleButton({
    super.key,
    required this.icon,
    required this.iconColor,
    this.tooltip,
    this.background = AppColors.surface,
    this.border = AppColors.border,
    this.onTap,
  });

  final IconData icon;
  final Color iconColor;
  final String? tooltip;
  final Color background;
  final Color border;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final Widget button = SizedBox(
      width: 44,
      height: 44,
      child: Material(
        color: onTap == null ? AppColors.paper : background,
        shape: CircleBorder(
          side: BorderSide(color: onTap == null ? AppColors.border : border),
        ),
        child: InkWell(
          canRequestFocus: onTap != null,
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: Icon(
            icon,
            size: 20,
            color: onTap == null ? Theme.of(context).disabledColor : iconColor,
          ),
        ),
      ),
    );
    if (tooltip == null) {
      return button;
    }
    return Tooltip(message: tooltip!, child: button);
  }
}

/// DEA-520 v1 Option A quote bar spanning across the top of the composer row.
class _ReplyComposerBar extends StatelessWidget {
  const _ReplyComposerBar({
    required this.quote,
    required this.author,
    required this.onCancel,
  });

  final ReplyQuote quote;
  final String author;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final String preview = quote.preview.isEmpty ? '[消息]' : quote.preview;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: ClipRRect(
        key: ChatComposer.replyBarKey,
        borderRadius: BorderRadius.circular(AppRadius.media),
        child: Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: AppColors.accentSoft,
            borderRadius: BorderRadius.circular(AppRadius.media),
            border: Border.all(color: AppColors.border),
          ),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Container(width: 3, color: AppColors.accent),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(9, 6, 4, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          '回复 $author',
                          key: ChatComposer.replyAuthorKey,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            height: 1.35,
                            fontWeight: FontWeight.w800,
                            color: AppColors.accentDeep,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          preview,
                          key: ChatComposer.replyPreviewKey,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: AppFontSize.meta,
                            height: 1.35,
                            color: AppColors.inkMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Center(
                  child: Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Tooltip(
                      message: '取消引用',
                      child: Semantics(
                        button: true,
                        label: '取消引用',
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            key: ChatComposer.replyCancelKey,
                            onTap: onCancel,
                            customBorder: const CircleBorder(),
                            child: SizedBox(
                              width: 30,
                              height: 30,
                              child: Center(
                                child: Container(
                                  width: 24,
                                  height: 24,
                                  decoration: BoxDecoration(
                                    color: AppColors.surface,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: AppColors.warningBorder,
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.close_rounded,
                                    size: 14,
                                    color: AppColors.warning,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MentionTextEditingController extends TextEditingController {
  _MentionTextEditingController({
    required this.mentionsProvider,
    required this.isGroupProvider,
  });

  final GroupMentionComposerController Function() mentionsProvider;
  final bool Function() isGroupProvider;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (!isGroupProvider()) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final List<MentionSpan> spans = mentionsProvider().spans;
    final String text = value.text;
    final bool hasComposing =
        withComposing &&
        value.composing.isValid &&
        !value.composing.isCollapsed &&
        value.composing.start >= 0 &&
        value.composing.end <= text.length;
    if (spans.isEmpty || hasComposing) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final List<MentionSpan> validSpans = <MentionSpan>[
      for (final MentionSpan span in spans)
        if (span.start >= 0 &&
            span.end <= text.length &&
            span.start < span.end &&
            text.substring(span.start, span.end) == span.label)
          span,
    ]..sort((MentionSpan a, MentionSpan b) => a.start.compareTo(b.start));
    if (validSpans.isEmpty) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final TextStyle tokenStyle = (style ?? const TextStyle()).copyWith(
      color: AppColors.accentDeep,
      backgroundColor: AppColors.accentSoft,
      fontWeight: FontWeight.w700,
    );
    final List<InlineSpan> children = <InlineSpan>[];
    int cursor = 0;
    for (final MentionSpan span in validSpans) {
      if (span.start < cursor) {
        continue;
      }
      if (span.start > cursor) {
        children.add(
          TextSpan(text: text.substring(cursor, span.start), style: style),
        );
      }
      children.add(
        TextSpan(text: text.substring(span.start, span.end), style: tokenStyle),
      );
      cursor = span.end;
    }
    if (cursor < text.length) {
      children.add(TextSpan(text: text.substring(cursor), style: style));
    }
    return TextSpan(style: style, children: children);
  }
}

/// AnimatedList preserves each surviving thumbnail's position as a removed
/// chip gives back its width. Draft contents remain owned by the composer.
class _DraftStrip extends StatefulWidget {
  const _DraftStrip({required this.items, required this.chip});

  final List<Object> items;
  final Widget Function(Object) chip;

  @override
  State<_DraftStrip> createState() => _DraftStripState();
}

class _DraftStripState extends State<_DraftStrip> {
  static const double _height = 64;

  final _listKey = GlobalKey<AnimatedListState>();
  late final List<Object> _items = List.of(widget.items);

  @override
  void didUpdateWidget(_DraftStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    final list = _listKey.currentState;
    if (list == null || AppMotion.isReduced(context)) {
      _items
        ..clear()
        ..addAll(widget.items);
      return;
    }
    for (int i = _items.length - 1; i >= 0; i--) {
      final item = _items[i];
      if (widget.items.contains(item)) continue;
      _items.removeAt(i);
      list.removeItem(
        i,
        (context, animation) => _transition(item, animation, removing: true),
        duration: AppMotion.micro,
      );
    }
    for (int i = 0; i < widget.items.length; i++) {
      final item = widget.items[i];
      if (i < _items.length && identical(_items[i], item)) continue;
      _items.insert(i, item);
      list.insertItem(i, duration: AppMotion.micro);
    }
  }

  Widget _transition(
    Object item,
    Animation<double> animation, {
    bool removing = false,
  }) {
    final Animation<double> progress = animation.drive(
      CurveTween(curve: AppMotion.standard),
    );
    return SizeTransition(
      axis: Axis.horizontal,
      alignment: Alignment.centerLeft,
      sizeFactor: progress,
      child: FadeTransition(
        opacity: progress,
        child: IgnorePointer(
          ignoring: removing,
          child: ExcludeSemantics(
            excluding: removing,
            child: KeyedSubtree(key: ObjectKey(item), child: widget.chip(item)),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool reduced = AppMotion.isReduced(context);
    const padding = EdgeInsets.only(bottom: AppSpacing.sm);
    if (reduced) {
      return SizedBox(
        height: widget.items.isEmpty ? 0 : _height,
        child: ListView(
          padding: padding,
          scrollDirection: Axis.horizontal,
          children: [for (final item in widget.items) widget.chip(item)],
        ),
      );
    }
    return TweenAnimationBuilder<double>(
      tween: Tween(end: widget.items.isEmpty ? 0 : 1),
      duration: AppMotion.micro,
      curve: AppMotion.standard,
      builder: (context, value, child) => value <= 0
          ? const SizedBox.shrink()
          : ClipRect(
              child: SizedBox(
                height: _height * value,
                child: OverflowBox(
                  alignment: Alignment.bottomCenter,
                  minHeight: _height,
                  maxHeight: _height,
                  child: Opacity(opacity: value, child: child),
                ),
              ),
            ),
      child: AnimatedList(
        key: _listKey,
        padding: padding,
        scrollDirection: Axis.horizontal,
        initialItemCount: _items.length,
        itemBuilder: (context, index, animation) =>
            _transition(_items[index], animation),
      ),
    );
  }
}
