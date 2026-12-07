import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Uint8List;

import '../models/send_capability.dart';
import '../models/auth_models.dart';
import '../models/chat_models.dart';
import '../models/mention_models.dart';
import '../models/reply_models.dart';
import '../models/voice_call.dart';
import 'http_transport.dart';

/// HTTP/WebSocket client for the server's STEP-3 chat REST surface.
///
/// The same transport runs in the Flutter UI, the standalone Dart control API
/// and widget/integration tests. No platform plugin and no server token ever
/// leaves the client process.
class ChatApiClient {
  ChatApiClient({
    required this.baseUri,
    this.timeout = const Duration(seconds: 15),
    this.mediaTimeout = const Duration(seconds: 120),
    this.transport,
    this.application = false,
    this.voiceHistory = false,
  });

  final Uri baseUri;
  final bool application;
  final bool voiceHistory;
  final Duration timeout;

  /// Large media transfers get a longer bound than JSON calls.
  final Duration mediaTimeout;

  /// Optional shared transport. Tests inject one whose client factory returns
  /// a real [HttpClient] created before the test binding blocks socket access.
  final HttpTransport? transport;

  /// Reused across calls so the TLS connection is not rebuilt per request.
  late final HttpTransport _http =
      transport ?? HttpTransport(connectionTimeout: timeout);

  void networkChanged() => _http.refreshReadPool();

  static const int maxJsonBytes = 8 * 1024 * 1024;
  static const int maxMediaResponseBytes = chatMaxUploadBytes + (1024 * 1024);
  static const int maxAnnouncementImageBase64 =
      4 * ((chatMaxUploadBytes + 2) ~/ 3);

  // ---------------------------------------------------------------- REST ----

  Future<Map<String, dynamic>?> serverReadiness({required String token}) async {
    final response = await _send('GET', _query('/health/schema'), token: token);
    if (response.status == 404) return null;
    _requireSuccess(response, const {200});

    final readiness = _decode(response.body);
    final contract = readiness['bridge_contract_version'];
    final current = readiness['current_schema_version'];
    final expected = readiness['expected_schema_version'];
    final state = readiness['state'];
    const states = {
      'ready',
      'migration_pending',
      'migration_in_progress',
      'schema_version_ahead',
      'storage_busy',
      'storage_unavailable',
    };
    const maxSchemaVersion = 9007199254740991;
    if (contract is! int ||
        contract < 1 ||
        !readiness.containsKey('current_schema_version') ||
        (current != null &&
            (current is! int || current < 0 || current > maxSchemaVersion)) ||
        expected is! int ||
        expected < 0 ||
        expected > maxSchemaVersion ||
        !states.contains(state)) {
      throw upstreamMalformed;
    }
    return {
      'bridge_contract_version': contract,
      'current_schema_version': current,
      'expected_schema_version': expected,
      'state': state,
    };
  }

  Future<Map<String, dynamic>> recallMessage({
    required String token,
    required ConversationRef conversation,
    required String messageId,
  }) => _applicationCommand(
    '/chat/app/messages/${Uri.encodeComponent(messageId)}/recall',
    token,
    {'conversation': conversation.toJson()},
  );

  Future<Map<String, dynamic>> groupAnnouncementCommand({
    required String token,
    required ConversationRef conversation,
    required Map<String, dynamic> command,
  }) => _applicationCommand('/chat/app/groups/announcements', token, {
    'conversation': conversation.toJson(),
    'command': command,
  });

  Future<Map<String, dynamic>> groupAnnouncementImage({
    required String token,
    required ConversationRef conversation,
    required bool stage,
    required Map<String, dynamic> fields,
  }) => _applicationCommand(
    '/chat/app/groups/announcements/images/${stage ? 'stage' : 'read'}',
    token,
    {'conversation': conversation.toJson(), ...fields},
    imageTransfer: true,
  );

  Future<Map<String, dynamic>> _applicationCommand(
    String path,
    String token,
    Map<String, dynamic> body, {
    bool imageTransfer = false,
    Duration? requestTimeout,
  }) async {
    final response = await _sendRaw(
      'POST',
      _query(path),
      token: token,
      body: utf8.encode(jsonEncode(body)),
      timeout: requestTimeout ?? (imageTransfer ? mediaTimeout : timeout),
      maxBytes: imageTransfer
          ? maxAnnouncementImageBase64 + 4096
          : maxJsonBytes,
    );
    _requireSuccess(response, const {200});
    return _decode(response.body);
  }

  Future<Map<String, dynamic>> voiceRequest(
    String token,
    String action,
    Map<String, dynamic> body,
  ) => _applicationCommand(
    '/chat/app/calls/$action',
    token,
    body,
    requestTimeout: timeout < const Duration(seconds: 4)
        ? timeout
        : const Duration(seconds: 4),
  );

  Future<int> markMissedCallSeen({
    required String token,
    required ConversationRef conversation,
    required int position,
  }) async {
    final response = await _applicationCommand(
      '/chat/app/conversations/missed-calls/seen',
      token,
      {'conversation_id': conversation.id, 'position': position},
    );
    final through = response['seen_through_position'];
    if (through is! int || through < position || through > 9007199254740991) {
      throw upstreamMalformed;
    }
    return through;
  }

  Future<int> eventHead({required String token}) async {
    final _RawResponse response = await _send(
      'GET',
      _query('/events/head'),
      token: token,
    );
    _requireSuccess(response, const <int>{200});
    final Object? value = _decode(response.body)['event_id'];
    if (value is! int || value < 0) throw upstreamMalformed;
    return value;
  }

  Future<Map<String, dynamic>> notificationPreference({
    required String token,
    required ConversationRef conversation,
    Map<String, dynamic>? update,
  }) async {
    final response = await _send(
      update == null ? 'GET' : 'PUT',
      _query(
        '/chat/app/conversations/${Uri.encodeComponent(conversation.id)}/notification-preference',
      ),
      token: token,
      payload: update,
    );
    if (response.status == 409) {
      final decoded = _decode(response.body);
      if (decoded['error'] case {'code': 'revision_conflict'}) return decoded;
    }
    _requireSuccess(response, const {200});
    return _decode(response.body);
  }

  Future<Map<String, dynamic>> notificationPreferenceSnapshot({
    required String token,
  }) async {
    final response = await _send(
      'GET',
      _query('/chat/app/conversations/notification-preferences'),
      token: token,
    );
    _requireSuccess(response, const {200});
    return _decode(response.body);
  }

  Future<String> applicationUserId({required String token}) async {
    final _RawResponse response = await _send(
      'GET',
      _query('/chat/app/me'),
      token: token,
    );
    _requireSuccess(response, const <int>{200});
    final Object? value = _decode(response.body)['user_id'];
    if (value is! String || value.isEmpty) throw upstreamMalformed;
    return value;
  }

  Future<Map<String, dynamic>> resolveDirectoryNumber({
    required String token,
    required String number,
    required ConversationType type,
  }) async {
    final response = await _send(
      'POST',
      _query('/chat/app/directory/resolve-number'),
      token: token,
      payload: {
        'kind': type == ConversationType.group ? 'group' : 'user',
        'number': number,
      },
    );
    if (response.status == 404) {
      throw const AuthFailure(
        status: 404,
        code: 'not_found',
        message: '服务器未提供号码目录',
      );
    }
    _requireSuccess(response, const {200});
    return _decode(response.body);
  }

  Future<bool> supportsSpaceFederation(String token) async {
    final response = await _send(
      'GET',
      _query('/chat/app/capabilities'),
      token: token,
    );
    if (response.status == 404) return false;
    _requireSuccess(response, const {200});
    final features = _decode(response.body)['capabilities'] as List;
    return features.contains('space_federation');
  }

  Future<Map<String, dynamic>> directoryContacts({
    required String token,
    required String cursor,
    required int limit,
  }) async {
    final response = await _send(
      'GET',
      _query('/chat/app/users', {
        'include_refs': 'true',
        if (cursor.isNotEmpty) 'cursor': cursor,
        'limit': '$limit',
      }),
      token: token,
    );
    _requireSuccess(response, const {200});
    return _decode(response.body);
  }

  Future<({ConversationRef conversation, String? userId})> resolveDirectoryRef({
    required String token,
    required FederationRef target,
  }) async {
    final result = await _applicationCommand(
      '/chat/app/directory/resolve-ref',
      token,
      {'target_ref': target.toJson()},
    );
    final conversation = ConversationRef.fromJson(result['conversation']);
    if (conversation.type != target.type) throw upstreamMalformed;
    final user = result['user_id'];
    if (target.type == ConversationType.direct &&
        (user is! String || !federationInstancePattern.hasMatch(user))) {
      throw upstreamMalformed;
    }
    return (conversation: conversation, userId: user as String?);
  }

  Future<FederationRef> directorySelf({
    required String token,
    required String account,
  }) async {
    final resolution = await resolveDirectoryNumber(
      token: token,
      number: account,
      type: ConversationType.direct,
    );
    final candidates = (resolution['candidates'] as List)
        .cast<Map<String, dynamic>>();
    final self = candidates.where(
      (row) => row['stale'] == false && row['conversation'] == null,
    );
    if (self.length != 1) throw upstreamMalformed;
    return FederationRef.fromJson(self.single['ref']);
  }

  Future<Map<String, dynamic>> directoryGroupMembers({
    required String token,
    FederationRef? reference,
    ConversationRef? conversation,
    required int limit,
    String? cursor,
  }) => _applicationCommand('/chat/app/groups/members', token, {
    if (reference != null) 'group_ref': reference.toJson(),
    if (conversation != null) 'conversation': conversation.toJson(),
    'cursor': ?cursor,
    'limit': limit,
    'include_refs': true,
  });

  Future<UserPage> searchUsers({
    required String token,
    required String query,
    String? cursor,
    int limit = 100,
    bool includeRefs = false,
  }) async {
    final _RawResponse response = await _send(
      'POST',
      _query('/chat/app/users/search'),
      token: token,
      payload: <String, dynamic>{
        'query': query,
        'cursor': ?cursor,
        'limit': limit,
        if (includeRefs) 'include_refs': true,
      },
    );
    _requireSuccess(response, const <int>{200});
    return UserPage.fromJson(_decode(response.body));
  }

  Future<UserPage> listUsers({
    required String token,
    String afterAccount = '',
    int limit = 50,
  }) async {
    if (application) {
      return UserPage.fromJson(
        await directoryContacts(
          token: token,
          cursor: afterAccount,
          limit: limit,
        ),
      );
    }
    final Uri url = _query('/users', <String, String>{
      'after_account': afterAccount,
      if (limit != 50) 'limit': '$limit',
    });
    final _RawResponse response = await _send('GET', url, token: token);
    _requireSuccess(response, const <int>{200});
    return UserPage.fromJson(_decode(response.body));
  }

  Future<ChatMessage> sendMessage({
    required String token,
    required String targetAccount,
    required String clientNonce,
    required List<MessagePart> content,
    String? replyToMessageId,
  }) => _sendMessageRequest(
    token: token,
    targetAccount: targetAccount,
    clientNonce: clientNonce,
    content: content,
    replyToMessageId: replyToMessageId,
  );

  Future<ChatMessage> sendConversationMessage({
    required String token,
    required ConversationRef conversation,
    required String clientNonce,
    required List<BodySendPart> content,
    List<String> mentionedAccounts = const <String>[],
    String? replyToMessageId,
  }) => _sendMessageRequest(
    token: token,
    conversation: conversation,
    clientNonce: clientNonce,
    content: content,
    mentionedAccounts: mentionedAccounts,
    replyToMessageId: replyToMessageId,
  );

  Future<ChatMessage> sendMarkdownMessage({
    required String token,
    required String targetAccount,
    required String clientNonce,
    required List<BodySendPart> content,
    List<String> mentionedAccounts = const <String>[],
    String? replyToMessageId,
  }) {
    final bool referenced =
        isValidGroupConversationId(targetAccount) ||
        (application && targetAccount.startsWith('dm:'));
    return _sendMessageRequest(
      token: token,
      targetAccount: referenced ? null : targetAccount,
      conversation: referenced ? ConversationRef.parseId(targetAccount) : null,
      clientNonce: clientNonce,
      content: content,
      mentionedAccounts: mentionedAccounts,
      replyToMessageId: replyToMessageId,
      bodyFormat: 'markdown',
    );
  }

  Future<ChatMessage> _sendMessageRequest({
    required String token,
    String? targetAccount,
    ConversationRef? conversation,
    required String clientNonce,
    required List<BodySendPart> content,
    List<String> mentionedAccounts = const <String>[],
    String? replyToMessageId,
    String? bodyFormat,
  }) async {
    if (content.isEmpty) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: '正文不能为空',
      );
    }
    validateMentionAccounts(
      mentionedAccounts,
      isGroup: conversation?.isGroup ?? false,
    );
    if (content.any(
          (part) => part is MentionSendPart || part is MentionedTextSendPart,
        ) &&
        (conversation?.isGroup != true || mentionedAccounts.isNotEmpty)) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: '行内提及仅用于群聊，不能同时传入提及账号列表',
      );
    }
    final _RawResponse response = await _send(
      'POST',
      _query('$_applicationPrefix/messages'),
      token: token,
      payload: <String, dynamic>{
        'target_account': ?targetAccount,
        if (conversation != null) 'conversation': conversation.toJson(),
        'client_nonce': clientNonce,
        'reply_to_message_id': ?replyToMessageId,
        'body_format': ?bodyFormat,
        'content': [
          for (final part in content)
            part is ImagePart ? part.toSendJson() : part.toJson(),
        ],
        if (mentionedAccounts.isNotEmpty)
          'mentioned_accounts': mentionedAccounts,
      },
    );
    _requireSuccess(response, const <int>{200});
    return ChatMessage.fromJson(
      _decodeMessages(response),
      scope: application ? conversation : null,
    );
  }

  Future<ReplyPage<UnreadReply>> listUnreadReplies({
    required String token,
    required String conversationId,
    int? beforePosition,
    int limit = 50,
  }) async {
    final data = await _replyRequest('/chat/replies/unread', token, {
      'conversation_id': conversationId,
      'before_position': ?beforePosition,
      'limit': limit,
    });
    try {
      return ReplyPage.fromJson(data, UnreadReply.fromJson);
    } on FormatException {
      throw upstreamMalformed;
    }
  }

  Future<ReplyPage<ReplyMessage>> listDirectReplies({
    required String token,
    required String originalMessageId,
    int? beforePosition,
    int limit = 50,
  }) async {
    final data = await _replyRequest('/chat/replies/direct', token, {
      'original_message_id': originalMessageId,
      'before_position': ?beforePosition,
      'limit': limit,
    });
    try {
      return ReplyPage.fromJson(data, ReplyMessage.fromJson);
    } on FormatException {
      throw upstreamMalformed;
    }
  }

  Future<Map<String, dynamic>> _replyRequest(
    String path,
    String token,
    Map<String, dynamic> payload,
  ) async {
    final response = await _send(
      'POST',
      _query(path),
      token: token,
      payload: payload,
    );
    _requireSuccess(response, const <int>{200});
    return _decodeMessages(response);
  }

  Future<ChatMessage> sendAttachment({
    required String token,
    required String targetAccount,
    required String clientNonce,
    required String mediaId,
    String? replyToMessageId,
  }) => _sendAttachmentRequest(
    token: token,
    targetAccount: targetAccount,
    clientNonce: clientNonce,
    mediaId: mediaId,
    replyToMessageId: replyToMessageId,
  );

  Future<ChatMessage> sendConversationAttachment({
    required String token,
    required ConversationRef conversation,
    required String clientNonce,
    required String mediaId,
    String? replyToMessageId,
  }) => _sendAttachmentRequest(
    token: token,
    conversation: conversation,
    clientNonce: clientNonce,
    mediaId: mediaId,
    replyToMessageId: replyToMessageId,
  );

  Future<ChatMessage> _sendAttachmentRequest({
    required String token,
    String? targetAccount,
    ConversationRef? conversation,
    required String clientNonce,
    required String mediaId,
    String? replyToMessageId,
  }) async {
    final _RawResponse response = await _send(
      'POST',
      _query('$_applicationPrefix/messages/attachments'),
      token: token,
      payload: <String, dynamic>{
        'target_account': ?targetAccount,
        if (conversation != null) 'conversation': conversation.toJson(),
        'client_nonce': clientNonce,
        'media_id': mediaId,
        'reply_to_message_id': ?replyToMessageId,
      },
    );
    _requireSuccess(response, const <int>{200});
    return ChatMessage.fromJson(
      _decodeMessages(response),
      scope: application ? conversation : null,
    );
  }

  /// One page of shared conversation history (`GET /chat/conversations/{id}/messages`).
  ///
  /// Works for both direct (`dm:<low>:<high>`) and group (`group:<hex>`)
  /// conversations using the shared `after_position` / `before_position` /
  /// `limit` paging contract.
  Future<MessagePage> conversationHistory({
    required String token,
    required ConversationRef conversation,
    int? afterPosition = 0,
    int? beforePosition,
    int limit = 50,
  }) async {
    if (afterPosition != null && beforePosition != null) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: 'before_position 与 after_position 互斥',
      );
    }
    final Uri url = _query(
      '${application ? '/chat/app' : '/chat'}/conversations/${Uri.encodeComponent(conversation.id)}/messages',
      <String, String>{
        if (application && voiceHistory) 'include_calls': 'true',
        if (beforePosition != null)
          'before_position': '$beforePosition'
        else if ((afterPosition ?? 0) > 0)
          'after_position': '$afterPosition',
        if (limit != 50) 'limit': '$limit',
      },
    );
    final _RawResponse response = await _send('GET', url, token: token);
    _requireSuccess(response, const <int>{200});
    return MessagePage.fromJson(
      _decodeMessages(response),
      scope: application ? conversation : null,
    );
  }

  /// Shared direct + active group conversations (`GET /chat/conversations`).
  Future<SharedConversationPage> sharedConversations({
    required String token,
    String afterId = '',
    int limit = 50,
  }) async {
    final Uri url = _query(
      '${application ? '/chat/app' : '/chat'}/conversations',
      <String, String>{
        if (application && voiceHistory) 'include_calls': 'true',
        if (application) 'include_refs': 'true',
        if (afterId.isNotEmpty) 'after_id': afterId,
        if (limit != 50) 'limit': '$limit',
      },
    );
    final _RawResponse response = await _send('GET', url, token: token);
    _requireSuccess(response, const <int>{200});
    return SharedConversationPage.fromJson(_decodeMessages(response));
  }

  /// Summary of direct and group conversations that currently have unread
  /// alerts for the viewer (`POST /chat/alerts/summary`).
  Future<ClientAlertSummaryPage> alertSummary({
    required String token,
    String? afterConversationId,
    int limit = mentionDefaultPageLimit,
  }) async {
    if (afterConversationId != null &&
        afterConversationId.isNotEmpty &&
        !isValidConversationId(afterConversationId)) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: '无效的会话游标',
      );
    }
    if (limit < 1 || limit > mentionMaxPageLimit) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: 'limit 必须在 1 到 100 之间',
      );
    }
    final _RawResponse response = await _send(
      'POST',
      _query(application ? '/chat/app/alerts/summary' : alertSummaryPath),
      token: token,
      payload: <String, dynamic>{
        if (afterConversationId != null && afterConversationId.isNotEmpty)
          'after_conversation_id': afterConversationId,
        if (limit != mentionDefaultPageLimit) 'limit': limit,
      },
    );
    _requireSuccess(response, const <int>{200});
    return ClientAlertSummaryPage.fromJson(_decode(response.body));
  }

  /// Reverse-ordered page of unread alerts in one direct or group
  /// conversation (`POST /chat/alerts/list`).
  Future<AlertPage> listAlerts({
    required String token,
    required ConversationRef conversation,
    int? beforePosition,
    int limit = mentionDefaultPageLimit,
  }) async {
    if (beforePosition != null && !isValidPositivePosition(beforePosition)) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: 'before_position 无效',
      );
    }
    if (limit < 1 || limit > mentionMaxPageLimit) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: 'limit 必须在 1 到 100 之间',
      );
    }
    final _RawResponse response = await _send(
      'POST',
      _query(application ? '/chat/app/alerts/list' : alertListPath),
      token: token,
      payload: <String, dynamic>{
        'conversation_id': conversation.id,
        'before_position': ?beforePosition,
        if (limit != mentionDefaultPageLimit) 'limit': limit,
      },
    );
    _requireSuccess(response, const <int>{200});
    return AlertPage.fromJson(_decode(response.body));
  }

  /// Explicitly marks foreground-visible alert messages as seen by ID
  /// (`POST /chat/alerts/mark_seen`), clearing both mention and reply alerts
  /// on each submitted message ID.
  Future<AlertCounts> markAlertsSeen({
    required String token,
    required ConversationRef conversation,
    required List<String> messageIds,
  }) async {
    if (messageIds.isEmpty ||
        messageIds.length > mentionMaxPageLimit ||
        messageIds.any((String id) => !isValidMentionMessageId(id))) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: 'message_ids 必须包含 1 到 100 个有效消息 ID',
      );
    }
    final _RawResponse response = await _send(
      'POST',
      _query(application ? '/chat/app/alerts/mark_seen' : alertMarkSeenPath),
      token: token,
      payload: <String, dynamic>{
        'conversation_id': conversation.id,
        'message_ids': messageIds,
      },
    );
    _requireSuccess(response, const <int>{200});
    return AlertCounts.fromJson(_decode(response.body));
  }

  /// Reverse-ordered page of unread mentions in one active group
  /// (`POST /chat/mentions/list`).
  Future<MentionPage> listMentions({
    required String token,
    required ConversationRef conversation,
    int? beforePosition,
    int limit = mentionDefaultPageLimit,
  }) async {
    if (!conversation.isGroup) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: '需要群会话 ID',
      );
    }
    if (beforePosition != null && !isValidPositivePosition(beforePosition)) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: 'before_position 无效',
      );
    }
    if (limit < 1 || limit > mentionMaxPageLimit) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: 'limit 必须在 1 到 100 之间',
      );
    }
    final _RawResponse response = await _send(
      'POST',
      _query(mentionListPath),
      token: token,
      payload: <String, dynamic>{
        'conversation_id': conversation.id,
        'before_position': ?beforePosition,
        if (limit != mentionDefaultPageLimit) 'limit': limit,
      },
    );
    _requireSuccess(response, const <int>{200});
    return MentionPage.fromJson(_decode(response.body));
  }

  /// One page of a pair's history.
  ///
  /// [afterPosition] and [beforePosition] are mutually exclusive; both
  /// directions return ascending items. Omitting both is the historical
  /// `after_position=0` call.
  Future<MessagePage> conversation({
    required String token,
    required String account,
    int? afterPosition = 0,
    int? beforePosition,
    int limit = 50,
  }) async {
    if (afterPosition != null && beforePosition != null) {
      throw const AuthFailure(
        status: 422,
        code: 'validation_error',
        message: 'before_position 与 after_position 互斥',
      );
    }
    final Uri url = _query(
      '/conversations/${Uri.encodeComponent(account)}/messages',
      <String, String>{
        if (beforePosition != null)
          'before_position': '$beforePosition'
        else if ((afterPosition ?? 0) > 0)
          'after_position': '$afterPosition',
        if (limit != 50) 'limit': '$limit',
      },
    );
    final _RawResponse response = await _send('GET', url, token: token);
    _requireSuccess(response, const <int>{200});
    return MessagePage.fromJson(_decodeMessages(response));
  }

  /// Existing private conversations, peer-account keyset order.
  Future<ConversationRecordPage> conversations({
    required String token,
    String afterAccount = '',
    int limit = 50,
  }) async {
    final Uri url = _query('/conversations', <String, String>{
      'after_account': afterAccount,
      if (limit != 50) 'limit': '$limit',
    });
    final _RawResponse response = await _send('GET', url, token: token);
    _requireSuccess(response, const <int>{200});
    return ConversationRecordPage.fromJson(_decodeMessages(response));
  }

  /// Direct message lookup. 404 is the uniform safe miss for absent/forbidden.
  Future<ChatMessage?> messageById({
    required String token,
    required String messageId,
  }) async {
    final _RawResponse response = await _send(
      'GET',
      _query('$_applicationPrefix/messages/${Uri.encodeComponent(messageId)}', {
        if (application && voiceHistory) 'include_calls': 'true',
      }),
      token: token,
    );
    if (response.status == 404) {
      return null;
    }
    _requireSuccess(response, const <int>{200});
    return ChatMessage.fromJson(_decodeMessages(response));
  }

  /// Direct context lookup from the same server query layer.
  Future<MessageContextRecord?> messageContext({
    required String token,
    required String messageId,
    int beforeLimit = 10,
    int afterLimit = 10,
  }) => scopedMessageContext(
    token: token,
    messageId: messageId,
    beforeLimit: beforeLimit,
    afterLimit: afterLimit,
  );

  Future<MessageContextRecord?> scopedMessageContext({
    required String token,
    required String messageId,
    int beforeLimit = 10,
    int afterLimit = 10,
    ConversationRef? conversation,
  }) async {
    final _RawResponse response = await _send(
      'GET',
      _query(
        '$_applicationPrefix/messages/${Uri.encodeComponent(messageId)}/context',
        <String, String>{
          if (application && voiceHistory) 'include_calls': 'true',
          if (beforeLimit != 10) 'before_limit': '$beforeLimit',
          if (afterLimit != 10) 'after_limit': '$afterLimit',
          if (conversation != null) 'conversation_id': conversation.id,
        },
      ),
      token: token,
    );
    if (response.status == 404) {
      return null;
    }
    _requireSuccess(response, const <int>{200});
    return MessageContextRecord.fromJson(_decodeMessages(response));
  }

  /// Returns null on 404 so a lost socket can query before retrying.
  Future<OperationResult?> getOperation({
    required String token,
    required String operationId,
  }) async {
    final _RawResponse response = await _send(
      'GET',
      _query('/operations/${Uri.encodeComponent(operationId)}'),
      token: token,
    );
    if (response.status == 404) {
      return null;
    }
    _requireSuccess(response, const <int>{200});
    return OperationResult.fromJson(_decodeMessages(response));
  }

  Future<Attachment> uploadMedia({
    required String token,
    required String targetAccount,
    required Uint8List bytes,
    required String filename,
    required String mimeType,
    String? coverMediaId,
  }) => _uploadMediaRequest(
    token: token,
    targetAccount: targetAccount,
    bytes: bytes,
    filename: filename,
    mimeType: mimeType,
    coverMediaId: coverMediaId,
  );

  Future<Attachment> uploadConversationMedia({
    required String token,
    required ConversationRef conversation,
    required Uint8List bytes,
    required String filename,
    required String mimeType,
    String? coverMediaId,
  }) => _uploadMediaRequest(
    token: token,
    conversation: conversation,
    bytes: bytes,
    filename: filename,
    mimeType: mimeType,
    coverMediaId: coverMediaId,
  );

  Future<Attachment> _uploadMediaRequest({
    required String token,
    String? targetAccount,
    ConversationRef? conversation,
    required Uint8List bytes,
    required String filename,
    required String mimeType,
    String? coverMediaId,
  }) async {
    if (bytes.length > chatMaxUploadBytes) {
      throw const AuthFailure(
        status: 413,
        code: 'payload_too_large',
        message: '文件超过 32 MiB 上限',
      );
    }
    final String safeName = _headerSafeFilename(filename);
    final String boundary =
        'bb-${DateTime.now().microsecondsSinceEpoch}-${bytes.length}';
    final BytesBuilder body = BytesBuilder(copy: false);
    void field(String name, String value) {
      body.add(utf8.encode('--$boundary\r\n'));
      body.add(
        utf8.encode('Content-Disposition: form-data; name="$name"\r\n\r\n'),
      );
      body.add(utf8.encode('$value\r\n'));
    }

    if (conversation != null) {
      field('conversation_id', conversation.id);
    } else {
      field('target_account', targetAccount!);
    }
    if (coverMediaId != null && coverMediaId.isNotEmpty) {
      field('cover_media_id', coverMediaId);
    }
    body.add(utf8.encode('--$boundary\r\n'));
    body.add(
      utf8.encode(
        'Content-Disposition: form-data; name="file"; filename="$safeName"\r\n',
      ),
    );
    body.add(utf8.encode('Content-Type: $mimeType\r\n\r\n'));
    body.add(bytes);
    body.add(utf8.encode('\r\n--$boundary--\r\n'));

    final _RawResponse response = await _sendRaw(
      'POST',
      _query('$_applicationPrefix/media'),
      token: token,
      body: body.takeBytes(),
      contentType: ContentType(
        'multipart',
        'form-data',
        parameters: <String, String>{'boundary': boundary},
      ),
      timeout: mediaTimeout,
    );
    _requireSuccess(response, const <int>{200});
    return Attachment.fromJson(_decode(response.body));
  }

  /// Byte range read used for message images, covers and downloads.
  ///
  /// [onProgress] reports received bytes and the declared total (null when the
  /// server sent no length) while the body is still streaming, so the viewer
  /// can show real progress instead of an unbounded spinner.
  Future<MediaResponse> fetchMedia({
    required String token,
    required String mediaId,
    String? range,
    String? variant,
    void Function(int received, int? total)? onProgress,
  }) async {
    final response = await _http.send(
      'GET',
      _query(
        '$_applicationPrefix/media/${Uri.encodeComponent(mediaId)}',
        variant == null || variant.isEmpty ? null : {'variant': variant},
      ),
      service: 'chat',
      timeout: mediaTimeout,
      maxBytes: maxMediaResponseBytes,
      headers: {
        HttpHeaders.authorizationHeader: 'Bearer $token',
        if (range != null && range.isNotEmpty) HttpHeaders.rangeHeader: range,
      },
      onProgress: onProgress,
    );
    if (response.status != 200 && response.status != 206) {
      throw _decodeFailure(response.status, utf8.decode(response.bytes));
    }
    return MediaResponse(
      status: response.status,
      bytes: response.bytes,
      mimeType: HttpTransport.parseContentType(
        response.headers,
        service: 'chat',
        elapsed: response.elapsed,
        status: response.status,
      ).mimeType,
      filename: _filenameFromDisposition(
        response.headers[HttpHeaders.contentDisposition],
      ),
      byteSize: response.totalBytes,
    );
  }

  /// `GET /media/{id}/metadata` (DEA-471): the shared `Media` DTO including
  /// the immutable original `byte_size`, without opening the original file or
  /// generating a thumbnail.
  Future<Attachment> fetchMediaMetadata({
    required String token,
    required String mediaId,
  }) async {
    final _RawResponse response = await _send(
      'GET',
      _query(
        '$_applicationPrefix/media/${Uri.encodeComponent(mediaId)}/metadata',
      ),
      token: token,
    );
    _requireSuccess(response, const <int>{200});
    return Attachment.fromJson(_decode(response.body));
  }

  /// Header-only probe: requests a single byte to learn the type and filename
  /// without downloading the attachment original.
  Future<MediaProbe> probeMedia({
    required String token,
    required String mediaId,
  }) async {
    final response = await _http.send(
      'GET',
      _query('$_applicationPrefix/media/${Uri.encodeComponent(mediaId)}'),
      service: 'chat',
      timeout: timeout,
      maxBytes: maxMediaResponseBytes,
      headers: {
        HttpHeaders.authorizationHeader: 'Bearer $token',
        HttpHeaders.rangeHeader: 'bytes=0-0',
      },
    );
    if (response.status != 200 && response.status != 206) {
      if (response.status == 401) throw unauthenticated;
      if (response.status == 404) {
        throw const AuthFailure(
          status: 404,
          code: 'not_found',
          message: '附件不存在或无权访问',
        );
      }
      throw _decodeFailure(response.status, utf8.decode(response.bytes));
    }
    return MediaProbe(
      mimeType: HttpTransport.parseContentType(
        response.headers,
        service: 'chat',
        elapsed: response.elapsed,
        status: response.status,
      ).mimeType,
      filename: _filenameFromDisposition(
        response.headers[HttpHeaders.contentDisposition],
      ),
      byteSize: response.totalBytes,
    );
  }

  Future<ServerEventPage> events({
    required String token,
    int afterEventId = 0,
    int limit = 100,
    bool includeGroups = false,
    bool includeCalls = false,
    bool includeNoticeChanges = false,
    bool includeFederation = false,
  }) async {
    final Uri url = _query('/events', <String, String>{
      if (afterEventId > 0) 'after_event_id': '$afterEventId',
      if (limit != 100) 'limit': '$limit',
      if (includeGroups) 'include_groups': 'true',
      if (includeCalls) 'include_calls': 'true',
      if (includeNoticeChanges) 'include_notice_changes': 'true',
      if (includeFederation) 'include_federation': 'true',
    });
    final _RawResponse response = await _send('GET', url, token: token);
    _requireSuccess(response, const <int>{200});
    return ServerEventPage.fromJson(_decode(response.body));
  }

  /// Hints only: the durable replay remains `GET /events`.
  Future<WebSocket> connectEvents(String token) =>
      connectAllEvents(token, includeGroups: false);

  /// Event-hint WebSocket with optional group and notice change events.
  Future<WebSocket> connectAllEvents(
    String token, {
    bool includeGroups = true,
    bool includeNoticeChanges = false,
    bool includeFederation = false,
    bool includeCalls = false,
    bool includeNotificationPreferences = false,
  }) async {
    final Uri ws = baseUri.replace(
      scheme: baseUri.scheme == 'https' ? 'wss' : 'ws',
      path: '/events',
      queryParameters: <String, String>{
        if (includeGroups) 'include_groups': 'true',
        if (includeNoticeChanges) 'include_notice_changes': 'true',
        if (includeFederation) 'include_federation': 'true',
        if (includeCalls) 'include_calls': 'true',
        if (includeNotificationPreferences)
          'include_notification_preferences': 'true',
      },
    );
    // Dedicated handshake client: unlike Future.timeout alone this closes a
    // stalled upgrade. Successful WebSockets detach their socket from the pool.
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      return await WebSocket.connect(
        ws.toString(),
        customClient: client,
        headers: <String, Object>{
          HttpHeaders.authorizationHeader: 'Bearer $token',
        },
      ).timeout(
        timeout,
        onTimeout: () {
          client.close(force: true);
          throw TimeoutException('WebSocket handshake deadline');
        },
      );
    } finally {
      client.close();
    }
  }

  // ------------------------------------------------------------- private ----

  String get _applicationPrefix => application ? '/chat/app' : '';

  Uri _query(String path, [Map<String, String>? params]) {
    final Uri base = baseUri.resolve(path);
    if (params == null || params.isEmpty) {
      return base;
    }
    return base.replace(queryParameters: params);
  }

  Future<_RawResponse> _send(
    String method,
    Uri url, {
    required String token,
    Map<String, dynamic>? payload,
  }) {
    List<int>? body;
    if (payload != null) {
      body = utf8.encode(jsonEncode(payload));
    }
    return _sendRaw(
      method,
      url,
      token: token,
      body: body,
      contentType: payload == null ? null : ContentType.json,
      timeout: timeout,
    );
  }

  Future<_RawResponse> _sendRaw(
    String method,
    Uri url, {
    required String token,
    List<int>? body,
    ContentType? contentType,
    required Duration timeout,
    int maxBytes = maxJsonBytes,
  }) async {
    final response = await _http.send(
      method,
      url,
      service: 'chat',
      timeout: timeout,
      maxBytes: maxBytes,
      headers: {
        HttpHeaders.authorizationHeader: 'Bearer $token',
        'X-BB-Message-Association': '1',
        if (body != null)
          HttpHeaders.contentTypeHeader: (contentType ?? ContentType.json)
              .toString(),
      },
      retryRead: method == 'GET',
      body: body,
    );
    return _RawResponse(
      response.status,
      utf8.decode(response.bytes, allowMalformed: true),
      retryAfterSeconds: int.tryParse(response.headers['retry-after'] ?? ''),
      association: response.headers['x-bb-message-association'] == '1',
    );
  }

  Map<String, dynamic> _decodeMessages(_RawResponse response) {
    final value = _decode(response.body);
    // Only a negotiated response can supply association evidence.
    if (!response.association) {
      void strip(Object? node) {
        if (node is Map<String, dynamic>) {
          if (node.containsKey('sender_account') &&
              (node.containsKey('target_account') ||
                  node.containsKey('conversation'))) {
            node.remove('operation_id');
          }
          for (final child in node.values) {
            strip(child);
          }
        } else if (node is List) {
          for (final child in node) {
            strip(child);
          }
        }
      }

      strip(value);
    }
    return value;
  }

  Map<String, dynamic> _decode(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    } on FormatException {
      // Fall through.
    }
    throw upstreamMalformed;
  }

  void _requireSuccess(_RawResponse response, Set<int> allowed) {
    if (allowed.contains(response.status)) {
      return;
    }
    throw _decodeFailure(
      response.status,
      response.body,
      retryAfterSeconds: response.retryAfterSeconds,
    );
  }

  AuthFailure _decodeFailure(
    int status,
    String rawBody, {
    int? retryAfterSeconds,
  }) {
    try {
      final Object? decoded = jsonDecode(rawBody);
      if (decoded is Map<String, dynamic>) {
        final Object? error = decoded['error'];
        if (error is Map<String, dynamic>) {
          final Object? code = error['code'];
          final Object? message = error['message'];
          final Object? rawFields = error['fields'];
          if (code is String && message is String) {
            final List<AuthFieldError> fields = <AuthFieldError>[];
            if (rawFields is List) {
              for (final Object? entry in rawFields) {
                try {
                  fields.add(AuthFieldError.fromJson(entry));
                } on FormatException {
                  // Ignore malformed field entries.
                }
              }
            }
            return AuthFailure(
              status: status,
              code: code,
              message: message,
              fields: fields,
              retryAfterSeconds: retryAfterSeconds,
              sendCapability: SendCapability.parseOptional(
                decoded['send_capability'],
              ),
            );
          }
        }
      }
    } on FormatException {
      // Fall through.
    }
    if (status == 401) {
      return unauthenticated;
    }
    return upstreamMalformed;
  }

  static String _headerSafeFilename(String name) {
    final String base = name.replaceAll(RegExp(r'[\r\n"\\/]'), '_').trim();
    return base.isEmpty ? 'attachment' : base;
  }

  static String? _filenameFromDisposition(String? header) {
    if (header == null || header.isEmpty) {
      return null;
    }
    final RegExp extended = RegExp(
      r"filename\*=UTF-8''([^;]+)",
      caseSensitive: false,
    );
    final Match? star = extended.firstMatch(header);
    if (star != null) {
      try {
        final String decoded = Uri.decodeComponent(star.group(1)!);
        return decoded.isEmpty ? null : decoded;
      } on ArgumentError {
        // Fall through to the plain filename.
      }
    }
    final RegExp plain = RegExp(r'filename="?([^";]+)"?', caseSensitive: false);
    final Match? match = plain.firstMatch(header);
    final String? value = match?.group(1)?.trim();
    return (value == null || value.isEmpty) ? null : value;
  }
}

class _RawResponse {
  const _RawResponse(
    this.status,
    this.body, {
    this.retryAfterSeconds,
    this.association = false,
  });

  final bool association;

  final int status;
  final String body;
  final int? retryAfterSeconds;
}

/// Media bytes plus the server's content headers.
class MediaResponse {
  const MediaResponse({
    required this.status,
    required this.bytes,
    required this.mimeType,
    this.filename,
    this.byteSize,
  });

  final int status;
  final Uint8List bytes;
  final String mimeType;
  final String? filename;
  final int? byteSize;
}

/// Metadata probe result (no attachment original kept).
class MediaProbe {
  const MediaProbe({required this.mimeType, this.filename, this.byteSize});

  final String mimeType;
  final String? filename;

  /// Original size learned from `Content-Range`/`Content-Length` without
  /// downloading the bytes.
  final int? byteSize;
}

/// One durable server event. Only IDs/positions/access state; never bodies.
class ServerEvent {
  const ServerEvent({
    required this.eventId,
    required this.type,
    required this.occurredAt,
    this.messageId = '',
    this.peerAccount = '',
    this.position = 0,
    this.conversation,
    this.active,
    this.membershipRevision,
    this.historyThrough,
    this.notificationId = '',
    this.announcementId,
    this.action,
    this.errorCode,
    this.call,
    this.voiceAddress,
    this.targetRef,
    this.resource,
    this.resourceRevision,
  });

  final int eventId;
  final String type;
  final DateTime occurredAt;
  final String messageId;
  final String peerAccount;
  final int position;
  final ConversationRef? conversation;
  final bool? active;
  final int? membershipRevision;
  final int? historyThrough;
  final String notificationId;
  final String? announcementId;
  final String? action;
  final String? errorCode;
  final VoiceCall? call;
  final VoiceEventAddress? voiceAddress;
  final FederationRef? targetRef;
  final Map<String, dynamic>? resource;
  final int? resourceRevision;

  bool get invalidatesMessageMedia =>
      type == 'message.deleted' || type == 'message.recalled';
  bool get isRecallAttempt =>
      type == 'message.recall_pending' || type == 'message.recall_failed';

  bool get isAccessChanged => type == 'conversation.access_changed';

  bool get isNotificationAvailable => type == 'notification.available';

  bool get isNoticeEvent =>
      isNotificationAvailable || type == 'notification.changed';

  bool get isGroupMessage =>
      _isMessageAvailable && (conversation?.isGroup ?? false);

  bool get isDirectMessage =>
      _isMessageAvailable && !(conversation?.isGroup ?? false);

  bool get _isMessageAvailable =>
      type == 'message.available' || type == 'federation.message_available';

  factory ServerEvent.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('event must be an object');
    }
    final Object? eventId = json['event_id'];
    final Object? type = json['type'];
    final Object? occurredAt = json['occurred_at'];
    if (eventId is! int || type is! String || occurredAt is! String) {
      throw const FormatException('event has invalid fields');
    }
    final DateTime? timestamp = DateTime.tryParse(occurredAt);
    if (timestamp == null) {
      throw const FormatException('event occurred_at is invalid');
    }

    if (type == 'call.incoming' || type == 'call.changed') {
      final address = VoiceEventAddress.fromJson(json);
      return ServerEvent(
        eventId: eventId,
        type: type,
        occurredAt: timestamp.toUtc(),
        call: VoiceCall.fromJson(json['call'] as Map<String, dynamic>),
        conversation: address.conversation,
        voiceAddress: address,
      );
    }

    final kind = LocalEventType.tryParse(type);
    if (kind == LocalEventType.federatedMessageAvailable) {
      final scope = ConversationRef.fromJson(json['conversation']);
      final ref = FederationRef.fromJson(json['target_ref']);
      final message = json['message_id'];
      final position = json['position'];
      final revision = json['membership_revision'];
      if (scope.type != ref.type ||
          message is! String ||
          !isValidMessageId(message) ||
          position is! int ||
          position < 1 ||
          (scope.isGroup
              ? revision is! int || revision < 1
              : revision != null)) {
        throw const FormatException('Invalid federated message event');
      }
      return ServerEvent(
        eventId: eventId,
        type: type,
        occurredAt: timestamp.toUtc(),
        conversation: scope,
        targetRef: ref,
        messageId: message,
        position: position,
        membershipRevision: revision as int?,
      );
    }
    if (kind?.federated == true) {
      final raw = json['resource'];
      final revision = json['revision'];
      if (revision is! int || revision < 0 || raw is! Map<String, dynamic>) {
        throw const FormatException('Invalid federated resource event');
      }
      final Map<String, dynamic> resource;
      if (kind == LocalEventType.mediaRevoked) {
        resource = MediaResourceRef.fromJson(raw).toJson();
      } else if (kind == LocalEventType.spaceChanged ||
          kind == LocalEventType.spaceAccessRevoked) {
        final instance = raw['instance_id'];
        final post = raw['post_id'];
        if (raw.length != 2 ||
            instance is! String ||
            !federationInstancePattern.hasMatch(instance) ||
            post is! String ||
            !isValidMessageId(post) ||
            revision == 0) {
          throw const FormatException('Invalid Space resource event');
        }
        resource = Map.unmodifiable(raw);
      } else {
        final ref = FederationRef.fromJson(raw);
        if (ref.type != ConversationType.direct) {
          throw const FormatException('Invalid profile resource event');
        }
        resource = ref.toJson();
      }
      return ServerEvent(
        eventId: eventId,
        type: type,
        occurredAt: timestamp.toUtc(),
        resource: resource,
        resourceRevision: revision,
      );
    }

    if (type == 'notification.available' || type == 'notification.changed') {
      final Object? notificationId = json['notification_id'];
      if (notificationId is! String || notificationId.isEmpty) {
        throw const FormatException('notification event has invalid fields');
      }
      return ServerEvent(
        eventId: eventId,
        type: type,
        occurredAt: timestamp.toUtc(),
        notificationId: notificationId,
      );
    }

    if (type == 'message.deleted' ||
        type == 'message.recalled' ||
        type == 'message.recall_pending' ||
        type == 'message.recall_failed') {
      final messageId = json['message_id'];
      if (messageId is! String || messageId.isEmpty) {
        throw const FormatException(
          'message invalidation is missing message_id',
        );
      }
      return ServerEvent(
        eventId: eventId,
        type: type,
        occurredAt: timestamp.toUtc(),
        conversation: ConversationRef.fromJson(json['conversation']),
        messageId: messageId,
        errorCode: json['error_code'] as String?,
      );
    }

    if (type == 'group.announcement_changed') {
      final announcementId = json['announcement_id'];
      final action = json['action'];
      if (announcementId is! String ||
          !isValidMessageId(announcementId) ||
          !const {'publish', 'update', 'delete'}.contains(action)) {
        throw const FormatException('invalid announcement event');
      }
      return ServerEvent(
        eventId: eventId,
        type: type,
        occurredAt: timestamp.toUtc(),
        conversation: ConversationRef.fromJson(
          json['conversation'],
          requireGroup: true,
        ),
        announcementId: announcementId,
        action: action as String,
      );
    }

    if (type == 'conversation.access_changed') {
      final ConversationRef conversation = ConversationRef.fromJson(
        json['conversation'],
        requireGroup: true,
      );
      final Object? active = json['active'];
      final Object? membershipRevision = json['membership_revision'];
      final Object? historyThrough = json['history_through'];
      if (active is! bool ||
          membershipRevision is! int ||
          membershipRevision < 1 ||
          historyThrough is! int ||
          historyThrough < 0) {
        throw const FormatException('access event has invalid fields');
      }
      return ServerEvent(
        eventId: eventId,
        type: type,
        occurredAt: timestamp.toUtc(),
        conversation: conversation,
        active: active,
        membershipRevision: membershipRevision,
        historyThrough: historyThrough,
      );
    }

    final Object? messageId = json['message_id'];
    final Object? position = json['position'];
    if (messageId is! String || position is! int) {
      throw const FormatException('message event has invalid fields');
    }
    final Object? rawConversation = json['conversation'];
    if (rawConversation != null) {
      final ConversationRef conversation = ConversationRef.fromJson(
        rawConversation,
        requireGroup: true,
      );
      final Object? membershipRevision = json['membership_revision'];
      if (membershipRevision is! int || membershipRevision < 1) {
        throw const FormatException(
          'group message event missing membership_revision',
        );
      }
      return ServerEvent(
        eventId: eventId,
        type: type,
        occurredAt: timestamp.toUtc(),
        messageId: messageId,
        position: position,
        conversation: conversation,
        membershipRevision: membershipRevision,
      );
    }

    final Object? peer = json['peer_account'];
    if (peer is! String) {
      throw const FormatException('event has invalid fields');
    }
    return ServerEvent(
      eventId: eventId,
      type: type,
      occurredAt: timestamp.toUtc(),
      messageId: messageId,
      peerAccount: peer,
      position: position,
    );
  }
}

class ServerEventPage {
  const ServerEventPage({
    required this.items,
    required this.nextEventId,
    required this.hasMore,
  });

  final List<ServerEvent> items;
  final int nextEventId;
  final bool hasMore;

  factory ServerEventPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        json['next_event_id'] is! int ||
        json['has_more'] is! bool) {
      throw const FormatException('event page has invalid fields');
    }
    return ServerEventPage(
      items: List<ServerEvent>.unmodifiable(
        (json['items'] as List).map(ServerEvent.fromJson),
      ),
      nextEventId: json['next_event_id'] as int,
      hasMore: json['has_more'] as bool,
    );
  }
}
