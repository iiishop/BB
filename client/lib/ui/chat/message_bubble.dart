import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import '../widgets/app_status.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/mention_models.dart';
import '../../services/chat_service.dart';
import '../../services/conversation_access.dart';
import '../widgets/profile_avatar.dart';
import 'chat_avatars.dart';
import '../media/photo_format.dart';
import '../media/thumbnail_image.dart';
import 'chat_format.dart';
import 'chat_markdown.dart';
import 'chat_reply_helpers.dart';
import 'pending_send.dart';
import 'directory_name.dart';

/// Plays the entrance for a genuinely new message.
///
/// The flag is computed by the chat page from "this identity was not on screen
/// before", so history loads, scroll rebuilds, conversation switches and
/// refreshed pages pass `animate: false` and never replay an old bubble.
class MessageEntrance extends StatefulWidget {
  const MessageEntrance({
    super.key,
    required this.child,
    required this.animate,
    this.duration = const Duration(milliseconds: 160),
  });

  final Widget child;
  final bool animate;
  final Duration duration;

  static const Key animationKey = Key('message-entrance-animation');

  @override
  State<MessageEntrance> createState() => _MessageEntranceState();
}

class _MessageEntranceState extends State<MessageEntrance>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  bool _resolvedEntrance = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool reduced = AppMotion.isReduced(context);
    final controller = _controller;
    if (reduced && controller != null && controller.isAnimating) {
      controller.value = 1;
    }
    if (!_resolvedEntrance) {
      _resolvedEntrance = true;
      if (widget.animate && !reduced) {
        _controller = AnimationController(
          vsync: this,
          duration: widget.duration,
        )..forward();
      }
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AnimationController? controller = _controller;
    if (controller == null) {
      return widget.child;
    }
    return AnimatedBuilder(
      key: MessageEntrance.animationKey,
      animation: controller,
      child: widget.child,
      builder: (BuildContext context, Widget? child) {
        final double value = Curves.easeOutCubic.transform(controller.value);
        return Opacity(
          opacity: value,
          child: Transform.translate(
            offset: Offset(0, (1 - value) * 6),
            child: child,
          ),
        );
      },
    );
  }
}

/// Visual distinction for scroll-jump target pulses in [MessageBubble].
enum MessageHighlightKind { quote, alert }

/// One incoming/outgoing chat bubble with ordered text/image content or an
/// independent attachment card.
class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.message,
    required this.selfAccount,
    this.selfUserId,
    this.senderAvatarKey,
    required this.peerUsername,
    required this.chat,
    required this.avatars,
    this.onSaveAs,
    this.onDownload,
    this.onPlay,
    this.onOpenMedia,
    this.onAvatarTap,
    this.prepareAvatarMention,
    this.onMentionTap,
    this.duplicateMentionNames = const <String, String>{},
    this.onReply,
    this.onRecall,
    this.canRecall,
    this.recallDeadline,
    this.onTapQuote,
    this.highlightKind,
    this.composingReplyTarget = false,
    this.localMediaPreview,
    this.mediaConversation,
    this.mediaAccess,
    this.busy = false,
    this.sendState,
    this.onRetry,
    this.statusUnconfirmed = false,
    this.waitingForNetwork = false,
    this.senderOffline = false,
    this.showAvatar = true,
    this.isRunEnd = true,
    this.showSenderName = false,
    this.loadedQuoteSenderId,
    this.originKeyFor,
    this.mediaMaxWidth,
    this.bubbleMaxWidth,
    this.unreadAlert,
  });

  final ChatMessage message;
  final bool waitingForNetwork;
  final bool senderOffline;
  final String selfAccount;
  final String? selfUserId;
  final String? senderAvatarKey;
  final String peerUsername;
  final ChatService chat;
  final ConversationRef? mediaConversation;
  final ConversationAccessController? mediaAccess;

  /// One request per account per chat visit, shared with the AppBar.
  final ChatAvatarController avatars;
  final VoidCallback? onSaveAs;
  final VoidCallback? onDownload;
  final VoidCallback? onPlay;

  /// Enters reply composition targeting this message (right-click, long-press,
  /// or mobile left-swipe).
  final VoidCallback? onReply;
  final VoidCallback? onRecall;
  final bool Function()? canRecall;
  final DateTime? recallDeadline;

  /// Invoked when the user taps the quoted original block (`replyTo`) inside
  /// this bubble. Receives the original message id.
  final ValueChanged<String>? onTapQuote;

  /// Temporary visual pulse after jumping to a quoted original vs unread alert.
  final MessageHighlightKind? highlightKind;

  /// True while the composer below is currently drafting a reply to this bubble.
  final bool composingReplyTarget;

  /// Opens the full-screen viewer at this media slot; null disables the tap.
  final void Function(ChatMessage message, int? partIndex)? onOpenMedia;

  /// Opens the sender's profile when tapping a left-side message avatar.
  final VoidCallback? onAvatarTap;
  final VoidCallback? Function()? prepareAvatarMention;
  final Future<void> Function(String account)? onMentionTap;

  /// Current duplicate display names, keyed by each member's account.
  final Map<String, String> duplicateMentionNames;

  /// Already-held bytes for a just-sent or still-pending image of the current
  /// account.
  final Uint8List? Function(String mediaId)? localMediaPreview;
  final bool busy;

  /// Local only: null means the server committed this message.
  final SendFeedbackState? sendState;
  final VoidCallback? onRetry;

  /// A local failure whose authoritative operation lookup is not terminal.
  /// It keeps the retry entry but must not claim the message was not sent.
  final bool statusUnconfirmed;

  /// Grouping: only the first bubble of a same-sender run shows the avatar.
  final bool showAvatar;

  /// Grouping: the sender-side bottom corner tightens at the run end.
  final bool isRunEnd;

  /// Group chats display the sender's username above incoming runs.
  final bool showSenderName;
  final String? loadedQuoteSenderId;

  /// Page-owned key for one painted thumbnail occurrence of this message.
  ///
  /// The same media id may legitimately appear in several messages (the user
  /// sends one image twice). Each occurrence needs its own key — keyed by the
  /// message and the content slot — or the viewer transition anchors two live
  /// `RepaintBoundary`s on one `GlobalKey`.
  final GlobalKey? Function(ChatMessage message, int? partIndex)? originKeyFor;

  /// Width of the transcript's message area (2/3 of it is the body-photo
  /// width). Computed by the page, so a dual pane never asks for a phone-wide
  /// picture.
  final double? mediaMaxWidth;

  /// Desktop limit derived from the containing chat pane.
  final double? bubbleMaxWidth;

  /// Server unread alert metadata for this message, if still unread.
  final UnreadAlert? unreadAlert;

  /// True briefly after jumping to this message from the unread jump button.

  static const Key sendingKey = Key('chat-bubble-sending');
  static const Key failedKey = Key('chat-bubble-failed');
  static const Key tailKey = Key('chat-bubble-tail');
  static const Key copyActionKey = Key('chat-message-action-copy');
  static const Key replyActionKey = Key('chat-message-action-reply');
  static const Key sheetCancelKey = Key('chat-message-sheet-cancel');

  static Key avatarKeyFor(String messageIdentity) =>
      ValueKey<String>('chat-message-avatar-$messageIdentity');
  static Key mentionKeyFor(String messageIdentity, int partIndex, int start) =>
      ValueKey<String>(
        'chat-message-mention-$messageIdentity-$partIndex-$start',
      );
  static Key quoteKeyFor(String messageIdentity) =>
      ValueKey<String>('chat-bubble-quote-$messageIdentity');
  static Key highlightKeyFor(String messageIdentity) =>
      ValueKey<String>('chat-bubble-highlight-$messageIdentity');
  static Key swipeAffordanceKeyFor(String messageIdentity) =>
      ValueKey<String>('chat-bubble-swipe-$messageIdentity');

  bool get mine => message.isMine(selfAccount, selfUserId: selfUserId);

  @override
  Widget build(BuildContext context) {
    final bool failed = sendState == SendFeedbackState.failed;
    final bool unconfirmed = failed && statusUnconfirmed;
    final bool sending = sendState == SendFeedbackState.sending;
    final bool interactive = sendState == null;

    // A message that carries only pictures renders as photo blocks on the
    // transcript itself: no bubble fill, no bubble padding, no per-message
    // time. Reference image: the landscape shot is the largest object on the
    // screen and the rounded corners are cut on the photo.
    final bool photosOnly =
        message.kind == ChatMessageKind.body &&
        message.parts.isNotEmpty &&
        message.parts.every((MessagePart part) => part is ImagePart);
    if (photosOnly) {
      return _photoMessage(
        context,
        failed: failed,
        unconfirmed: unconfirmed,
        sending: sending,
        interactive: interactive,
      );
    }

    final Color fill = failed
        ? unconfirmed
              ? AppColors.warningSurface
              : AppColors.dangerSurface
        : mine
        ? AppColors.bubbleMine
        : AppColors.bubblePeer;
    final Color textColor = AppColors.ink;
    final Color mutedColor = unconfirmed
        ? AppColors.warning
        : failed
        ? AppColors.danger
        : AppColors.inkMutedOnTint;
    final double maxWidth =
        bubbleMaxWidth ??
        math.min(340, MediaQuery.sizeOf(context).width * 0.74);
    final Border? bubbleBorder = failed
        ? Border.all(
            color: unconfirmed
                ? AppColors.warningBorder
                : AppColors.dangerBorder,
          )
        : highlightKind == MessageHighlightKind.quote
        ? Border.all(color: AppColors.warning, width: 2)
        : highlightKind == MessageHighlightKind.alert
        ? Border.all(color: AppColors.accent, width: 2)
        : composingReplyTarget
        ? Border.all(
            color: AppColors.warning.withValues(alpha: 0.5),
            width: 1.5,
          )
        : null;
    final markdown = message.bodyFormat == 'markdown';
    final Widget content = Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (message.replyTo != null)
              _BubbleReplyQuote(
                quoteKey: MessageBubble.quoteKeyFor(message.identity),
                quote: message.replyTo!,
                chat: chat,
                senderId: message.replyTo!.senderId ?? loadedQuoteSenderId,
                mine: mine,
                selfAccount: selfAccount,
                selfUserId: selfUserId,
                onTap: interactive && onTapQuote != null
                    ? () => onTapQuote!(message.replyTo!.messageId)
                    : null,
              ),
            if (message.kind == ChatMessageKind.attachment)
              _AttachmentCard(
                message: message,
                conversation: mediaConversation ?? message.conversation,
                access: mediaAccess,
                chat: chat,
                mine: mine,
                busy: busy,
                interactive: interactive,
                senderOffline: senderOffline,
                textColor: textColor,
                mutedColor: mutedColor,
                localMediaPreview: localMediaPreview,
                onSaveAs: interactive ? onSaveAs : null,
                onDownload: interactive ? onDownload : null,
                onOpenMedia: interactive ? onOpenMedia : null,
                originKeyFor: originKeyFor,
                mediaMaxWidth: mediaMaxWidth,
              )
            else if (markdown)
              _markdownBody(context, textColor, interactive)
            else
              ..._bodyContent(context, textColor, interactive),
            if (sending || failed) ...<Widget>[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerRight,
                child: _StatusSlot(
                  sending: sending,
                  failed: failed,
                  unconfirmed: unconfirmed,
                  onRetry: waitingForNetwork ? onRetry : null,
                  waitingForNetwork: waitingForNetwork,
                  mutedColor: mutedColor,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    final Widget bubble = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: markdown ? content : IntrinsicWidth(child: content),
    );

    // The group head carries a small tail on the sender's side.
    final Widget tailed = Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        bubble,
        if (bubbleBorder != null)
          Positioned.fill(
            child: IgnorePointer(
              key: highlightKind == null
                  ? null
                  : MessageBubble.highlightKeyFor(message.identity),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: bubbleBorder,
                  borderRadius: BorderRadius.circular(18),
                ),
              ),
            ),
          ),
        if (showAvatar)
          Positioned(
            top: 9,
            left: mine ? null : -6,
            right: mine ? -6 : null,
            child: CustomPaint(
              key: MessageBubble.tailKey,
              size: const Size(7, 10),
              painter: _BubbleTailPainter(color: fill, pointLeft: !mine),
            ),
          ),
      ],
    );

    final Widget tailedBubble = _BubbleActionSurface(
      message: message,
      onTap: failed ? onRetry : null,
      onReply: interactive ? onReply : null,
      onRecall: interactive ? onRecall : null,
      canRecall: canRecall,
      recallDeadline: recallDeadline,
      onDownload: interactive ? onDownload : null,
      onPlay:
          interactive &&
              onPlay != null &&
              message.isAttachmentKind(AttachmentKind.video)
          ? onPlay
          : null,
      onSaveAs: interactive ? onSaveAs : null,
      semanticsLabel: failed
          ? unconfirmed
                ? '消息状态待确认，点按重试'
                : '消息未发送，点按重试'
          : sending
          ? '消息发送中'
          : null,
      semanticsButton: failed,
      child: tailed,
    );
    final List<Widget> headerTags = <Widget>[
      if (!mine && unreadAlert?.mention == true)
        const _UnreadAlertTag(
          label: '未读 @',
          background: AppColors.accentSoft,
          foreground: AppColors.accentDeep,
        ),
      if (!mine && unreadAlert?.reply == true)
        const _UnreadAlertTag(
          label: '未读回复',
          background: AppColors.warningSurface,
          foreground: AppColors.warning,
        ),
    ];
    final bool showHeaderRow =
        (!mine && showAvatar && showSenderName) || headerTags.isNotEmpty;
    final Widget bubbleColumn = showHeaderRow
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 3),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    if (!mine && showAvatar && showSenderName) _senderName(),
                    ...headerTags,
                  ],
                ),
              ),
              tailedBubble,
            ],
          )
        : tailedBubble;

    return Row(
      crossAxisAlignment: showAvatar
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.end,
      mainAxisAlignment: mine ? MainAxisAlignment.end : MainAxisAlignment.start,
      children: <Widget>[
        if (!mine) ...<Widget>[
          _avatarSlot(false),
          const SizedBox(width: AppSpacing.sm),
        ],
        Flexible(child: bubbleColumn),
      ],
    );
  }

  Widget _senderName() => DirectoryName(
    name: _resolvedSenderLabel(),
    number: message.senderAccount,
    senderId: isValidAccount(message.senderAccount) ? message.senderId : null,
    chat: chat,
    style: const TextStyle(
      fontSize: AppFontSize.meta,
      color: AppColors.inkMuted,
      fontWeight: FontWeight.w600,
    ),
  );

  String _resolvedSenderLabel() {
    if (message.senderUsername != null && message.senderUsername!.isNotEmpty) {
      return message.senderUsername!;
    }
    if (message.senderAccount.isNotEmpty) {
      return message.senderAccount;
    }
    return peerUsername;
  }

  /// Photo blocks for a picture-only message, plus any send feedback.
  Widget _photoMessage(
    BuildContext context, {
    required bool failed,
    required bool unconfirmed,
    required bool sending,
    required bool interactive,
  }) {
    final double maxWidth =
        mediaMaxWidth ?? math.min(MediaQuery.sizeOf(context).width * 0.66, 420);
    final List<Widget> blocks = <Widget>[
      if (message.replyTo != null)
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: _BubbleReplyQuote(
            quoteKey: MessageBubble.quoteKeyFor(message.identity),
            quote: message.replyTo!,
            chat: chat,
            senderId: message.replyTo!.senderId ?? loadedQuoteSenderId,
            mine: mine,
            selfAccount: selfAccount,
            selfUserId: selfUserId,
            onTap: interactive && onTapQuote != null
                ? () => onTapQuote!(message.replyTo!.messageId)
                : null,
          ),
        ),
    ];
    for (int index = 0; index < message.parts.length; index += 1) {
      final MessagePart part = message.parts[index];
      if (part is! ImagePart) {
        continue;
      }
      blocks.add(
        Padding(
          padding: EdgeInsets.only(
            bottom: index == message.parts.length - 1 ? 0 : AppSpacing.xs,
          ),
          child: GestureDetector(
            key: ValueKey<String>('chat-media-${part.mediaId}'),
            behavior: HitTestBehavior.opaque,
            onTap: failed
                ? onRetry
                : onOpenMedia == null
                ? null
                : () => onOpenMedia!(message, index),
            child: RepaintBoundary(
              key: originKeyFor?.call(message, index),
              child: _BodyPhoto(
                chat: chat,
                conversation: mediaConversation ?? message.conversation,
                access: mediaAccess,
                messageId: message.id,
                part: part,
                localBytes: localMediaPreview?.call(part.mediaId),
                maxWidth: maxWidth,
                animateResize: true,
              ),
            ),
          ),
        ),
      );
    }
    final Widget photoColumn = Column(
      crossAxisAlignment: mine
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (!mine && showAvatar && showSenderName)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: _senderName(),
          ),
        _BubbleActionSurface(
          message: message,
          onReply: interactive ? onReply : null,
          onRecall: interactive ? onRecall : null,
          canRecall: canRecall,
          recallDeadline: recallDeadline,
          child: Stack(
            children: [
              Column(
                crossAxisAlignment: mine
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: blocks,
              ),
              if (highlightKind != null)
                Positioned.fill(
                  child: IgnorePointer(
                    key: MessageBubble.highlightKeyFor(message.identity),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: highlightKind == MessageHighlightKind.quote
                              ? AppColors.warning
                              : AppColors.accent,
                          width: 2,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (sending || failed)
          _StatusSlot(
            sending: sending,
            failed: failed,
            unconfirmed: unconfirmed,
            mutedColor: unconfirmed
                ? AppColors.warning
                : failed
                ? AppColors.danger
                : AppColors.inkMuted,
          ),
      ],
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: mine ? MainAxisAlignment.end : MainAxisAlignment.start,
      children: <Widget>[
        if (!mine) ...<Widget>[
          _avatarSlot(false),
          const SizedBox(width: AppSpacing.sm),
        ],
        Flexible(child: photoColumn),
      ],
    );
  }

  /// A hidden 30px slot keeps consecutive bubbles on one text edge without
  /// repeating the same avatar for every message in a run.
  Widget _avatarSlot(bool isMine) {
    if (!showAvatar) {
      return const SizedBox(width: 32, height: 32);
    }
    return _MessageAvatar(
      key: MessageBubble.avatarKeyFor(message.identity),
      avatars: avatars,
      account: senderAvatarKey ?? message.senderAccount,
      semanticLabel: isMine ? '我的头像' : '$peerUsername 的头像',
      onTap: !isMine && message.senderAccount.isNotEmpty ? onAvatarTap : null,
      prepareMention: prepareAvatarMention,
    );
  }

  bool _useMobileSheet(BuildContext context) {
    final bool compactViewport = MediaQuery.sizeOf(context).width < 600;
    final bool touchPlatform =
        !kIsWeb && (Platform.isAndroid || Platform.isIOS);
    return compactViewport || touchPlatform;
  }

  TextStyle _readingStyle(BuildContext context, Color color) =>
      Theme.of(context).textTheme.bodyLarge!.copyWith(
        color: color,
        fontSize: 16,
        height: 1.5,
        fontWeight: FontWeight.w400,
      );

  Widget _markdownBody(
    BuildContext context,
    Color textColor,
    bool interactive,
  ) {
    final objects = MarkdownObjects(
      message.parts.whereType<TextPart>().map((part) => part.text).join(),
    );
    final text = StringBuffer();
    final style = _readingStyle(context, textColor);
    for (final (index, part) in message.parts.indexed) {
      switch (part) {
        case MentionPart():
          final duplicateName = duplicateMentionNames[part.account];
          text.write(
            objects.add(
              interactive && onMentionTap != null
                  ? _MentionPill(
                      key: mentionKeyFor(message.identity, index, 0),
                      text: part.text,
                      account: part.account,
                      style: style,
                      onTap: onMentionTap!,
                      avatar:
                          duplicateName != null &&
                              part.text == '@$duplicateName'
                          ? ProfileAvatar(
                              bytes: avatars.bytesFor(part.account),
                              size: 16,
                              showBorder: false,
                            )
                          : null,
                    )
                  : Text(part.text, style: style),
            ),
          );
        case TextPart():
          text.write(part.text);
        case ImagePart():
          final placeholder = objects.add(
            _inlinePhoto(part, index, interactive),
          );
          final source = part.markdownSource?.trimLeft();
          final block =
              source == null ||
              source.startsWith('```') ||
              source.startsWith('~~~');
          text.write(block ? '\n\n$placeholder\n\n' : placeholder);
      }
    }
    return ChatMarkdown(
      nodes: objects.parse(text.toString()),
      style: style,
      objects: objects,
    );
  }

  Widget _inlinePhoto(ImagePart part, int index, bool interactive) => Padding(
    padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
    child: GestureDetector(
      key: ValueKey<String>('chat-media-${part.mediaId}'),
      behavior: HitTestBehavior.opaque,
      onTap: interactive && onOpenMedia != null
          ? () => onOpenMedia!(message, index)
          : null,
      child: RepaintBoundary(
        key: originKeyFor?.call(message, index),
        child: _BodyPhoto(
          chat: chat,
          conversation: mediaConversation ?? message.conversation,
          access: mediaAccess,
          messageId: message.id,
          part: part,
          localBytes: localMediaPreview?.call(part.mediaId),
          maxWidth: 220,
        ),
      ),
    ),
  );

  List<Widget> _bodyContent(
    BuildContext context,
    Color textColor,
    bool interactive,
  ) {
    final bool allowTextSelection = interactive && !_useMobileSheet(context);
    final TextStyle textStyle = _readingStyle(context, textColor);
    final List<Widget> children = <Widget>[];
    for (int index = 0; index < message.parts.length; index += 1) {
      final MessagePart part = message.parts[index];
      if (part is TextPart) {
        children.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child:
                part.mentions.isNotEmpty && interactive && onMentionTap != null
                ? _mentionedText(part, index, textStyle, allowTextSelection)
                : IgnorePointer(
                    ignoring: !allowTextSelection,
                    child: SelectableText(
                      part.text,
                      enableInteractiveSelection: allowTextSelection,
                      contextMenuBuilder: (
                        BuildContext _,
                        EditableTextState _,
                      ) => const SizedBox.shrink(),
                      style: textStyle,
                      textAlign: TextAlign.left,
                    ),
                  ),
          ),
        );
      } else if (part is ImagePart) {
        children.add(_inlinePhoto(part, index, interactive));
      }
    }
    return children;
  }

  Widget _mentionedText(
    TextPart part,
    int partIndex,
    TextStyle style,
    bool allowTextSelection,
  ) {
    final List<InlineSpan> spans = <InlineSpan>[];
    int cursor = 0;
    for (final MessageMention mention in part.mentions) {
      if (mention.start < cursor ||
          mention.end <= mention.start ||
          mention.end > part.text.length) {
        continue;
      }
      if (mention.start > cursor) {
        spans.add(TextSpan(text: part.text.substring(cursor, mention.start)));
      }
      final String text = part.text.substring(mention.start, mention.end);
      final String? duplicateName = duplicateMentionNames[mention.account];
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: SelectionContainer.disabled(
            child: _MentionPill(
              key: mentionKeyFor(message.identity, partIndex, mention.start),
              text: text,
              account: mention.account,
              style: style,
              onTap: onMentionTap!,
              avatar: duplicateName != null && text == '@$duplicateName'
                  ? ProfileAvatar(
                      bytes: avatars.bytesFor(mention.account),
                      size: 16,
                      showBorder: false,
                    )
                  : null,
            ),
          ),
        ),
      );
      cursor = mention.end;
    }
    spans.add(TextSpan(text: part.text.substring(cursor)));
    final Widget paragraph = Text.rich(TextSpan(style: style, children: spans));
    return allowTextSelection
        ? SelectionArea(
            contextMenuBuilder: (BuildContext _, SelectableRegionState _) =>
                const SizedBox.shrink(),
            child: paragraph,
          )
        : paragraph;
  }
}

class _MentionPill extends StatefulWidget {
  const _MentionPill({
    super.key,
    required this.text,
    required this.account,
    required this.style,
    required this.onTap,
    this.avatar,
  });

  final String text;
  final String account;
  final TextStyle style;
  final Future<void> Function(String account) onTap;
  final ProfileAvatar? avatar;

  @override
  State<_MentionPill> createState() => _MentionPillState();
}

class _MentionPillState extends State<_MentionPill> {
  Timer? _returnHighlight;

  Future<void> _open() async {
    await widget.onTap(widget.account);
    if (!mounted) {
      return;
    }
    _returnHighlight?.cancel();
    setState(() {
      _returnHighlight = Timer(const Duration(milliseconds: 1300), () {
        setState(() => _returnHighlight = null);
      });
    });
  }

  @override
  void dispose() {
    _returnHighlight?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool returned = _returnHighlight != null;
    final ProfileAvatar? avatar = widget.avatar;
    final StadiumBorder border = StadiumBorder(
      side: BorderSide(
        color: AppColors.accent.withValues(alpha: returned ? 1 : 0.34),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 1),
      child: Semantics(
        link: true,
        label: '提及 ${widget.text}，BB号 ${widget.account}，打开个人资料',
        onTap: _open,
        child: Material(
          color: AppColors.accentSoft,
          shape: border,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: border,
            onTap: _open,
            excludeFromSemantics: true,
            child: ExcludeSemantics(
              child: Padding(
                padding: EdgeInsets.only(
                  left: avatar == null ? 6 : 3,
                  right: 6,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (avatar != null) ...<Widget>[
                      avatar,
                      const SizedBox(width: 4),
                    ],
                    Flexible(
                      child: Text(
                        widget.text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: widget.style.copyWith(
                          color: AppColors.accentDeep,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Clickable original-message quote snippet rendered at the top of a reply
/// bubble.
class _BubbleReplyQuote extends StatelessWidget {
  const _BubbleReplyQuote({
    required this.quoteKey,
    required this.quote,
    required this.chat,
    required this.senderId,
    required this.mine,
    required this.selfAccount,
    this.selfUserId,
    this.onTap,
  });

  final Key quoteKey;
  final ReplyQuote quote;
  final ChatService chat;
  final String? senderId;
  final bool mine;
  final String selfAccount;
  final String? selfUserId;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    if (quote.recalled) {
      return Padding(
        key: quoteKey,
        padding: const EdgeInsets.only(bottom: 5),
        child: DecoratedBox(
          decoration: const BoxDecoration(
            color: AppColors.paper,
            border: Border(
              left: BorderSide(color: AppColors.chatTime, width: 2.5),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
            child: Text(
              '引用消息已撤回',
              style: Theme.of(context).textTheme.labelMedium,
            ),
          ),
        ),
      );
    }
    final String author = replyQuoteAuthorLabel(
      quote,
      selfAccount,
      selfUserId: selfUserId,
      senderId: senderId,
    );
    final String preview = quote.preview.isEmpty ? '[消息]' : quote.preview;
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Semantics(
        button: onTap != null,
        label: '跳转到原消息：$author，$preview',
        child: Material(
          color: Colors.white.withValues(alpha: mine ? 0.42 : 0.48),
          borderRadius: BorderRadius.circular(6),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: quoteKey,
            onTap: onTap,
            borderRadius: BorderRadius.circular(6),
            child: IntrinsicHeight(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  ColoredBox(
                    color: mine ? AppColors.accent : AppColors.chatTime,
                    child: const SizedBox(width: 2.5),
                  ),
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Flexible(
                            child: DirectoryName(
                              name: author,
                              number: quote.senderAccount ?? '',
                              senderId:
                                  isValidAccount(quote.senderAccount ?? '')
                                  ? senderId
                                  : null,
                              chat: chat,
                              intrinsic: true,
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.accentDeep,
                                  ),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.xs),
                          Flexible(
                            flex: 2,
                            child: Text(
                              preview,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(color: AppColors.inkMutedOnTint),
                            ),
                          ),
                          if (onTap != null) ...<Widget>[
                            const SizedBox(width: 4),
                            const Icon(
                              Icons.north_east_rounded,
                              size: 12,
                              color: AppColors.accentDeep,
                            ),
                          ],
                        ],
                      ),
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
}

/// Anchors the action menu to the bubble for pointer, touch and keyboard input,
/// and preserves the horizontal reply gesture.
class _BubbleActionSurface extends StatefulWidget {
  const _BubbleActionSurface({
    required this.message,
    required this.child,
    this.onTap,
    this.onReply,
    this.onRecall,
    this.canRecall,
    this.recallDeadline,
    this.onDownload,
    this.onPlay,
    this.onSaveAs,
    this.semanticsLabel,
    this.semanticsButton = false,
  });

  final ChatMessage message;
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onReply;
  final VoidCallback? onRecall;
  final bool Function()? canRecall;
  final DateTime? recallDeadline;
  final VoidCallback? onDownload;
  final VoidCallback? onPlay;
  final VoidCallback? onSaveAs;
  final String? semanticsLabel;
  final bool semanticsButton;

  @override
  State<_BubbleActionSurface> createState() => _BubbleActionSurfaceState();
}

class _BubbleActionSurfaceState extends State<_BubbleActionSurface>
    with SingleTickerProviderStateMixin {
  final _markdownDrag = MarkdownDrag();
  bool get _hasHorizontalDrag =>
      widget.onReply != null || widget.message.bodyFormat == 'markdown';

  static const double _swipeCommitThreshold = 56.0;
  static const double _swipeVisualCap = 40.0;

  late final FocusNode _focusNode = FocusNode(
    debugLabel: 'chat-bubble-${widget.message.identity}',
  );
  late final AnimationController _swipePosition = AnimationController.unbounded(
    vsync: this,
  );
  double _swipeDx = 0;
  bool _swiping = false;
  final Set<int> _swipePointers = <int>{};
  int? _replySwipePointer;
  bool _swipeReleased = false;
  bool _desktopMenuOpen = false;
  int? _secondaryPointer;
  Offset? _secondaryDownPosition;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool canAnimate =
        !AppMotion.isReduced(context) && TickerMode.valuesOf(context).enabled;
    if (!canAnimate && _swipePosition.isAnimating) {
      _swipePosition.value = 0;
    }
  }

  @override
  void dispose() {
    _swipePosition.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _resetSwipe({double velocity = 0}) {
    _swipeReleased = false;
    _swipeDx = 0;
    if (_swiping) setState(() => _swiping = false);
    final double offset = _swipePosition.value;
    if (offset == 0 || AppMotion.isReduced(context)) {
      _swipePosition.value = 0;
      return;
    }
    // Stay within the visual cap and approach zero without crossing it.
    final double speed = velocity.clamp(offset * 18, -offset * 18);
    _swipePosition.animateWith(
      SpringSimulation(
        AppMotion.springSettle,
        offset,
        0,
        speed,
        snapToEnd: true,
      ),
    );
  }

  void _beginSwipePointer(PointerEvent event) {
    _markdownDrag.begin(event.position);
    _replySwipePointer = _swipePointers.isEmpty ? event.pointer : null;
    _swipePointers.add(event.pointer);
    _swipeReleased = false;
    if (_replySwipePointer == null && _swiping) _resetSwipe();
  }

  void _endSwipePointer(PointerEvent event, {required bool released}) {
    if (!_swipePointers.remove(event.pointer)) return;
    _swipeReleased = released && event.pointer == _replySwipePointer;
    _replySwipePointer = null;
  }

  String? get _copyText => copyableMessageBodyText(widget.message);

  bool get _hasAnyMenuAction =>
      widget.onReply != null ||
      _copyText != null ||
      widget.onDownload != null ||
      widget.onPlay != null ||
      widget.onSaveAs != null ||
      (widget.onRecall != null && widget.canRecall?.call() == true);

  Future<void> _copyWholeText() async {
    final String? text = _copyText;
    if (text == null) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text('已复制整条 · ${text.length} 字'),
        duration: const Duration(milliseconds: 1800),
      ),
    );
  }

  void _handleAction(String? value, {required bool returnFocusOnDismiss}) {
    if (!mounted) {
      return;
    }
    if (value == null) {
      if (returnFocusOnDismiss) {
        _focusNode.requestFocus();
      }
      return;
    }
    switch (value) {
      case 'reply':
        widget.onReply?.call();
      case 'copy':
        unawaited(_copyWholeText());
      case 'download':
        widget.onDownload?.call();
      case 'play':
        widget.onPlay?.call();
      case 'save':
        widget.onSaveAs?.call();
      case 'recall':
        if (widget.canRecall?.call() == true) widget.onRecall?.call();
    }
  }

  Future<void> _showMessageMenu(
    BuildContext context, {
    Offset? globalAnchor,
  }) async {
    if (!_hasAnyMenuAction || _desktopMenuOpen) return;
    final navigator = Navigator.of(context);
    const arrowHeight = 14.0;
    _BubbleMenuGeometry? measure() {
      if (!context.mounted || !navigator.mounted) return null;
      final overlay = navigator.overlay?.context.findRenderObject();
      final bubble = context.findRenderObject();
      final viewport = Scrollable.maybeOf(context)?.context.findRenderObject();
      if (overlay is! RenderBox ||
          !overlay.attached ||
          !overlay.hasSize ||
          bubble is! RenderBox ||
          !bubble.attached ||
          !bubble.hasSize) {
        return null;
      }
      Rect bounds(RenderBox box) => MatrixUtils.transformRect(
        box.getTransformTo(overlay),
        Offset.zero & box.size,
      );
      final overlayBounds = Offset.zero & overlay.size;
      final view =
          viewport is RenderBox && viewport.attached && viewport.hasSize
          ? bounds(viewport).intersect(overlayBounds)
          : overlayBounds;
      final safeView = view.deflate(8);
      final target = bounds(bubble).intersect(view);
      if (target.isEmpty ||
          safeView.width <= 0 ||
          safeView.height <= arrowHeight) {
        return null;
      }

      final pointer = globalAnchor == null
          ? target.center
          : overlay.globalToLocal(globalAnchor);
      return (
        safeView: safeView,
        target: target,
        anchor: Offset(
          pointer.dx
              .clamp(target.left, target.right)
              .clamp(safeView.left, safeView.right),
          pointer.dy
              .clamp(target.top, target.bottom)
              .clamp(safeView.top, safeView.bottom),
        ),
      );
    }

    final initialGeometry = measure();
    if (initialGeometry == null) return;

    final actions = <({String value, String label, IconData icon, Key? key})>[
      if (widget.onReply != null)
        (
          value: 'reply',
          label: '回复',
          icon: Icons.reply_rounded,
          key: MessageBubble.replyActionKey,
        ),
      if (_copyText != null)
        (
          value: 'copy',
          label: '复制整条',
          icon: Icons.copy_rounded,
          key: MessageBubble.copyActionKey,
        ),
      if (widget.onDownload != null)
        (
          value: 'download',
          label: '下载',
          icon: Icons.download_rounded,
          key: null,
        ),
      if (widget.onPlay != null)
        (value: 'play', label: '播放', icon: Icons.play_arrow_rounded, key: null),
      if (widget.onSaveAs != null)
        (value: 'save', label: '另存为', icon: Icons.save_alt_rounded, key: null),
    ];
    final recallRemaining = widget.recallDeadline?.difference(DateTime.now());
    final recall = ValueNotifier(
      widget.onRecall != null &&
          widget.canRecall?.call() == true &&
          (recallRemaining == null || recallRemaining > Duration.zero),
    );
    if (actions.isEmpty && !recall.value) {
      recall.dispose();
      return;
    }

    final textScale = MediaQuery.textScalerOf(context).scale(12) / 12;
    final columns = math.min(3, actions.length);
    final rowHeight = 56.0 + math.max(0, textScale - 1) * 22;
    final gridHeight = actions.isEmpty
        ? 0.0
        : (actions.length / columns).ceil() * rowHeight;
    final recallHeight = 48.0 + math.max(0, textScale - 1) * 14;
    final reduced = AppMotion.isReduced(context);
    final preferredWidth = math.max(
      112.0,
      76.0 * columns * math.min(textScale, 1.25),
    );
    _desktopMenuOpen = true;
    try {
      late final _BubbleMenuRoute route;
      route = _BubbleMenuRoute(
        reduced: reduced,
        recall: recall,
        recallRemaining: recallRemaining,
        dismissWhenRecallExpires: actions.isEmpty,
        barrierDismissible: true,
        barrierColor: Colors.transparent,
        barrierLabel: MaterialLocalizations.of(context)
            .modalBarrierDismissLabel,
        transitionBuilder: (context, animation, _, child) {
          final progress = animation.drive(CurveTween(curve: AppMotion.out));
          return FadeTransition(opacity: progress, child: child);
        },
        pageBuilder: (routeContext, _, _) => _BubbleMenuViewport(
          initial: initialGeometry,
          measure: measure,
          onTargetLost: () {
            if (route.isActive) navigator.removeRoute(route);
          },
          builder: (context, geometry) => ValueListenableBuilder<bool>(
            valueListenable: recall,
            builder: (context, showRecall, _) {
              final (:safeView, :target, :anchor) = geometry;
              final width = math.min(safeView.width, preferredWidth);
              final maxHeight = safeView.height - arrowHeight;
              if (!showRecall && actions.isEmpty) {
                return const SizedBox.shrink();
              }
              final actionHeight =
                  gridHeight +
                  (showRecall ? recallHeight + (actions.isEmpty ? 0 : 1) : 0);
              final height = math.min(maxHeight, actionHeight) + arrowHeight;
              final aboveFits = target.top - safeView.top >= height;
              final belowFits = safeView.bottom - target.bottom >= height;
              final usePointer = !aboveFits && !belowFits;
              final origin = usePointer ? anchor : target.center;
              final above =
                  aboveFits || (usePointer && origin.dy >= safeView.center.dy);
              final left = (origin.dx - width / 2)
                  .clamp(safeView.left, safeView.right - width)
                  .toDouble();
              final top =
                  (above
                          ? (usePointer ? origin.dy : target.top) - height
                          : (usePointer ? origin.dy : target.bottom))
                      .clamp(safeView.top, safeView.bottom - height)
                      .toDouble();
              final arrow = ((origin.dx - left) / width * 2 - 1).clamp(
                -0.9,
                0.9,
              );
              return Stack(
                children: [
                  Positioned(
                    left: left,
                    top: top,
                    width: width,
                    child: Column(
                      children: [
                        if (!above)
                          Align(
                            alignment: Alignment(arrow, 0),
                            child: const Icon(
                              Icons.arrow_drop_up,
                              size: arrowHeight,
                              color: AppColors.surface,
                            ),
                          ),
                        Material(
                          color: AppColors.surface,
                          elevation: 2,
                          clipBehavior: Clip.antiAlias,
                          shape: RoundedRectangleBorder(
                            side: const BorderSide(color: AppColors.border),
                            borderRadius: BorderRadius.circular(
                              AppRadius.media,
                            ),
                          ),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(maxHeight: maxHeight),
                            child: SingleChildScrollView(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (actions.isNotEmpty)
                                    Wrap(
                                      children: [
                                        for (final item in actions)
                                          SizedBox(
                                            width: width / columns - 1,
                                            height: rowHeight,
                                            child: InkWell(
                                              key: item.key,
                                              onTap: () =>
                                                  Navigator.of(routeContext)
                                                      .pop(item.value),
                                              child: Column(
                                                mainAxisAlignment:
                                                    MainAxisAlignment.center,
                                                children: [
                                                  Icon(item.icon, size: 18),
                                                  const SizedBox(
                                                    height: AppSpacing.xs,
                                                  ),
                                                  Text(
                                                    item.label,
                                                    textAlign: TextAlign.center,
                                                    style: Theme.of(
                                                      routeContext,
                                                    ).textTheme.labelMedium,
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  if (showRecall && actions.isNotEmpty)
                                    const Divider(height: 1),
                                  if (showRecall)
                                    SizedBox(
                                      width: double.infinity,
                                      height: recallHeight,
                                      child: TextButton.icon(
                                        onPressed: () =>
                                            Navigator.of(routeContext)
                                                .pop('recall'),
                                        style: TextButton.styleFrom(
                                          foregroundColor: AppColors.danger,
                                        ),
                                        icon: const Icon(
                                          Icons.undo_rounded,
                                          size: 18,
                                        ),
                                        label: const Text('撤回'),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        if (above)
                          Align(
                            alignment: Alignment(arrow, 0),
                            child: const Icon(
                              Icons.arrow_drop_down,
                              size: arrowHeight,
                              color: AppColors.surface,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      );
      final action = await navigator.push(route);
      _handleAction(action, returnFocusOnDismiss: true);
    } finally {
      _desktopMenuOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool showSwipeIcon = _swiping;
    return Focus(
      focusNode: _focusNode,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent ||
            !(event.logicalKey == LogicalKeyboardKey.contextMenu ||
                event.logicalKey == LogicalKeyboardKey.f10 &&
                    HardwareKeyboard.instance.isShiftPressed) ||
            !_hasAnyMenuAction) {
          return KeyEventResult.ignored;
        }
        unawaited(_showMessageMenu(context));
        return KeyEventResult.handled;
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (PointerDownEvent event) {
          if ((event.buttons & kPrimaryButton) != 0) {
            _beginSwipePointer(event);
          }
          if ((event.buttons & kSecondaryMouseButton) != 0) {
            _secondaryPointer = event.pointer;
            _secondaryDownPosition = event.position;
          }
        },
        onPointerPanZoomStart: _beginSwipePointer,
        onPointerPanZoomEnd: (event) => _endSwipePointer(event, released: true),
        onPointerUp: (PointerUpEvent event) {
          _endSwipePointer(event, released: true);
          if (_secondaryPointer == event.pointer) {
            final Offset? downPos = _secondaryDownPosition;
            _secondaryPointer = null;
            _secondaryDownPosition = null;
            if (downPos != null &&
                (event.position - downPos).distance <= 18.0) {
              unawaited(
                _showMessageMenu(context, globalAnchor: event.position),
              );
            }
          }
        },
        onPointerCancel: (PointerCancelEvent event) {
          _endSwipePointer(event, released: false);
          if (_secondaryPointer == event.pointer) {
            _secondaryPointer = null;
            _secondaryDownPosition = null;
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onLongPressStart: (LongPressStartDetails details) => unawaited(
            _showMessageMenu(context, globalAnchor: details.globalPosition),
          ),
          onHorizontalDragStart: !_hasHorizontalDrag
              ? null
              : (_) {
                  _swipePosition.stop();
                  _swipeDx = _swipePosition.value.clamp(-_swipeVisualCap, 0);
                  if (_swiping) setState(() => _swiping = false);
                },
          onHorizontalDragUpdate: !_hasHorizontalDrag
              ? null
              : (DragUpdateDetails details) {
                  if (_markdownDrag.move(details.delta.dx) ||
                      widget.onReply == null ||
                      _replySwipePointer == null) {
                    return;
                  }
                  _swipeDx = (_swipeDx + details.delta.dx).clamp(-100.0, 24.0);
                  _swipePosition.value = _swipeDx.clamp(-_swipeVisualCap, 0);
                  final bool show = _swipeDx <= -12;
                  if (_swiping != show) setState(() => _swiping = show);
                },
          onHorizontalDragEnd: !_hasHorizontalDrag
              ? null
              : (DragEndDetails details) {
                  final VoidCallback? reply = widget.onReply;
                  // Accepted Flutter drags also end on PointerCancel.
                  final bool shouldReply =
                      _swipeReleased &&
                      reply != null &&
                      !_markdownDrag.claimed &&
                      _swiping &&
                      _swipeDx <= -_swipeCommitThreshold;
                  _resetSwipe(
                    velocity: _swipeReleased ? details.primaryVelocity ?? 0 : 0,
                  );
                  if (shouldReply) reply();
                },
          onHorizontalDragCancel: !_hasHorizontalDrag ? null : _resetSwipe,
          child: Semantics(
            button: widget.semanticsButton,
            label: widget.semanticsLabel,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.centerRight,
              children: <Widget>[
                if (showSwipeIcon)
                  Positioned(
                    right: 2,
                    child: DecoratedBox(
                      key: MessageBubble.swipeAffordanceKeyFor(
                        widget.message.identity,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.warningSurface,
                        shape: BoxShape.circle,
                        border: Border.all(color: AppColors.warningBorder),
                      ),
                      child: const SizedBox(
                        width: 30,
                        height: 30,
                        child: Icon(
                          Icons.reply_rounded,
                          size: 16,
                          color: AppColors.warning,
                        ),
                      ),
                    ),
                  ),
                AnimatedBuilder(
                  animation: _swipePosition,
                  child: MarkdownDragScope(
                    drag: _markdownDrag,
                    child: widget.child,
                  ),
                  builder: (context, child) => Transform.translate(
                    offset: Offset(
                      _swipePosition.value.clamp(-_swipeVisualCap, 0),
                      0,
                    ),
                    child: child,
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

typedef _BubbleMenuGeometry = ({Rect safeView, Rect target, Offset anchor});

class _BubbleMenuViewport extends StatefulWidget {
  const _BubbleMenuViewport({
    required this.initial,
    required this.measure,
    required this.onTargetLost,
    required this.builder,
  });

  final _BubbleMenuGeometry initial;
  final _BubbleMenuGeometry? Function() measure;
  final VoidCallback onTargetLost;
  final Widget Function(BuildContext, _BubbleMenuGeometry) builder;

  @override
  State<_BubbleMenuViewport> createState() => _BubbleMenuViewportState();
}

class _BubbleMenuViewportState extends State<_BubbleMenuViewport> {
  late _BubbleMenuGeometry _geometry = widget.initial;
  Size? _size;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      if (size != _size) {
        _size = size;
        // The transcript under this route must finish reflow before we read
        // the bubble and viewport render boxes.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _size != size) return;
          final geometry = widget.measure();
          if (geometry == null) {
            widget.onTargetLost();
          } else if (geometry != _geometry) {
            setState(() => _geometry = geometry);
          }
        });
      }
      return widget.builder(context, _geometry);
    },
  );
}

class _BubbleMenuRoute extends RawDialogRoute<String> {
  _BubbleMenuRoute({
    required bool reduced,
    required ValueNotifier<bool> recall,
    required Duration? recallRemaining,
    required bool dismissWhenRecallExpires,
    required super.pageBuilder,
    required super.barrierColor,
    required super.barrierLabel,
    required super.barrierDismissible,
    required super.transitionBuilder,
  }) : _recall = recall,
       reverseTransitionDuration = reduced
           ? AppMotion.instant
           : AppMotion.popoverExit,
       super(
         transitionDuration: reduced
             ? AppMotion.instant
             : AppMotion.popoverEnter,
       ) {
    if (recall.value && recallRemaining != null) {
      _recallTimer = Timer(recallRemaining, () {
        recall.value = false;
        if (dismissWhenRecallExpires && isCurrent) navigator?.pop();
      });
    }
  }

  final ValueNotifier<bool> _recall;
  Timer? _recallTimer;

  @override
  final Duration reverseTransitionDuration;

  @override
  void dispose() {
    _recallTimer?.cancel();
    _recall.dispose();
    super.dispose();
  }
}

/// Time or local send feedback in one fixed-height slot.
class _StatusSlot extends StatelessWidget {
  const _StatusSlot({
    required this.sending,
    required this.failed,
    required this.unconfirmed,
    required this.mutedColor,
    this.waitingForNetwork = false,
    this.onRetry,
  });

  final bool sending;
  final bool failed;
  final bool unconfirmed;
  final Color mutedColor;
  final bool waitingForNetwork;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final bool reducedMotion = AppMotion.isReduced(context);
    final TextStyle? labelStyle = Theme.of(context).textTheme.labelMedium;
    final Widget child;
    if (sending) {
      child = Row(
        key: MessageBubble.sendingKey,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (reducedMotion)
            Icon(Icons.pending_outlined, size: 12, color: mutedColor)
          else
            SizedBox(
              width: 9,
              height: 9,
              child: AppBusyIndicator(strokeWidth: 1.4, color: mutedColor),
            ),
          const SizedBox(width: 4),
          Flexible(
            child: Text('发送中…', style: labelStyle?.copyWith(color: mutedColor)),
          ),
        ],
      );
    } else if (failed && waitingForNetwork) {
      child = Wrap(
        key: MessageBubble.failedKey,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '待发送 · 等待网络',
            style: labelStyle?.copyWith(color: AppColors.warning),
          ),
          if (onRetry != null)
            TextButton(onPressed: onRetry, child: const Text('重试')),
        ],
      );
    } else if (failed) {
      final Color color = unconfirmed ? AppColors.warning : AppColors.danger;
      child = Row(
        key: MessageBubble.failedKey,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            unconfirmed
                ? Icons.help_outline_rounded
                : Icons.error_outline_rounded,
            size: 12,
            color: color,
          ),
          const SizedBox(width: 3),
          Flexible(
            child: Text(
              unconfirmed ? '状态待确认 · 点按重试' : '未发送 · 点按重试',
              style: labelStyle?.copyWith(color: color),
            ),
          ),
        ],
      );
    } else {
      // The transcript renders committed-message timestamps separately.
      return const SizedBox.shrink();
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 14),
      child: AnimatedSwitcher(
        duration: AppMotion.duration(context, AppMotion.frequentState),
        layoutBuilder: (currentChild, _) =>
            currentChild ?? const SizedBox.shrink(),
        transitionBuilder: (child, animation) {
          if (child.key == const ValueKey('failed')) return child;
          return FadeTransition(
            opacity: animation,
            alwaysIncludeSemantics: true,
            child: child,
          );
        },
        child: KeyedSubtree(
          key: ValueKey<String>(sending ? 'sending' : 'failed'),
          child: child,
        ),
      ),
    );
  }
}

class _AttachmentCard extends StatelessWidget {
  const _AttachmentCard({
    required this.message,
    required this.conversation,
    required this.access,
    required this.chat,
    required this.mine,
    required this.busy,
    required this.interactive,
    required this.senderOffline,
    required this.textColor,
    required this.mutedColor,
    this.localMediaPreview,
    this.onSaveAs,
    this.onDownload,
    this.onOpenMedia,
    this.originKeyFor,
    this.mediaMaxWidth,
  });

  final ChatMessage message;
  final ConversationRef? conversation;
  final ConversationAccessController? access;
  final ChatService chat;
  final bool mine;
  final bool busy;
  final bool interactive;
  final bool senderOffline;
  final Color textColor;
  final Color mutedColor;
  final Uint8List? Function(String mediaId)? localMediaPreview;
  final VoidCallback? onSaveAs;
  final VoidCallback? onDownload;
  final void Function(ChatMessage message, int? partIndex)? onOpenMedia;

  /// One key per message/attachment occurrence; see [MessageBubble.originKeyFor].
  final GlobalKey? Function(ChatMessage message, int? partIndex)? originKeyFor;

  /// Page-computed width for a full-bleed body media block.
  final double? mediaMaxWidth;

  @override
  Widget build(BuildContext context) {
    final Attachment attachment = message.attachment!;
    final bool video = attachment.kind == AttachmentKind.video;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (video)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: GestureDetector(
              key: ValueKey<String>('chat-media-${attachment.mediaId}'),
              behavior: HitTestBehavior.opaque,
              onTap: onOpenMedia == null
                  ? null
                  : () => onOpenMedia!(message, null),
              child: RepaintBoundary(
                key: originKeyFor?.call(message, null),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox(
                    width: 260,
                    height: 150,
                    child: Stack(
                      fit: StackFit.expand,
                      children: <Widget>[
                        if (attachment.coverMediaId != null)
                          _MediaImage(
                            chat: chat,
                            conversation: conversation,
                            access: access,
                            messageId: message.id,
                            mediaId: attachment.coverMediaId!,
                            localBytes: localMediaPreview?.call(
                              attachment.coverMediaId!,
                            ),
                            width: 260,
                            height: 150,
                          )
                        else
                          Container(
                            color: AppColors.ink,
                            alignment: Alignment.center,
                            child: const Icon(
                              Icons.videocam_outlined,
                              color: AppColors.surface,
                              size: 34,
                            ),
                          ),
                        Center(
                          child: Container(
                            width: 48,
                            height: 48,
                            decoration: BoxDecoration(
                              color: AppColors.ink.withValues(alpha: 0.55),
                              shape: BoxShape.circle,
                            ),
                            child: busy
                                ? const Padding(
                                    padding: EdgeInsets.all(13),
                                    child: AppBusyIndicator(
                                      color: AppColors.surface,
                                    ),
                                  )
                                : const Icon(
                                    Icons.play_arrow_rounded,
                                    color: AppColors.surface,
                                    size: 32,
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (video)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(
                child: Text(
                  attachment.filename,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppFontSize.meta,
                    color: mutedColor,
                  ),
                ),
              ),
              Text(
                ' · ${formatBytes(attachment.byteSize)}',
                style: TextStyle(fontSize: AppFontSize.meta, color: mutedColor),
              ),
            ],
          )
        else
          InkWell(
            onTap: attachment.opensExternally && !busy && onOpenMedia != null
                ? () => onOpenMedia!(message, null)
                : null,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: mine
                        ? AppColors.surface.withValues(alpha: 0.16)
                        : AppColors.accentSoft,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    attachmentIcon(attachment.mimeType),
                    color: mine
                        ? AppColors.surface
                        : attachmentColor(attachment.mimeType),
                    size: 20,
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        attachment.filename,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppFontSize.body,
                          fontWeight: FontWeight.w600,
                          color: textColor,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${attachment.kind.previewLabel} · '
                        '${formatBytes(attachment.byteSize)}',
                        style: TextStyle(fontSize: 12, color: mutedColor),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        // Videos keep only the picture and its actions on long press / right
        // click. Other attachments keep the visible download/save shortcuts.
        if (interactive && !video) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          if (senderOffline)
            _OfflineMediaStatus(onRetry: busy ? null : onDownload)
          else
            Wrap(
              spacing: AppSpacing.xs,
              children: <Widget>[
                _TinyAction(
                  icon: Icons.download_rounded,
                  label: busy ? '下载中…' : '下载',
                  color: mutedColor,
                  onTap: busy ? null : onDownload,
                ),
                _TinyAction(
                  icon: Icons.save_alt_rounded,
                  label: '另存为',
                  color: mutedColor,
                  onTap: busy ? null : onSaveAs,
                ),
              ],
            ),
        ],
      ],
    );
  }
}

class _TinyAction extends StatelessWidget {
  const _TinyAction({
    required this.icon,
    required this.label,
    required this.color,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 16, color: color),
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: AppFontSize.meta,
                color: color,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

bool _senderIsOffline(Object? error) =>
    error is AuthFailure && error.code == 'sender_server_offline';

bool _mediaTemporarilyUnavailable(Object? error) =>
    error is AuthFailure &&
    error.status == 503 &&
    error.code == 'media_unavailable';

class _OfflineMediaStatus extends StatelessWidget {
  const _OfflineMediaStatus({
    required this.onRetry,
    this.senderOffline = true,
    this.width,
    this.height,
  });

  final VoidCallback? onRetry;
  final bool senderOffline;
  final double? width;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final content = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          senderOffline ? '暂不可下载（发件服务器离线）' : '暂不可下载',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: AppColors.inkMutedOnTint),
        ),
        if (onRetry != null)
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
            onPressed: onRetry,
            child: const Text('重试'),
          ),
      ],
    );
    if (height == null) return content;
    return Container(
      width: width,
      height: height,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(AppSpacing.xs),
      decoration: BoxDecoration(
        color: AppColors.accentSoft,
        borderRadius: BorderRadius.circular(AppRadius.media),
      ),
      child: SingleChildScrollView(child: content),
    );
  }
}

abstract class _ChatImage extends StatefulWidget {
  const _ChatImage({
    required this.chat,
    required this.conversation,
    required this.access,
    required this.mediaId,
    required this.messageId,
    this.localBytes,
  });

  final ChatService chat;
  final ConversationRef? conversation;
  final ConversationAccessController? access;
  final String mediaId;
  final String messageId;
  final Uint8List? localBytes;
}

abstract class _ChatImageState<T extends _ChatImage> extends State<T> {
  late ChatMediaAccess _access;
  Future<Uint8List>? _preview;

  @override
  void initState() {
    super.initState();
    _bind();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mediaId != widget.mediaId ||
        oldWidget.messageId != widget.messageId ||
        oldWidget.chat != widget.chat ||
        oldWidget.conversation != widget.conversation ||
        oldWidget.access != widget.access) {
      _access.removeListener(_onAccessChanged);
      _bind();
    } else if (oldWidget.localBytes != widget.localBytes) {
      _preview = null;
    }
  }

  void _bind() {
    _preview = null;
    _access = ChatMediaAccess(
      chat: widget.chat,
      mediaId: widget.mediaId,
      messageId: widget.messageId,
      conversation: widget.conversation,
      access: widget.access,
    )..addListener(_onAccessChanged);
  }

  void _onAccessChanged() {
    if (mounted && _access.invalidated) setState(() {});
  }

  Future<Uint8List> _previewFuture({bool thumbnailOnly = false}) =>
      _preview ??= _access.loadListPreview(thumbnailOnly: thumbnailOnly);

  void _retryPreview() => setState(() => _preview = null);

  @override
  void dispose() {
    _access.removeListener(_onAccessChanged);
    super.dispose();
  }
}

/// Lazily fetches an authorized media image from the client service.
class _MediaImage extends _ChatImage {
  const _MediaImage({
    required super.chat,
    required super.conversation,
    required super.access,
    required super.mediaId,
    required super.messageId,
    super.localBytes,
    this.width,
    this.height,
  });

  final double? width;
  final double? height;

  @override
  State<_MediaImage> createState() => _MediaImageState();
}

class _MediaImageState extends _ChatImageState<_MediaImage> {
  @override
  Widget build(BuildContext context) {
    if (_access.invalidated) {
      return _placeholder(
        widget.width ?? 220,
        widget.height ?? 120,
        Icons.image_not_supported_outlined,
      );
    }
    final Uint8List? local = widget.localBytes;
    if (local != null && local.isNotEmpty) {
      return Image(
        image: thumbnailImage(context, local, width: widget.width ?? 220),
        width: widget.width,
        height: widget.height,
        fit: widget.height == null ? BoxFit.contain : BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder:
            (BuildContext context, Object error, StackTrace? stackTrace) =>
                _placeholder(
                  widget.width ?? 220,
                  widget.height ?? 120,
                  Icons.broken_image_outlined,
                ),
      );
    }
    return FutureBuilder<Uint8List>(
      key: ObjectKey(_access),
      future: _previewFuture(),
      builder: (BuildContext context, AsyncSnapshot<Uint8List> snapshot) {
        final double w = widget.width ?? 220;
        final double h = widget.height ?? 120;
        if (snapshot.hasData) {
          return Image(
            image: thumbnailImage(context, snapshot.data!, width: w),
            width: w,
            height: widget.height,
            fit: widget.height == null ? BoxFit.contain : BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder:
                (BuildContext context, Object error, StackTrace? stackTrace) {
                  return _placeholder(w, h, Icons.broken_image_outlined);
                },
          );
        }
        if (snapshot.hasError) {
          if (_senderIsOffline(snapshot.error)) {
            return _OfflineMediaStatus(
              onRetry: _retryPreview,
              width: w,
              height: h,
            );
          }
          return _placeholder(w, h, Icons.image_not_supported_outlined);
        }
        return Container(
          width: w,
          height: h,
          alignment: Alignment.center,
          color: AppColors.border.withValues(alpha: 0.35),
          child: const SizedBox(
            width: 18,
            height: 18,
            child: AppBusyIndicator(),
          ),
        );
      },
    );
  }

  Widget _placeholder(double w, double h, IconData icon) {
    return Container(
      width: w,
      height: h,
      alignment: Alignment.center,
      color: AppColors.border.withValues(alpha: 0.25),
      child: Icon(icon, color: AppColors.inkMuted, size: 22),
    );
  }
}

/// Bubble avatar: the real bytes fetched for the sender's account.
///
/// Loading and failure both stay inside [ProfileAvatar]; a failed fetch shows
/// its explicit placeholder instead of an invented initial.
class _MessageAvatar extends StatelessWidget {
  const _MessageAvatar({
    super.key,
    required this.avatars,
    required this.account,
    required this.semanticLabel,
    this.onTap,
    this.prepareMention,
  });

  final ChatAvatarController avatars;
  final String account;
  final String semanticLabel;
  final VoidCallback? onTap;
  final VoidCallback? Function()? prepareMention;

  @override
  Widget build(BuildContext context) {
    final Widget avatar = ProfileAvatar(
      bytes: avatars.bytesFor(account),
      size: 32,
      showBorder: false,
      loading: avatars.isLoading(account),
      semanticLabel: semanticLabel,
      onTap: onTap,
    );
    if (onTap == null) {
      return avatar;
    }
    return _PressableMessageAvatar(
      prepareMention: prepareMention,
      child: avatar,
    );
  }
}

/// Tactile press and hover ring for clickable message
/// avatars, collapsing to instant feedback when reduced motion is enabled.
class _PressableMessageAvatar extends StatefulWidget {
  const _PressableMessageAvatar({required this.child, this.prepareMention});

  final Widget child;
  final VoidCallback? Function()? prepareMention;

  @override
  State<_PressableMessageAvatar> createState() =>
      _PressableMessageAvatarState();
}

class _PressableMessageAvatarState extends State<_PressableMessageAvatar> {
  bool _pressed = false;
  bool _hovered = false;
  VoidCallback? _insertMention;

  @override
  Widget build(BuildContext context) {
    final bool reducedMotion = AppMotion.isReduced(context);
    final Duration duration = AppMotion.duration(
      context,
      _pressed ? AppMotion.pressIn : AppMotion.pressOut,
    );
    final prepareMention = widget.prepareMention;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Listener(
        onPointerDown: (_) => setState(() => _pressed = true),
        onPointerUp: (_) => setState(() => _pressed = false),
        onPointerCancel: (_) => setState(() => _pressed = false),
        child: AnimatedScale(
          scale: _pressed && !reducedMotion ? AppMotion.pressScale : 1.0,
          duration: duration,
          curve: AppMotion.out,
          child: AnimatedContainer(
            duration: duration,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: _hovered
                  ? Border.all(color: AppColors.accent, width: 2)
                  : null,
            ),
            child: Material(
              type: MaterialType.transparency,
              child: prepareMention == null
                  ? widget.child
                  : GestureDetector(
                      onLongPressDown: (_) => _insertMention = prepareMention(),
                      onLongPressCancel: () => _insertMention = null,
                      onLongPress: () {
                        final insert = _insertMention ?? prepareMention();
                        _insertMention = null;
                        insert?.call();
                      },
                      child: widget.child,
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Small tail on the group-head bubble, pointing at the sender's avatar edge.
class _BubbleTailPainter extends CustomPainter {
  const _BubbleTailPainter({required this.color, required this.pointLeft});

  final Color color;
  final bool pointLeft;

  @override
  void paint(Canvas canvas, Size size) {
    final Path path = Path();
    if (pointLeft) {
      path
        ..moveTo(size.width, 0)
        ..lineTo(0, size.height / 2)
        ..lineTo(size.width, size.height);
    } else {
      path
        ..moveTo(0, 0)
        ..lineTo(size.width, size.height / 2)
        ..lineTo(0, size.height);
    }
    path.close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _BubbleTailPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.pointLeft != pointLeft;
}

/// Aspect ratio of compressed image bytes, read from the header so the tile
/// can reserve its final height without decoding the pixels first.
double imageAspectRatioOf(Uint8List bytes) {
  // PNG: IHDR width/height are big-endian uint32 at offsets 16 and 20.
  if (bytes.length > 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    final int width = _u32(bytes, 16);
    final int height = _u32(bytes, 20);
    if (width > 0 && height > 0) {
      return width / height;
    }
  }
  // GIF: little-endian uint16 at 6 and 8.
  if (bytes.length > 10 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46) {
    final int width = bytes[6] | (bytes[7] << 8);
    final int height = bytes[8] | (bytes[9] << 8);
    if (width > 0 && height > 0) {
      return width / height;
    }
  }
  // JPEG: walk the marker segments to the first SOF (C0..CF, except C4/C8/CC).
  if (bytes.length > 4 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
    int offset = 2;
    while (offset + 9 < bytes.length) {
      if (bytes[offset] != 0xFF) {
        offset += 1;
        continue;
      }
      final int marker = bytes[offset + 1];
      if (marker == 0xD8 ||
          marker == 0x01 ||
          (marker >= 0xD0 && marker <= 0xD7)) {
        offset += 2;
        continue;
      }
      final int length = (bytes[offset + 2] << 8) | bytes[offset + 3];
      final bool isSof =
          marker >= 0xC0 &&
          marker <= 0xCF &&
          marker != 0xC4 &&
          marker != 0xC8 &&
          marker != 0xCC;
      if (isSof) {
        final int height = (bytes[offset + 5] << 8) | bytes[offset + 6];
        final int width = (bytes[offset + 7] << 8) | bytes[offset + 8];
        if (width > 0 && height > 0) {
          return width / height;
        }
      }
      offset += 2 + length;
    }
  }
  return 4 / 3;
}

int _u32(Uint8List bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];

/// A body photo: original ratio, rounded on the photo itself, no bubble fill.
class _BodyPhoto extends _ChatImage {
  _BodyPhoto({
    required super.chat,
    required super.conversation,
    required super.access,
    required super.messageId,
    required this.part,
    required this.maxWidth,
    super.localBytes,
    this.animateResize = false,
  }) : super(mediaId: part.mediaId);

  final ImagePart part;
  final double maxWidth;

  /// True for a full-bleed transcript photo; false inside a text bubble, where
  /// an intrinsic-width parent cannot measure an animated size.
  final bool animateResize;

  @override
  State<_BodyPhoto> createState() => _BodyPhotoState();
}

class _BodyPhotoState extends _ChatImageState<_BodyPhoto> {
  @override
  Widget build(BuildContext context) {
    final bool reducedMotion = AppMotion.isReduced(context);
    final invalidated = _access.invalidated;
    final local = invalidated ? null : widget.localBytes;
    return FutureBuilder<Uint8List>(
      key: ObjectKey(_access),
      future: invalidated || (local?.isNotEmpty ?? false)
          ? null
          : _previewFuture(thumbnailOnly: widget.part.byteSize != null),
      builder: (BuildContext context, AsyncSnapshot<Uint8List> snapshot) {
        final Uint8List? bytes = invalidated
            ? null
            : (local?.isNotEmpty ?? false)
            ? local
            : snapshot.data;
        final projectedRatio = invalidated ? null : widget.part.aspectRatio;
        final ratio =
            projectedRatio ??
            (bytes == null ? 4 / 3 : imageAspectRatioOf(bytes));
        final width = projectedRatio == null
            ? widget.maxWidth
            : math.min(
                widget.maxWidth,
                MediaQuery.sizeOf(context).height * 0.6 * ratio,
              );
        final double height = width / ratio;
        final senderOffline = _senderIsOffline(snapshot.error);
        final unavailable =
            !invalidated &&
            (senderOffline || _mediaTemporarilyUnavailable(snapshot.error));
        final Widget picture;
        if (bytes != null) {
          picture = ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: Image(
              image: thumbnailImage(
                context,
                bytes,
                width: width,
                height: height,
              ),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder:
                  (BuildContext context, Object error, StackTrace? stack) =>
                      _photoPlaceholder(
                        width,
                        height,
                        Icons.broken_image_outlined,
                      ),
            ),
          );
        } else if (unavailable) {
          picture = _photoPlaceholder(width, height, Icons.cloud_off_outlined);
        } else if (invalidated || snapshot.hasError) {
          picture = _photoPlaceholder(
            width,
            height,
            Icons.image_not_supported_outlined,
          );
        } else {
          picture = Container(
            width: width,
            height: height,
            decoration: BoxDecoration(
              color: AppColors.border.withValues(alpha: 0.35),
              borderRadius: BorderRadius.circular(16),
            ),
            alignment: Alignment.center,
            child: const SizedBox(
              width: 18,
              height: 18,
              child: AppBusyIndicator(),
            ),
          );
        }
        final tile = SizedBox(
          width: width,
          child: AspectRatio(aspectRatio: ratio, child: picture),
        );
        final filename = widget.part.filename;
        final byteSize = widget.part.byteSize;
        final content = unavailable
            ? SizedBox(
                width: widget.maxWidth,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    tile,
                    if (filename != null || byteSize != null)
                      Padding(
                        padding: const EdgeInsets.only(top: AppSpacing.xs),
                        child: Text(
                          [
                            ?filename,
                            if (byteSize != null) formatBytes(byteSize),
                          ].join(' · '),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    _OfflineMediaStatus(
                      onRetry: _retryPreview,
                      senderOffline: senderOffline,
                    ),
                  ],
                ),
              )
            : tile;
        if (!widget.animateResize || reducedMotion) {
          return content;
        }
        return AnimatedSize(
          duration: AppMotion.state,
          curve: AppMotion.out,
          child: content,
        );
      },
    );
  }
}

Widget _photoPlaceholder(double width, double height, IconData icon) {
  return Container(
    width: width,
    height: height,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: AppColors.border.withValues(alpha: 0.25),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Icon(icon, color: AppColors.inkMuted, size: 22),
  );
}

class _UnreadAlertTag extends StatelessWidget {
  const _UnreadAlertTag({
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: AppFontSize.badge,
          fontWeight: FontWeight.w800,
          color: foreground,
          height: 1.2,
        ),
      ),
    );
  }
}
