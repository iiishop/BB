import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../app.dart';
import '../../config/media_policy.dart';
import '../../models/auth_models.dart';
import '../../models/space_models.dart';
import '../../services/auth_session.dart';
import '../../services/media_disk_cache.dart';
import '../../services/private_cache_scope.dart';
import '../../services/space_download_log.dart';
import '../../ui/chat/media_actions.dart';
import '../../ui/chat/media_save.dart';
import '../../ui/media/photo_page.dart';
import '../../ui/media/photo_pager.dart';
import '../../ui/media/photo_source.dart';
import '../widgets/app_overlays.dart';
import '../widgets/app_status.dart';
import 'space_gateway.dart';

/// Thrown when an image response arrives after the image was invalidated, or
/// when a viewer asks for bytes that are no longer current.
class SpaceImageInvalidated implements Exception {
  const SpaceImageInvalidated();
}

/// Shares image state across entry points for one authenticated Space viewer.
class SpaceImageLoader extends ChangeNotifier {
  factory SpaceImageLoader(
    SpaceGateway gateway, {
    int maxEntries = 96,
    MediaDiskCache? disk,
  }) {
    disk ??= gateway is SpaceServiceGateway ? gateway.mediaDisk : null;
    final session = gateway is SpaceServiceGateway
        ? gateway.service.session
        : null;
    final identity = session?.identity;
    final scope = PrivateCacheScope.of(
      gateway.serverUri,
      session == null ? gateway.account : identity?.account,
    );
    final state = disk == null || scope == null
        ? _SpaceImageState()
        : _sharedState(disk, '${scope.tag}|${identity?.authGeneration ?? ''}');
    return SpaceImageLoader._(
      gateway,
      maxEntries,
      disk,
      scope,
      session,
      identity,
      state,
    );
  }

  SpaceImageLoader._(
    this.gateway,
    this.maxEntries,
    this.disk,
    this._scope,
    this._session,
    this._identity,
    this._state,
  ) {
    _listener = WeakReference(this);
    _state.loaders.removeWhere((ref) => ref.target == null);
    _state.loaders.add(_listener);
    if (_session case final session?) {
      _state.observeIdentity(session, _identity);
    }
  }

  static final _states =
      Expando<Map<String, WeakReference<_SpaceImageState>>>();

  static _SpaceImageState _sharedState(MediaDiskCache disk, String key) {
    final states = _states[disk] ??= {};
    states.removeWhere((_, ref) => ref.target == null);
    final existing = states[key]?.target;
    if (existing != null) return existing;
    final state = _SpaceImageState();
    states[key] = WeakReference(state);
    return state;
  }

  final SpaceGateway gateway;
  final int maxEntries;
  final MediaDiskCache? disk;
  final PrivateCacheScope? _scope;
  final AuthSession? _session;
  final AuthIdentity? _identity;
  final _SpaceImageState _state;
  late final WeakReference<SpaceImageLoader> _listener;

  bool get _current => _session == null || _session.isCurrent(_identity);
  int get epoch => _state.epoch;
  bool imageInvalidated(String imageId) => _state.invalidated.contains(imageId);
  Set<String> get revokedPosts => Set.unmodifiable(_state.revokedPosts);

  bool canDisplay(String imageId, int capturedEpoch) =>
      _current && capturedEpoch == epoch && !imageInvalidated(imageId);

  Future<Uint8List> loadThumbnail(String imageId) async {
    final capturedEpoch = epoch;
    final original = await peek(imageId, variant: 'original');
    _requireCurrent(imageId, capturedEpoch);
    if (original != null) return original;
    final thumbnail = await load(imageId);
    _requireCurrent(imageId, capturedEpoch);
    return thumbnail;
  }

  String _key(String imageId, String variant) => 'space-$variant|$imageId';
  MediaCacheKey? _diskKey(String imageId, String variant) =>
      _scope?.key('space-$variant', imageId);

  Uint8List? cached(String imageId, {String variant = 'thumb'}) =>
      _current && !imageInvalidated(imageId)
      ? _state.cache[_key(imageId, variant)]
      : null;

  Future<Uint8List> load(String imageId, {String variant = 'thumb'}) {
    if (!_current || imageInvalidated(imageId)) {
      return Future.error(const SpaceImageInvalidated());
    }
    final key = _key(imageId, variant);
    final hit = _state.cache[key];
    if (hit != null) return Future.value(hit);
    final running = _state.inflight[key];
    if (running != null) return running;
    final request = _loadWithDisk(imageId, variant);
    _state.inflight[key] = request;
    return request.whenComplete(() {
      if (identical(_state.inflight[key], request)) _state.inflight.remove(key);
    });
  }

  Future<Uint8List> _loadWithDisk(String imageId, String variant) async {
    final requestEpoch = epoch;
    final stored = await peek(imageId, variant: variant);
    _requireCurrent(imageId, requestEpoch);
    if (stored != null) return stored;
    final SpaceImageContent content;
    try {
      content = await gateway.image(imageId, variant: variant);
    } on AuthFailure catch (failure) {
      if (failure.deniesAccess && _current && requestEpoch == epoch) {
        await invalidateImage(imageId);
      }
      rethrow;
    }
    _requireCurrent(imageId, requestEpoch);
    final bytes = base64Decode(content.base64);
    final diskKey = _diskKey(imageId, variant);
    final store = disk;
    if (store != null && diskKey != null) {
      await store.write(diskKey, bytes);
      _requireCurrent(imageId, requestEpoch);
    }
    _remember(_key(imageId, variant), bytes);
    return bytes;
  }

  Future<Uint8List?> peek(String imageId, {String variant = 'thumb'}) async {
    if (!_current || imageInvalidated(imageId)) return null;
    final hit = cached(imageId, variant: variant);
    if (hit != null) return hit;
    final requestEpoch = epoch;
    final diskKey = _diskKey(imageId, variant);
    final store = disk;
    if (diskKey == null || store == null) return null;
    final stored = await store.read(diskKey);
    if (stored == null ||
        !_current ||
        epoch != requestEpoch ||
        imageInvalidated(imageId)) {
      return null;
    }
    _remember(_key(imageId, variant), stored);
    return stored;
  }

  void _requireCurrent(String imageId, int requestEpoch) {
    if (!_current || epoch != requestEpoch || imageInvalidated(imageId)) {
      throw const SpaceImageInvalidated();
    }
  }

  void _remember(String key, Uint8List bytes) {
    _state.cache.remove(key);
    _state.cache[key] = bytes;
    while (_state.cache.length > maxEntries) {
      _state.cache.remove(_state.cache.keys.first);
    }
  }

  Future<void> invalidateImage(String imageId) {
    _state.invalidated.add(imageId);
    final store = disk;
    final pending = <Future<void>>[];
    for (final variant in ['thumb', 'original']) {
      _state.cache.remove(_key(imageId, variant));
      final diskKey = _diskKey(imageId, variant);
      if (store != null && diskKey != null && _current) {
        pending.add(store.delete(diskKey));
      }
    }
    _notifyLoaders();
    return Future.wait(pending);
  }

  void observePost(SpacePost post) {
    _state.postImages[post.postId] = post.images
        .map((image) => image.imageId)
        .toSet();
  }

  void allowPostImages(SpacePost post) {
    final ids = post.images.map((image) => image.imageId);
    _state.invalidatedPosts.remove(post.postId);
    if (ids.any(_state.invalidated.contains)) {
      clear();
      _state.invalidated.removeAll(ids);
      _notifyLoaders();
    }
    observePost(post);
    if (_state.revokedPosts.remove(post.postId)) _notifyLoaders();
  }

  Future<void> revokePostAccess(String postId) {
    if (_state.revokedPosts.add(postId)) _notifyLoaders();
    return invalidatePost(postId);
  }

  Future<void> invalidatePost(String postId) {
    if (_state.invalidatedPosts.contains(postId)) return Future<void>.value();
    return _state.postInvalidations.putIfAbsent(postId, () async {
      try {
        await _evictPostImages(postId);
        _state.invalidatedPosts.add(postId);
      } finally {
        _state.postInvalidations.remove(postId);
      }
    });
  }

  Future<void> _evictPostImages(String postId) async {
    final images = _state.postImages[postId];
    if (images != null) {
      await Future.wait(images.map(invalidateImage));
      return;
    }
    // Deletion events contain only the post ID. After a restart the previous
    // process may be the only one that saw its image IDs.
    await _clearDiskImages();
  }

  Future<void> _clearDiskImages() async {
    final scope = _scope;
    final store = disk;
    final pending = scope == null || store == null || !_current
        ? null
        : store.clearCategories(scope, {'space-thumb', 'space-original'});
    clear();
    await pending;
  }

  /// On a cold start, resume deletion replay from the last applied page. If
  /// that checkpoint was lost, its cached image bytes cannot be proven current.
  Future<int?> restoreEventCursor(int latest) async {
    final key = _scope?.key('space-events', 'cursor');
    final store = disk;
    if (key == null || store == null || !_current) return null;
    final bytes = await store.read(key);
    final cursor = bytes == null
        ? null
        : int.tryParse(String.fromCharCodes(bytes));
    if (cursor != null && cursor >= 0 && cursor <= latest) return cursor;
    await _clearDiskImages();
    await saveEventCursor(latest);
    return null;
  }

  Future<void> saveEventCursor(int cursor) async {
    final key = _scope?.key('space-events', 'cursor');
    if (key != null && _current) {
      await disk?.write(key, Uint8List.fromList(cursor.toString().codeUnits));
    }
  }

  void clear() {
    _state.epoch++;
    _state.cache.clear();
    _state.inflight.clear();
    _notifyLoaders();
  }

  void _notifyChanged() => notifyListeners();

  void _notifyLoaders() {
    _state.loaders.removeWhere((ref) => ref.target == null);
    for (final ref in _state.loaders.toList()) {
      ref.target?._notifyChanged();
    }
  }

  @override
  void dispose() {
    _state.loaders.remove(_listener);
    super.dispose();
  }
}

class _SpaceImageState {
  int epoch = 0;
  final cache = <String, Uint8List>{};
  final inflight = <String, Future<Uint8List>>{};
  final invalidated = <String>{};
  final invalidatedPosts = <String>{};
  final revokedPosts = <String>{};
  final postInvalidations = <String, Future<void>>{};
  final postImages = <String, Set<String>>{};
  final loaders = <WeakReference<SpaceImageLoader>>{};
  bool _observesIdentity = false;

  void observeIdentity(AuthSession session, AuthIdentity? identity) {
    if (_observesIdentity) return;
    _observesIdentity = true;
    final state = WeakReference(this);
    void changed() {
      if (session.isCurrent(identity)) return;
      session.removeIdentityListener(changed);
      final current = state.target;
      if (current == null) return;
      current.epoch++;
      current.cache.clear();
      current.inflight.clear();
      for (final ref in current.loaders.toList()) {
        ref.target?._notifyChanged();
      }
    }

    session.addIdentityListener(changed);
  }
}

/// Save hook for the viewer. Production uses the same gallery/file paths as
/// chat media; tests inject a recorder so no platform dialog is opened.
typedef SpaceImageSaver = Future<String?> Function(
  SpaceImage image,
  Uint8List bytes,
);

Future<String?> defaultSpaceImageSaver(
  SpaceImage image,
  Uint8List bytes,
) async {
  final String filename = image.filename.isEmpty
      ? 'space-image'
      : image.filename;
  final Directory directory = await getTemporaryDirectory();
  final String path = '${directory.path}${Platform.pathSeparator}$filename';
  final File file = File(path);
  await file.writeAsBytes(bytes, flush: true);
  try {
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      final GallerySaveOutcome outcome = await const PlatformGallerySaver()
          .save(
            path: path,
            filename: filename,
            mimeType: image.mimeType,
            isVideo: false,
          );
      return outcome.location;
    }
    final String? destination = await MediaActions.pickSaveLocation(filename);
    if (destination == null) {
      return null;
    }
    await File(destination).writeAsBytes(bytes, flush: true);
    return destination;
  } finally {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Best effort: a surviving temp file is not a user-visible artifact.
    }
  }
}

/// Adapts [SpaceImageLoader] to the shared photo contract.
///
/// The loader signals when a viewer must discard bytes it already displayed.
class SpacePhotoSource implements PhotoSource {
  SpacePhotoSource({required this.image, required this.loader})
    : _epoch = loader.epoch;

  final SpaceImage image;
  final SpaceImageLoader loader;
  final int _epoch;

  @override
  int? get byteSize => image.byteSize;

  /// Space images are never "just sent by this account"; there is no local copy
  /// to hand over.
  @override
  Uint8List? get heldOriginal => null;

  @override
  Listenable? get changes => loader;

  @override
  bool get invalidated =>
      !loader._current ||
      loader.epoch != _epoch ||
      loader.imageInvalidated(image.imageId);

  @override
  Future<Uint8List?> readCachedOriginal() async {
    if (invalidated) return null;
    final bytes = await loader.peek(image.imageId, variant: 'original');
    return invalidated ? null : bytes;
  }

  @override
  Future<PhotoPreview> loadPreview() async {
    // Same DEA-471 rule as chat: only a large image gets a bounded derivative
    // first, everything else is shown at full quality immediately.
    final bool derivative = mediaNeedsExplicitOriginal(image.byteSize);
    final Uint8List bytes = await loader.load(
      image.imageId,
      variant: derivative ? 'thumb' : 'original',
    );
    return PhotoPreview(bytes: bytes, isDerivative: derivative);
  }

  @override
  Future<Uint8List> loadOriginal({PhotoProgress? onProgress}) =>
      loader.load(image.imageId, variant: 'original');
}

/// Space can open the viewer from three reading surfaces. Fade through the
/// current route because paging, zooming and resizing can change the target
/// geometry while the viewer is open.
Future<void> openSpaceImageViewer(
  BuildContext context, {
  required List<SpaceImage> images,
  required int initialIndex,
  required SpaceImageLoader loader,
  required SpaceDownloadLog downloadLog,
}) {
  return Navigator.of(context).push<void>(
    _SpaceImageRoute(
      reduced: AppMotion.isReduced(context),
      pageBuilder: (_, _, _) => SpaceImageViewer(
        images: images,
        initialIndex: initialIndex,
        loader: loader,
        downloadLog: downloadLog,
      ),
    ),
  );
}

class _SpaceImageRoute extends PageRouteBuilder<void> {
  _SpaceImageRoute({required bool reduced, required super.pageBuilder})
    : super(
        transitionDuration: reduced ? AppMotion.instant : AppMotion.sharedMedia,
        reverseTransitionDuration: reduced
            ? AppMotion.instant
            : AppMotion.sharedMediaExit,
      );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final bool reduced = AppMotion.isReduced(context);
    final AnimationController routeController = controller!;
    routeController.duration = reduced
        ? AppMotion.instant
        : AppMotion.sharedMedia;
    routeController.reverseDuration = reduced
        ? AppMotion.instant
        : AppMotion.sharedMediaExit;
    if (reduced && routeController.isAnimating) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted &&
            AppMotion.isReduced(context) &&
            routeController.isAnimating) {
          routeController.value =
              routeController.status == AnimationStatus.reverse ? 0 : 1;
        }
      });
    }
    // Keep the current opacity until the controller settles in either direction.
    return FadeTransition(
      opacity: animation.drive(CurveTween(curve: AppMotion.standard)),
      child: child,
    );
  }
}

/// Full-screen viewer for the current post's ordered images only.
///
/// Paging, pinch zoom, the preview→original switch and the on-disk cache all
/// come from `ui/media`; this file owns only what is Space-specific: the
/// ordered sequence of one post, the save flow with its download log, and the
/// status line. Switching posts is impossible by design, so an image sequence
/// never blends with a reference or a neighbour.
class SpaceImageViewer extends StatefulWidget {
  const SpaceImageViewer({
    super.key,
    required this.images,
    required this.initialIndex,
    required this.loader,
    this.saver,
    this.downloadLog,
  });

  final List<SpaceImage> images;
  final int initialIndex;
  final SpaceImageLoader loader;
  final SpaceImageSaver? saver;

  /// Remembers earlier downloads so re-saving the same picture asks first.
  final SpaceDownloadLog? downloadLog;

  static const PhotoViewerKeys keys = PhotoViewerKeys('space-viewer');

  static const Key pagesKey = Key('space-viewer-pages');
  static const Key closeKey = Key('space-viewer-close');
  static const Key saveKey = Key('space-viewer-save');
  static const Key previousKey = Key('space-viewer-previous');
  static const Key nextKey = Key('space-viewer-next');
  static const Key indexKey = Key('space-viewer-index');
  static const Key statusKey = Key('space-viewer-status');

  @override
  State<SpaceImageViewer> createState() => _SpaceImageViewerState();
}

class _SpaceImageViewerState extends State<SpaceImageViewer> {
  late final PageController _controller;
  late int _index;
  bool _saving = false;
  String? _notice;
  final PhotoPageRegistry _pages = PhotoPageRegistry();

  @override
  void initState() {
    super.initState();
    _index = widget.images.isEmpty
        ? 0
        : widget.initialIndex.clamp(0, widget.images.length - 1);
    _controller = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _pages.dispose();
    _controller.dispose();
    super.dispose();
  }

  SpaceImage get _current => widget.images[_index];

  /// One controller per image, created on first sight so paging back and forth
  /// does not refetch. Starting the load is the registry's job.
  PhotoPageController _pageFor(int index) {
    final SpaceImage image = widget.images[index];
    return _pages.of(
      image.imageId,
      () => SpacePhotoSource(image: image, loader: widget.loader),
    );
  }

  /// Asks before saving a picture that was downloaded once before.
  ///
  /// On mobile the earlier location is a gallery handle, not a path we can stat,
  /// so the prompt says "saved once" rather than claiming the file is still
  /// there — the user may have deleted it.
  Future<bool> _confirmRedownload(SpaceDownloadRecord earlier) async {
    final bool mobile = !kIsWeb && (Platform.isAndroid || Platform.isIOS);
    final String when = _formatSavedAt(earlier.savedAt);
    final bool? answer = await showAppDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('这张图保存过'),
        content: Text(
          mobile
              ? '你在 $when 保存过一次。相册里可能还在，也可能已经删了——系统查不到。还要再存一份吗？'
              : '你在 $when 保存过一次。还要再存一份吗？',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('仍然保存'),
          ),
        ],
      ),
    );
    return answer ?? false;
  }

  String _formatSavedAt(DateTime at) {
    final DateTime local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  Future<void> _save() async {
    if (_saving) {
      return;
    }
    final SpaceImage image = _current;
    final SpaceDownloadLog? log = widget.downloadLog;
    if (log != null) {
      await log.load();
      final SpaceDownloadRecord? earlier = log.find(image.imageId);
      if (earlier != null && mounted) {
        final bool again = await _confirmRedownload(earlier);
        if (!again) {
          return;
        }
      }
    }
    setState(() {
      _saving = true;
      _notice = null;
    });
    try {
      final Uint8List bytes = await widget.loader.load(
        image.imageId,
        variant: 'original',
      );
      final String? location = await (widget.saver ?? defaultSpaceImageSaver)(
        image,
        bytes,
      );
      if (location != null && log != null) {
        // Bookkeeping only; a failure here must not report a bad save.
        await log.record(image.imageId, location: location);
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _notice = location == null ? '已取消保存' : '已保存：$location';
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() => _notice = '保存失败，请稍后重试');
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  Widget _topBar() {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xs,
      ),
      child: Row(
        children: <Widget>[
          IconButton(
            key: SpaceImageViewer.closeKey,
            onPressed: () => Navigator.of(context).maybePop(),
            color: Colors.white,
            icon: const Icon(Icons.close_rounded),
            tooltip: '关闭',
          ),
          const Spacer(),
          Text(
            '${_index + 1} / ${widget.images.length}',
            key: SpaceImageViewer.indexKey,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(color: Colors.white),
          ),
          const Spacer(),
          IconButton(
            key: SpaceImageViewer.saveKey,
            onPressed: _saving ? null : _save,
            color: Colors.white,
            icon: _saving
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: AppBusyIndicator(color: Colors.white),
                  )
                : const Icon(Icons.download_rounded),
            tooltip: '保存原图',
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.images.isEmpty) {
      return const Scaffold(backgroundColor: Colors.black);
    }
    final PhotoPageController current = _pageFor(_index);
    final Widget pager = PhotoPager(
      controller: _controller,
      initialIndex: _index,
      itemCount: widget.images.length,
      keys: SpaceImageViewer.keys,
      onPageChanged: (int value) => setState(() => _index = value),
      onDismiss: () => Navigator.of(context).maybePop(),
      itemBuilder:
          (BuildContext context, int index, PhotoPagerHandlers handlers) {
            final String imageId = widget.images[index].imageId;
            final PhotoPageController page = _pageFor(index);
            final Widget photo = PhotoPage(
              key: ValueKey<String>(imageId),
              controller: page,
              onZoomChanged: handlers.onZoom,
              onPanDelta: handlers.onPanDelta,
              onPanEnd: handlers.onPanEnd,
              retryKey: SpaceImageViewer.keys.previewRetry,
              failureLabel: '原图加载失败',
            );
            return ListenableBuilder(
              listenable: page,
              child: photo,
              builder: (context, child) {
                final Uint8List? thumbnail = widget.loader.cached(imageId);
                if (thumbnail == null ||
                    page.source.invalidated ||
                    page.phase != PhotoPhase.loadingPreview) {
                  return child!;
                }
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    child!,
                    IgnorePointer(
                      child: ColoredBox(
                        color: Colors.black,
                        child: Image.memory(thumbnail, fit: BoxFit.contain),
                      ),
                    ),
                  ],
                );
              },
            );
          },
    );
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            _topBar(),
            Expanded(
              child: AnimatedBuilder(
                animation: current,
                child: pager,
                builder: (BuildContext context, Widget? child) {
                  return Stack(
                    alignment: Alignment.center,
                    children: <Widget>[
                      child!,
                      if (current.offersOriginal)
                        Positioned(
                          left: AppSpacing.md,
                          bottom: AppSpacing.lg,
                          child: SafeArea(
                            right: false,
                            top: false,
                            child: OutlinedButton.icon(
                              key: SpaceImageViewer.keys.original,
                              onPressed: current.isDownloading
                                  ? null
                                  : () => unawaited(current.loadOriginal()),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.white,
                                backgroundColor: AppColors.mediaControlScrim,
                                side: const BorderSide(color: Colors.white24),
                                minimumSize: const Size(0, 44),
                              ),
                              icon: current.isDownloading
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: AppBusyIndicator(
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(Icons.hd_outlined, size: 18),
                              label: Text(current.originalLabel),
                            ),
                          ),
                        ),
                      if (current.isDownloading)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: LinearProgressIndicator(
                            key: SpaceImageViewer.keys.originalProgress,
                            value: current.progress,
                            minHeight: 3,
                            backgroundColor: Colors.white12,
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: AppSpacing.xxl),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
                child: Center(
                  heightFactor: 1,
                  child: Text(
                    _notice ?? '',
                    key: SpaceImageViewer.statusKey,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: Colors.white70),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
