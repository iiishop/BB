part of 'space_gateway.dart';

/// Locked square cards have no body or interaction data in the server DTO.
class SpaceLockedFeedPost extends SpacePost {
  const SpaceLockedFeedPost({
    required super.postId,
    required super.author,
    required super.createdAt,
    required this.canFollow,
  }) : super(
         visibility: 'followers',
         version: 1,
         authorFollowing: false,
         text: '',
         images: const [],
         reference: null,
         liked: false,
         read: true,
         likeCount: 0,
         commentCount: 0,
         rootCount: 0,
         repostCount: 0,
         viewCount: 0,
         canDelete: false,
         canListVisitors: false,
         previewComments: const [],
         remainingRoots: 0,
       );

  final bool canFollow;
}

String spaceFederatedKey(String instance, String id) => '${instance}_$id';

Map<String, dynamic>? _spaceRef(String key, String field) {
  if (key.length < 66 ||
      key[64] != '_' ||
      !federationInstancePattern.hasMatch(key.substring(0, 64))) {
    return null;
  }
  final id = key.substring(65);
  if (!isValidMessageId(id)) return null;
  return {'instance_id': key.substring(0, 64), field: id};
}

String _spaceKey(Map<String, dynamic> reference, String field) =>
    spaceFederatedKey(
      reference['instance_id'] as String,
      reference[field] as String,
    );

Map<String, dynamic> _spaceObject(Object? value) =>
    value as Map<String, dynamic>;

extension _SpaceFederation on SpaceServiceGateway {
  Future<String?> _homeInstance() async => (await _homeReference())?.instanceId;

  Future<FederationRef?> _homeReference() async {
    final captured = service.session.identity;
    if (captured == null) throw unauthenticated;
    if (!captured.sameAs(_federationLogin)) {
      _federationHome = null;
      _federationLogin = captured;
      _federationFirstPage.clear();
    }
    final api = service.chat.api;
    final read = _federationHome ??= () async {
      if (!api.application ||
          !await api.supportsSpaceFederation(captured.token)) {
        return null;
      }
      return api.directorySelf(
        token: captured.token,
        account: captured.account,
      );
    }();
    try {
      final home = await read;
      if (!service.session.isCurrent(captured)) throw staleIdentity;
      return home;
    } catch (_) {
      if (identical(_federationHome, read)) _federationHome = null;
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _federation(
    String action,
    Map<String, dynamic> payload,
  ) => service.call('federation/$action', payload);

  Future<SpacePagePost> _mixedFeed(
    String home, {
    required String? cursor,
    required int limit,
    required String scope,
    String? author,
    DateTime? before,
  }) async {
    final captured = service.session.identity;
    final rows = <SpacePost>[];
    final firstSquare = cursor == null && scope == 'all' && author == null;
    var next = cursor;
    do {
      final previous = next;
      final page = await _federation('list_posts', {
        'cursor': ?next,
        'limit': limit - rows.length,
      });
      final cards = (page['items'] as List).cast<Map<String, dynamic>>();
      final filtered = cards.where((card) {
        if (scope == 'following' && card['following'] != true) return false;
        if (author != null) {
          final ref = _spaceObject(_spaceObject(card['author'])['user']);
          if (_spaceKey(ref, 'user_id') != author) return false;
        }
        return before == null ||
            DateTime.parse(card['published_at'] as String).isBefore(before);
      });
      rows.addAll(
        await Future.wait(filtered.map((card) => _displayCard(home, card))),
      );
      next = page['next_cursor'] as String?;
      if (next != null && next == previous) throw upstreamMalformed;
      if (firstSquare && page['partial'] == true) {
        final present = rows.map((post) => post.postId).toSet();
        final missing = _federationFirstPage.values.where(
          (post) =>
              !present.contains(post.postId) && post is! SpaceLockedFeedPost,
        );
        final retained = await Future.wait(
          missing.map((post) async {
            try {
              return await getPost(post.postId);
            } on AuthFailure catch (failure) {
              if (failure.status == 404 || failure.status == 403) return null;
              if (isSpaceOffline(failure)) return post;
              rethrow;
            }
          }),
        );
        rows.addAll(retained.whereType<SpacePost>());
        rows.sort((left, right) => right.createdAt.compareTo(left.createdAt));
      }
    } while (next != null && rows.length < limit);
    if (!service.session.isCurrent(captured)) throw staleIdentity;
    if (firstSquare) {
      _federationFirstPage
        ..clear()
        ..addEntries(
          rows
              .where((post) => _spaceRef(post.postId, 'post_id') != null)
              .map((post) => MapEntry(post.postId, post)),
        );
    }
    return SpacePagePost(items: rows, nextCursor: next, hasMore: next != null);
  }

  Future<SpacePost> _displayCard(
    String? home,
    Map<String, dynamic> card, {
    SpacePost? existing,
  }) async {
    final post = _spaceObject(card['post']);
    final key = _spaceKey(post, 'post_id');
    final date = card['published_at'] as String;
    final author = _federationAuthor(_spaceObject(card['author']));
    if (card['access'] == 'followers_only') {
      return SpaceLockedFeedPost(
        postId: key,
        author: author,
        createdAt: date,
        canFollow: card['can_follow'] as bool,
      );
    }
    final rawReference = card['reference'] as Map<String, dynamic>?;
    final preview = card['reference_preview'] as Map<String, dynamic>?;
    final local = post['instance_id'] == home;
    final native =
        existing ??
        (local
            ? await service.getPost(postId: post['post_id'] as String)
            : null);
    if (native != null &&
        (rawReference == null || rawReference['instance_id'] == home)) {
      return native;
    }
    final reference = rawReference == null || preview == null
        ? null
        : SpaceReference(
            postId: rawReference['instance_id'] == home
                ? rawReference['post_id'] as String
                : _spaceKey(rawReference, 'post_id'),
            deleted: preview['access'] == 'unavailable',
            visibilityRestricted: preview['access'] == 'restricted',
            author: null,
            text: preview['access'] == 'readable'
                ? preview['text'] as String?
                : null,
            image:
                preview['access'] == 'readable' &&
                    (preview['images'] as List).isNotEmpty
                ? _federationImage(
                    _spaceKey(rawReference, 'post_id'),
                    _spaceObject((preview['images'] as List).first),
                  )
                : null,
          );
    return SpacePost(
      postId: native?.postId ?? key,
      visibility: card['visibility'] as String,
      version: card['version'] as int,
      author: native?.author ?? author,
      authorFollowing: card['following'] as bool,
      createdAt: date,
      text: card['text'] as String,
      images:
          native?.images ??
          (card['images'] as List)
              .map((image) => _federationImage(key, _spaceObject(image)))
              .toList(growable: false),
      reference: reference,
      liked: card['liked'] as bool,
      read: native?.read ?? true,
      likeCount: card['like_count'] as int,
      commentCount: native?.commentCount ?? 0,
      rootCount: native?.rootCount ?? 0,
      repostCount: native?.repostCount ?? 0,
      viewCount: native?.viewCount ?? 0,
      canDelete: native?.canDelete ?? false,
      canListVisitors: native?.canListVisitors ?? false,
      previewComments: native?.previewComments ?? const [],
      remainingRoots: native?.remainingRoots ?? 0,
    );
  }

  SpaceAuthor _federationAuthor(Map<String, dynamic> author) {
    final ref = FederationRef.fromJson(author['user']);
    return SpaceAuthor(
      account: spaceFederatedKey(ref.instanceId, ref.id),
      username: author['username'] as String,
      avatarUrl: '',
      userRef: ref,
    );
  }

  SpaceImage _federationImage(String postKey, Map<String, dynamic> image) =>
      SpaceImage(
        imageId: "$postKey~${image['image_id']}",
        filename: image['filename'] as String,
        mimeType: image['mime_type'] as String,
        byteSize: image['byte_size'] as int,
        originalUrl: '',
        thumbnailUrl: '',
      );

  SpaceComment _federationComment(String postId, Map<String, dynamic> row) {
    final comment = _spaceObject(row['comment']);
    return SpaceComment(
      commentId: comment['comment_id'] as String,
      postId: postId,
      rootId: row['root_id'] as String,
      replyToId: row['reply_to'] as String?,
      replyToAuthor: row['reply_to_author'] == null
          ? null
          : _federationAuthor(_spaceObject(row['reply_to_author'])),
      author: _federationAuthor(_spaceObject(row['author'])),
      createdAt: row['created_at'] as String,
      text: row['text'] as String?,
      deleted: row['text'] == null,
      canDelete: false,
    );
  }
}
