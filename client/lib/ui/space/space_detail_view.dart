import 'dart:async';

import 'package:flutter/material.dart';

import '../media/photo_transition.dart';

import '../widgets/app_status.dart';

import '../../app.dart';
import '../../models/space_models.dart';
import '../../services/space_download_log.dart';
import '../widgets/app_overlays.dart';
import 'space_avatars.dart';
import 'space_detail_columns.dart';
import 'space_detail_controller.dart';
import 'space_follow_button.dart';
import 'space_follow_store.dart';
import 'space_format.dart';
import 'space_gateway.dart';
import 'space_image_viewer.dart';
import 'space_layout.dart';
import 'space_local_store.dart';
import 'space_people_sheets.dart';
import 'space_widgets.dart';
import 'space_visibility.dart';

/// One post's full surface: body, images, direct reference, comments and the
/// independent read/visit facts. It never loads a recursive comment tree.
class SpaceDetailView extends StatefulWidget {
  const SpaceDetailView({
    super.key,
    required this.controller,
    required this.images,
    required this.downloads,
    required this.layout,
    required this.followStore,
    required this.onClose,
    required this.onBack,
    required this.onOpenReference,
    this.showClose = true,
    this.sourceLabel = '空间',
    this.historyDepth = 1,
  });

  final SpaceDetailController controller;

  /// Shared media dependencies, passed explicitly so the same detail surface
  /// can be opened as a route above the author home page without owning the
  /// whole Space feed controller.
  final SpaceImageLoader images;
  final SpaceDownloadLog downloads;
  final SpaceLayout layout;
  final SpaceFollowStore followStore;
  final String sourceLabel;
  final VoidCallback onClose;
  final VoidCallback onBack;
  final void Function(String postId) onOpenReference;
  final bool showClose;

  /// Number of detail pages on the local back stack; >1 shows the back-to-
  /// previous-detail affordance instead of close.
  final int historyDepth;

  static const Key detailKey = Key('space-detail');
  static const Key articleScrollKey = Key('space-detail-article-scroll');
  static const Key commentsHeaderKey = Key('space-detail-comments-header');
  static const Key jumpToCommentsKey = Key('space-detail-jump-comments');
  static const Key followKey = Key('space-detail-follow');
  static const Key bodyKey = Key('space-detail-body');
  static const Key discussionPaneKey = Key('space-detail-discussion-pane');
  static const Key commentsKey = Key('space-detail-comments');
  static const Key composerKey = Key('space-detail-composer');
  static const Key sendKey = Key('space-detail-send');
  static const Key replyChipKey = Key('space-detail-reply-chip');
  static const Key moreRootsKey = Key('space-detail-more-roots');
  static const Key visitorsKey = Key('space-detail-visitors');
  static const Key likesKey = Key('space-detail-likes');
  static const Key likeKey = Key('space-detail-like');
  static const Key deletePostKey = Key('space-detail-delete-post');
  static const Key backKey = Key('space-detail-back');
  static const Key closeKey = Key('space-detail-close');

  @override
  State<SpaceDetailView> createState() => _SpaceDetailViewState();
}

class _SpaceDetailViewState extends State<SpaceDetailView> {
  late final TextEditingController _text;
  String? _replyToId;
  final GlobalKey _focusKey = GlobalKey();
  final GlobalKey _commentsAnchor = GlobalKey();
  final GlobalKey _composerState = GlobalKey();
  final ScrollController _discussionScroll = ScrollController();
  final FocusNode _commentsFocus = FocusNode(skipTraversal: true);
  final FocusNode _composerFocus = FocusNode();
  String? _scrolledFor;
  Future<void> Function(Duration)? _activeReadingJump;
  bool _sending = false;
  String? _sendError;

  SpaceDetailController get _detail => widget.controller;

  @override
  void initState() {
    super.initState();
    final SpaceCommentBuffer? buffer = _detail.unsentComment;
    _text = TextEditingController(text: buffer?.text ?? '');
    _replyToId = buffer?.replyToId;
    _text.addListener(_remember);
    _detail.addListener(_onDetailChanged);
    _scheduleFocus();
  }

  @override
  void didUpdateWidget(SpaceDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onDetailChanged);
      widget.controller.addListener(_onDetailChanged);
    }
  }

  @override
  void dispose() {
    _detail.removeListener(_onDetailChanged);
    _text.removeListener(_remember);
    _remember();
    _text.dispose();
    _discussionScroll.dispose();
    _commentsFocus.dispose();
    _composerFocus.dispose();
    super.dispose();
  }

  void _remember() {
    _detail.rememberUnsent(_text.text, _replyToId);
  }

  void _onDetailChanged() {
    if (!mounted) {
      return;
    }
    setState(() {});
    _scheduleFocus();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool reduced = AppMotion.isReduced(context);
    final jump = _activeReadingJump;
    if (!reduced || jump == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          AppMotion.isReduced(context) &&
          _activeReadingJump == jump) {
        unawaited(_runReadingJump(jump));
      }
    });
  }

  void _scheduleFocus() {
    final String? target = _detail.highlightedCommentId;
    if (target == null || _scrolledFor == target) {
      return;
    }
    _scrolledFor = target;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _detail.highlightedCommentId == target) {
        unawaited(
          _runReadingJump((duration) => _reveal(_focusKey, duration, 0.3)),
        );
      }
    });
  }

  Future<void> _runReadingJump(Future<void> Function(Duration) jump) async {
    final Duration duration = AppMotion.duration(context, AppMotion.local);
    _activeReadingJump = duration == AppMotion.instant ? null : jump;
    try {
      await jump(duration);
    } finally {
      if (_activeReadingJump == jump) _activeReadingJump = null;
    }
  }

  Future<void> _reveal(
    GlobalKey key,
    Duration duration,
    double alignment,
  ) async {
    final BuildContext? target = key.currentContext;
    if (target == null) return;
    await Scrollable.ensureVisible(
      target,
      duration: duration,
      curve: AppMotion.standard,
      alignment: alignment,
    );
  }

  void _jumpToComments() {
    if (_commentsAnchor.currentContext == null) return;
    _commentsFocus.requestFocus();
    unawaited(
      _runReadingJump((duration) async {
        if (!_discussionScroll.hasClients) {
          await _reveal(_commentsAnchor, duration, 0);
        } else if (duration == AppMotion.instant) {
          _discussionScroll.jumpTo(0);
        } else {
          await _discussionScroll.animateTo(
            0,
            duration: duration,
            curve: AppMotion.standard,
          );
        }
      }),
    );
  }

  Future<void> _send() async {
    final String text = _text.text.trim();
    if (text.isEmpty || _sending) {
      return;
    }
    setState(() {
      _sending = true;
      _sendError = null;
    });
    final String? failure = await _detail.submitComment(
      text,
      replyToId: _replyToId,
    );
    if (!mounted) {
      return;
    }
    setState(() {
      _sending = false;
      _sendError = failure;
      if (failure == null) {
        _text.clear();
        _replyToId = null;
      }
    });
    _remember();
  }

  SpaceAuthor? _replyAuthor(String id) {
    for (final SpaceComment comment in _detail.roots) {
      if (comment.commentId == id) {
        return comment.author;
      }
    }
    for (final List<SpaceComment> items in _detail.replies.values) {
      for (final SpaceComment comment in items) {
        if (comment.commentId == id) {
          return comment.author;
        }
      }
    }
    final SpaceCommentContext? context = _detail.context;
    if (context != null) {
      if (context.target.commentId == id) {
        return context.target.author;
      }
      for (final SpaceComment comment in context.nearby) {
        if (comment.commentId == id) {
          return comment.author;
        }
      }
    }
    return null;
  }

  Future<void> _deletePost() async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('删除这条说说？'),
        content: const Text('删除后正文、图片和全部评论互动都会失效，且无法恢复。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      final bool ok = await _detail.deletePost();
      if (ok && mounted) {
        widget.onClose();
      }
    }
  }

  Future<void> _deleteComment(SpaceComment comment) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('删除这条评论？'),
        content: const Text('已有回复会保留，但正文不再显示。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _detail.deleteComment(comment.commentId);
    }
  }

  Future<void> _openViewer(
    SpacePost post,
    int index,
    List<PhotoOrigin> origins,
  ) => openSpaceImageViewer(
    context,
    images: post.images,
    initialIndex: index,
    loader: widget.images,
    downloadLog: widget.downloads,
    origins: origins,
  );

  Future<void> _openVisitors() async {
    final SpacePost? post = _detail.post;
    if (post == null) {
      return;
    }
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext context) => _withAvatars(
        SpaceVisitorsSheet(
          load: _detail.loadVisitors,
          postId: post.postId,
          gateway: widget.images.gateway,
        ),
      ),
    );
  }

  Future<void> _openLikes() async {
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext context) => _withAvatars(
        SpaceLikesSheet(
          load: _detail.loadLikes,
          gateway: widget.images.gateway,
        ),
      ),
    );
  }

  /// A bottom sheet builds on the root Navigator, outside this page's
  /// [SpaceAvatarScope] subtree; hand the existing store to it explicitly so
  /// the like/visitor rows show the same authorized avatar bytes.
  Widget _withAvatars(Widget child) {
    final SpaceAvatarStore? avatars = SpaceAvatarScope.read(context);
    if (avatars == null) {
      return child;
    }
    return SpaceAvatarScope(store: avatars, child: child);
  }

  @override
  Widget build(BuildContext context) {
    final SpacePost? post = _detail.post;
    final TextTheme text = Theme.of(context).textTheme;
    return Container(
      key: SpaceDetailView.detailKey,
      color: AppColors.surface,
      child: Column(
        children: <Widget>[
          _header(text),
          const Divider(height: 1),
          Expanded(
            child: post == null
                ? _unavailable()
                : LayoutBuilder(
                    builder:
                        (BuildContext context, BoxConstraints constraints) {
                          final bool folded =
                              widget.layout.verticalHingeX != null;
                          final bool split =
                              folded ||
                              constraints.maxWidth >=
                                  SpaceBreakpoints.masterDetail;
                          return _readingBody(
                            post,
                            text,
                            split: split,
                            folded: folded,
                          );
                        },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _unavailable() {
    if (_detail.phase != SpacePhase.error && !_detail.deleted) {
      return const Center(
        child: AppBusyIndicator(size: null, semanticLabel: '正在加载'),
      );
    }
    return SpaceStateView(
      icon: _detail.deleted
          ? Icons.delete_outline_rounded
          : Icons.cloud_off_rounded,
      title: _detail.deleted ? '内容已删除' : '详情加载失败',
      message: _detail.error ?? '请稍后重试',
      actionLabel: _detail.deleted ? null : '重试',
      onAction: _detail.deleted ? null : _detail.load,
    );
  }

  Widget _readingBody(
    SpacePost post,
    TextTheme text, {
    required bool split,
    required bool folded,
  }) {
    final Widget article = _article(post, text);
    final Widget heading = Focus(
      key: _commentsAnchor,
      focusNode: _commentsFocus,
      child: Semantics(
        header: true,
        child: Wrap(
          key: SpaceDetailView.commentsHeaderKey,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: AppSpacing.sm,
          children: <Widget>[
            Text('评论', style: text.titleMedium),
            Text('${post.commentCount}', style: text.bodySmall),
          ],
        ),
      ),
    );
    final List<Widget> comments = <Widget>[
      ..._buildComments(),
      if (_detail.rootsHasMore)
        Center(
          child: OutlinedButton(
            key: SpaceDetailView.moreRootsKey,
            onPressed: _detail.loadMoreRoots,
            child: const Text('加载更多评论'),
          ),
        ),
    ];
    final Widget? composer = _detail.deleted
        ? null
        : KeyedSubtree(
            key: _composerState,
            child: _composer(
              text,
              background: split ? AppColors.paper : AppColors.surface,
            ),
          );
    if (!split) {
      return Column(
        children: <Widget>[
          Expanded(
            child: SingleChildScrollView(
              key: SpaceDetailView.commentsKey,
              primary: false,
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.md,
                AppSpacing.md,
                AppSpacing.xl,
              ),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      article,
                      const Divider(height: AppSpacing.xl),
                      heading,
                      ...comments,
                    ],
                  ),
                ),
              ),
            ),
          ),
          ?composer,
        ],
      );
    }

    final double readingInset = folded ? AppSpacing.lgPlus : AppSpacing.xl;
    final double discussionInset = folded ? readingInset : AppSpacing.lgPlus;
    return SpaceDetailColumns(
      layout: widget.layout,
      article: SingleChildScrollView(
        key: SpaceDetailView.articleScrollKey,
        primary: false,
        padding: EdgeInsets.fromLTRB(
          readingInset,
          AppSpacing.lg,
          readingInset,
          AppSpacing.xl,
        ),
        child: article,
      ),
      discussion: DecoratedBox(
        key: SpaceDetailView.discussionPaneKey,
        decoration: const BoxDecoration(
          color: AppColors.paper,
          border: Border(left: BorderSide(color: AppColors.border)),
        ),
        child: Padding(
          padding: const EdgeInsets.only(left: 1),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: EdgeInsets.fromLTRB(
                  discussionInset,
                  AppSpacing.md,
                  discussionInset,
                  AppSpacing.sm,
                ),
                child: heading,
              ),
              const Divider(height: 1),
              Expanded(
                child: SingleChildScrollView(
                  key: SpaceDetailView.commentsKey,
                  controller: _discussionScroll,
                  padding: EdgeInsets.fromLTRB(
                    discussionInset,
                    AppSpacing.xs,
                    discussionInset,
                    AppSpacing.md,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: comments,
                  ),
                ),
              ),
              ?composer,
            ],
          ),
        ),
      ),
    );
  }

  Widget _article(SpacePost post, TextTheme text) {
    final SpaceDetailController detail = _detail;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (detail.offline)
          const SpaceInlineBanner(
            message: '当前离线，评论和计数可能不是最新',
            icon: Icons.cloud_off_rounded,
          ),
        if (detail.actionError != null)
          SpaceInlineBanner(
            message: detail.actionError!,
            tone: AppColors.danger,
            background: AppColors.dangerSurface,
            icon: Icons.error_outline_rounded,
          ),
        Row(
          children: <Widget>[
            SpaceAvatar(author: post.author, size: 48),
            const SizedBox(width: AppSpacing.smPlus),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SpaceAuthorName(
                    author: post.author,
                    gateway: widget.images.gateway,
                    style: text.titleMedium,
                  ),
                  Text(spaceExactTime(post.createdAt), style: text.labelMedium),
                ],
              ),
            ),
            if (!widget.followStore.isSelf(post.author.account))
              _followButton(post),
            if (post.visibility != 'public')
              SpaceVisibilityBadge(value: post.visibility),
            if (post.canDelete)
              SpaceVisibilityMenu(
                value: post.visibility,
                iconOnly: true,
                onChanged: (value) => unawaited(detail.updateVisibility(value)),
              ),
            if (post.canDelete)
              IconButton(
                key: SpaceDetailView.deletePostKey,
                onPressed: _deletePost,
                tooltip: '删除说说',
                icon: const Icon(Icons.delete_outline_rounded),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        Text(post.text, key: SpaceDetailView.bodyKey, style: text.bodyLarge),
        if (post.images.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.lgPlus),
          SpaceImageGrid(
            images: post.images,
            loader: widget.images,
            onOpen: (index, origins) => _openViewer(post, index, origins),
          ),
        ],
        if (post.reference != null) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          SpaceReferenceCard(
            reference: post.reference!,
            onOpen: () => widget.onOpenReference(post.reference!.postId),
            gateway: widget.images.gateway,
          ),
        ],
        const SizedBox(height: AppSpacing.md),
        Wrap(
          spacing: AppSpacing.xs,
          runSpacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            TextButton.icon(
              key: SpaceDetailView.likeKey,
              onPressed: detail.likePending ? null : detail.toggleLike,
              icon: Icon(
                post.liked
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
                size: 18,
                color: post.liked ? AppColors.accent : AppColors.inkMuted,
              ),
              label: Text(post.liked ? '取消赞' : '赞'),
            ),
            TextButton.icon(
              key: SpaceDetailView.jumpToCommentsKey,
              onPressed: _jumpToComments,
              icon: const Icon(Icons.chat_bubble_outline_rounded, size: 18),
              label: Text('评论 ${post.commentCount}'),
            ),
            TextButton.icon(
              key: SpaceDetailView.visitorsKey,
              onPressed: _openVisitors,
              icon: const Icon(Icons.visibility_outlined, size: 18),
              label: Text('浏览 ${post.viewCount}'),
            ),
            TextButton(
              key: SpaceDetailView.likesKey,
              onPressed: _openLikes,
              child: Text('${post.likeCount} 人赞过'),
            ),
            if (post.canListVisitors)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
                child: Text('访客明细仅作者可见', style: text.labelMedium),
              ),
          ],
        ),
      ],
    );
  }

  Widget _followButton(SpacePost post) {
    final SpaceFollowStore follows = widget.followStore;
    final String account = post.author.account;
    return ListenableBuilder(
      listenable: follows,
      builder: (BuildContext context, Widget? child) {
        final bool? following = follows.stateFor(account);
        if (following == null) {
          return const SizedBox.shrink();
        }
        return SpaceFollowButton(
          key: SpaceDetailView.followKey,
          compact: true,
          following: following,
          busy: follows.isWriting(account),
          onPressed: () => toggleSpaceFollow(
            context,
            store: follows,
            account: account,
            name: post.author.username,
          ),
        );
      },
    );
  }

  Widget _header(TextTheme text) {
    final bool nested = widget.historyDepth > 1;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 52),
        child: Row(
          children: <Widget>[
            if (nested || widget.showClose)
              Tooltip(
                message: nested ? '返回上一条' : '关闭详情',
                child: TextButton.icon(
                  key: nested
                      ? SpaceDetailView.backKey
                      : SpaceDetailView.closeKey,
                  onPressed: nested ? widget.onBack : widget.onClose,
                  icon: const Icon(Icons.arrow_back_rounded, size: 20),
                  label: Text(nested ? '上一条' : widget.sourceLabel),
                ),
              ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Semantics(
                header: true,
                child: Text('说说详情', style: text.titleMedium),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _composer(TextTheme text, {required Color background}) {
    final replyAuthor = _replyToId == null ? null : _replyAuthor(_replyToId!);
    final gateway = widget.images.gateway;
    return Container(
      key: SpaceDetailView.composerKey,
      padding: EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.sm,
        AppSpacing.md,
        AppSpacing.sm + MediaQuery.of(context).viewInsets.bottom,
      ),
      decoration: BoxDecoration(
        color: background,
        border: const Border(top: BorderSide(color: AppColors.border)),
      ),
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (_replyToId != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                  child: InputChip(
                    key: SpaceDetailView.replyChipKey,
                    label: replyAuthor != null && gateway is SpaceServiceGateway
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text('回复 '),
                              Flexible(
                                child: SpaceAuthorName(
                                  author: replyAuthor,
                                  gateway: gateway,
                                  style: null,
                                  maxLines: 1,
                                  inline: true,
                                ),
                              ),
                            ],
                          )
                        : Text('回复 ${replyAuthor?.username ?? '评论'}'),
                    onDeleted: () {
                      setState(() => _replyToId = null);
                      _remember();
                    },
                  ),
                ),
              if (_sendError != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                  child: Text(
                    _sendError!,
                    style: text.bodySmall?.copyWith(color: AppColors.danger),
                  ),
                ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      key: const Key('space-detail-input'),
                      controller: _text,
                      focusNode: _composerFocus,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.newline,
                      decoration: InputDecoration(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.md,
                          vertical: AppSpacing.smPlus,
                        ),
                        hintText: _replyToId == null
                            ? '写下评论'
                            : '回复 ${replyAuthor?.username ?? '评论'}',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  IconButton.filled(
                    key: SpaceDetailView.sendKey,
                    onPressed: _sending ? null : _send,
                    tooltip: '发送评论',
                    style: IconButton.styleFrom(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(AppRadius.field),
                      ),
                    ),
                    icon: _sending
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: AppBusyIndicator(),
                          )
                        : const Icon(Icons.send_rounded),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildComments() {
    final SpaceDetailController detail = widget.controller;
    final List<Widget> result = <Widget>[];
    for (final SpaceComment root in detail.roots) {
      if (result.isNotEmpty) {
        result.add(const Divider(height: 1));
      }
      result.add(
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.sm),
          child: _commentTile(root, isRoot: true),
        ),
      );
      final List<SpaceComment> branch =
          detail.replies[root.commentId] ?? const <SpaceComment>[];
      if (branch.isNotEmpty) {
        result.add(
          Padding(
            padding: const EdgeInsets.only(left: AppSpacing.md),
            child: DecoratedBox(
              decoration: const BoxDecoration(
                border: Border(left: BorderSide(color: AppColors.border)),
              ),
              child: Padding(
                padding: const EdgeInsets.only(left: AppSpacing.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (final SpaceComment reply in branch)
                      _commentTile(reply, isRoot: false),
                  ],
                ),
              ),
            ),
          ),
        );
      }
      if (detail.loadingReplies.contains(root.commentId)) {
        const Padding(
          padding: EdgeInsets.only(left: AppSpacing.lg, top: AppSpacing.xs),
          child: SizedBox(width: 18, height: 18, child: AppBusyIndicator()),
        );
      }
      if (branch.isEmpty &&
          !detail.probedReplies.contains(root.commentId) &&
          !detail.loadingReplies.contains(root.commentId) &&
          !(detail.repliesHasMore[root.commentId] ?? false)) {
        result.add(
          Padding(
            padding: const EdgeInsets.only(left: AppSpacing.lg),
            child: TextButton(
              key: Key('space-comment-replies-${root.commentId}'),
              onPressed: () => detail.expandReplies(root.commentId),
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 32),
                padding: EdgeInsets.zero,
                alignment: Alignment.centerLeft,
              ),
              child: const Text('查看回复'),
            ),
          ),
        );
      }
      if (detail.repliesHasMore[root.commentId] ?? false) {
        result.add(
          Padding(
            padding: const EdgeInsets.only(left: AppSpacing.lg),
            child: TextButton(
              key: Key('space-detail-more-replies-${root.commentId}'),
              onPressed: () => detail.expandReplies(root.commentId, more: true),
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 32),
                padding: EdgeInsets.zero,
                alignment: Alignment.centerLeft,
              ),
              child: const Text('加载更多回复'),
            ),
          ),
        );
      }
    }
    return result;
  }

  Widget _commentTile(SpaceComment comment, {required bool isRoot}) {
    final TextTheme text = Theme.of(context).textTheme;
    final bool focus = _detail.highlightedCommentId == comment.commentId;
    final gateway = widget.images.gateway;
    final authorStyle = text.bodySmall?.copyWith(
      color: AppColors.accentDeep,
      fontWeight: FontWeight.w700,
    );
    final target = isRoot
        ? null
        : comment.replyToAuthor ??
              (comment.replyToId == null
                  ? null
                  : _replyAuthor(comment.replyToId!));
    final Widget tile = Padding(
      key: focus ? _focusKey : Key('space-comment-${comment.commentId}'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              SpaceAvatar(author: comment.author, size: 24),
              const SizedBox(width: AppSpacing.xs + 2),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: <InlineSpan>[
                      SpaceAuthorName.span(
                        comment.author,
                        gateway: gateway,
                        style: authorStyle,
                        widthFraction: target == null ? 1 : 0.34,
                      ),
                      if (comment.author.account ==
                          _detail.post?.author.account)
                        WidgetSpan(
                          alignment: PlaceholderAlignment.middle,
                          child: Container(
                            margin: const EdgeInsets.only(left: AppSpacing.xs),
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.xs,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.accentSoft,
                              borderRadius: BorderRadius.circular(
                                AppRadius.micro,
                              ),
                            ),
                            child: Text(
                              '作者',
                              // The enclosing WidgetSpan already scales its child.
                              textScaler: TextScaler.noScaling,
                              style: text.labelSmall?.copyWith(
                                color: AppColors.accentDeep,
                              ),
                            ),
                          ),
                        ),
                      if (target != null) ...[
                        const TextSpan(text: ' 回复 '),
                        SpaceAuthorName.span(
                          target,
                          gateway: gateway,
                          style: text.bodySmall?.copyWith(
                            color: AppColors.inkMuted,
                          ),
                          widthFraction: 0.34,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                spaceRelativeTime(comment.createdAt),
                style: text.labelMedium,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.micro),
          Padding(
            padding: const EdgeInsets.only(left: 30),
            child: comment.deleted
                ? Text(
                    '该评论已删除',
                    style: text.bodySmall?.copyWith(
                      fontStyle: FontStyle.italic,
                    ),
                  )
                : Text(comment.text ?? '', style: text.bodyMedium),
          ),
          Row(
            children: <Widget>[
              const SizedBox(width: 30),
              if (!comment.deleted)
                TextButton(
                  key: Key('space-comment-reply-${comment.commentId}'),
                  onPressed: () {
                    setState(() => _replyToId = comment.commentId);
                    _remember();
                    _composerFocus.requestFocus();
                  },
                  style: TextButton.styleFrom(
                    minimumSize: const Size(44, 30),
                    padding: EdgeInsets.zero,
                  ),
                  child: const Text('回复'),
                ),
              if (comment.canDelete && !comment.deleted)
                TextButton(
                  key: Key('space-comment-delete-${comment.commentId}'),
                  onPressed: () => _deleteComment(comment),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(44, 30),
                    padding: EdgeInsets.zero,
                    foregroundColor: AppColors.danger,
                  ),
                  child: const Text('删除'),
                ),
            ],
          ),
        ],
      ),
    );
    if (!focus) {
      return tile;
    }
    return Container(
      decoration: BoxDecoration(
        color: AppColors.accentSoft,
        borderRadius: BorderRadius.circular(AppRadius.brand),
      ),
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      child: tile,
    );
  }
}
