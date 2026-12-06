/// Pure-Dart shared services for groups, directory, notices, and shared
/// conversation messaging/media caching with revocation support.
///
/// Consumed by both the Flutter UI and DEA-503's local control API (`chat_v2`)
/// without modifying `chat_service.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../models/auth_models.dart';
import '../models/chat_models.dart';
import '../models/group_models.dart';
import '../models/mention_models.dart';
import '../models/reply_models.dart';
import 'auth_session.dart';
import 'avatar_cache.dart';
import 'avatar_reads.dart';
import 'avatar_source.dart';
import 'chat_api_client.dart';
import 'chat_ledger.dart';
import 'chat_service.dart';
import 'client_identity.dart';
import 'conversation_access.dart';
import 'group_api_client.dart';
import 'install_safety_gate.dart';
import 'media_source.dart';
import 'profile_api_client.dart';

/// Pure-Dart service for `group.REMOTE` operations, group avatar caching, and
/// general notice actions.
///
/// Group avatars live in their own [AvatarCacheStore] and use `'group-<number>'`
/// keys so a group number identical to a user's 8-digit account can never
/// collide with or overwrite a user's avatar cache.
typedef _NoticeQuery = (NoticeFilter, String?, int);

class GroupService {
  GroupService({
    required this.api,
    required this.session,
    AvatarCacheStore? avatarCache,
    AvatarSourceReader? avatarSources,
    this.access,
  }) : avatarCache = avatarCache ?? AvatarCache(),
       avatarSources = avatarSources ?? DefaultAvatarSourceReader() {
    access?.registerPurger(_onAccessRevoked);
    session.addIdentityListener(_resetNotices);
  }

  final GroupApiClient api;
  final AuthSession session;
  final AvatarCacheStore avatarCache;
  final AvatarSourceReader avatarSources;
  final ConversationAccessController? access;
  final StreamController<GroupProfile> _groupUpdates =
      StreamController<GroupProfile>.broadcast();
  int _profileTicket = 0;
  int _publishEpoch = 0;
  String? _profileAuthGeneration;
  final _publishedProfiles =
      <String, ({int ticket, int epoch, GroupProfile profile})>{};
  final Map<String, int> _latestMutationCommit = <String, int>{};
  final Map<String, String> _knownAvatarVersions = <String, String>{};
  late final _avatarReads = AvatarReads(session, avatarCache);
  final _numberByConversation = <String, String>{};
  static const noticeFeedPageSize = 100;
  static const _noticeSnapshotLifetime = Duration(seconds: 5);
  final _noticeClock = Stopwatch()..start();
  final _noticeRequests = <_NoticeQuery, Future<NoticePage>>{};
  final _noticePages = <_NoticeQuery, ({Duration expires, NoticePage page})>{};
  final _noticeChanges = StreamController<void>.broadcast(sync: true);
  int _noticeRevision = 0;
  int _noticeMutations = 0;
  int? _lastNoticeEvent;
  bool _disposed = false;

  void _resetNotices() {
    _lastNoticeEvent = null;
    _noticeMutations = 0;
    _clearNoticeSnapshots();
  }

  void applyNoticeEvent(ServerEvent event) {
    if (!event.isNoticeEvent ||
        (_lastNoticeEvent != null && event.eventId <= _lastNoticeEvent!)) {
      return;
    }
    _lastNoticeEvent = event.eventId;
    invalidateNotices();
  }

  Stream<void> get noticeChanges => _noticeChanges.stream;

  void _clearNoticeSnapshots() {
    _noticeRevision++;
    _noticeRequests.clear();
    _noticePages.clear();
  }

  void invalidateNotices() {
    _clearNoticeSnapshots();
    if (!_noticeChanges.isClosed) _noticeChanges.add(null);
  }

  Future<T> _mutateNotices<T>(
    AuthIdentity identity,
    Future<T> Function() request,
  ) async {
    // Force later reads to query the server while the mutation is pending.
    // Refresh listeners after the reply, when the final state can be read.
    _noticeMutations++;
    _clearNoticeSnapshots();
    try {
      final result = await request();
      _ensureCurrent(identity);
      return result;
    } finally {
      if (session.isCurrent(identity)) {
        _noticeMutations--;
        invalidateNotices();
      }
    }
  }

  void dispose() {
    _disposed = true;
    session.removeIdentityListener(_resetNotices);
    access?.unregisterPurger(_onAccessRevoked);
    _clearNoticeSnapshots();
    unawaited(_noticeChanges.close());
    unawaited(_groupUpdates.close());
  }

  /// Broadcasts authoritative [GroupProfile] snapshots returned by group
  /// queries and mutations so open chat views stay synchronized.
  Stream<GroupProfile> get groupUpdates => _groupUpdates.stream;

  Future<void> _onAccessRevoked(
    String account,
    String conversationId,
    Set<String> _,
  ) async {
    if (session.identity?.account != account) return;
    final target = api.application
        ? conversationId
        : _numberByConversation[conversationId];
    if (target != null) {
      await _avatarReads.invalidate(_avatarKey(target), withdraw: true);
    }
  }

  GroupProfile _emitGroupUpdate(
    GroupProfile profile, {
    required int ticket,
    bool invalidateAvatar = false,
  }) {
    final String convId = profile.conversation.id;
    _numberByConversation[convId] = profile.groupNumber;
    final latest = _publishedProfiles[convId];
    if (latest != null) {
      final revision = profile.revision;
      final publishedRevision = latest.profile.revision;
      if (publishedRevision != null
          ? revision == null || revision.compareTo(publishedRevision) < 0
          : revision == null && ticket < latest.ticket) {
        return latest.profile;
      }
    }
    _publishedProfiles[convId] = (
      ticket: ticket,
      epoch: ++_publishEpoch,
      profile: profile,
    );
    final String avatarScope = api.application ? convId : profile.groupNumber;
    final String? previousVersion = _knownAvatarVersions[avatarScope];
    _knownAvatarVersions[avatarScope] = profile.avatarVersion;
    if (previousVersion == null
        ? invalidateAvatar
        : previousVersion != profile.avatarVersion) {
      unawaited(
        invalidateGroupAvatar(
          api.application ? profile.conversation.id : profile.groupNumber,
        ),
      );
    }
    if (!_groupUpdates.isClosed) {
      _groupUpdates.add(profile);
    }
    return profile;
  }

  Future<GroupProfile> _finalizeMutation(
    GroupProfile profile, {
    required int startTicket,
    required int startEpoch,
    required AuthIdentity captured,
    bool invalidateAvatar = false,
  }) async {
    _ensureCurrent(captured);
    final String convId = profile.conversation.id;
    final int commitTicket = ++_profileTicket;
    if (profile.revision != null ||
        _publishedProfiles[convId]?.profile.revision != null) {
      return _emitGroupUpdate(
        profile,
        ticket: commitTicket,
        invalidateAvatar: invalidateAvatar,
      );
    }
    final int? priorCommit = _latestMutationCommit[convId];
    final int currentEpoch = _publishedProfiles[convId]?.epoch ?? 0;
    _latestMutationCommit[convId] = commitTicket;
    if ((priorCommit != null && startTicket < priorCommit) ||
        currentEpoch > startEpoch) {
      // Another mutation committed or a fresher profile snapshot was published
      // while this request was in flight; re-query so the UI converges to the
      // authoritative server state regardless of commit order or session writes.
      try {
        return await groupProfile(
          profile.conversation,
          groupNumber: profile.groupNumber,
          captured: captured,
        );
      } on AuthFailure catch (failure) {
        if (failure.status == 401 || failure == staleIdentity) {
          rethrow;
        }
        return profile;
      } catch (_) {
        return profile;
      }
    }
    if (invalidateAvatar) {
      await invalidateGroupAvatar(
        api.application ? profile.conversation.id : profile.groupNumber,
      );
    }
    _ensureCurrent(captured);
    return _emitGroupUpdate(profile, ticket: commitTicket);
  }

  AuthIdentity _requireIdentity(AuthIdentity? captured) {
    final AuthIdentity? current = session.identity;
    if (captured != null && !captured.sameAs(current)) {
      throw staleIdentity;
    }
    if (current == null) {
      throw unauthenticated;
    }
    if (_profileAuthGeneration != current.authGeneration) {
      _profileAuthGeneration = current.authGeneration;
      _publishedProfiles.clear();
      _latestMutationCommit.clear();
    }
    return captured ?? current;
  }

  void _ensureCurrent(AuthIdentity captured) {
    if (!session.isCurrent(captured)) {
      throw staleIdentity;
    }
  }

  Future<GroupProfile> createGroup({
    required String operationId,
    required String name,
    String description = '',
    List<String> invitees = const <String>[],
    MediaSource? avatar,
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(
    () => _createGroup(
      operationId: operationId,
      name: name,
      description: description,
      invitees: invitees,
      avatar: avatar,
      captured: captured,
    ),
  );

  Future<GroupProfile> _createGroup({
    required String operationId,
    required String name,
    required String description,
    required List<String> invitees,
    required MediaSource? avatar,
    required AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!operationIdPattern.hasMatch(operationId)) {
      throw _validation('operation_id', 'operation_id 无效');
    }
    final String normalizedName = _validateGroupName(name);
    final String normalizedDescription = _validateGroupDescription(description);
    if (invitees.length > 100) {
      throw _validation('invitees', '初始邀请对象不能超过 100 人');
    }
    for (final String account in invitees) {
      if (!isValidAccount(account)) {
        throw _validation('invitees', '邀请对象必须是 8 位 BB 号');
      }
    }
    final GroupAvatarBytes? avatarBytes = avatar == null
        ? null
        : await _resolveAvatarBytes(avatar);
    _ensureCurrent(identity);
    final int startTicket = ++_profileTicket;
    final int startEpoch = _publishEpoch;
    final GroupProfile profile = await api.createGroup(
      token: identity.token,
      operationId: operationId,
      name: normalizedName,
      description: normalizedDescription,
      invitees: invitees,
      avatar: avatarBytes,
    );
    _ensureCurrent(identity);
    if (access != null &&
        !access!.isRevoked(identity.account, profile.conversation.id)) {
      access!.grant(
        identity.account,
        profile.conversation.id,
        membershipRevision: 1,
        historyThrough: 0,
      );
    }
    return _finalizeMutation(
      profile,
      startTicket: startTicket,
      startEpoch: startEpoch,
      captured: identity,
    );
  }

  Future<List<GroupProfile>> searchGroups(String groupNumber) async {
    if (!api.application) return <GroupProfile>[await findGroup(groupNumber)];
    final AuthIdentity identity = _requireIdentity(null);
    final List<GroupProfile> results = await api.searchGroups(
      token: identity.token,
      groupNumber: groupNumber,
    );
    _ensureCurrent(identity);
    return results;
  }

  Future<GroupProfile> groupProfile(
    ConversationRef conversation, {
    required String groupNumber,
    AuthIdentity? captured,
  }) async {
    if (!api.application) return findGroup(groupNumber, captured: captured);
    final AuthIdentity identity = _requireIdentity(captured);
    final int ticket = ++_profileTicket;
    final GroupProfile profile = await api.loadGroupProfile(
      token: identity.token,
      conversation: conversation,
    );
    _ensureCurrent(identity);
    if (profile.conversation != conversation) throw upstreamMalformed;
    return _emitGroupUpdate(profile, ticket: ticket);
  }

  Future<GroupProfile> findGroup(
    String groupNumber, {
    AuthIdentity? captured,
  }) => _findGroup(groupNumber, captured: captured, overlapRetriesRemaining: 2);

  Future<GroupProfile> _findGroup(
    String groupNumber, {
    required AuthIdentity? captured,
    required int overlapRetriesRemaining,
    bool suppressDuplicate = false,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!isValidGroupNumber(groupNumber)) {
      throw _validation('group_number', '群号必须是 8 位数字');
    }
    final int requestTicket = ++_profileTicket;
    final int startEpoch = _publishEpoch;
    final GroupProfile profile = await api.findGroup(
      token: identity.token,
      groupNumber: groupNumber,
    );
    _ensureCurrent(identity);
    final String convId = profile.conversation.id;
    final latest = _publishedProfiles[convId];
    // SQL snapshot order, unlike request start order, can establish whether a
    // late response actually observed a newer state. Older servers omit it.
    if (profile.revision != null || latest?.profile.revision != null) {
      return _emitGroupUpdate(profile, ticket: requestTicket);
    }
    if (latest != null) {
      suppressDuplicate = suppressDuplicate || requestTicket < latest.ticket;
      if (suppressDuplicate &&
          jsonEncode(profile.toJson()) == jsonEncode(latest.profile.toJson())) {
        return latest.profile;
      }
    }
    if (latest != null && latest.epoch > startEpoch) {
      // With older servers a conflicting response could have read either side
      // of the publication. Resolve it with a bounded new read in either order.
      if (overlapRetriesRemaining == 0) {
        return latest.profile;
      }
      try {
        return await _findGroup(
          groupNumber,
          captured: identity,
          overlapRetriesRemaining: overlapRetriesRemaining - 1,
          suppressDuplicate: suppressDuplicate,
        );
      } on AuthFailure catch (failure) {
        if (failure == staleIdentity ||
            (failure.status >= 400 && failure.status < 500)) {
          rethrow;
        }
        _ensureCurrent(identity);
        return _publishedProfiles[convId]!.profile;
      }
    }
    return _emitGroupUpdate(profile, ticket: requestTicket);
  }

  /// Resolves a group profile from a [GroupConversationItem] returned by
  /// `GET /chat/conversations`, using its explicit [GroupConversationItem.groupNumber].
  Future<GroupProfile> findGroupForConversationItem(
    GroupConversationItem item, {
    AuthIdentity? captured,
  }) async {
    final GroupProfile profile = await groupProfile(
      item.conversation,
      groupNumber: item.groupNumber,
      captured: captured,
    );
    if (profile.conversation != item.conversation) {
      throw upstreamMalformed;
    }
    return profile;
  }

  Future<GroupProfile> updateGroup({
    required ConversationRef conversation,
    String? name,
    String? description,
    bool? allowMemberInvites,
    MediaSource? avatar,
    bool resetAvatar = false,
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(
    () => _updateGroup(
      conversation: conversation,
      name: name,
      description: description,
      allowMemberInvites: allowMemberInvites,
      avatar: avatar,
      resetAvatar: resetAvatar,
      captured: captured,
    ),
  );

  Future<GroupProfile> _updateGroup({
    required ConversationRef conversation,
    required String? name,
    required String? description,
    required bool? allowMemberInvites,
    required MediaSource? avatar,
    required bool resetAvatar,
    required AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    _requireGroupConversation(conversation);
    if (avatar != null && resetAvatar) {
      throw _validation('avatar', '不能同时上传新头像和恢复默认头像');
    }
    final String? normalizedName = name == null
        ? null
        : _validateGroupName(name);
    final String? normalizedDescription = description == null
        ? null
        : _validateGroupDescription(description);
    final GroupAvatarBytes? avatarBytes = avatar == null
        ? null
        : await _resolveAvatarBytes(avatar);
    _ensureCurrent(identity);
    final int startTicket = ++_profileTicket;
    final int startEpoch = _publishedProfiles[conversation.id]?.epoch ?? 0;
    final GroupProfile profile = await api.updateGroup(
      token: identity.token,
      conversation: conversation,
      name: normalizedName,
      description: normalizedDescription,
      allowMemberInvites: allowMemberInvites,
      avatar: avatarBytes,
      resetAvatar: resetAvatar,
    );
    _ensureCurrent(identity);
    return _finalizeMutation(
      profile,
      startTicket: startTicket,
      startEpoch: startEpoch,
      captured: identity,
      invalidateAvatar: avatarBytes != null || resetAvatar,
    );
  }

  Future<DirectoryPage> listDirectory({
    String afterAccount = '',
    int limit = 50,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (afterAccount.isNotEmpty && !isValidAccount(afterAccount)) {
      throw _validation('after_account', 'after_account 必须是 8 位账号');
    }
    if (limit < 1 || limit > 100) {
      throw _validation('limit', 'limit 必须在 1–100 之间');
    }
    final DirectoryPage page = await api.listDirectory(
      token: identity.token,
      afterAccount: afterAccount,
      limit: limit,
    );
    _ensureCurrent(identity);
    return page;
  }

  Future<GroupMemberPage> listGroupMembers({
    required ConversationRef conversation,
    String afterAccount = '',
    int limit = 50,
    bool includeCounts = false,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    _requireGroupConversation(conversation);
    if (!api.application &&
        afterAccount.isNotEmpty &&
        !isValidAccount(afterAccount)) {
      throw _validation('after_account', 'after_account 必须是 8 位账号');
    }
    if (limit < 1 || limit > 100) {
      throw _validation('limit', 'limit 必须在 1–100 之间');
    }
    try {
      final GroupMemberPage page = await api.listGroupMembers(
        token: identity.token,
        conversation: conversation,
        afterAccount: afterAccount,
        limit: limit,
        includeCounts: includeCounts,
      );
      _ensureCurrent(identity);
      return page;
    } on AuthFailure catch (failure) {
      if (!api.application && session.isCurrent(identity)) {
        await _maybeRevokeOnFailure(identity.account, conversation, failure);
      }
      rethrow;
    }
  }

  Future<GroupRequestsResult> inviteToGroup({
    required ConversationRef conversation,
    required List<String> accounts,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    _requireGroupConversation(conversation);
    if (accounts.isEmpty || accounts.length > 100) {
      throw _validation('accounts', '邀请列表必须包含 1–100 个账号');
    }
    for (final String account in accounts) {
      if (api.application ? account.isEmpty : !isValidAccount(account)) {
        throw _validation('accounts', '账号必须是 8 位 BB 号');
      }
    }
    return _mutateNotices(
      identity,
      () => api.inviteToGroup(
        token: identity.token,
        conversation: conversation,
        accounts: accounts,
      ),
    );
  }

  Future<GroupRequestsResult> applyToGroup({
    required ConversationRef conversation,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    _requireGroupConversation(conversation);
    return _mutateNotices(
      identity,
      () => api.applyToGroup(token: identity.token, conversation: conversation),
    );
  }

  Future<GroupProfile> leaveGroup({
    required ConversationRef conversation,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    _requireGroupConversation(conversation);
    final GroupProfile profile = await api.leaveGroup(
      token: identity.token,
      conversation: conversation,
    );
    _ensureCurrent(identity);
    await access?.revoke(identity.account, conversation.id);
    _ensureCurrent(identity);
    invalidateNotices();
    if (profile.revision != null) {
      return _emitGroupUpdate(profile, ticket: ++_profileTicket);
    }
    return profile;
  }

  Future<GroupProfile> removeGroupMember({
    required ConversationRef conversation,
    required String account,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    _requireGroupConversation(conversation);
    if (api.application ? account.isEmpty : !isValidAccount(account)) {
      throw _validation('account', '账号必须是 8 位 BB 号');
    }
    final int startTicket = ++_profileTicket;
    final int startEpoch = _publishedProfiles[conversation.id]?.epoch ?? 0;
    final GroupProfile profile = await api.removeGroupMember(
      token: identity.token,
      conversation: conversation,
      account: account,
    );
    _ensureCurrent(identity);
    if (!api.application && account == identity.account) {
      await access?.revoke(identity.account, conversation.id);
    }
    return _finalizeMutation(
      profile,
      startTicket: startTicket,
      startEpoch: startEpoch,
      captured: identity,
    );
  }

  Future<GroupProfile> dissolveGroup({
    required ConversationRef conversation,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    _requireGroupConversation(conversation);
    final int startTicket = ++_profileTicket;
    final int startEpoch = _publishedProfiles[conversation.id]?.epoch ?? 0;
    final GroupProfile profile = await api.dissolveGroup(
      token: identity.token,
      conversation: conversation,
    );
    _ensureCurrent(identity);
    await access?.revoke(identity.account, conversation.id);
    return _finalizeMutation(
      profile,
      startTicket: startTicket,
      startEpoch: startEpoch,
      captured: identity,
    );
  }

  Future<NoticePage> listNotices({
    NoticeFilter filter = NoticeFilter.all,
    String? cursor,
    int limit = 50,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (cursor != null && !opaqueIdPattern.hasMatch(cursor)) {
      throw _validation('cursor', 'cursor 无效');
    }
    if (limit < 1 || limit > 100) {
      throw _validation('limit', 'limit 必须在 1–100 之间');
    }
    final _NoticeQuery query = (filter, cursor, limit);
    while (true) {
      _ensureCurrent(identity);
      if (_disposed) throw staleIdentity;
      final snapshot = _noticePages[query];
      if (snapshot != null && _noticeClock.elapsed < snapshot.expires) {
        return snapshot.page;
      }
      final revision = _noticeRevision;
      final pending = _noticeRequests.putIfAbsent(
        query,
        () => _loadNoticePage(query, identity, revision).whenComplete(() {
          if (revision == _noticeRevision) _noticeRequests.remove(query);
        }),
      );
      try {
        final page = await pending;
        _ensureCurrent(identity);
        if (revision == _noticeRevision) return page;
      } catch (_) {
        _ensureCurrent(identity);
        if (revision == _noticeRevision) rethrow;
      }
      if (cursor != null) throw staleIdentity;
    }
  }

  Future<NoticePage> _loadNoticePage(
    _NoticeQuery query,
    AuthIdentity identity,
    int revision,
  ) async {
    final (filter, cursor, limit) = query;
    final page = await api.listNotices(
      token: identity.token,
      filter: filter,
      cursor: cursor,
      limit: limit,
    );
    if (session.isCurrent(identity) &&
        revision == _noticeRevision &&
        _noticeMutations == 0) {
      _noticePages.remove(query);
      _noticePages[query] = (
        expires: _noticeClock.elapsed + _noticeSnapshotLifetime,
        page: page,
      );
      if (_noticePages.length > 32) {
        _noticePages.remove(_noticePages.keys.first);
      }
    }
    return page;
  }

  /// Finds a specific general [Notice] by its durable [notificationId] (e.g.
  /// from a `notification.available` server event), paging until found.
  Future<Notice?> findNoticeById(
    String notificationId, {
    NoticeFilter filter = NoticeFilter.all,
    AuthIdentity? captured,
  }) async {
    if (!opaqueIdPattern.hasMatch(notificationId)) {
      throw _validation('notification_id', '通知 ID 格式无效');
    }
    final AuthIdentity identity = _requireIdentity(captured);
    String? cursor;
    while (true) {
      final NoticePage page = await listNotices(
        filter: filter,
        cursor: cursor,
        limit: 100,
        captured: identity,
      );
      for (final Notice item in page.items) {
        if (item.id == notificationId) {
          return item;
        }
      }
      if (page.nextCursor == null) {
        return null;
      }
      cursor = page.nextCursor;
    }
  }

  Future<Notice> markNoticeRead(
    String notificationId, {
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!opaqueIdPattern.hasMatch(notificationId)) {
      throw _validation('notification_id', 'notification_id 无效');
    }
    return _mutateNotices(
      identity,
      () => api.markNoticeRead(
        token: identity.token,
        notificationId: notificationId,
      ),
    );
  }

  Future<Notice> executeNoticeAction({
    required String notificationId,
    required String actionId,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!opaqueIdPattern.hasMatch(notificationId)) {
      throw _validation('notification_id', 'notification_id 无效');
    }
    if (!opaqueIdPattern.hasMatch(actionId)) {
      throw _validation('action_id', 'action_id 无效');
    }
    return _mutateNotices(
      identity,
      () => api.executeNoticeAction(
        token: identity.token,
        notificationId: notificationId,
        actionId: actionId,
      ),
    );
  }

  String _avatarTarget(String groupNumber, ConversationRef? conversation) {
    if (conversation != null) {
      _numberByConversation[conversation.id] = groupNumber;
    }
    final target = api.application
        ? conversation?.id ?? groupNumber
        : groupNumber;
    if (!isValidGroupNumber(target) && !isValidGroupConversationId(target)) {
      throw _validation('group_number', '群号必须是 8 位数字');
    }
    return target;
  }

  bool Function()? _avatarAccess(
    String groupNumber,
    ConversationRef? conversation,
    AuthIdentity identity,
  ) {
    final controller = access;
    final conversationId =
        conversation?.id ??
        (isValidGroupConversationId(groupNumber) ? groupNumber : null) ??
        _numberByConversation.keys
            .where(
              (id) =>
                  id == groupNumber || _numberByConversation[id] == groupNumber,
            )
            .firstOrNull;
    if (controller == null || conversationId == null) return null;
    final epoch = controller.epochFor(identity.account, conversationId);
    return () => !controller.isStale(identity.account, conversationId, epoch);
  }

  Future<AvatarFetch> Function(String?) _avatarFetch(
    AuthIdentity identity,
    String avatarUrl,
    bool thumb,
  ) =>
      (version) => api.fetchGroupAvatar(
        token: identity.token,
        avatarUrl: avatarUrl,
        ifNoneMatch: version,
        thumb: thumb,
      );

  /// Strong avatar read for callers that need current server bytes.
  Future<GroupAvatarImage> loadGroupAvatar({
    required String groupNumber,
    required String avatarUrl,
    ConversationRef? conversation,
    AuthIdentity? captured,
    bool thumb = false,
  }) async {
    final identity = _requireIdentity(captured);
    final target = _avatarTarget(groupNumber, conversation);
    final image = await _avatarReads.load(
      key: _avatarKey(target),
      thumb: thumb,
      identity: identity,
      allowed: _avatarAccess(groupNumber, conversation, identity),
      fetch: _avatarFetch(identity, avatarUrl, thumb),
    );
    return GroupAvatarImage(
      groupNumber: target,
      bytes: image.bytes,
      version: image.version,
    );
  }

  AvatarObservation observeGroupAvatar({
    required String groupNumber,
    required String avatarUrl,
    required ConversationRef conversation,
    bool thumb = false,
    required AvatarChanged changed,
  }) {
    final identity = session.identity;
    if (identity == null) {
      return AvatarObservation.fromFuture(
        () async => throw unauthenticated,
        changed,
      );
    }
    final target = _avatarTarget(groupNumber, conversation);
    return _avatarReads.observe(
      key: _avatarKey(target),
      identity: identity,
      thumb: thumb,
      fetch: _avatarFetch(identity, avatarUrl, thumb),
      changed: changed,
      allowed: _avatarAccess(groupNumber, conversation, identity),
      addAccessListener: access?.addListener,
      removeAccessListener: access?.removeListener,
    );
  }

  Future<void> invalidateGroupAvatar(String groupNumber) =>
      _avatarReads.invalidate(_avatarKey(groupNumber));

  Future<GroupAvatarBytes> _resolveAvatarBytes(MediaSource source) async {
    if (!source.hasExactlyOne) {
      throw _validation('avatar', '头像必须且只能提供 path、url、base64 或 bytes 之一');
    }
    final Uint8List bytes;
    if (source.bytes != null) {
      bytes = source.bytes!;
    } else if (source.path != null) {
      bytes = await avatarSources.readPath(source.path!);
    } else if (source.url != null) {
      bytes = await avatarSources.readUrl(source.url!);
    } else {
      bytes = await avatarSources.readBase64(source.base64!);
    }
    validateAvatarBytes(bytes, sourceField: 'avatar', subject: '群头像');
    final String mime = detectImageMime(bytes)!;
    return GroupAvatarBytes(base64: base64Encode(bytes), mimeType: mime);
  }

  Future<void> _maybeRevokeOnFailure(
    String account,
    ConversationRef conversation,
    AuthFailure failure,
  ) async {
    if (failure.status == 403 ||
        failure.status == 404 ||
        failure.code == 'group_unavailable') {
      await access?.revoke(account, conversation.id);
    }
  }

  static String _avatarKey(String groupNumber) => 'group-$groupNumber';

  static void _requireGroupConversation(ConversationRef conversation) {
    if (!conversation.isGroup) {
      throw _validation('conversation', '需要群会话 ID');
    }
  }

  static String _validateGroupName(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.runes.length > 80) {
      throw _validation('name', '群名称长度必须在 1–80 个字符之间');
    }
    return trimmed;
  }

  static String _validateGroupDescription(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.runes.length > 500) {
      throw _validation('description', '群简介不能超过 500 个字符');
    }
    return trimmed;
  }

  static AuthFailure _validation(String field, String message) => AuthFailure(
    status: 422,
    code: 'validation_error',
    message: message,
    fields: <AuthFieldError>[
      AuthFieldError(field: field, code: 'invalid', message: message),
    ],
  );
}

/// Outcome of processing a [ServerEvent] in [SharedConversationService].
enum ServerEventDisposition {
  directMessage,
  groupCurrentMessage,
  staleGroupMessage,
  revokedGroupMessage,
  groupAccessGranted,
  groupAccessRevoked,
  staleAccessEvent,
  notificationAvailable,
  notificationChanged,
}

/// Pure-Dart shared conversation queries & revocable media byte store.
///
/// Uses `ChatApiClient` and [ConversationAccessController] so group
/// conversations, history, and media caches respect membership revocation.
class SharedConversationService {
  SharedConversationService({
    required this.api,
    required this.session,
    required this.access,
    MediaSourceResolver? resolver,
    this.durableChat,
  }) : _resolver = resolver ?? MediaSourceResolver() {
    access.registerPurger(_purgeMemoryForConversation);
    session.addIdentityListener(_clearMemory);
  }

  final ChatApiClient api;
  final AuthSession session;
  final ConversationAccessController access;
  final MediaSourceResolver _resolver;
  final ChatService? durableChat;

  final Map<String, Uint8List> _thumbCache = <String, Uint8List>{};
  final Map<String, Uint8List> _originalCache = <String, Uint8List>{};
  final Map<String, Attachment> _metadataCache = <String, Attachment>{};
  final Map<String, Set<String>> _scopeMedia = <String, Set<String>>{};
  final Map<String, String> _groupNumbers = <String, String>{};
  final StreamController<void> _displayedChanges =
      StreamController<void>.broadcast();

  Stream<void> get displayedChanges => _displayedChanges.stream;

  void _clearMemory() {
    _thumbCache.clear();
    _originalCache.clear();
    _metadataCache.clear();
    _scopeMedia.clear();
    _groupNumbers.clear();
  }

  void dispose() {
    session.removeIdentityListener(_clearMemory);
    access.unregisterPurger(_purgeMemoryForConversation);
    _clearMemory();
    if (!_displayedChanges.isClosed) {
      unawaited(_displayedChanges.close());
    }
  }

  String? groupNumberFor(String account, String conversationId) =>
      _groupNumbers[ConversationAccessController.scopeKey(
        account,
        conversationId,
      )];

  AuthIdentity _requireIdentity(AuthIdentity? captured) {
    final AuthIdentity? current = session.identity;
    if (captured != null) {
      if (current == null || !captured.sameAs(current)) {
        throw staleIdentity;
      }
      return captured;
    }
    if (current == null) {
      throw unauthenticated;
    }
    return current;
  }

  Future<SharedConversationPage> listSharedConversations({
    String afterId = '',
    int limit = 50,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    final SharedConversationPage page = await api.sharedConversations(
      token: identity.token,
      afterId: afterId,
      limit: limit.clamp(1, 100),
    );
    if (!session.isCurrent(identity)) {
      throw staleIdentity;
    }
    for (final SharedConversation item in page.items) {
      if (item is GroupConversationItem) {
        _groupNumbers[ConversationAccessController.scopeKey(
              identity.account,
              item.conversation.id,
            )] =
            item.groupNumber;
        access.grant(
          identity.account,
          item.conversation.id,
          membershipRevision: item.membershipRevision,
          historyThrough: item.historyThrough,
        );
      }
    }
    return page;
  }

  /// Looks up a group's profile via `POST /chat/groups/find` using the
  /// `group_number` associated with [conversation] from shared conversation
  /// items (fetching shared conversation pages if not yet cached).
  Future<GroupProfile> loadGroupProfile({
    required ConversationRef conversation,
    required GroupService groups,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!conversation.isGroup) {
      throw GroupService._validation('conversation', '需要群会话 ID');
    }
    if (api.application) {
      return groups.groupProfile(
        conversation,
        groupNumber: '',
        captured: identity,
      );
    }
    String? groupNumber = groupNumberFor(identity.account, conversation.id);
    if (groupNumber == null) {
      String afterId = '';
      while (true) {
        final SharedConversationPage page = await listSharedConversations(
          afterId: afterId,
          limit: 100,
          captured: identity,
        );
        groupNumber = groupNumberFor(identity.account, conversation.id);
        if (groupNumber != null || page.nextCursor == null) {
          break;
        }
        afterId = page.nextCursor!;
      }
    }
    if (groupNumber == null) {
      throw const AuthFailure(
        status: 404,
        code: 'not_found',
        message: '未找到对应群会话的群号',
      );
    }
    final GroupProfile profile = await groups.findGroup(
      groupNumber,
      captured: identity,
    );
    if (profile.conversation != conversation) {
      throw upstreamMalformed;
    }
    return profile;
  }

  /// Computes account-level incoming unread counts per shared group from the
  /// sole [ChatLedger] confirmed display receipts, counting only post-join
  /// (`position > historyThrough`) non-system inbound messages from others.
  Future<Map<String, int>> incomingUnreadByGroup({
    required Iterable<GroupConversationItem> groups,
    required ChatLedger ledger,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    final String? selfUserId = api.application
        ? await durableChat?.applicationUserId()
        : null;
    final Set<String> displayed = await ledger.displayedMessageIds(
      identity.account,
    );
    final Map<String, int> counts = <String, int>{};
    for (final GroupConversationItem group in groups) {
      final String convId = group.conversation.id;
      if (group.latestPosition <= group.historyThrough ||
          access.isRevoked(identity.account, convId)) {
        counts[convId] = 0;
        continue;
      }
      int unread = 0;
      int position = group.historyThrough;
      try {
        while (position < group.latestPosition) {
          final MessagePage page = await loadConversationHistory(
            conversation: group.conversation,
            afterPosition: position,
            limit: 100,
            captured: identity,
          );
          for (final ChatMessage message in page.items) {
            if (message.position > group.latestPosition) {
              break;
            }
            if (message.position <= group.historyThrough ||
                message.isSystem ||
                message.isMine(identity.account, selfUserId: selfUserId) ||
                displayed.contains(message.id)) {
              continue;
            }
            unread += 1;
          }
          if (!page.hasMore || page.nextPosition <= position) {
            break;
          }
          position = page.nextPosition;
        }
      } on AuthFailure catch (failure) {
        if (failure.status == 401 || failure == staleIdentity) {
          rethrow;
        }
      }
      counts[convId] = unread;
    }
    if (!session.isCurrent(identity)) {
      throw staleIdentity;
    }
    return Map<String, int>.unmodifiable(counts);
  }

  /// Records exact display confirmations in [ledger] for post-join inbound group
  /// messages that the human UI actually rendered.
  Future<int> recordGroupDisplayedIncoming({
    required GroupConversationItem group,
    required ChatLedger ledger,
    required Iterable<ChatMessage> messages,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    final String? selfUserId = api.application
        ? await durableChat?.applicationUserId()
        : null;
    if (!group.conversation.isGroup) {
      throw GroupService._validation('conversation', '需要群会话 ID');
    }
    if (access.isRevoked(identity.account, group.conversation.id)) {
      return 0;
    }
    final List<ChatMessage> inbound = <ChatMessage>[
      for (final ChatMessage message in messages)
        if (!message.isSystem &&
            !message.isMine(identity.account, selfUserId: selfUserId) &&
            message.position > group.historyThrough &&
            (message.conversation == null ||
                message.conversation == group.conversation))
          message,
    ];
    if (inbound.isEmpty) {
      return 0;
    }
    final ConsumerBinding binding = await ledger.bindConsumer(
      account: identity.account,
      authGeneration: identity.authGeneration,
      consumerSession: 'human:${identity.account}',
      allowGenerationRotation: true,
    );
    final Set<String> displayed = await ledger.displayedMessageIds(
      identity.account,
    );
    final String peerKey =
        '${group.conversation.id}@${group.membershipRevision}';
    final List<String> receiptIds = <String>[];
    for (final ChatMessage message in inbound) {
      if (displayed.contains(message.id)) {
        continue;
      }
      final String parts = message.kind == ChatMessageKind.body
          ? MessagePart.digestOf(message.parts)
          : 'attachment:${message.attachment?.mediaId ?? ''}';
      final String digest = sha256Hex(
        utf8.encode(
          <String>[
            message.id,
            '${message.position}',
            message.kind.wire,
            parts,
          ].join('\u0001'),
        ),
      );
      final PresentationReceipt receipt = await ledger.prepareReceipt(
        account: identity.account,
        consumerId: binding.consumerId,
        consumerSession: 'human:${identity.account}',
        peerAccount: peerKey,
        messageId: message.id,
        position: message.position,
        contentDigest: digest,
      );
      receiptIds.add(receipt.receiptId);
    }
    if (receiptIds.isEmpty) {
      return 0;
    }
    final List<String> confirmed = await ledger.confirmReceipts(
      account: identity.account,
      receiptIds: receiptIds,
    );
    if (!session.isCurrent(identity)) {
      throw staleIdentity;
    }
    if (confirmed.isNotEmpty && !_displayedChanges.isClosed) {
      _displayedChanges.add(null);
    }
    return confirmed.length;
  }

  Future<MessagePage> loadConversationHistory({
    required ConversationRef conversation,
    int? afterPosition = 0,
    int? beforePosition,
    int limit = 50,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (conversation.isGroup &&
        access.isRevoked(identity.account, conversation.id)) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '已无权查看该群聊天记录',
      );
    }
    try {
      final MessagePage page = await api.conversationHistory(
        token: identity.token,
        conversation: conversation,
        afterPosition: afterPosition,
        beforePosition: beforePosition,
        limit: limit.clamp(1, 100),
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      if (conversation.isGroup) {
        for (final ChatMessage message in page.items) {
          _registerMessageMedia(identity.account, conversation.id, message);
        }
      }
      return page;
    } on AuthFailure catch (failure) {
      if (conversation.isGroup &&
          (failure.status == 403 ||
              failure.status == 404 ||
              failure.code == 'group_unavailable')) {
        await access.revoke(identity.account, conversation.id);
      }
      rethrow;
    }
  }

  Future<ReplyPage<UnreadReply>> listUnreadReplies({
    required String conversationId,
    int? beforePosition,
    int limit = 50,
    AuthIdentity? captured,
  }) async {
    final identity = _requireIdentity(captured);
    if (!isValidConversationId(conversationId)) {
      throw GroupService._validation('conversation_id', 'conversation_id 无效');
    }
    if (beforePosition != null && !isValidPositivePosition(beforePosition)) {
      throw GroupService._validation(
        'before_position',
        'before_position 必须大于 0',
      );
    }
    if (limit < 1 || limit > 100) {
      throw GroupService._validation('limit', 'limit 必须在 1–100 之间');
    }
    final page = await api.listUnreadReplies(
      token: identity.token,
      conversationId: conversationId,
      beforePosition: beforePosition,
      limit: limit,
    );
    _requireIdentity(identity);
    return page;
  }

  Future<ReplyPage<ReplyMessage>> listDirectReplies({
    required String originalMessageId,
    int? beforePosition,
    int limit = 50,
    AuthIdentity? captured,
  }) async {
    final identity = _requireIdentity(captured);
    if (!isValidMessageId(originalMessageId)) {
      throw GroupService._validation(
        'original_message_id',
        'original_message_id 无效',
      );
    }
    if (beforePosition != null && !isValidPositivePosition(beforePosition)) {
      throw GroupService._validation(
        'before_position',
        'before_position 必须大于 0',
      );
    }
    if (limit < 1 || limit > 100) {
      throw GroupService._validation('limit', 'limit 必须在 1–100 之间');
    }
    final page = await api.listDirectReplies(
      token: identity.token,
      originalMessageId: originalMessageId,
      beforePosition: beforePosition,
      limit: limit,
    );
    _requireIdentity(identity);
    return page;
  }

  Future<ChatMessage> sendGroupMessage({
    required ConversationRef conversation,
    required String clientNonce,
    required List<BodySendPart> content,
    List<String> mentionedAccounts = const <String>[],
    String? replyToMessageId,
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(() async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!conversation.isGroup) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: '需要群会话 ID',
      );
    }
    validateMentionAccounts(mentionedAccounts, isGroup: true);
    if (replyToMessageId != null && !isValidMessageId(replyToMessageId)) {
      throw GroupService._validation(
        'reply_to_message_id',
        'reply_to_message_id 无效',
      );
    }
    try {
      final ChatMessage message = await api.sendConversationMessage(
        token: identity.token,
        conversation: conversation,
        clientNonce: clientNonce,
        content: content,
        mentionedAccounts: mentionedAccounts,
        replyToMessageId: replyToMessageId,
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      return message;
    } on AuthFailure catch (failure) {
      await _recheckFailedGroupWrite(
        conversation,
        identity,
        failure,
        replyToMessageId,
      );
      rethrow;
    }
  });

  Future<ChatMessage> sendGroupAttachment({
    required ConversationRef conversation,
    required String clientNonce,
    required String mediaId,
    String? replyToMessageId,
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(() async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!conversation.isGroup) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: '需要群会话 ID',
      );
    }
    if (replyToMessageId != null && !isValidMessageId(replyToMessageId)) {
      throw GroupService._validation(
        'reply_to_message_id',
        'reply_to_message_id 无效',
      );
    }
    try {
      final ChatMessage message = await api.sendConversationAttachment(
        token: identity.token,
        conversation: conversation,
        clientNonce: clientNonce,
        mediaId: mediaId,
        replyToMessageId: replyToMessageId,
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      access.registerMedia(identity.account, conversation.id, mediaId);
      return message;
    } on AuthFailure catch (failure) {
      await _recheckFailedGroupWrite(
        conversation,
        identity,
        failure,
        replyToMessageId,
      );
      rethrow;
    }
  });

  Future<void> _recheckFailedGroupWrite(
    ConversationRef conversation,
    AuthIdentity identity,
    AuthFailure failure,
    String? replyToMessageId,
  ) async {
    if (failure.status == 404 && replyToMessageId != null) {
      // The server also returns 404 for an unavailable original message.
      // History access can confirm lost membership without exposing the quote.
      try {
        await loadConversationHistory(
          conversation: conversation,
          limit: 1,
          captured: identity,
        );
      } on AuthFailure {
        // The history check handles revocation. Preserve the send error.
      }
    } else if (failure.status == 403 ||
        failure.status == 404 ||
        failure.code == 'group_unavailable') {
      await access.revoke(identity.account, conversation.id);
    }
  }

  /// Sends one ordered body message to a group and wraps the outcome with the
  /// same [SendOutcome] shape used by `ChatComposer` retries.
  Future<SendOutcome> sendGroupBodyOutcome({
    required ConversationRef conversation,
    required List<OutgoingPart> content,
    required String operationId,
    List<String> mentionedAccounts = const <String>[],
    String? replyToMessageId,
    bool markdown = false,
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(() async {
    final AuthIdentity identity = _requireIdentity(captured);
    final List<String> frozenMentions = List<String>.unmodifiable(
      mentionedAccounts,
    );
    if (!conversation.isGroup) {
      return SendOutcome(
        operationId: operationId,
        failure: const AuthFailure(
          status: 422,
          code: 'validation_error',
          message: '需要群会话 ID',
        ),
        part: content,
        mentionedAccounts: frozenMentions,
      );
    }
    try {
      validateMentionAccounts(frozenMentions, isGroup: true);
      final ChatService? sender = durableChat;
      if (sender != null &&
          (markdown ||
              frozenMentions.isNotEmpty ||
              replyToMessageId != null ||
              content.any(
                (part) =>
                    part is OutgoingMention ||
                    (part is OutgoingText && part.mentions.isNotEmpty),
              ))) {
        final SendOutcome outcome = await sender.sendBody(
          targetAccount: conversation.id,
          content: content,
          mentionedAccounts: frozenMentions,
          replyToMessageId: replyToMessageId,
          operationId: operationId,
          markdown: markdown,
        );
        _requireIdentity(identity);
        return outcome;
      }
      final List<BodySendPart> wireParts = <BodySendPart>[];
      for (final OutgoingPart part in content) {
        if (part is OutgoingText) {
          if (part.text.isNotEmpty) {
            wireParts.add(part.toWirePart(null));
          }
        } else if (part is OutgoingImage) {
          final Attachment uploaded = await uploadConversationMedia(
            conversation: conversation,
            source: part.source,
            captured: identity,
          );
          wireParts.add(ImagePart(uploaded.mediaId));
        } else if (part is OutgoingMention) {
          wireParts.add(part.toWirePart(null));
        }
      }
      final ChatMessage committed = await sendGroupMessage(
        conversation: conversation,
        clientNonce: operationId,
        content: wireParts,
        mentionedAccounts: frozenMentions,
        replyToMessageId: replyToMessageId,
        captured: identity,
      );
      return SendOutcome(
        operationId: operationId,
        message: committed,
        mentionedAccounts: frozenMentions,
      );
    } on AuthFailure catch (failure) {
      return SendOutcome(
        operationId: operationId,
        failure: failure,
        part: content,
        mentionedAccounts: frozenMentions,
      );
    }
  });

  /// Sends one attachment (uploading cover when present) to a group and wraps
  /// the result in [SendOutcome].
  Future<SendOutcome> sendGroupAttachmentOutcome({
    required ConversationRef conversation,
    required OutgoingAttachment attachment,
    required String operationId,
    String? replyToMessageId,
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(() async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!conversation.isGroup) {
      return SendOutcome(
        operationId: operationId,
        failure: const AuthFailure(
          status: 422,
          code: 'validation_error',
          message: '需要群会话 ID',
        ),
        attachment: attachment,
      );
    }
    try {
      final ChatService? sender = durableChat;
      if (sender != null && (api.application || replyToMessageId != null)) {
        final SendOutcome outcome = await sender.sendAttachment(
          targetAccount: conversation.id,
          attachment: attachment,
          operationId: operationId,
          replyToMessageId: replyToMessageId,
        );
        _requireIdentity(identity);
        return outcome;
      }
      String? coverMediaId;
      if (attachment.cover != null) {
        final Attachment cover = await uploadConversationMedia(
          conversation: conversation,
          source: attachment.cover!,
          captured: identity,
        );
        coverMediaId = cover.mediaId;
      }
      final Attachment uploaded = await uploadConversationMedia(
        conversation: conversation,
        source: attachment.source,
        coverMediaId: coverMediaId,
        captured: identity,
      );
      final ChatMessage committed = await sendGroupAttachment(
        conversation: conversation,
        clientNonce: operationId,
        mediaId: uploaded.mediaId,
        replyToMessageId: replyToMessageId,
        captured: identity,
      );
      return SendOutcome(operationId: operationId, message: committed);
    } on AuthFailure catch (failure) {
      return SendOutcome(
        operationId: operationId,
        failure: failure,
        attachment: attachment,
      );
    }
  });

  /// UI entry: sends ordered body parts first, then each attachment, returning
  /// the exact [ComposedSendResult] consumed by `ChatComposer`.
  Future<ComposedSendResult> sendGroupComposed({
    required ConversationRef conversation,
    required List<OutgoingPart> body,
    required List<OutgoingAttachment> attachments,
    List<String> mentionedAccounts = const <String>[],
    String? replyToMessageId,
    String? operationSeed,
    bool markdown = false,
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(() async {
    final AuthIdentity identity = _requireIdentity(captured);
    final String seed = operationSeed ?? newOperationId('x');
    SendOutcome? bodyOutcome;
    final List<SendOutcome> outcomes = <SendOutcome>[];
    final List<OutgoingPart> cleaned = <OutgoingPart>[
      for (final OutgoingPart part in body)
        if (part is! OutgoingText || part.text.isNotEmpty) part,
    ];
    if (cleaned.isNotEmpty) {
      bodyOutcome = await sendGroupBodyOutcome(
        conversation: conversation,
        content: cleaned,
        replyToMessageId: replyToMessageId,
        operationId: '$seed-b',
        mentionedAccounts: mentionedAccounts,
        markdown: markdown,
        captured: identity,
      );
    }
    for (int i = 0; i < attachments.length; i += 1) {
      outcomes.add(
        await sendGroupAttachmentOutcome(
          conversation: conversation,
          attachment: attachments[i],
          replyToMessageId: cleaned.isEmpty && i == 0 ? replyToMessageId : null,
          operationId: '$seed-a$i',
          captured: identity,
        ),
      );
    }
    return ComposedSendResult(
      body: bodyOutcome,
      attachments: outcomes,
      operationSeed: seed,
    );
  });

  /// Fetches one page of conversations that still have unread alerts
  /// (`POST /chat/alerts/summary`).
  Future<ClientAlertSummaryPage> listAlertSummary({
    String? afterConversationId,
    int limit = mentionDefaultPageLimit,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    final ClientAlertSummaryPage page = await api.alertSummary(
      token: identity.token,
      afterConversationId: afterConversationId,
      limit: limit.clamp(1, mentionMaxPageLimit),
    );
    if (!session.isCurrent(identity)) {
      throw staleIdentity;
    }
    return page;
  }

  /// Pages through all conversations with remaining unread alerts, guarding
  /// against non-advancing cursors.
  Future<List<ClientAlertSummary>> listAllAlertSummaries({
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    final List<ClientAlertSummary> summaries = <ClientAlertSummary>[];
    final Set<String> seen = <String>{};
    String? afterConversationId;
    while (true) {
      final ClientAlertSummaryPage page = await listAlertSummary(
        afterConversationId: afterConversationId,
        limit: mentionMaxPageLimit,
        captured: identity,
      );
      for (final ClientAlertSummary item in page.items) {
        final bool revoked =
            item.conversation.isGroup &&
            access.isRevoked(identity.account, item.conversationId);
        if (!revoked && seen.add(item.conversationId)) {
          summaries.add(item);
        }
      }
      final String? next = page.nextCursor;
      if (next == null) {
        return List<ClientAlertSummary>.unmodifiable(summaries);
      }
      if (afterConversationId != null &&
          next.compareTo(afterConversationId) <= 0) {
        throw upstreamMalformed;
      }
      afterConversationId = next;
    }
  }

  /// Fetches one reverse-ordered page of unread alerts in [conversation]
  /// (`POST /chat/alerts/list`).
  Future<AlertPage> listConversationAlerts({
    required ConversationRef conversation,
    int? beforePosition,
    int limit = mentionDefaultPageLimit,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (conversation.isGroup &&
        access.isRevoked(identity.account, conversation.id)) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '已无权查看该群未读提醒',
      );
    }
    try {
      final AlertPage page = await api.listAlerts(
        token: identity.token,
        conversation: conversation,
        beforePosition: beforePosition,
        limit: limit.clamp(1, mentionMaxPageLimit),
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      return page;
    } on AuthFailure catch (failure) {
      if (conversation.isGroup &&
          (failure.status == 403 ||
              failure.status == 404 ||
              failure.code == 'group_unavailable')) {
        await access.revoke(identity.account, conversation.id);
      }
      rethrow;
    }
  }

  /// Fetches one reverse-ordered page of unread mentions in a group
  /// (`POST /chat/mentions/list`).
  Future<MentionPage> listGroupMentions({
    required ConversationRef conversation,
    int? beforePosition,
    int limit = mentionDefaultPageLimit,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (!conversation.isGroup) {
      throw GroupService._validation('conversation', '需要群会话 ID');
    }
    if (access.isRevoked(identity.account, conversation.id)) {
      throw const AuthFailure(
        status: 404,
        code: 'not_found',
        message: '已无权查看该群提及记录',
      );
    }
    try {
      final MentionPage page = await api.listMentions(
        token: identity.token,
        conversation: conversation,
        beforePosition: beforePosition,
        limit: limit.clamp(1, mentionMaxPageLimit),
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      return page;
    } on AuthFailure catch (failure) {
      if (failure.status == 403 ||
          failure.status == 404 ||
          failure.code == 'group_unavailable') {
        await access.revoke(identity.account, conversation.id);
      }
      rethrow;
    }
  }

  /// Submits exact foreground-visible alert message IDs (chunked by 100) to
  /// `POST /chat/alerts/mark_seen` and returns the latest [AlertCounts].
  Future<AlertCounts> markConversationAlertsSeen({
    required ConversationRef conversation,
    required List<String> messageIds,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (messageIds.isEmpty) {
      throw GroupService._validation('message_ids', '至少需要一条消息 ID');
    }
    if (conversation.isGroup &&
        access.isRevoked(identity.account, conversation.id)) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '已无权更新该群提醒已读状态',
      );
    }
    final List<String> deduped = <String>[];
    final Set<String> seen = <String>{};
    for (final String id in messageIds) {
      if (seen.add(id)) {
        deduped.add(id);
      }
    }
    try {
      late AlertCounts latest;
      for (
        int offset = 0;
        offset < deduped.length;
        offset += mentionMaxPageLimit
      ) {
        final int end = (offset + mentionMaxPageLimit).clamp(0, deduped.length);
        latest = await api.markAlertsSeen(
          token: identity.token,
          conversation: conversation,
          messageIds: deduped.sublist(offset, end),
        );
        if (!session.isCurrent(identity)) {
          throw staleIdentity;
        }
      }
      return latest;
    } on AuthFailure catch (failure) {
      if (conversation.isGroup &&
          (failure.status == 403 ||
              failure.status == 404 ||
              failure.code == 'group_unavailable')) {
        await access.revoke(identity.account, conversation.id);
      }
      rethrow;
    }
  }

  /// Loads surrounding context for an unloaded conversation message via
  /// `GET /messages/{message_id}/context`.
  Future<MessageContextRecord?> loadMessageContext({
    required ConversationRef conversation,
    required String messageId,
    String? peerUserId,
    int beforeLimit = 25,
    int afterLimit = 25,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (conversation.isGroup &&
        access.isRevoked(identity.account, conversation.id)) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '已无权查看该群历史上下文',
      );
    }
    try {
      final MessageContextRecord? record = await api.messageContext(
        token: identity.token,
        messageId: messageId,
        beforeLimit: beforeLimit.clamp(0, 49),
        afterLimit: afterLimit.clamp(0, 49),
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      if (record == null) {
        return null;
      }
      final bool matches;
      if (record.conversation != null || conversation.isGroup) {
        matches = record.conversation == conversation;
      } else if (api.application) {
        final String? self = await durableChat?.applicationUserId();
        matches =
            self != null &&
            peerUserId != null &&
            record.items.isNotEmpty &&
            record.items.every(
              (message) =>
                  (message.senderId == self &&
                      message.targetUserId == peerUserId) ||
                  (message.senderId == peerUserId &&
                      message.targetUserId == self),
            );
      } else {
        matches =
            record.peerAccount == conversation.directPeerFor(identity.account);
      }
      if (!matches) {
        throw upstreamMalformed;
      }
      if (conversation.isGroup) {
        for (final ChatMessage message in record.items) {
          _registerMessageMedia(identity.account, conversation.id, message);
        }
      }
      return record;
    } on AuthFailure catch (failure) {
      if (conversation.isGroup &&
          (failure.status == 403 || failure.code == 'group_unavailable')) {
        await access.revoke(identity.account, conversation.id);
      }
      rethrow;
    }
  }

  Future<Attachment> uploadConversationMedia({
    required ConversationRef conversation,
    required MediaSource source,
    String? coverMediaId,
    AuthIdentity? captured,
  }) => InstallSafetyGate.instance.protect(() async {
    final AuthIdentity identity = _requireIdentity(captured);
    final ResolvedMedia resolved = await _resolver.resolve(source);
    if (!session.isCurrent(identity)) {
      throw staleIdentity;
    }
    try {
      final Attachment uploaded = await api.uploadConversationMedia(
        token: identity.token,
        conversation: conversation,
        bytes: resolved.bytes,
        filename: resolved.filename,
        mimeType: resolved.mimeType,
        coverMediaId: coverMediaId,
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      access.registerMedia(identity.account, conversation.id, uploaded.mediaId);
      return uploaded;
    } on AuthFailure catch (failure) {
      if (conversation.isGroup &&
          (failure.status == 403 ||
              failure.status == 404 ||
              failure.code == 'group_unavailable')) {
        await access.revoke(identity.account, conversation.id);
      }
      rethrow;
    }
  });

  /// Scoped media metadata lookup; purges cached metadata on 403/404 or group
  /// access revocation.
  Future<Attachment> loadScopedMediaMetadata({
    required ConversationRef conversation,
    required String mediaId,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (conversation.isGroup &&
        access.isRevoked(identity.account, conversation.id)) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '无权访问该会话媒体',
      );
    }
    final String key = _cacheKey(identity.account, conversation.id, mediaId);
    final Attachment? hit = _metadataCache[key];
    if (hit != null) {
      return hit;
    }
    try {
      final Attachment metadata = await api.fetchMediaMetadata(
        token: identity.token,
        mediaId: mediaId,
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      if (conversation.isGroup &&
          access.isRevoked(identity.account, conversation.id)) {
        throw const AuthFailure(
          status: 403,
          code: 'forbidden',
          message: '无权访问该会话媒体',
        );
      }
      _rememberMediaKey(identity.account, conversation.id, key);
      _metadataCache[key] = metadata;
      return metadata;
    } on AuthFailure catch (failure) {
      if (!api.application &&
          session.isCurrent(identity) &&
          conversation.isGroup &&
          (failure.status == 403 || failure.status == 404)) {
        await access.revoke(identity.account, conversation.id);
      }
      rethrow;
    }
  }

  /// Scoped media bytes lookup (`thumb` or `original`), purged when revoked.
  Future<Uint8List> loadScopedMediaBytes({
    required ConversationRef conversation,
    required String mediaId,
    bool thumb = false,
    AuthIdentity? captured,
  }) async {
    final AuthIdentity identity = _requireIdentity(captured);
    if (conversation.isGroup &&
        access.isRevoked(identity.account, conversation.id)) {
      throw const AuthFailure(
        status: 403,
        code: 'forbidden',
        message: '无权访问该会话媒体',
      );
    }
    final String key = _cacheKey(identity.account, conversation.id, mediaId);
    final Map<String, Uint8List> store = thumb ? _thumbCache : _originalCache;
    final Uint8List? hit = store[key];
    if (hit != null) {
      return hit;
    }
    try {
      final MediaResponse media = await api.fetchMedia(
        token: identity.token,
        mediaId: mediaId,
        variant: thumb ? 'thumb' : null,
      );
      if (!session.isCurrent(identity)) {
        throw staleIdentity;
      }
      if (conversation.isGroup &&
          access.isRevoked(identity.account, conversation.id)) {
        throw const AuthFailure(
          status: 403,
          code: 'forbidden',
          message: '无权访问该会话媒体',
        );
      }
      _rememberMediaKey(identity.account, conversation.id, key);
      store[key] = media.bytes;
      return media.bytes;
    } on AuthFailure catch (failure) {
      if (!api.application &&
          session.isCurrent(identity) &&
          conversation.isGroup &&
          (failure.status == 403 || failure.status == 404)) {
        await access.revoke(identity.account, conversation.id);
      }
      rethrow;
    }
  }

  /// Applies a server event (`notification.available`,
  /// `conversation.access_changed`, group `message.available` with
  /// `membership_revision`, or direct `message.available`) and reports its
  /// [ServerEventDisposition].
  Future<ServerEventDisposition> applyServerEvent(
    String account,
    ServerEvent event,
  ) async {
    final identity = session.identity;
    if (identity == null || identity.account != account) {
      return ServerEventDisposition.staleAccessEvent;
    }
    if (event.isNoticeEvent) durableChat?.groups.applyNoticeEvent(event);
    final conversation = event.conversation;
    if ((event.invalidatesMessageMedia || event.type == 'message.recall_pending') &&
        conversation != null) {
      durableChat?.publishChatChange(event);
      await durableChat?.invalidateMessageMedia(
        identity,
        conversation,
        event.messageId,
      );
      return ServerEventDisposition.directMessage;
    }
    if (event.type == 'message.recall_failed' && conversation != null) {
      durableChat?.allowRestoredMessage(conversation, event.messageId);
    }
    if (event.isRecallAttempt || event.type == 'group.announcement_changed') {
      durableChat?.publishChatChange(event);
    }
    if (event.isNotificationAvailable) {
      return ServerEventDisposition.notificationAvailable;
    }
    if (event.isNoticeEvent) {
      return ServerEventDisposition.notificationChanged;
    }
    final ConversationRef? conv = event.conversation;
    if (conv == null) {
      return ServerEventDisposition.directMessage;
    }
    if (event.isAccessChanged) {
      final bool applied = await access.applyAccessEvent(
        account: account,
        conversationId: conv.id,
        active: event.active ?? false,
        membershipRevision: event.membershipRevision ?? 1,
        historyThrough: event.historyThrough,
      );
      if (!applied) {
        return ServerEventDisposition.staleAccessEvent;
      }
      durableChat?.publishChatChange(event);
      return (event.active ?? false)
          ? ServerEventDisposition.groupAccessGranted
          : ServerEventDisposition.groupAccessRevoked;
    }
    if (event.isGroupMessage && event.membershipRevision != null) {
      final GroupMessageEventStatus status = access.classifyGroupMessageEvent(
        account,
        conv.id,
        membershipRevision: event.membershipRevision!,
        position: event.position > 0 ? event.position : null,
      );
      return switch (status) {
        GroupMessageEventStatus.currentCycle =>
          ServerEventDisposition.groupCurrentMessage,
        GroupMessageEventStatus.stalePreLeaveRevision =>
          ServerEventDisposition.staleGroupMessage,
        GroupMessageEventStatus.revokedAccess =>
          ServerEventDisposition.revokedGroupMessage,
      };
    }
    return ServerEventDisposition.directMessage;
  }

  void _registerMessageMedia(
    String account,
    String conversationId,
    ChatMessage message,
  ) {
    if (message.attachment != null) {
      access.registerMedia(
        account,
        conversationId,
        message.attachment!.mediaId,
      );
      if (message.attachment!.coverMediaId != null) {
        access.registerMedia(
          account,
          conversationId,
          message.attachment!.coverMediaId!,
        );
      }
    }
    for (final MessagePart part in message.parts) {
      if (part is ImagePart) {
        access.registerMedia(account, conversationId, part.mediaId);
      }
    }
  }

  String _cacheKey(String account, String conversationId, String mediaId) =>
      '${api.baseUri}\u0001$account\u0001$conversationId\u0001$mediaId';

  void _rememberMediaKey(String account, String conversationId, String key) {
    final String scope = ConversationAccessController.scopeKey(
      account,
      conversationId,
    );
    _scopeMedia.putIfAbsent(scope, () => <String>{}).add(key);
  }

  void _purgeMemoryForConversation(
    String account,
    String conversationId,
    Set<String> mediaIds,
  ) {
    final String scope = ConversationAccessController.scopeKey(
      account,
      conversationId,
    );
    final Set<String>? keys = _scopeMedia.remove(scope);
    if (keys != null) {
      for (final String key in keys) {
        _thumbCache.remove(key);
        _originalCache.remove(key);
        _metadataCache.remove(key);
      }
    }
    for (final String mediaId in mediaIds) {
      final String key = _cacheKey(account, conversationId, mediaId);
      _thumbCache.remove(key);
      _originalCache.remove(key);
      _metadataCache.remove(key);
    }
  }
}
