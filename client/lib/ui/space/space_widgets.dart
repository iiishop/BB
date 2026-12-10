import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../widgets/app_status.dart';

import '../../app.dart';
import '../../models/chat_models.dart';
import '../../models/space_models.dart';
import '../../services/profile_service.dart';
import '../chat/chat_format.dart';
import '../chat/directory_name.dart';
import '../widgets/profile_avatar.dart';
import '../media/photo_format.dart' show imageAspectRatioOf;
import '../media/photo_transition.dart';
import '../media/thumbnail_image.dart';
import 'space_avatars.dart';
import 'space_follow_button.dart';
import 'space_format.dart';
import 'space_gateway.dart';
import 'space_post_menu.dart';
import 'space_visibility.dart';
import 'space_image_viewer.dart';

class SpaceAuthorName extends StatefulWidget {
  const SpaceAuthorName({
    super.key,
    required this.author,
    required this.gateway,
    required this.style,
    this.maxLines,
    this.nameKey,
    this.inline = false,
  });

  final SpaceAuthor author;
  final SpaceGateway? gateway;
  final TextStyle? style;
  final int? maxLines;
  final Key? nameKey;
  final bool inline;

  static InlineSpan span(
    SpaceAuthor author, {
    required SpaceGateway? gateway,
    TextStyle? style,
    double widthFraction = 1,
  }) {
    if (gateway is! SpaceServiceGateway) {
      return TextSpan(text: author.username, style: style);
    }
    final name = SpaceAuthorName(
      author: author,
      gateway: gateway,
      style: style,
      maxLines: 1,
      inline: true,
    );
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: LayoutBuilder(
        builder: (context, constraints) => ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: constraints.maxWidth * widthFraction,
          ),
          // The enclosing paragraph scales inline widgets.
          child: MediaQuery.withNoTextScaling(child: name),
        ),
      ),
    );
  }

  @override
  State<SpaceAuthorName> createState() => _SpaceAuthorNameState();
}

class _SpaceAuthorNameState extends State<SpaceAuthorName> {
  (SpaceGateway?, String, FederationRef?, bool, ProfileGateway?)? _scope;
  Future<({String number, FederationRef reference})?>? _reference;

  @override
  Widget build(BuildContext context) {
    final profile = SpaceAvatarScope.maybeOf(context)?.profile;
    final gateway = widget.gateway;
    final author = widget.author;
    final key = (
      gateway,
      author.account,
      author.userRef,
      author.avatarUrl.isEmpty,
      profile,
    );
    if (_scope != key) {
      _scope = key;
      _reference = gateway is SpaceServiceGateway && profile is ProfileService
          ? gateway.directoryAuthor(author, profile)
          : null;
    }
    return FutureBuilder<({String number, FederationRef reference})?>(
      key: ValueKey(key),
      future: _reference,
      builder: (context, snapshot) => DirectoryName(
        name: widget.author.username,
        number: snapshot.data?.number ?? widget.author.account,
        reference: snapshot.data?.reference,
        chat: gateway is SpaceServiceGateway ? gateway.service.chat : null,
        style: widget.style,
        maxLines: widget.maxLines,
        nameKey: widget.nameKey,
        intrinsic: widget.inline,
      ),
    );
  }
}

/// Author avatar from the authorized Profile entry, with deterministic initials
/// only as the loading/failure placeholder.
///
/// `SpaceAuthor.avatarUrl` is the server's `/avatars/{account}.png`; Space does
/// not fetch that path itself because the existing `ProfileGateway` owns the
/// token, ETag revalidation and shared avatar cache. Without a scope (e.g. a
/// standalone widget test) or with an empty `avatarUrl` the initials are final.
class SpaceAvatar extends StatefulWidget {
  const SpaceAvatar({
    super.key,
    required this.author,
    this.size = 40,
    this.framed = false,
  });

  final SpaceAuthor author;
  final double size;
  final bool framed;

  @override
  State<SpaceAvatar> createState() => _SpaceAvatarState();
}

class _SpaceAvatarState extends State<SpaceAvatar> {
  SpaceAvatarStore? _store;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _store = SpaceAvatarScope.maybeOf(context);
    _requestAvatar();
  }

  @override
  void didUpdateWidget(covariant SpaceAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.author.account != widget.author.account ||
        oldWidget.author.avatarUrl != widget.author.avatarUrl) {
      _requestAvatar();
    }
  }

  void _requestAvatar() {
    if (widget.author.avatarUrl.isEmpty) {
      return;
    }
    _store?.ensureLoaded(widget.author.account);
  }

  @override
  Widget build(BuildContext context) {
    final Uint8List? bytes = _store?.bytesFor(widget.author.account);
    final Widget avatar = AvatarFace(
      key: ValueKey(widget.author.account),
      bytes: bytes,
      size: widget.size,
      initials: initialsOf(widget.author.username),
    );
    return Semantics(
      label: '${widget.author.username}的头像',
      child: widget.framed
          ? DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.border),
              ),
              child: Padding(padding: const EdgeInsets.all(3), child: avatar),
            )
          : avatar,
    );
  }
}

/// Ordered image preview: three columns, at most nine tiles, the ninth carries
/// the hidden count. Seven or eight images simply leave the last row short.
class SpaceImageGrid extends StatefulWidget {
  const SpaceImageGrid({
    super.key,
    required this.images,
    required this.loader,
    required this.onOpen,
    this.feedStyle = false,
  });

  final List<SpaceImage> images;
  final SpaceImageLoader loader;
  final void Function(int index, List<PhotoOrigin> origins) onOpen;

  final bool feedStyle;

  static const int previewLimit = 9;

  @override
  State<SpaceImageGrid> createState() => _SpaceImageGridState();
}

class _SpaceImageGridState extends State<SpaceImageGrid> {
  final _origins = <(String, int), PhotoOrigin>{};

  @override
  Widget build(BuildContext context) {
    final images = widget.images;
    final feedStyle = widget.feedStyle;
    if (images.isEmpty) {
      return const SizedBox.shrink();
    }
    const previewLimit = SpaceImageGrid.previewLimit;
    final int shown = images.length < previewLimit
        ? images.length
        : previewLimit;
    final slots = [for (int i = 0; i < shown; i++) (images[i].imageId, i)];
    _origins.removeWhere((slot, _) => !slots.contains(slot));
    final origins = [
      for (final slot in slots)
        _origins.putIfAbsent(
          slot,
          () => PhotoOrigin('space:${slot.$1}:${slot.$2}'),
        ),
    ];
    final int hidden = images.length - shown;
    final int columns = feedStyle
        ? switch (shown) {
            1 => 1,
            2 || 4 => 2,
            _ => 3,
          }
        : 3;
    final double ratio = feedStyle
        ? switch (shown) {
            1 => 16 / 10,
            2 => 4 / 3,
            _ => 1,
          }
        : 1;
    final double gap = feedStyle ? 3 : 4;
    return GridView.count(
      key: const Key('space-image-grid'),
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      crossAxisCount: columns,
      mainAxisSpacing: gap,
      crossAxisSpacing: gap,
      childAspectRatio: ratio,
      children: List<Widget>.generate(shown, (int index) {
        final SpaceImage image = images[index];
        final Key key = Key('space-image-${image.imageId}');
        void open() => widget.onOpen(index, origins);
        final Widget tile = Stack(
          fit: StackFit.expand,
          children: <Widget>[
            _SpaceThumb(
              image: image,
              loader: widget.loader,
              origin: origins[index],
              radius: feedStyle
                  ? BorderRadius.zero
                  : BorderRadius.circular(AppRadius.brand),
            ),
            if (index == previewLimit - 1 && hidden > 0)
              Container(
                key: const Key('space-image-more'),
                color: Colors.black.withValues(alpha: 0.52),
                alignment: Alignment.center,
                child: Text(
                  '+$hidden',
                  style: Theme.of(context).textTheme.titleLarge
                      ?.copyWith(color: Colors.white),
                ),
              ),
          ],
        );
        return feedStyle
            ? InkWell(key: key, onTap: open, child: tile)
            : GestureDetector(key: key, onTap: open, child: tile);
      }),
    );
  }
}

class _SpaceThumb extends StatefulWidget {
  const _SpaceThumb({
    required this.image,
    required this.loader,
    required this.radius,
    required this.origin,
  });

  final SpaceImage image;
  final SpaceImageLoader loader;
  final BorderRadius radius;
  final PhotoOrigin origin;

  @override
  State<_SpaceThumb> createState() => _SpaceThumbState();
}

class _SpaceThumbState extends State<_SpaceThumb> {
  late Future<Uint8List> _thumbnail;
  late int _epoch;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _SpaceThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loader != widget.loader ||
        oldWidget.image.imageId != widget.image.imageId ||
        _epoch != widget.loader.epoch) {
      _load();
    }
  }

  void _load() {
    _epoch = widget.loader.epoch;
    _thumbnail = widget.loader.loadThumbnail(widget.image.imageId);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.loader,
      builder: (context, _) {
        final epoch = _epoch;
        bool canDisplay() =>
            mounted && widget.loader.canDisplay(widget.image.imageId, epoch);
        final available = canDisplay();
        return FutureBuilder<Uint8List>(
          key: ObjectKey(_thumbnail),
          future: _thumbnail,
          builder: (context, snapshot) {
            final bytes = available ? snapshot.data : null;
            return ClipRRect(
              borderRadius: widget.radius,
              child: Container(
                color: AppColors.paper,
                child: bytes != null
                    ? LayoutBuilder(
                        builder: (context, constraints) {
                          final provider = thumbnailImage(
                            context,
                            bytes,
                            width: constraints.maxWidth,
                            height: constraints.maxHeight,
                          );
                          return PhotoOriginTile(
                            origin: widget.origin,
                            thumbnail: (
                              image: provider,
                              aspectRatio: imageAspectRatioOf(bytes),
                            ),
                            radius: widget.radius,
                            canDisplay: canDisplay,
                            child: Image(
                              image: provider,
                              fit: BoxFit.cover,
                              semanticLabel: widget.image.filename,
                            ),
                          );
                        },
                      )
                    : Center(
                        child: !available || snapshot.hasError
                            ? const Icon(
                                Icons.broken_image_outlined,
                                size: 22,
                                color: AppColors.inkMuted,
                              )
                            : const SizedBox(
                                width: 18,
                                height: 18,
                                child: AppBusyIndicator(),
                              ),
                      ),
              ),
            );
          },
        );
      },
    );
  }
}

/// One direct reference level. A deleted source is stated in place and never
/// recursively expands or leaks a cached body.
class SpaceReferenceCard extends StatelessWidget {
  const SpaceReferenceCard({
    super.key,
    required this.reference,
    required this.onOpen,
    this.gateway,
  });

  final SpaceReference reference;
  final void Function() onOpen;
  final SpaceGateway? gateway;

  static const Key cardKey = Key('space-reference-card');

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final bool deleted = reference.deleted;
    final bool unavailable = deleted || reference.visibilityRestricted;
    return Material(
      color: AppColors.paper,
      borderRadius: BorderRadius.circular(AppRadius.brand),
      child: InkWell(
        key: cardKey,
        borderRadius: BorderRadius.circular(AppRadius.brand),
        onTap: unavailable ? null : onOpen,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                reference.visibilityRestricted
                    ? Icons.lock_outline_rounded
                    : deleted
                    ? Icons.link_off_rounded
                    : Icons.format_quote_rounded,
                size: 18,
                color: unavailable ? AppColors.inkMuted : AppColors.accent,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (reference.author != null && !unavailable)
                      SpaceAuthorName(
                        author: reference.author!,
                        gateway: gateway,
                        maxLines: 1,
                        style: text.labelLarge?.copyWith(
                          color: AppColors.accentDeep,
                        ),
                      ),
                    const SizedBox(height: AppSpacing.micro),
                    Text(
                      referenceStateLabel(reference),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodySmall?.copyWith(
                        color: deleted ? AppColors.inkMuted : AppColors.ink,
                        fontStyle: deleted ? FontStyle.italic : null,
                      ),
                    ),
                  ],
                ),
              ),
              if (reference.image != null && !unavailable) ...<Widget>[
                const SizedBox(width: AppSpacing.sm),
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.compact),
                  child: Container(
                    width: 48,
                    height: 48,
                    color: AppColors.border,
                    child: const Icon(
                      Icons.image_outlined,
                      color: AppColors.inkMuted,
                      size: 20,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class SpacePostCard extends StatelessWidget {
  const SpacePostCard({
    super.key,
    required this.post,
    required this.loader,
    required this.onOpen,
    required this.onOpenReference,
    required this.onLike,
    required this.onComment,
    required this.onRepost,
    required this.onOpenImage,
    this.onDelete,
    this.onVisibilityChanged,
    this.onOpenVisitors,
    this.onOpenAuthor,
    this.timelineAt,
    this.timezoneOffsetMinutes,
    this.following,
    this.onFollow,
    this.followBusy = false,
    this.actionsEnabled = true,
    this.feedStyle = false,
    this.showActionsMenu = false,
    this.isOwnPost = false,
    this.feedPadding = AppSpacing.md,
  });

  final SpacePost post;
  final SpaceImageLoader loader;
  final void Function() onOpen;
  final void Function() onOpenReference;
  final void Function() onLike;
  final void Function() onComment;
  final void Function() onRepost;
  final void Function(int index, List<PhotoOrigin> origins) onOpenImage;
  final void Function()? onDelete;
  final ValueChanged<String>? onVisibilityChanged;
  final void Function()? onOpenVisitors;

  /// Opens the author's home page. Null keeps the header inert, so a read-only
  /// host (or a widget test) never renders a dead affordance.
  final void Function()? onOpenAuthor;

  /// Author-scoped timeline time for this row. Defaults to the post's own
  /// publication time; a repost row passes the repost time so the visible date
  /// matches the month it is archived under.
  final String? timelineAt;

  /// Fixed DEA-485 browsing offset for the visible date. Null keeps the legacy
  /// local-zone label for the global feed.
  final int? timezoneOffsetMinutes;

  /// Author follow state from the shared store. Null renders no follow control
  /// (own posts, unknown state, read-only hosts).
  final bool? following;
  final void Function()? onFollow;
  final bool followBusy;
  final bool actionsEnabled;

  final bool feedStyle;
  final bool showActionsMenu;
  final bool isOwnPost;
  final double feedPadding;

  static const int previewLines = 4;

  Key get cardKey => Key('space-post-${post.postId}');
  Key get authorKey => Key('space-post-author-${post.postId}');
  Key get bodyKey => Key('space-post-body-${post.postId}');
  Key get likeKey => Key('space-post-like-${post.postId}');
  Key get commentKey => Key('space-post-comment-${post.postId}');
  Key get repostKey => Key('space-post-repost-${post.postId}');
  Key get expandKey => Key('space-post-expand-${post.postId}');
  Key get followKey => Key('space-post-follow-${post.postId}');
  Key get visitorsKey => Key('space-post-visitors-${post.postId}');

  @override
  Widget build(BuildContext context) => SpacePostMenu(
    post: post,
    buildCard: _buildCard,
    onOpen:
        post is! SpaceLockedFeedPost &&
            (showActionsMenu || onDelete != null || onVisibilityChanged != null)
        ? onOpen
        : null,
    onRepost: post.visibility == 'public' && actionsEnabled ? onRepost : null,
    onDelete: post.canDelete ? onDelete : null,
    onVisibilityChanged: onVisibilityChanged,
  );

  Widget _buildCard(BuildContext context, Widget? menuTrigger) {
    final TextTheme text = Theme.of(context).textTheme;
    Widget inset(Widget child) => feedStyle
        ? Padding(
            padding: EdgeInsets.symmetric(horizontal: feedPadding - 1),
            child: child,
          )
        : child;
    final locked = post is SpaceLockedFeedPost;
    final followButton =
        following != null &&
            onFollow != null &&
            (!locked || (post as SpaceLockedFeedPost).canFollow)
        ? SpaceFollowButton(
            key: followKey,
            following: following!,
            busy: followBusy,
            compact: true,
            feedStyle: feedStyle,
            onPressed: onFollow,
          )
        : null;
    final remote = post.postId.length > 65 && post.postId[64] == '_';
    final Widget visitors = feedStyle
        ? Tooltip(
            message: '浏览 ${post.viewCount}，查看详情',
            child: InkWell(
              key: visitorsKey,
              borderRadius: BorderRadius.circular(AppRadius.field),
              onTap: onOpenVisitors,
              child: Text(
                '浏览 ${post.viewCount}',
                style: text.labelMedium,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
          )
        : TextButton.icon(
            key: visitorsKey,
            onPressed: onOpenVisitors,
            icon: const Icon(Icons.visibility_outlined, size: 18),
            label: Text('浏览 ${post.viewCount}'),
          );
    final String time = spaceRelativeTime(
      timelineAt ?? post.createdAt,
      offsetMinutes: timezoneOffsetMinutes,
    );
    final Widget authorTime = feedStyle && !locked && !remote
        ? Row(
            children: <Widget>[
              Flexible(
                child: Text(
                  time,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.labelMedium,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: SizedBox.square(
                  dimension: 2,
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppColors.inkMuted,
                    ),
                  ),
                ),
              ),
              Flexible(child: visitors),
            ],
          )
        : Text(time, style: text.bodySmall);
    final Widget media = SpaceImageGrid(
      images: post.images,
      loader: loader,
      onOpen: onOpenImage,
      feedStyle: feedStyle,
    );
    final List<Widget> actions = <Widget>[
      _CountAction(
        key: likeKey,
        feedStyle: feedStyle,
        icon: post.liked
            ? Icons.favorite_rounded
            : Icons.favorite_border_rounded,
        active: post.liked,
        count: post.likeCount,
        label: post.liked ? '取消赞' : '赞',
        onTap: actionsEnabled ? onLike : null,
      ),
      _CountAction(
        key: commentKey,
        feedStyle: feedStyle,
        icon: Icons.mode_comment_outlined,
        count: post.commentCount,
        label: '评论',
        onTap: actionsEnabled ? onComment : null,
      ),
      if (post.visibility == 'public')
        _CountAction(
          key: repostKey,
          feedStyle: feedStyle,
          icon: Icons.repeat_rounded,
          count: post.repostCount,
          label: '转发',
          onTap: actionsEnabled ? onRepost : null,
        ),
    ];
    return Container(
      key: cardKey,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: AppColors.border),
      ),
      clipBehavior: feedStyle ? Clip.antiAlias : Clip.none,
      padding: feedStyle
          ? EdgeInsets.only(top: feedPadding, bottom: AppSpacing.sm)
          : const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          inset(
            Row(
              children: <Widget>[
                Expanded(
                  child: InkWell(
                    key: authorKey,
                    onTap: onOpenAuthor,
                    borderRadius: BorderRadius.circular(AppRadius.brand),
                    child: Row(
                      children: <Widget>[
                        SpaceAvatar(
                          author: post.author,
                          size: feedStyle ? 34 : 40,
                          framed: feedStyle,
                        ),
                        const SizedBox(width: AppSpacing.sm + 2),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              SpaceAuthorName(
                                author: post.author,
                                gateway: loader.gateway,
                                style: text.titleMedium,
                                maxLines: feedStyle ? 1 : null,
                              ),
                              authorTime,
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (!locked && followButton != null) followButton,
                if (!locked && (post.visibility != 'public' || isOwnPost))
                  SpaceVisibilityBadge(value: post.visibility),
                ?menuTrigger,
              ],
            ),
          ),
          if (locked) ...<Widget>[
            const SizedBox(height: AppSpacing.smPlus),
            inset(
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(AppRadius.field),
                  border: Border.all(color: AppColors.border),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.smPlus),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.lock_outline_rounded, size: 18),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('仅粉丝可见', style: text.titleSmall),
                            if (followButton != null)
                              Text('关注后可查看这条说说。', style: text.bodySmall),
                            ?followButton,
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ] else ...<Widget>[
            if (!feedStyle || post.text.isNotEmpty) ...<Widget>[
              SizedBox(height: AppSpacing.smPlus),
              inset(
                InkWell(
                  key: bodyKey,
                  onTap: onOpen,
                  borderRadius: BorderRadius.circular(AppRadius.brand),
                  child: _ClampedBody(
                    text: post.text,
                    onOpen: onOpen,
                    expandKey: expandKey,
                    feedStyle: feedStyle,
                  ),
                ),
              ),
            ],
            if (post.images.isNotEmpty) ...<Widget>[
              SizedBox(height: feedStyle ? AppSpacing.md : AppSpacing.smPlus),
              if (feedStyle)
                media
              else
                Align(
                  alignment: Alignment.centerLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: media,
                  ),
                ),
            ],
            if (post.reference != null) ...<Widget>[
              const SizedBox(height: AppSpacing.smPlus),
              inset(
                SpaceReferenceCard(
                  reference: post.reference!,
                  onOpen: onOpenReference,
                  gateway: loader.gateway,
                ),
              ),
            ],
            if (feedStyle && post.commentCount > 0)
              inset(
                _FeedCommentPreview(
                  post: post,
                  onOpen: onComment,
                  gateway: loader.gateway,
                ),
              )
            else if (!feedStyle &&
                (post.previewComments.isNotEmpty ||
                    post.remainingRoots > 0)) ...<Widget>[
              const SizedBox(height: AppSpacing.smPlus),
              _CommentPreview(
                post: post,
                onOpen: onComment,
                gateway: loader.gateway,
              ),
            ],
            if (feedStyle) ...<Widget>[
              const SizedBox(height: AppSpacing.smPlus),
              inset(const Divider(height: 1)),
              inset(
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: Wrap(spacing: AppSpacing.micro, children: actions),
                ),
              ),
            ] else ...<Widget>[
              const SizedBox(height: AppSpacing.smPlus),
              Row(
                children: <Widget>[
                  Expanded(child: Wrap(children: actions)),
                  if (!remote)
                    Flexible(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: visitors,
                      ),
                    ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _ClampedBody extends StatelessWidget {
  const _ClampedBody({
    required this.text,
    required this.onOpen,
    required this.expandKey,
    required this.feedStyle,
  });

  final String text;
  final VoidCallback onOpen;
  final Key expandKey;
  final bool feedStyle;

  @override
  Widget build(BuildContext context) {
    final TextStyle? style = Theme.of(context).textTheme.bodyLarge;
    if (text.isEmpty) {
      return const SizedBox.shrink();
    }
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final TextPainter painter = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: SpacePostCard.previewLines,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          locale: Localizations.maybeLocaleOf(context),
        )..layout(maxWidth: constraints.maxWidth);
        final bool clipped = painter.didExceedMaxLines;
        painter.dispose();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (clipped)
              ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (Rect bounds) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: <double>[0.55, 1],
                  colors: <Color>[Colors.white, Colors.transparent],
                ).createShader(bounds),
                child: Text(
                  text,
                  maxLines: SpacePostCard.previewLines,
                  overflow: TextOverflow.clip,
                  style: style,
                ),
              )
            else
              Text(text, style: style),
            if (clipped)
              TextButton(
                key: expandKey,
                onPressed: onOpen,
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(48, 36),
                  alignment: Alignment.centerLeft,
                ),
                child: feedStyle
                    ? const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text('展开全文'),
                          Icon(Icons.chevron_right_rounded, size: 15),
                        ],
                      )
                    : const Text('查看全文'),
              ),
          ],
        );
      },
    );
  }
}

class _CountAction extends StatelessWidget {
  const _CountAction({
    super.key,
    required this.icon,
    required this.count,
    required this.label,
    required this.onTap,
    this.active = false,
    this.feedStyle = false,
  });

  final IconData icon;
  final int count;
  final String label;
  final VoidCallback? onTap;
  final bool active;
  final bool feedStyle;

  @override
  Widget build(BuildContext context) {
    final Color color = active ? AppColors.accent : AppColors.inkMuted;
    return Semantics(
      button: true,
      label: feedStyle && count > 0 ? '$label，$count' : label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.brand),
        child: ConstrainedBox(
          constraints: feedStyle
              ? const BoxConstraints(minHeight: 44, minWidth: 44)
              : const BoxConstraints(),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: feedStyle ? AppSpacing.xs : AppSpacing.sm,
              vertical: AppSpacing.sm,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(icon, size: 18, color: color),
                if (count > 0) ...<Widget>[
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    '$count',
                    style: Theme.of(context).textTheme.labelMedium
                        ?.copyWith(color: color, fontWeight: FontWeight.w600),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class SpaceSectionHeader extends StatelessWidget {
  const SpaceSectionHeader({
    super.key,
    required this.title,
    required this.subtitle,
    this.onPublish,
    this.onNotifications,
    this.onDrafts,
    this.onRefresh,
    this.unreadNotifications = 0,
    this.draftCount = 0,
    this.onBack,
    this.dense = false,
    this.feedStyle = false,
  });

  final String title;
  final String subtitle;
  final VoidCallback? onPublish;
  final VoidCallback? onNotifications;
  final VoidCallback? onDrafts;
  final VoidCallback? onRefresh;
  final int unreadNotifications;
  final int draftCount;
  final VoidCallback? onBack;

  /// Narrow master-detail pane: keep every action, drop the subtitle.
  final bool dense;
  final bool feedStyle;

  static const Key publishKey = Key('space-publish');
  static const Key notificationsKey = Key('space-notifications');
  static const Key notificationDotKey = Key('space-notification-dot');
  static const Key draftsKey = Key('space-drafts');
  static const Key refreshKey = Key('space-refresh');
  static const Key backKey = Key('space-header-back');

  @override
  Widget build(BuildContext context) {
    if (!feedStyle) {
      return _header(context, compact: false, narrow: false);
    }
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) => _header(
        context,
        compact: constraints.maxWidth < 560,
        narrow: constraints.maxWidth < 355,
      ),
    );
  }

  Widget _header(
    BuildContext context, {
    required bool compact,
    required bool narrow,
  }) {
    final TextTheme text = Theme.of(context).textTheme;
    final double inset = dense || narrow
        ? AppSpacing.smPlus
        : (compact ? AppSpacing.md : AppSpacing.lg);
    final ButtonStyle? iconStyle = feedStyle
        ? IconButton.styleFrom(
            fixedSize: Size.square(narrow ? 36 : (compact ? 40 : 42)),
            padding: EdgeInsets.zero,
            foregroundColor: AppColors.inkMuted,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          )
        : null;
    final Widget subtitleLabel = Text(
      subtitle,
      style: text.bodySmall,
      maxLines: feedStyle ? 2 : 1,
      overflow: TextOverflow.ellipsis,
    );
    final Widget titleLabel = Text(
      title,
      style: dense ? text.titleMedium : text.titleLarge,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final Widget titleBlock = feedStyle
        ? Row(
            children: <Widget>[
              if (!narrow) ...<Widget>[
                Icon(
                  Icons.language_rounded,
                  size: dense ? 18 : (compact ? 23 : 26),
                  color: AppColors.accent,
                ),
                SizedBox(width: dense ? 7 : 10),
              ],
              Flexible(child: titleLabel),
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[titleLabel, if (!dense) subtitleLabel],
          );
    final List<Widget> actions = <Widget>[
      if (onRefresh != null)
        IconButton(
          key: refreshKey,
          style: iconStyle,
          onPressed: onRefresh,
          tooltip: '刷新',
          icon: const Icon(Icons.refresh_rounded),
        ),
      if (onDrafts != null)
        Badge(
          isLabelVisible: draftCount > 0,
          label: Text('$draftCount'),
          child: IconButton(
            key: draftsKey,
            style: iconStyle,
            onPressed: onDrafts,
            tooltip: '草稿',
            icon: const Icon(Icons.edit_note_rounded),
          ),
        ),
      if (onNotifications != null)
        Badge(
          isLabelVisible: unreadNotifications > 0,
          backgroundColor: AppColors.danger,
          label: Text(
            unreadNotifications > 99 ? '99+' : '$unreadNotifications',
            key: notificationDotKey,
          ),
          child: IconButton(
            key: notificationsKey,
            style: iconStyle,
            onPressed: onNotifications,
            tooltip: '互动通知',
            icon: const Icon(Icons.notifications_none_rounded),
          ),
        ),
      if (onPublish != null) ...<Widget>[
        const SizedBox(width: AppSpacing.xs),
        if (dense && !feedStyle)
          IconButton.filled(
            key: publishKey,
            onPressed: onPublish,
            tooltip: '发布',
            icon: const Icon(Icons.add_rounded, size: 20),
          )
        else
          FilledButton.icon(
            key: publishKey,
            onPressed: onPublish,
            style: FilledButton.styleFrom(
              minimumSize: Size(0, feedStyle && compact ? 40 : 44),
              padding: EdgeInsets.symmetric(
                horizontal: feedStyle && compact
                    ? (narrow ? 10 : 12)
                    : AppSpacing.md,
              ),
            ),
            icon: const Icon(Icons.add_rounded, size: 20),
            label: const Text('发布'),
          ),
      ],
    ];
    // Give the masthead its own row when scaled text competes with actions.
    final bool stacked =
        feedStyle && compact && MediaQuery.textScalerOf(context).scale(24) > 30;
    final Widget mainRow = stacked
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              titleBlock,
              Wrap(alignment: WrapAlignment.end, children: actions),
            ],
          )
        : Row(
            children: <Widget>[
              if (onBack != null)
                IconButton(
                  key: backKey,
                  onPressed: onBack,
                  tooltip: '返回',
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
              Expanded(child: titleBlock),
              ...actions,
            ],
          );
    if (!feedStyle) {
      return Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        child: mainRow,
      );
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(
        inset,
        dense
            ? AppSpacing.sm
            : (compact ? AppSpacing.smPlus : AppSpacing.lgPlus),
        inset,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          mainRow,
          if (!dense) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            subtitleLabel,
          ],
        ],
      ),
    );
  }
}

class SpaceStateView extends StatelessWidget {
  const SpaceStateView({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
    this.tone = AppColors.inkMuted,
  });

  final IconData icon;
  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Color tone;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpacing.lg),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 40, color: tone),
              const SizedBox(height: AppSpacing.md),
              Text(title, style: text.titleMedium, textAlign: TextAlign.center),
              const SizedBox(height: AppSpacing.sm),
              Text(message, style: text.bodySmall, textAlign: TextAlign.center),
              if (actionLabel != null && onAction != null) ...<Widget>[
                const SizedBox(height: AppSpacing.md),
                OutlinedButton(onPressed: onAction, child: Text(actionLabel!)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class SpaceInlineBanner extends StatelessWidget {
  const SpaceInlineBanner({
    super.key,
    required this.message,
    this.tone = AppColors.warning,
    this.background = AppColors.warningSurface,
    this.actionLabel,
    this.onAction,
    this.actionKey,
    this.icon = Icons.info_outline_rounded,
  });

  final String message;
  final Color tone;
  final Color background;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Key? actionKey;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.xs,
        AppSpacing.md,
        AppSpacing.xs,
      ),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(AppRadius.brand),
        border: Border.all(color: tone.withValues(alpha: 0.2)),
      ),
      child: Row(
        children: <Widget>[
          Icon(icon, size: 18, color: tone),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: tone),
            ),
          ),
          if (actionLabel != null && onAction != null)
            TextButton(
              key: actionKey,
              onPressed: onAction,
              style: TextButton.styleFrom(foregroundColor: tone),
              child: Text(actionLabel!),
            ),
        ],
      ),
    );
  }
}

class _FeedCommentPreview extends StatelessWidget {
  const _FeedCommentPreview({
    required this.post,
    required this.onOpen,
    required this.gateway,
  });

  final SpaceGateway? gateway;
  final SpacePost post;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final List<SpaceComment> available = <SpaceComment>[
      for (final SpaceBranch branch in post.previewComments) ...<SpaceComment>[
        if (!branch.root.deleted) branch.root,
        ...branch.replies.where((SpaceComment reply) => !reply.deleted),
      ],
    ];
    final bool hasMore = post.commentCount > 2;
    final List<SpaceComment> lines = available
        .take(hasMore ? 2 : post.commentCount)
        .toList();
    if (hasMore && lines.length == 2) {
      final int replyIndex = available.indexWhere(
        (SpaceComment comment) => comment.replyToId != null,
        1,
      );
      if (replyIndex >= 0) {
        lines[1] = available[replyIndex];
      }
    }
    if (lines.isEmpty && !hasMore) {
      return const SizedBox.shrink();
    }
    final TextStyle? style = Theme.of(context).textTheme.bodySmall;
    final bool largeText =
        MediaQuery.textScalerOf(context).scale(AppFontSize.secondary) >
        AppFontSize.secondary * 1.3;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.smPlus),
      child: InkWell(
        key: Key('space-feed-preview-${post.postId}'),
        onTap: onOpen,
        borderRadius: BorderRadius.circular(AppRadius.micro),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Padding(
              padding: EdgeInsets.only(top: 2, right: 6),
              child: Icon(
                Icons.format_quote_rounded,
                size: 14,
                color: AppColors.accent,
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  for (final SpaceComment comment in lines)
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.micro),
                      child: Text.rich(
                        TextSpan(
                          children: <InlineSpan>[
                            ..._commentPreviewSpans(
                              comment,
                              gateway: gateway,
                              authorStyle: style?.copyWith(
                                color: AppColors.ink,
                                fontWeight: FontWeight.w600,
                              ),
                              replyStyle: Theme.of(context)
                                  .textTheme
                                  .labelMedium,
                            ),
                          ],
                        ),
                        key: Key(
                          'space-feed-preview-comment-${comment.commentId}',
                        ),
                        style: style,
                        maxLines: largeText && comment.replyToAuthor != null
                            ? 2
                            : 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  if (hasMore)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        '查看全部 ${post.commentCount} 条评论',
                        key: Key('space-feed-preview-all-${post.postId}'),
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(
                              color: AppColors.accentDeep,
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

List<InlineSpan> _commentPreviewSpans(
  SpaceComment comment, {
  required SpaceGateway? gateway,
  required TextStyle? authorStyle,
  TextStyle? replyStyle,
  TextStyle? bodyStyle,
  bool isReply = false,
}) {
  final showReply = !comment.deleted && (isReply || comment.replyToId != null);
  final target = showReply ? comment.replyToAuthor : null;
  final nameWidth = target == null ? 0.60 : 0.36;
  return [
    SpaceAuthorName.span(
      comment.author,
      gateway: gateway,
      style: authorStyle,
      widthFraction: nameWidth,
    ),
    if (showReply) ...[
      TextSpan(text: ' 回复 ', style: replyStyle ?? authorStyle),
      if (target == null)
        TextSpan(text: '楼主', style: replyStyle ?? authorStyle)
      else
        SpaceAuthorName.span(
          target,
          gateway: gateway,
          style: replyStyle ?? authorStyle,
          widthFraction: nameWidth,
        ),
    ],
    TextSpan(
      text: comment.deleted ? '：该评论已删除' : '：${comment.text ?? ''}',
      style: bodyStyle,
    ),
  ];
}

/// Profile cards keep their existing branch preview and separate counts.
class _CommentPreview extends StatelessWidget {
  const _CommentPreview({
    required this.post,
    required this.onOpen,
    required this.gateway,
  });

  final SpaceGateway? gateway;
  final SpacePost post;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.sm + 2),
      decoration: BoxDecoration(
        color: AppColors.paper,
        borderRadius: BorderRadius.circular(AppRadius.brand),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (final SpaceBranch branch in post.previewComments) ...<Widget>[
            InkWell(
              key: Key('space-preview-root-${branch.root.commentId}'),
              onTap: onOpen,
              child: Text.rich(
                TextSpan(
                  children: <InlineSpan>[
                    if (branch.root.deleted)
                      TextSpan(
                        text: '该评论已删除',
                        style: text.bodySmall?.copyWith(
                          color: AppColors.accentDeep,
                          fontWeight: FontWeight.w600,
                          fontStyle: FontStyle.italic,
                        ),
                      )
                    else
                      ..._commentPreviewSpans(
                        branch.root,
                        gateway: gateway,
                        authorStyle: text.bodySmall?.copyWith(
                          color: AppColors.accentDeep,
                          fontWeight: FontWeight.w600,
                        ),
                        bodyStyle: text.bodySmall?.copyWith(
                          color: AppColors.ink,
                        ),
                      ),
                  ],
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            for (final SpaceComment reply in branch.replies)
              Padding(
                padding: const EdgeInsets.only(left: AppSpacing.md, top: 2),
                child: Text.rich(
                  TextSpan(
                    children: <InlineSpan>[
                      ..._commentPreviewSpans(
                        reply,
                        gateway: gateway,
                        authorStyle: text.bodySmall?.copyWith(
                          color: AppColors.inkMuted,
                          fontWeight: FontWeight.w600,
                        ),
                        bodyStyle: text.bodySmall?.copyWith(
                          color: AppColors.ink,
                        ),
                        isReply: true,
                      ),
                    ],
                  ),
                  key: Key('space-preview-reply-${reply.commentId}'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (branch.remainingReplies > 0)
              TextButton(
                key: Key('space-preview-more-replies-${branch.root.commentId}'),
                onPressed: onOpen,
                style: TextButton.styleFrom(
                  minimumSize: const Size(48, 32),
                  padding: EdgeInsets.zero,
                  alignment: Alignment.centerLeft,
                ),
                child: Text('还有 ${branch.remainingReplies} 条回复'),
              ),
          ],
          if (post.remainingRoots > 0)
            TextButton(
              key: Key('space-preview-more-roots-${post.postId}'),
              onPressed: onOpen,
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 32),
                padding: EdgeInsets.zero,
                alignment: Alignment.centerLeft,
              ),
              child: Text('还有 ${post.remainingRoots} 条评论'),
            ),
        ],
      ),
    );
  }
}
