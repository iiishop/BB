import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app.dart';
import '../../../models/space_models.dart';
import '../../../services/space_download_log.dart';
import '../../home_navigation.dart';
import '../space_avatars.dart';
import '../space_detail_controller.dart';
import '../space_detail_view.dart';
import '../space_follow_store.dart';
import '../space_gateway.dart';
import '../space_image_viewer.dart';
import '../space_layout.dart';
import '../space_local_store.dart';

/// What the home page should do with the card after the detail closes.
class SpaceDetailOutcome {
  const SpaceDetailOutcome({required this.deleted, required this.post});

  final bool deleted;
  final SpacePost? post;
}

/// The existing Space detail surface opened as its own route.
///
/// It reuses [SpaceDetailView] and [SpaceDetailController] for the same
/// body/images/reference/comments, same visit ID semantics, same like and
/// delete actions. Closing it returns the final post so the author home page
/// updates the card in place instead of reloading the timeline and losing the
/// browse position.
class SpacePostDetailPage extends StatefulWidget {
  const SpacePostDetailPage({
    super.key,
    required this.gateway,
    required this.store,
    required this.postId,
    required this.images,
    required this.downloads,
    required this.followStore,
    this.avatars,
    this.navigation,
    this.focusCommentId,
    this.historyDepth = 1,
    this.onSessionExpired,
  });

  final SpaceGateway gateway;
  final SpaceLocalStore store;
  final String postId;
  final SpaceImageLoader images;
  final SpaceDownloadLog downloads;
  final SpaceFollowStore followStore;
  final SpaceAvatarStore? avatars;
  final HomeNavigationActions? navigation;
  final String? focusCommentId;
  final int historyDepth;
  final VoidCallback? onSessionExpired;

  static const Key pageKey = Key('space-post-detail-page');

  /// Opens one detail visit and returns the post's final state (or a null post
  /// when the close produced no usable snapshot).
  static Future<SpaceDetailOutcome?> open(
    BuildContext context, {
    required SpaceGateway gateway,
    required SpaceLocalStore store,
    required String postId,
    required SpaceImageLoader images,
    required SpaceDownloadLog downloads,
    required SpaceFollowStore followStore,
    SpaceAvatarStore? avatars,
    HomeNavigationActions? navigation,
    String? focusCommentId,
    int historyDepth = 1,
    VoidCallback? onSessionExpired,
  }) {
    return Navigator.of(context).push<SpaceDetailOutcome>(
      MaterialPageRoute<SpaceDetailOutcome>(
        builder: (BuildContext context) => SpacePostDetailPage(
          gateway: gateway,
          store: store,
          postId: postId,
          images: images,
          downloads: downloads,
          followStore: followStore,
          avatars: avatars,
          navigation: navigation,
          focusCommentId: focusCommentId,
          historyDepth: historyDepth,
          onSessionExpired: onSessionExpired,
        ),
      ),
    );
  }

  @override
  State<SpacePostDetailPage> createState() => _SpacePostDetailPageState();
}

class _SpacePostDetailPageState extends State<SpacePostDetailPage> {
  late final SpaceDetailController _detail;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _detail = SpaceDetailController(
      gateway: widget.gateway,
      store: widget.store,
      postId: widget.postId,
      visitId: 'visit-${DateTime.now().microsecondsSinceEpoch}',
      focusCommentId: widget.focusCommentId,
      onSessionExpired: widget.onSessionExpired,
      onPostDeleted: widget.images.invalidatePost,
      isAccessRevoked: (id) => widget.images.revokedPosts.contains(id),
      onPostObserved: (SpacePost post) {
        widget.images.observePost(post);
        widget.followStore.seedFromPosts(<SpacePost>[post]);
      },
    );
    _detail.addListener(_onChanged);
    widget.images.addListener(_onAccessChanged);
    _detail.load();
  }

  @override
  void dispose() {
    widget.images.removeListener(_onAccessChanged);
    _detail.removeListener(_onChanged);
    _detail.dispose();
    super.dispose();
  }

  void _onAccessChanged() {
    final revoked = widget.images.revokedPosts;
    if (revoked.contains(widget.postId)) {
      if (!_detail.deleted) _detail.onAccessRevoked();
    } else if (_detail.deleted && _detail.error == '当前无法查看这条说说') {
      unawaited(_detail.reopenAfterAccessChange());
    } else if (_detail.post?.reference case final reference?) {
      if (revoked.contains(reference.postId)) {
        _detail.onReferenceDeletedEvent(reference.postId, restricted: true);
      } else if (reference.visibilityRestricted) {
        unawaited(_detail.refreshFacts());
      }
    }
  }

  void _onChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _close() {
    if (_closing) {
      return;
    }
    _closing = true;
    Navigator.of(context)
        .pop(SpaceDetailOutcome(deleted: _detail.deleted, post: _detail.post));
  }

  Future<void> _openReference(String postId) async {
    final SpaceDetailOutcome? outcome = await SpacePostDetailPage.open(
      context,
      gateway: widget.gateway,
      store: widget.store,
      postId: postId,
      images: widget.images,
      downloads: widget.downloads,
      followStore: widget.followStore,
      avatars: widget.avatars,
      navigation: widget.navigation,
      historyDepth: widget.historyDepth + 1,
      onSessionExpired: widget.onSessionExpired,
    );
    if (!mounted || outcome == null) {
      return;
    }
    // A reference is projected from the owning post; refetching the current
    // detail keeps a deleted source from staying visible.
    if (outcome.deleted) {
      _detail.onReferenceDeletedEvent(postId);
    }
  }

  Widget _buildDetail(BuildContext context, double shellWidth) {
    final SpaceLayout layout = SpaceLayout.of(context, shellWidth: shellWidth);
    final Widget detail = SpaceDetailView(
      controller: _detail,
      images: widget.images,
      downloads: widget.downloads,
      layout: layout,
      followStore: widget.followStore,
      sourceLabel: '个人主页',
      onClose: _close,
      onBack: _close,
      onOpenReference: _openReference,
      historyDepth: widget.historyDepth,
    );
    final SpaceAvatarStore? avatars = widget.avatars;
    return SpaceOcclusion(
      layout: layout,
      child: SafeArea(
        child: avatars == null
            ? detail
            : SpaceAvatarScope(store: avatars, child: detail),
      ),
    );
  }

  void _selectHomeSection(int index) {
    if (index == 1 || _closing) {
      return;
    }
    _close();
    widget.navigation?.select(index);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (!didPop) {
          _close();
        }
      },
      child: Material(
        key: SpacePostDetailPage.pageKey,
        color: AppColors.paper,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) =>
              HomeRailFrame(
                width: constraints.maxWidth < SpaceBreakpoints.compact
                    ? 0
                    : HomeRailFrame.spaceDetailWidth,
                items: HomeNavItem.primary(),
                selectedIndex: 1,
                onSelected: _selectHomeSection,
                footer: widget.navigation?.footer() ?? const SizedBox.shrink(),
                child: Builder(
                  builder: (context) =>
                      _buildDetail(context, constraints.maxWidth),
                ),
              ),
        ),
      ),
    );
  }
}
