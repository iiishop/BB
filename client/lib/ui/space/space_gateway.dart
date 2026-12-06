import 'dart:convert';

import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/profile_models.dart';
import '../../services/auth_session.dart';
import '../../services/chat_service.dart' show newOperationId;
import '../../services/client_identity.dart' show staleIdentity;
import '../../services/media_disk_cache.dart';
import '../../services/profile_service.dart';
import '../../services/space_api_client.dart' show spaceFailure;
import '../../services/space_service.dart';

part 'space_federation_gateway.dart';

/// UI-facing port for the one shared Space contract.
///
/// The only production implementation is [SpaceServiceGateway], which delegates
/// to Forge's generated `SpaceService` methods. Tests implement this port with
/// contract-shaped responses validated by `validateSpace`; the UI never speaks
/// HTTP or invents a second wire protocol.
abstract interface class SpaceGateway {
  /// `baseUri|account`, used to isolate local buffers and image caches.
  String get scopeKey;
  String get account;
  Uri? get serverUri;

  Future<SpaceOverview> overview();

  Future<SpacePagePost> listPosts({
    String? cursor,
    int limit = 20,
    bool unreadOnly = false,
    String? author,
    String scope = 'all',
  });

  /// DEA-485: one author's timeline. `month` is a `YYYY-MM` upper bound in the
  /// explicit display offset; older months stay reachable through the cursor.
  Future<SpacePagePost> listProfilePosts({
    required String targetAccount,
    required int timezoneOffsetMinutes,
    String? month,
    String? cursor,
    int limit = 20,
  });

  /// Visible (non-empty) months for one author under the same display offset.
  Future<SpaceProfileMonthDirectory> listProfileMonths({
    required String targetAccount,
    required int timezoneOffsetMinutes,
  });

  Future<SpaceFollowState> getFollow(String targetAccount);

  /// Desired-state write; returns the authoritative relationship. No operation
  /// ID by contract: duplicates are no-ops and a lost reply is reconciled with
  /// [getFollow].
  Future<SpaceFollowState> setFollow(
    String targetAccount, {
    required bool following,
  });

  Future<SpacePost> getPost(String postId, {String? visitId});

  Future<SpacePageComment> listComments(
    String postId, {
    String? rootId,
    String? cursor,
    int limit = 20,
  });

  Future<SpaceCommentContext> commentContext(
    String commentId, {
    int radius = 3,
  });

  Future<SpacePageAuthor> listLikes(String postId, {String? cursor});

  Future<SpaceImageContent> image(String imageId, {String variant = 'thumb'});

  Future<SpacePageNotification> listNotifications({
    String? cursor,
    int limit = 20,
    bool unreadOnly = false,
  });

  Future<SpacePageDraft> listDrafts({String? cursor, int limit = 20});

  Future<SpaceViewSummary> viewSummary(String postId);

  Future<SpacePageVisitor> listVisitors(String postId, {String? cursor});

  Future<SpaceEventPage> readEvents({int afterEventId = 0, int limit = 100});

  Future<SpaceOperation> markRead(
    List<String> postIds, {
    required String operationId,
  });

  Future<SpaceOperation> ackNotifications(
    List<SpaceAckVersion> items, {
    required String operationId,
  });

  Future<SpaceOperation> createDraft({
    required String operationId,
    String text = '',
    String? referenceId,
  });

  Future<SpaceDraft> getDraft(String draftId);

  Future<SpaceOperation> updateDraft({
    required String draftId,
    required String operationId,
    required int expectedVersion,
    required String text,
    String? referenceId,
    String? visibility,
    required List<String> imageIds,
  });

  Future<SpaceOperation> addImage({
    required String draftId,
    required String operationId,
    required int expectedVersion,
    required String filename,
    required List<int> bytes,
  });

  Future<SpaceOperation> publishDraft({
    required String draftId,
    required String operationId,
    required int expectedVersion,
  });

  Future<SpaceOperation> deleteDraft({
    required String draftId,
    required String operationId,
    required int expectedVersion,
  });

  Future<SpaceOperation> deletePost(
    String postId, {
    required String operationId,
  });

  Future<SpaceOperation> updatePostVisibility(
    SpacePost post,
    String visibility, {
    required String operationId,
  });

  Future<SpaceOperation> setLike(
    String postId, {
    required bool liked,
    required String operationId,
  });

  Future<SpaceOperation> createComment(
    String postId, {
    required String text,
    required String operationId,
    String? replyToId,
  });

  Future<SpaceOperation> deleteComment(
    String commentId, {
    required String operationId,
  });
}

/// Production adapter over the single shared Space client.
class SpaceServiceGateway implements SpaceGateway {
  SpaceServiceGateway(this.service, {this.mediaDisk});

  final SpaceService service;
  final MediaDiskCache? mediaDisk;
  AuthIdentity? _federationLogin;
  Future<FederationRef?>? _federationHome;
  final _federationFirstPage = <String, SpacePost>{};

  void discardFederatedPost(String postId) =>
      _federationFirstPage.remove(postId);

  bool isFederatedPost(String id) => _spaceRef(id, 'post_id') != null;

  Future<String> publishFederatedRepost({
    required String original,
    required String text,
    required String visibility,
    required String operationId,
  }) async {
    final post = _spaceRef(original, 'post_id');
    if (post == null) throw spaceFailure(422, 'validation_error');
    final receipt = await _federation('repost', {
      'original': post,
      'text': text,
      'visibility': visibility,
      'operation_id': operationId,
    });
    return _spaceObject(receipt['post'])['post_id'] as String;
  }

  Future<({Profile profile, String userId, AuthIdentity identity})?>
  readFederatedAuthor(String authorKey, ProfileService profile) async {
    final author = _spaceRef(authorKey, 'user_id');
    if (author == null) return null;
    final identity = service.session.identity;
    if (identity == null) throw unauthenticated;
    return _readFederatedAuthor(
      FederationRef.fromJson(author),
      profile,
      identity,
    );
  }

  Future<({Profile profile, String userId, AuthIdentity identity})>
  _readFederatedAuthor(
    FederationRef ref,
    ProfileService profile,
    AuthIdentity identity,
  ) async {
    if (!service.session.isCurrent(identity)) throw staleIdentity;
    final address = await service.chat.api.resolveDirectoryRef(
      token: identity.token,
      target: ref,
    );
    final userId = address.userId!;
    final result = await profile.loadProjectedProfile(userId, identity);
    service.chat.rememberDirectoryNumber(identity, ref, result.account);
    return (profile: result, userId: userId, identity: identity);
  }

  Future<({String number, FederationRef reference})?> directoryAuthor(
    SpaceAuthor author,
    ProfileService profile,
  ) async {
    final authorKey = author.account;
    final embedded = _spaceRef(authorKey, 'user_id');
    final ref =
        author.userRef ??
        (embedded == null ? null : FederationRef.fromJson(embedded));
    if (ref != null) {
      final identity = service.session.identity;
      if (identity == null) throw unauthenticated;
      final chat = service.chat;
      if (chat.knownDirectoryNumber(ref) case final number?) {
        return (number: number, reference: ref);
      }
      try {
        // The directory cannot open a conversation with the signed-in author.
        final home = await _homeReference();
        if (!service.session.isCurrent(identity)) throw staleIdentity;
        if (ref == home) {
          chat.rememberDirectoryNumber(identity, ref, identity.account);
          return (number: identity.account, reference: ref);
        }
        final target = await _readFederatedAuthor(ref, profile, identity);
        return (number: target.profile.account, reference: ref);
      } on AuthFailure catch (failure) {
        if (!isSpaceOffline(failure) || !service.session.isCurrent(identity)) {
          rethrow;
        }
        // A collision with the viewer can be found in the home server's exact
        // lookup even if this client has never loaded the remote author.
        if (chat.knownDirectoryNumber(ref) case final number?) {
          return (number: number, reference: ref);
        }
        await chat.directorySources(identity.account, ConversationType.direct);
        final number =
            chat.knownDirectoryNumber(ref) ??
            await chat.directoryNumberFromContacts(identity, ref);
        return number == null ? null : (number: number, reference: ref);
      }
    }
    // Legacy Space uses this shape for a remote author without an identity.
    if (authorKey == '10000000' && author.avatarUrl.isEmpty) return null;
    final home = await _homeInstance();
    if (home == null || !isValidAccount(authorKey)) return null;
    final result = await service.chat.directorySources(
      authorKey,
      ConversationType.direct,
    );
    for (final ref in result.labels.keys) {
      if (ref.instanceId == home) return (number: authorKey, reference: ref);
    }
    return null;
  }

  @override
  String get account =>
      service.session.user?.account ?? service.session.identity?.account ?? '';

  @override
  Uri get serverUri => service.api.baseUri;

  @override
  String get scopeKey => '${service.api.baseUri}|$account';

  @override
  Future<SpaceOverview> overview() => service.overview();

  @override
  Future<SpacePagePost> listPosts({
    String? cursor,
    int limit = 20,
    bool unreadOnly = false,
    String? author,
    String scope = 'all',
  }) async {
    final home = author == null && !unreadOnly ? await _homeInstance() : null;
    return home == null
        ? service.listPosts(
            cursor: cursor,
            limit: limit,
            unreadOnly: unreadOnly,
            author: author,
            scope: scope,
          )
        : _mixedFeed(home, cursor: cursor, limit: limit, scope: scope);
  }

  @override
  Future<SpacePagePost> listProfilePosts({
    required String targetAccount,
    required int timezoneOffsetMinutes,
    String? month,
    String? cursor,
    int limit = 20,
  }) async {
    if (_spaceRef(targetAccount, 'user_id') != null) {
      final home = await _homeInstance();
      if (home == null) throw spaceFailure(404, 'not_found');
      final current = month == null ? null : DateTime.parse('$month-01');
      final before = current == null
          ? null
          : DateTime.utc(
              current.year,
              current.month + 1,
            ).subtract(Duration(minutes: timezoneOffsetMinutes));
      return _mixedFeed(
        home,
        cursor: cursor,
        limit: limit,
        scope: 'all',
        author: targetAccount,
        before: before,
      );
    }
    return service.listProfilePosts(
      targetAccount: targetAccount,
      timezoneOffsetMinutes: timezoneOffsetMinutes,
      month: month,
      cursor: cursor,
      limit: limit,
    );
  }

  @override
  Future<SpaceProfileMonthDirectory> listProfileMonths({
    required String targetAccount,
    required int timezoneOffsetMinutes,
  }) => _spaceRef(targetAccount, 'user_id') != null
      ? Future.value(const SpaceProfileMonthDirectory(items: []))
      : service.listProfileMonths(
          targetAccount: targetAccount,
          timezoneOffsetMinutes: timezoneOffsetMinutes,
        );

  @override
  Future<SpaceFollowState> getFollow(String targetAccount) async {
    final author = _spaceRef(targetAccount, 'user_id');
    if (author == null) return service.getFollow(targetAccount: targetAccount);
    final result = await _federation('get_follow', {'author': author});
    return SpaceFollowState(
      targetAccount: targetAccount,
      following: result['following'] as bool,
    );
  }

  @override
  Future<SpaceFollowState> setFollow(
    String targetAccount, {
    required bool following,
  }) async {
    final author = _spaceRef(targetAccount, 'user_id');
    if (author == null) {
      return service.setFollow(
        targetAccount: targetAccount,
        following: following,
      );
    }
    final result = await _federation('set_follow', {
      'author': author,
      'following': following,
      'operation_id': newOperationId('follow'),
    });
    return SpaceFollowState(
      targetAccount: targetAccount,
      following: result['following'] as bool,
    );
  }

  @override
  Future<SpacePost> getPost(String postId, {String? visitId}) async {
    final post = _spaceRef(postId, 'post_id');
    if (post == null) {
      final native = await service.getPost(postId: postId, visitId: visitId);
      if (native.reference != null) return native;
      final home = await _homeInstance();
      if (home == null) return native;
      final result = await _federation('get_post', {
        'post': {'instance_id': home, 'post_id': postId},
      });
      final card =
          (result['items'] as List).singleOrNull as Map<String, dynamic>?;
      if (card?['reference'] == null) return native;
      return _displayCard(home, card!, existing: native);
    }
    final result = await _federation('get_post', {'post': post});
    final row = (result['items'] as List).singleOrNull;
    if (row == null) throw spaceFailure(404, 'not_found');
    return _displayCard(null, _spaceObject(row));
  }

  @override
  Future<SpacePageComment> listComments(
    String postId, {
    String? rootId,
    String? cursor,
    int limit = 20,
  }) async {
    final post = _spaceRef(postId, 'post_id');
    if (post == null) {
      return service.listComments(
        postId: postId,
        rootId: rootId,
        cursor: cursor,
        limit: limit,
      );
    }
    final result = await _federation('list_comments', {
      'post': post,
      'root_id': ?rootId,
      if (cursor != null) 'after': jsonDecode(cursor),
      'limit': limit,
    });
    final next = result['next_cursor'];
    return SpacePageComment(
      items: (result['items'] as List)
          .map((row) => _federationComment(postId, _spaceObject(row)))
          .toList(),
      nextCursor: next == null ? null : jsonEncode(next),
      hasMore: next != null,
    );
  }

  @override
  Future<SpaceCommentContext> commentContext(
    String commentId, {
    int radius = 3,
  }) => service.getCommentContext(commentId: commentId, radius: radius);

  @override
  Future<SpacePageAuthor> listLikes(String postId, {String? cursor}) =>
      service.listLikes(postId: postId, cursor: cursor);

  @override
  Future<SpaceImageContent> image(
    String imageId, {
    String variant = 'thumb',
  }) async {
    final separator = imageId.indexOf('~');
    if (separator < 0) {
      return service.getImage(imageId: imageId, variant: variant);
    }
    final post = _spaceRef(imageId.substring(0, separator), 'post_id');
    if (post == null) throw spaceFailure(404, 'not_found');
    final result = await _federation('get_image', {
      'post': post,
      'image_id': imageId.substring(separator + 1),
      'variant': variant,
    });
    return SpaceImageContent(
      imageId: imageId,
      mimeType: result['mime_type'] as String,
      base64: result['base64'] as String,
    );
  }

  @override
  Future<SpacePageNotification> listNotifications({
    String? cursor,
    int limit = 20,
    bool unreadOnly = false,
  }) => service.listNotifications(
    cursor: cursor,
    limit: limit,
    unreadOnly: unreadOnly,
  );

  @override
  Future<SpacePageDraft> listDrafts({String? cursor, int limit = 20}) =>
      service.listDrafts(cursor: cursor, limit: limit);

  @override
  Future<SpaceViewSummary> viewSummary(String postId) =>
      service.getViewSummary(postId: postId);

  @override
  Future<SpacePageVisitor> listVisitors(String postId, {String? cursor}) =>
      service.listVisitors(postId: postId, cursor: cursor);

  @override
  Future<SpaceEventPage> readEvents({int afterEventId = 0, int limit = 100}) =>
      service.readEvents(afterEventId: afterEventId, limit: limit);

  @override
  Future<SpaceOperation> markRead(
    List<String> postIds, {
    required String operationId,
  }) async {
    final local = postIds
        .where((id) => _spaceRef(id, 'post_id') == null)
        .toList();
    if (local.isNotEmpty) {
      return service.markRead(operationId: operationId, postIds: local);
    }
    return _mutation(operationId, 'mark_read', null);
  }

  @override
  Future<SpaceOperation> ackNotifications(
    List<SpaceAckVersion> items, {
    required String operationId,
  }) => service.ackNotifications(operationId: operationId, items: items);

  @override
  Future<SpaceOperation> createDraft({
    required String operationId,
    String text = '',
    String? referenceId,
  }) => service.createDraft(
    operationId: operationId,
    text: text,
    referenceId: referenceId,
  );

  @override
  Future<SpaceDraft> getDraft(String draftId) =>
      service.getDraft(draftId: draftId);

  @override
  Future<SpaceOperation> updateDraft({
    required String draftId,
    required String operationId,
    required int expectedVersion,
    required String text,
    String? referenceId,
    String? visibility,
    required List<String> imageIds,
  }) => service.updateDraft(
    draftId: draftId,
    operationId: operationId,
    expectedVersion: expectedVersion,
    text: text,
    referenceId: referenceId,
    visibility: visibility,
    imageIds: imageIds,
  );

  @override
  Future<SpaceOperation> addImage({
    required String draftId,
    required String operationId,
    required int expectedVersion,
    required String filename,
    required List<int> bytes,
  }) => service.addImage(
    draftId: draftId,
    operationId: operationId,
    expectedVersion: expectedVersion,
    filename: filename,
    base64: spaceBase64(bytes),
  );

  @override
  Future<SpaceOperation> publishDraft({
    required String draftId,
    required String operationId,
    required int expectedVersion,
  }) => service.publishDraft(
    draftId: draftId,
    operationId: operationId,
    expectedVersion: expectedVersion,
  );

  @override
  Future<SpaceOperation> deleteDraft({
    required String draftId,
    required String operationId,
    required int expectedVersion,
  }) => service.deleteDraft(
    draftId: draftId,
    operationId: operationId,
    expectedVersion: expectedVersion,
  );

  @override
  Future<SpaceOperation> deletePost(
    String postId, {
    required String operationId,
  }) => service.deletePost(postId: postId, operationId: operationId);

  @override
  Future<SpaceOperation> updatePostVisibility(
    SpacePost post,
    String visibility, {
    required String operationId,
  }) => service.updatePostVisibility(
    postId: post.postId,
    expectedVersion: post.version,
    visibility: visibility,
    operationId: operationId,
  );

  @override
  Future<SpaceOperation> setLike(
    String postId, {
    required bool liked,
    required String operationId,
  }) async {
    final post = _spaceRef(postId, 'post_id');
    if (post == null) {
      return service.setLike(
        postId: postId,
        operationId: operationId,
        liked: liked,
      );
    }
    await _federation('set_like', {
      'post': post,
      'operation_id': operationId,
      'liked': liked,
    });
    return _mutation(operationId, 'set_like', postId);
  }

  @override
  Future<SpaceOperation> createComment(
    String postId, {
    required String text,
    required String operationId,
    String? replyToId,
  }) async {
    final post = _spaceRef(postId, 'post_id');
    if (post == null) {
      return service.createComment(
        postId: postId,
        operationId: operationId,
        text: text,
        replyToId: replyToId,
      );
    }
    final comment = await _federation('create_comment', {
      'post': post,
      'operation_id': operationId,
      'text': text,
      'reply_to': ?replyToId,
    });
    return _mutation(
      operationId,
      'create_comment',
      _spaceObject(comment['comment'])['comment_id'] as String,
    );
  }

  SpaceOperation _mutation(
    String operationId,
    String action,
    String? resource,
  ) => SpaceOperation(
    operationId: operationId,
    status: 'succeeded',
    action: action,
    resourceId: resource,
    resourceVersion: null,
  );

  @override
  Future<SpaceOperation> deleteComment(
    String commentId, {
    required String operationId,
  }) => service.deleteComment(commentId: commentId, operationId: operationId);
}

/// The server contract transfers image bytes as base64; `dart:convert` is the
/// only encoder used so UI tests exercise the same bytes as the service.
String spaceBase64(List<int> bytes) => base64Encode(bytes);

/// Connection-level failures that the UI must show as offline rather than as
/// an empty Space or a permission error.
bool isSpaceOffline(Object error) {
  if (error is! AuthFailure) {
    return true;
  }
  return error.status == 502 ||
      error.status == 503 ||
      error.status == 504 ||
      error.code == 'upstream_unavailable' ||
      error.code == 'upstream_timeout' ||
      error.code == 'storage_unavailable';
}

bool isSpaceUnauthorized(Object error) =>
    error is AuthFailure && error.status == 401;

bool isSpaceUnsupported(Object error) =>
    error is AuthFailure &&
    (error.code == 'unsupported_space' ||
        (error.status == 404 && error.code == 'not_found'));

/// User-facing error copy. Service codes stay structured in logs; the person
/// sees an actionable sentence.
String spaceErrorText(Object error) {
  if (error is AuthFailure) {
    switch (error.code) {
      case 'unsupported_space':
        return '当前服务器还不支持 BB 空间，聊天仍可正常使用';
      case 'forbidden':
        return '你没有权限执行这个操作';
      case 'not_found':
        return '内容不存在或已被删除';
      case 'version_conflict':
        return '草稿已在别处更新，请先查看服务器版本';
      case 'idempotency_conflict':
        return '同一次提交的内容不一致，请刷新后重试';
      case 'source_deleted':
        return '来源说说已被删除，无法转发';
      case 'attachments_not_ready':
        return '还有图片没有准备完成，暂时不能发布';
      case 'validation_error':
        return '内容不符合要求，请检查后重试';
      case 'payload_too_large':
        return '文件超过大小上限';
      case 'unsupported_media_type':
        return '只支持 PNG、JPEG、WebP 图片';
      case 'stale_identity':
        return '登录状态已变化，请重新打开空间';
      default:
        break;
    }
  }
  if (isSpaceOffline(error)) {
    return '暂时无法连接服务器，请稍后重试';
  }
  return '操作失败，请稍后重试';
}
