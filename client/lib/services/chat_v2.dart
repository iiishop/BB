import 'dart:convert';
import 'dart:typed_data';

import '../models/auth_models.dart';
import '../models/chat_models.dart';
import '../models/group_models.dart';
import '../models/mention_models.dart';
import '../models/profile_models.dart';
import '../models/reply_models.dart';
import '../models/voice_call.dart';
import 'auth_session.dart';
import 'chat_api_client.dart';
import 'chat_query.dart';
import 'chat_delivery_remote.dart';
import 'chat_service.dart';
import 'client_identity.dart';
import '../validation/profile_rules.dart';
import 'media_source.dart';
import 'profile_service.dart';

part 'chat_v2_group_routes.dart';

/// Local-client v2 protocol (shared contract `dea467-local-v2`).
///
/// Only the client LocalAuthServer implements these routes; `server/contract`
/// is where the machine-readable wire schema lives. Requests are parsed
/// strictly before any side effect: unknown fields, explicit null and wrong
/// types are 422, then 401, then expected_auth/expected_identity, then the
/// owner capability, then business validation.
class ChatV2Router {
  ChatV2Router({required this.session, required this.chat, this.profile});

  final AuthSession session;
  final ChatService? chat;
  final ProfileGateway? profile;

  static const String _contract = v2Contract;
  static const String _ownerHeader = v2OwnerHeader;
  static const String _serverReadinessFeature = 'server_readiness';

  static const _voiceLookup = <String>{'expected_identity', 'peer', 'call_id'};
  static const _voiceActions = {'accept', 'reject', 'busy', 'cancel', 'hangup'};
  static const _voiceRoutes = {
    '/v2/calls/status': 'status',
    '/v2/calls/control': 'control',
    '/v2/calls/operation': 'operation',
  };
  static const Map<String, Set<String>> _fields = <String, Set<String>>{
    ..._groupFields,
    '/v2/calls/status': _voiceLookup,
    '/v2/calls/control': {
      ..._voiceLookup, 'operation_id', 'action', 'state_version',
      'ice_generation', 'expires_at',
    },
    '/v2/calls/operation': {'expected_identity', 'peer', 'operation_id'},
    '/v2/protocol/negotiate': <String>{'supported_versions', 'want_features'},
    '/v2/status': <String>{'include_server_readiness'},
    '/v2/consumers/create': <String>{'expected_auth', 'session_id'},
    '/v2/consumers/get': <String>{'expected_auth', 'consumer_id'},
    '/v2/consumers/bind': <String>{
      'expected_auth',
      'consumer_id',
      'expected_binding_revision',
      'session_id',
    },
    '/v2/profile/view_avatar': <String>{
      'expected_identity',
      'account',
      'user_ref',
    },
    '/v2/profile/update_avatar': <String>{
      'expected_identity',
      'path',
      'url',
      'base64',
    },
    '/v2/profile/view_cover': <String>{
      'expected_identity',
      'account',
      'user_ref',
    },
    '/v2/profile/view_nickname': <String>{
      'expected_identity',
      'account',
      'user_ref',
    },
    '/v2/profile/update_cover': <String>{'expected_identity', 'base64'},
    '/v2/profile/update_nickname': <String>{'expected_identity', 'value'},
    '/v2/profile/view_signature': <String>{
      'expected_identity',
      'account',
      'user_ref',
    },
    '/v2/profile/update_signature': <String>{'expected_identity', 'value'},
    '/v2/chat/list_conversations': <String>{
      'expected_identity',
      'after_account',
      'order',
      'unread_only',
      'cursor',
      'limit',
      'federation',
    },
    '/v2/chat/list_unread_mention_groups': <String>{
      'expected_identity',
      'after_conversation_id',
      'limit',
    },
    '/v2/chat/list_unread_mentions': <String>{
      'expected_identity',
      'conversation_id',
      'before_position',
      'limit',
    },
    '/v2/chat/list_unread_replies': <String>{
      'expected_identity',
      'conversation_id',
      'before_position',
      'limit',
    },
    '/v2/chat/list_direct_replies': <String>{
      'expected_identity',
      'original_message_id',
      'before_position',
      'limit',
    },
    '/v2/chat/get_message': <String>{'expected_identity', 'message_id'},
    '/v2/chat/get_context': <String>{
      'expected_identity',
      'message_id',
      'conversation',
      'before_limit',
      'after_limit',
    },
    '/v2/chat/list_users': <String>{
      'expected_identity',
      'after_account',
      'limit',
      'number',
      'federation',
    },
    '/v2/chat/send_message': <String>{
      'body_format',
      'expected_identity',
      'target_account',
      'conversation',
      'target_ref',
      'operation_id',
      'content',
    },
    '/v2/chat/send_group_mention': <String>{
      'body_format',
      'expected_identity',
      'conversation',
      'operation_id',
      'content',
    },
    '/v2/chat/send_reply': <String>{
      'body_format',
      'expected_identity',
      'conversation',
      'reply_to_message_id',
      'operation_id',
      'content',
    },
    '/v2/chat/send_attachment': <String>{
      'expected_identity',
      'target_account',
      'conversation',
      'target_ref',
      'operation_id',
      'source',
      'cover',
    },
    '/v2/chat/read_messages': <String>{
      'expected_identity',
      'unread_only',
      'account',
      'conversation',
      'target_ref',
      'after_position',
      'before_position',
      'limit',
    },
    '/v2/chat/wait_messages': <String>{
      'expected_identity',
      'account',
      'conversation',
      'target_ref',
      'seen_position',
      'timeout',
    },
    '/v2/chat/ack_messages': <String>{
      'expected_identity',
      'account',
      'conversation',
      'target_ref',
      'through_position',
    },
    '/v2/chat/consumption': <String>{
      'expected_identity',
      'account',
      'conversation',
      'target_ref',
    },
    '/v2/chat/confirm_presentation': <String>{
      'expected_identity',
      'attempt_id',
      'request_digest',
      'receipt_ids',
    },
    '/v2/operations/get': <String>{'expected_identity', 'operation_id'},
    '/v2/downloads/start': <String>{
      'expected_identity',
      'operation_id',
      'media_id',
      'source_ref',
      'directory',
    },
    '/v2/downloads/get': <String>{'expected_identity', 'task_id'},
    '/v2/notifications/get': <String>{'expected_identity'},
    '/v2/notifications/set': <String>{'expected_identity', 'enabled'},
    '/v2/notifications/changes': <String>{
      'expected_identity',
      'after_cursor',
      'through_cursor',
      'limit',
      'retry_cursors',
      'federation',
    },
    '/v2/events/subscribe': <String>{
      'expected_identity',
      'peer_account',
      'conversation',
      'discover',
      'target_ref',
    },
    '/v2/events/read': <String>{
      'include_calls',
      'peer_account',
      'conversation',
      'expected_identity',
      'after_cursor',
      'limit',
      'federation',
    },
    '/v2/events/wait': <String>{
      'include_calls',
      'peer_account',
      'conversation',
      'expected_identity',
      'after_cursor',
      'limit',
      'timeout',
      'federation',
    },
  };

  static const Map<String, int> _statusByCode = <String, int>{
    'call_protocol_unsupported': 426,
    'call_not_found': 404,
    'call_operation_not_found': 404,
    'call_stale': 409,
    'call_ended': 409,
    'call_expired': 409,
    'call_action_conflict': 409,
    'call_device_not_selected': 403,
    'call_idempotency_conflict': 409,
    'pairing_changed': 409,
    'validation_error': 422,
    'unsupported_version': 426,
    'unauthenticated': 401,
    'stale_identity': 409,
    'stale_binding': 409,
    'consumption_gap': 409,
    'idempotency_conflict': 409,
    'not_found': 404,
    'group_receipt_expired': 404,
    'forbidden': 403,
    'action_unavailable': 409,
    'group_unavailable': 409,
    'message_already_recalled': 409,
    'recall_window_elapsed': 409,
    'storage_unavailable': 503,
    'upstream_unavailable': 502,
    'upstream_timeout': 504,
    'sender_server_offline': 503,
    'payload_too_large': 413,
    'unsupported_media_type': 415,
  };

  static const Map<String, String> _messageByCode = <String, String>{
    'call_protocol_unsupported': '对方服务暂不支持语音通话',
    'call_not_found': '当前范围内不存在该通话',
    'call_operation_not_found': '当前范围内不存在该操作',
    'call_stale': '请重新读取通话状态',
    'call_ended': '通话已结束',
    'call_expired': '通话信令已过期',
    'call_action_conflict': '当前通话状态无法执行此操作',
    'call_device_not_selected': '通话已由其他设备处理',
    'call_idempotency_conflict': '同一操作 ID 的意图已改变',
    'pairing_changed': '服务配对已变化',
    'validation_error': '输入有误',
    'unsupported_version': '没有共同协议版本',
    'unauthenticated': '请重新登录',
    'stale_identity': '身份已变化，请重新登录或显式重绑',
    'stale_binding': '消费者能力或绑定不匹配',
    'consumption_gap': '该消费者缺少连续展示确认',
    'idempotency_conflict': '同一操作 ID 的意图已改变',
    'not_found': '当前范围内不存在',
    'group_receipt_expired': '群展示凭据已失效',
    'forbidden': '当前角色无权执行该操作',
    'action_unavailable': '该通知操作已不可用',
    'group_unavailable': '该群已不可用',
    'message_already_recalled': '消息已撤回',
    'recall_window_elapsed': '已超过撤回时限',
    'storage_unavailable': '客户端存储不可用',
    'upstream_unavailable': '上游结果不确定，请先对账',
    'upstream_timeout': '上游超时，结果不确定',
    'sender_server_offline': '暂不可下载（发件服务器离线）',
    'payload_too_large': '请求体过大',
    'unsupported_media_type': '媒体格式不受支持',
  };

  /// Handles one strict v2 request. The returned body is already the contract
  /// envelope: `{identity,result}`, a bootstrap DTO, or `{error:{...}}`.
  Future<({int status, Map<String, dynamic> body})> handle({
    required String path,
    required String? ownerKey,
    required Map<String, dynamic> body,
  }) async {
    try {
      return await _dispatch(path, ownerKey, body);
    } on _V2Error catch (failure) {
      return (status: failure.status, body: _error(failure));
    } on AuthFailure catch (failure) {
      return _fromFailure(failure, path);
    } on FormatException {
      return (
        status: 422,
        body: _error(
          _V2Error(422, 'validation_error', _messageByCode['validation_error']!),
        ),
      );
    } catch (_) {
      return (
        status: 503,
        body: _error(
          _V2Error(
            503,
            'storage_unavailable',
            _messageByCode['storage_unavailable']!,
          ),
        ),
      );
    }
  }

  Future<({int status, Map<String, dynamic> body})> _dispatch(
    String path,
    String? ownerKey,
    Map<String, dynamic> raw,
  ) async {
    final Set<String> allowed = _fields[path] ?? const <String>{};
    if (!_fields.containsKey(path)) {
      throw _V2Error(404, 'not_found', _messageByCode['not_found']!);
    }
    final _Request request = _Request(raw, allowed);
    // Strict schema first: unknown keys and every required/typed field are
    // validated before any auth or side effect.
    request.check();

    if (path == '/v2/protocol/negotiate') {
      final List<dynamic> versions = request.list('supported_versions', 1, 8);
      final List<int> parsed = <int>[];
      for (final Object? value in versions) {
        if (value is! int) {
          throw _V2Error(
            422,
            'validation_error',
            _messageByCode['validation_error']!,
            <String>['supported_versions'],
          );
        }
        parsed.add(value);
      }
      if (!parsed.contains(2)) {
        throw _V2Error(
          426,
          'unsupported_version',
          _messageByCode['unsupported_version']!,
        );
      }
      final requested = request.contains('want_features')
          ? request.opaqueList('want_features', 0, 16)
          : null;
      return (
        status: 200,
        body: <String, dynamic>{
          'selected_version': 2,
          'contract': _contract,
          'owner_header': _ownerHeader,
          if (requested != null)
            'features': [
              if (chat != null && requested.contains(_serverReadinessFeature))
                _serverReadinessFeature,
              if (chat?.applicationApi != null)
                for (final feature in const {
                  'directory_refs',
                  'space_federation',
                  'federation_events',
                })
                  if (requested.contains(feature)) feature,
            ],
        },
      );
    }

    if (path == '/v2/status') {
      final inspect = request.boolean('include_server_readiness', false);
      final identity = inspect ? _requireLogin() : session.identity;
      Map<String, dynamic>? readiness;
      if (inspect) {
        final api = _requireChat().api;
        try {
          readiness = await api.serverReadiness(token: identity!.token);
        } finally {
          if (!session.isCurrent(identity)) throw staleIdentity;
        }
      }
      return (
        status: 200,
        body: <String, dynamic>{
          'protocol_version': 2,
          'auth': identity == null
              ? null
              : <String, dynamic>{
                  'account': identity.account,
                  'auth_generation': identity.authGeneration,
                },
          if (inspect) _serverReadinessFeature: readiness,
        },
      );
    }

    final _Args args = _parse(path, request);
    final ChatService service = _requireChat();
    final AuthIdentity current = _requireLogin();
    if (path.startsWith('/v2/consumers/')) {
      final _ExpectedAuth expectedAuth = args.expectedAuth!;
      if (expectedAuth.account != current.account ||
          expectedAuth.authGeneration != current.authGeneration) {
        throw staleIdentity;
      }
    }
    final String ownerHash = _ownerHash(ownerKey);

    if (path == '/v2/consumers/create') {
      final ConsumerBinding binding = await service.enrollConsumer(
        ownerKeyHash: ownerHash,
        sessionId: args.sessionId!,
      );
      return (status: 200, body: _binding(binding, current));
    }
    if (path == '/v2/consumers/get') {
      final ConsumerBinding binding = await service.consumerForOwner(
        ownerKeyHash: ownerHash,
        consumerId: args.consumerId!,
      );
      return (status: 200, body: _binding(binding, current));
    }
    if (path == '/v2/consumers/bind') {
      final ConsumerBinding binding = await service.bindConsumerOwner(
        ownerKeyHash: ownerHash,
        consumerId: args.consumerId!,
        expectedBindingRevision: args.revision!,
        sessionId: args.sessionId!,
      );
      return (status: 200, body: _binding(binding, current));
    }

    // All business routes carry the four-field expected_identity.
    final ExpectedIdentity expected = args.expectedIdentity!;
    final ({AuthIdentity identity, ConsumerBinding binding}) context =
        await service.requireIdentity(expected);
    // Consumer id alone is not authority: business calls must prove the same
    // local owner capability that enrolled the consumer.
    if (context.binding.ownerKeyHash.isEmpty ||
        context.binding.ownerKeyHash != ownerHash) {
      throw staleBinding('消费者能力或归属不匹配');
    }

    if (_voiceRoutes[path] case final action?) {
      return _queryReply(expected, service, context.identity, context.binding,
        (_) async {
          final response = await service.api.voiceRequest(
            context.identity.token, action, args.values,
          );
          try {
            if (action == 'status') return VoiceCall.fromJson(response).toJson();
            final operationId = response['operation_id'];
            final collision = response['collision'];
            if (operationId != args.values['operation_id'] || collision is! bool) {
              throw const FormatException('Invalid call operation');
            }
            return {
              'operation_id': operationId,
              'call': VoiceCall.fromJson(response['call'] as Map<String, dynamic>).toJson(),
              'collision': collision,
            };
          } catch (_) {
            throw upstreamMalformed;
          }
        },
      );
    }

    if (_groupFields.containsKey(path)) {
      return _queryReply(expected, service, context.identity, context.binding,
        (_) => _dispatchGroup(path, service, context.identity, args),
      );
    }

    final userRef = args.values['user_ref'] as FederationRef?;
    if (userRef != null) {
      return _queryReply(
        expected,
        service,
        context.identity,
        context.binding,
        (_) => _viewFederatedProfile(path, service, context.identity, userRef),
      );
    }
    final legacyNumber = switch (path) {
      '/v2/chat/send_message' || '/v2/chat/send_attachment' => 'target_account',
      '/v2/chat/read_messages' ||
      '/v2/chat/wait_messages' ||
      '/v2/chat/ack_messages' ||
      '/v2/chat/consumption' ||
      '/v2/profile/view_avatar' ||
      '/v2/profile/view_cover' ||
      '/v2/profile/view_nickname' ||
      '/v2/profile/view_signature' => 'account',
      '/v2/events/subscribe' => 'peer_account',
      _ => null,
    };
    final selector = raw[legacyNumber];
    if (legacyNumber != null && selector is String) {
      await _guardDirectoryNumber(
        service,
        context.identity,
        selector,
        legacyNumber,
      );
      await _ensureBindingCurrent(service, context.identity, context.binding);
    }
    final targetRef = args.values['target_ref'] as FederationRef?;
    ConversationRef? resolvedConversation;
    if (targetRef != null) {
      final api = service.applicationApi;
      if (api == null) throw upstreamMalformed;
      final address = await api.resolveDirectoryRef(
        token: context.identity.token,
        target: targetRef,
      );
      final conversation = resolvedConversation = address.conversation;
      await _ensureBindingCurrent(service, context.identity, context.binding);
      final target =
          conversation.directPeerFor(expected.account) ?? conversation.id;
      final field = switch (path) {
        '/v2/chat/send_message' ||
        '/v2/chat/send_attachment' => 'target_account',
        '/v2/events/subscribe' => 'peer_account',
        _ => 'account',
      };
      args.values[field] = target;
    }

    switch (path) {
      case '/v2/profile/view_avatar':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          final AvatarImage image = await _profileGateway().loadAvatar(
            account: args.values['account'] as String?,
            captured: context.identity,
          );
          return <String, dynamic>{
            'account': image.account,
            'mime_type': image.mimeType,
            'data': base64Encode(image.bytes),
            'avatar_version': image.version,
          };
        });
      case '/v2/profile/update_avatar':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          final ({String source, String value}) input =
              args.values['avatar_source']
                  as ({String source, String value});
          final ProfileGateway gateway = _profileGateway();
          final AvatarInfo info = switch (input.source) {
            'path' => await gateway.updateAvatarFromPath(
              input.value,
              captured: context.identity,
            ),
            'url' => await gateway.updateAvatarFromUrl(
              input.value,
              captured: context.identity,
            ),
            _ => await gateway.updateAvatarFromBase64(
              input.value,
              captured: context.identity,
            ),
          };
          return info.toJson();
        });
      case '/v2/profile/view_cover':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          final CoverImage image = await _profileGateway().loadCover(
            account: args.values['account'] as String?,
            captured: context.identity,
          );
          return <String, dynamic>{
            'account': image.account,
            'cover_url': image.coverUrl,
            'cover_version': image.version,
            'mime_type': image.mimeType,
            'data': base64Encode(image.bytes),
            'is_default': image.isDefault,
          };
        });
      case '/v2/profile/update_cover':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          // Uploads always target the logged-in owner: the route has no
          // `account` field, so a caller cannot write someone else's cover.
          final CoverInfo info = await _profileGateway().updateCoverFromBytes(
            args.values['cover_bytes'] as Uint8List,
            captured: context.identity,
          );
          return info.toJson();
        });
      case '/v2/profile/view_nickname':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          final String? requested = args.values['account'] as String?;
          final String account = requested ?? context.identity.account;
          final String username = await _profileGateway().viewNickname(
            account: requested,
            captured: context.identity,
          );
          return <String, dynamic>{
            'account': account,
            'username': username,
          };
        });
      case '/v2/profile/update_nickname':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          final String username = await _profileGateway().updateNickname(
            args.values['value'] as String,
            captured: context.identity,
          );
          return <String, dynamic>{
            'account': context.identity.account,
            'username': username,
          };
        });
      case '/v2/profile/view_signature':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          final String? requested = args.values['account'] as String?;
          final String account = requested ?? context.identity.account;
          final String? signature = await _profileGateway().viewSignature(
            account: requested,
            captured: context.identity,
          );
          return <String, dynamic>{
            'account': account,
            'signature': signature,
          };
        });
      case '/v2/profile/update_signature':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          final String? signature = await _profileGateway().updateSignature(
            args.values['value'] as String?,
            captured: context.identity,
          );
          return <String, dynamic>{
            'account': context.identity.account,
            'signature': signature,
          };
        });
      case '/v2/chat/list_conversations':
        return _queryReply(expected, service, context.identity, context.binding,
          (_) => service.listConversationsFor(
            context.identity, expected,
            afterAccount: (args.values['after_account'] as String?) ?? '',
            limit: (args.values['limit'] as int?) ?? 50,
            includeFederation: args.values['federation'] == true,
            order: args.values['order'] as String,
            unreadOnly: args.values['unread_only'] as bool,
            cursor: args.values['cursor'] as String?,
          ));
      case '/v2/chat/list_unread_mention_groups':
        return _queryReply(
          expected,
          service,
          context.identity,
          context.binding,
          (_) async {
            final page = await service.sharedConversations.listAlertSummary(
              afterConversationId:
                  args.values['after_conversation_id'] as String?,
              limit: args.values['limit'] as int,
              captured: context.identity,
            );
            return <String, dynamic>{
              'items': [
                for (final item in page.items)
                  <String, dynamic>{
                    'conversation_id': item.conversationId,
                    'display_name': item.displayName,
                    ...item.counts.toJson(),
                  },
              ],
              'next_cursor': page.nextCursor,
            };
          },
        );
      case '/v2/chat/list_unread_mentions':
        return _queryReply(
          expected,
          service,
          context.identity,
          context.binding,
          (_) async {
            final page = await service.sharedConversations.listGroupMentions(
              conversation: ConversationRef.group(args.values['conversation_id'] as String),
              beforePosition: args.values['before_position'] as int?,
              limit: args.values['limit'] as int,
              captured: context.identity,
            );
            return page.toJson();
          },
        );
      case '/v2/chat/list_unread_replies':
        return _queryReply(
          expected,
          service,
          context.identity,
          context.binding,
          (_) async {
            final page = await service.sharedConversations.listUnreadReplies(
              conversationId: args.values['conversation_id'] as String,
              beforePosition: args.values['before_position'] as int?,
              limit: args.values['limit'] as int,
              captured: context.identity,
            );
            return page.toJson((UnreadReply item) => item.toJson());
          },
        );
      case '/v2/chat/list_direct_replies':
        return _queryReply(
          expected,
          service,
          context.identity,
          context.binding,
          (_) async {
            final page = await service.sharedConversations.listDirectReplies(
              originalMessageId: args.values['original_message_id'] as String,
              beforePosition: args.values['before_position'] as int?,
              limit: args.values['limit'] as int,
              captured: context.identity,
            );
            return page.toJson((ReplyMessage item) => item.toJson());
          },
        );
      case '/v2/chat/get_message':
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          final messageId = args.values['message_id'] as String;
          final projected = service.applicationApi;
          final anchor = projected == null ? null : await service.query.getContext(
            messageId: messageId, beforeLimit: 0, afterLimit: 0, projection: projected,
          );
          final ChatMessage? message = projected == null
            ? await service.query.messageById(messageId)
            : anchor?.items.singleOrNull;
          if (message == null) {
            throw _V2Error(404, 'not_found', _messageByCode['not_found']!);
          }
          final group = message.isGroup ? await service.requireGroup(
            context.identity, message.conversation!.id) : null;
          final QueryVisibleMessage visible = await service.visibleMessageForQuery(
            captured: context.identity,
            binding: context.binding,
            peerAccount: group == null ? message.conversation?.id ??
                _peerOf(message, context.identity.account) :
                ChatService.groupConsumptionKey(group.conversation.id, group.membershipRevision),
            message: message,
            createdReceiptIds: created,
            groupMembership: group,
          );
          await service.requireSameGroupMembership(context.identity, group);
          return <String, dynamic>{
            'item': visible.item.toJson(),
            'missing_media_ids': visible.missingMediaIds,
          };
        });
      case '/v2/chat/get_context':
        return _queryReply(
          expected,
          service,
          context.identity,
          context.binding,
          (Set<String> created) async {
            final ContextResult? contextResult = await service.query.getContext(
              messageId: args.values['message_id'] as String,
              beforeLimit: (args.values['before_limit'] as int?) ?? 10,
              afterLimit: (args.values['after_limit'] as int?) ?? 10,
              conversation: args.values['conversation'] as ConversationRef?,
              projection: service.applicationApi,
            );
            if (contextResult == null) {
              throw _V2Error(404, 'not_found', _messageByCode['not_found']!);
            }
            final List<Map<String, dynamic>> items = <Map<String, dynamic>>[];
            final Set<String> missing = <String>{};
            final group = contextResult.conversation?.isGroup == true
                ? await service.requireGroup(
                    context.identity,
                    contextResult.conversation!.id,
                  )
                : null;
            final scope = contextResult.conversation;
            final peer = group == null
                ? scope?.id ?? contextResult.peerAccount
                : ChatService.groupConsumptionKey(
                    group.conversation.id,
                    group.membershipRevision,
                  );
            for (final ChatMessage message in contextResult.items) {
              final QueryVisibleMessage visible = await service
                  .visibleMessageForQuery(
                    captured: context.identity,
                    binding: context.binding,
                    peerAccount: peer,
                    message: message,
                    groupMembership: group,
                    createdReceiptIds: created,
                  );
              items.add(visible.item.toJson());
              missing.addAll(visible.missingMediaIds);
            }
            await service.requireSameGroupMembership(context.identity, group);
            return <String, dynamic>{
              if (scope != null) 'conversation': scope.toJson(),
              if (group == null && contextResult.peerAccount.isNotEmpty)
                'peer_account': contextResult.peerAccount,
              'anchor_message_id': contextResult.anchorMessageId,
              'range': <String, dynamic>{
                'start_position': contextResult.startPosition,
                'end_position': contextResult.endPosition,
              },
              'before_has_more': contextResult.beforeHasMore,
              'after_has_more': contextResult.afterHasMore,
              'missing_positions': contextResult.missingPositions,
              'missing_truncated': contextResult.missingTruncated,
              'reply_relations': contextResult.replyRelations,
              'items': items,
              'missing_media_ids': missing.take(9900).toList(),
            };
          },
        );
      case '/v2/chat/list_users':
        final number = args.values['number'] as String?;
        if (number != null || args.values['federation'] == true) {
          return _queryReply(
            expected,
            service,
            context.identity,
            context.binding,
            (_) {
              final api = service.applicationApi;
              if (api == null) throw upstreamMalformed;
              return number != null
                  ? api.resolveDirectoryNumber(
                      token: context.identity.token,
                      number: number,
                      type: ConversationType.direct,
                    )
                  : api.directoryContacts(
                      token: context.identity.token,
                      cursor: args.values['after_account'] as String? ?? '',
                      limit: args.values['limit'] as int? ?? 50,
                    );
            },
          );
        }
        final UserPage page = await service.listUsers(
          afterAccount: (args.values['after_account'] as String?) ?? '',
          limit: (args.values['limit'] as int?) ?? 50,
          expectedIdentity: expected,
        );
        return _reply(expected, page.toJson());
      case '/v2/chat/send_message':
      case '/v2/chat/send_group_mention':
      case '/v2/chat/send_reply':
        final send = args.values['body_format'] == 'markdown'
            ? service.sendMarkdownBody
            : service.sendBody;
        final SendOutcome outcome = await send(
          targetAccount: args.values['target_account'] as String,
          content: args.content!,
          replyToMessageId: args.values['reply_to_message_id'] as String?,
          operationId: args.values['operation_id'] as String,
          expectedIdentity: expected,
        );
        final ChatMessage message = outcome.message ?? (throw upstreamMalformed);
        await _ensureBindingCurrent(service, context.identity, context.binding);
        return _reply(expected, _wireMessage(message));
      case '/v2/chat/send_attachment':
        final SendOutcome outcome = await service.sendAttachment(
          targetAccount: args.values['target_account'] as String,
          attachment: args.attachment!,
          operationId: args.values['operation_id'] as String,
          expectedIdentity: expected,
        );
        final ChatMessage message = outcome.message ?? (throw upstreamMalformed);
        await _ensureBindingCurrent(service, context.identity, context.binding);
        return _reply(expected, _wireMessage(message));
      case '/v2/chat/read_messages':
        final String peer = args.values['account'] as String;
        return _queryReply(expected, service, context.identity, context.binding, (
          Set<String> created,
        ) async {
          if (isGroupId(peer)) {
            return service.groupHistoryFor(
              expected: expected, group: peer,
              after: args.values['after_position'] as int?,
              before: args.values['before_position'] as int?,
              limit: (args.values['limit'] as int?) ?? 50,
              unreadOnly: args.values['unread_only'] == true,
              createdReceiptIds: created,
            );
          }
          final projected = opaqueDirectConversationIdPattern.hasMatch(peer);
          final HistoryPage history = projected
            ? await service.projectedHistory(context.identity, peer,
              afterPosition: args.values['after_position'] as int?,
              beforePosition: args.values['before_position'] as int?,
              limit: args.values['limit'] as int? ?? 50,
            ) : await service.query.readHistory(
            peerAccount: peer,
            afterPosition: args.values['after_position'] as int?,
            beforePosition: args.values['before_position'] as int?,
            limit: (args.values['limit'] as int?) ?? 50,
          );
          final List<Map<String, dynamic>> items = <Map<String, dynamic>>[];
          final displayed = args.values['unread_only'] == true
              ? await service.ledger.displayedMessageIds(expected.account) : null;
          final viewerId = projected && displayed != null
            ? await service.applicationApi!.applicationUserId(token: context.identity.token) : null;
          for (final ChatMessage message in history.items) {
            if (displayed != null && (message.isRecalled ||
                message.isMine(expected.account, selfUserId: viewerId) ||
                displayed.contains(message.id))) {
              continue;
            }
            final QueryVisibleMessage visible =
                await service.visibleMessageForQuery(
                  captured: context.identity,
                  binding: context.binding,
                  peerAccount: peer,
                  message: message,
                  createdReceiptIds: created,
                );
            items.add(visible.item.toJson());
          }
          return <String, dynamic>{
            'items': items,
            'next_position': history.nextPosition,
            'has_more': history.hasMore,
          };
        });
      case '/v2/chat/wait_messages':
        final target = args.values['account'] as String;
        if (isGroupId(target)) {
          return _queryReply(expected, service, context.identity, context.binding,
            (created) => service.waitGroupHistory(
              expected: expected, group: target,
              after: args.values['seen_position'] as int,
              timeout: (args.values['timeout'] as int?) ?? 60,
              createdReceiptIds: created,
            ));
        }
        final VisibleMessagePage page = await service.waitMessages(
          peerAccount: args.values['account'] as String,
          consumerSession: context.binding.sessionId,
          seenPosition: args.values['seen_position'] as int,
          timeoutSeconds: (args.values['timeout'] as int?) ?? 60,
          expectedIdentity: expected,
        );
        return _reply(expected, page.toJson());
      case '/v2/chat/ack_messages':
      case '/v2/chat/consumption':
        final target = args.values['account'] as String;
        final conversation = resolvedConversation;
        final home = targetRef == null
            ? null
            : await service.applicationApi!.directorySelf(
                token: context.identity.token,
                account: expected.account,
              );
        final group = conversation?.isGroup == true
            ? await service.requireGroup(context.identity, conversation!.id)
            : null;
        final revision = group?.membershipRevision;
        await _ensureBindingCurrent(service, context.identity, context.binding);
        final consumed = path.endsWith('/ack_messages')
            ? await service.ackMessages(
                peerAccount: target,
                consumerSession: context.binding.sessionId,
                throughPosition: args.values['through_position'] as int,
                expectedIdentity: expected,
                membershipRevision: revision,
              )
            : await service.consumptionFor(
                expectedIdentity: expected,
                peerAccount: target,
                membershipRevision: revision,
              );
        await service.requireSameGroupMembership(context.identity, group);
        await _ensureBindingCurrent(service, context.identity, context.binding);
        return _reply(expected, {
          'consumed_through': consumed,
          if (targetRef != null)
            'consumption_key': {
              'home_instance_id': home!.instanceId,
              'identity': expected.toJson(),
              'conversation': conversation!.toJson(),
              'target_ref': targetRef.toJson(),
              'membership_revision': revision,
            },
        });
      case '/v2/chat/confirm_presentation':
        final List<String> confirmed = await service.confirmPresentation(
          consumerSession: context.binding.sessionId,
          attemptId: args.values['attempt_id'] as String,
          requestDigest: args.values['request_digest'] as String,
          receiptIds: args.values['receipt_ids'] as List<String>,
          expectedIdentity: expected,
        );
        return _reply(expected, <String, dynamic>{
          'confirmed_receipt_ids': confirmed,
        });
      case '/v2/operations/get':
        final OperationResult? result = await service.operationForIdentity(
          expected,
          args.values['operation_id'] as String,
        );
        if (result == null) {
          throw _V2Error(404, 'not_found', _messageByCode['not_found']!);
        }
        final payload = result.toJson();
        if (result.message case final m? when !m.isGroup && !m.isSystem) {
          (payload['message'] as Map<String, dynamic>?)?.remove('conversation');
        }
        return _reply(expected, payload);
      case '/v2/downloads/start':
        final source = args.values['source_ref'] as MediaResourceRef?;
        final attachment = source == null
            ? null
            : await service.requireMediaResource(context.identity, source);
        await _ensureBindingCurrent(service, context.identity, context.binding);
        final DownloadTask task = await service.downloads.start(
          operationId: args.values['operation_id'] as String,
          consumerSession: context.binding.consumerId,
          mediaId: args.values['media_id'] as String,
          directory: args.values['directory'] as String?,
          expectedIdentity: expected,
          attachment: attachment,
          sourceRef: source,
        );
        return _reply(expected, _download(task), status: 202);
      case '/v2/downloads/get':
        final DownloadTask? task = await service.downloads.get(
          taskId: args.values['task_id'] as String,
          consumerSession: context.binding.consumerId,
        );
        if (task == null) {
          throw _V2Error(404, 'not_found', _messageByCode['not_found']!);
        }
        if (task.sourceRef case final source?) {
          await service.requireMediaResource(context.identity, source);
        }
        await _ensureBindingCurrent(service, context.identity, context.binding);
        return _reply(expected, _download(task));
      case '/v2/notifications/get':
        final settings = await service.ledger.notificationSettings(expected.account);
        await service.requireIdentity(expected);
        return _reply(expected, settings);
      case '/v2/notifications/set':
        final settings = await service.ledger.setNotificationSettings(
          identity: expected, enabled: args.values['enabled'] as bool,
          stillCurrent: () => session.isCurrent(context.identity),
          sourceHead: () => service.deliveryRemote.eventHead(context.identity.token));
        await service.requireIdentity(expected);
        return _reply(expected, settings);
      case '/v2/notifications/changes':
        final result = await service.notificationChanges(expectedIdentity: expected,
          afterCursor: (args.values['after_cursor'] as int?) ?? 0,
          throughCursor: args.values['through_cursor'] as int?,
          retryCursors:
              (args.values['retry_cursors'] as List<int>?) ?? const [],
          limit: (args.values['limit'] as int?) ?? 100,
          includeFederation: args.values['federation'] == true,
        );
        return _reply(expected, result);
      case '/v2/events/subscribe':
        final String? peer = args.values['peer_account'] as String?;
        await service.subscribeEventsFor(
          expectedIdentity: expected,
          peerAccount: peer,
          discover: args.values['discover'] as bool,
        );
        return _reply(expected, <String, dynamic>{
          'peer_account':
              peer != null &&
                  !isGroupId(peer) &&
                  !opaqueDirectConversationIdPattern.hasMatch(peer)
              ? peer
              : null,
          'conversation': peer == null
              ? null
              : peer.startsWith('dm:') || isGroupId(peer)
              ? ConversationRef.parseId(peer).toJson()
              : directConversation(expected.account, peer),
          'discover': args.values['discover'],
          if (targetRef != null) 'target_ref': targetRef.toJson(),
        });
      case '/v2/events/read':
        final LocalEventPage page = await service.readEventsFor(
          includeCalls: args.values['include_calls'] as bool,
          callSelector: args.values['call_selector'] as VoiceEventSelector?,
          expectedIdentity: expected,
          afterCursor: (args.values['after_cursor'] as int?) ?? 0,
          limit: (args.values['limit'] as int?) ?? 50,
          includeFederation: args.values['federation'] == true,
        );
        return _reply(expected, _eventPage(page));
      case '/v2/events/wait':
        final LocalEventPage page = await service.waitEventsFor(
          includeCalls: args.values['include_calls'] as bool,
          callSelector: args.values['call_selector'] as VoiceEventSelector?,
          expectedIdentity: expected,
          afterCursor: (args.values['after_cursor'] as int?) ?? 0,
          limit: (args.values['limit'] as int?) ?? 50,
          timeoutSeconds: (args.values['timeout'] as int?) ?? 60,
          includeFederation: args.values['federation'] == true,
        );
        return _reply(expected, _eventPage(page, wait: true));
    }

    throw _V2Error(404, 'not_found', _messageByCode['not_found']!);
  }

  /// Raw padded standard base64, decoded at most 8 MiB.
  ///
  /// The canonical round-trip rejects URL-safe alphabets, whitespace, missing
  /// padding and data: prefixes instead of silently normalizing them, because
  /// the shared contract says "raw padded standard base64".
  Uint8List _coverBase64(_Request request) {
    const int limit = 8 * 1024 * 1024;
    final String value = request.string('base64', maxLength: 11184812)!;
    if (value.length % 4 != 0 ||
        !RegExp(r'^[A-Za-z0-9+/]*={0,2}$').hasMatch(value)) {
      throw _validation('base64');
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(value);
    } on FormatException {
      throw _validation('base64');
    }
    if (base64Encode(bytes) != value) {
      throw _validation('base64');
    }
    if (bytes.length > limit) {
      throw _V2Error(
        413,
        'payload_too_large',
        _messageByCode['payload_too_large']!,
        <String>['base64'],
      );
    }
    return bytes;
  }

  _Args _parse(String path, _Request request) {
    final _Args args = _Args();
    if (path.startsWith('/v2/consumers/')) {
      args.expectedAuth = _expectedAuth(request);
      if (path != '/v2/consumers/create') {
        args.consumerId = request.opaque('consumer_id');
      }
      if (path == '/v2/consumers/bind') {
        args.revision = request.integer(
          'expected_binding_revision',
          1,
          maxBindingRevision,
        );
      }
      if (path != '/v2/consumers/get') {
        args.sessionId = request.opaque('session_id');
      }
      return args;
    }

    args.expectedIdentity = _expectedIdentity(request);
    if (_voiceRoutes[path] case final action?) {
      final peer = request.object('peer', {'instance_id', 'user_id'});
      try {
        args.values['peer'] = voicePeerJson(voicePeerFromJson(peer));
      } on FormatException {
        throw _validation('peer');
      }
      if (action != 'operation') {
        args.values['call_id'] = request.pattern('call_id', voiceCallId);
      }
      if (action != 'status') {
        args.values['operation_id'] = request.operationId('operation_id');
      }
      if (action == 'control') {
        final control = request.raw['action'];
        final expires = request.raw['expires_at'];
        if (!_voiceActions.contains(control)) throw _validation('action');
        if (expires is! num || !expires.isFinite || expires <= 0) {
          throw _validation('expires_at');
        }
        args.values.addAll({
          'action': control,
          'expires_at': expires,
          'state_version': request.integer('state_version', 1, maxBindingRevision),
          'ice_generation': request.integer('ice_generation', 0, maxBindingRevision),
        });
      }
      return args;
    }

    if (_groupFields.containsKey(path)) {
      _parseGroupRequest(path, request, args);
      return args;
    }
    switch (path) {
      case '/v2/profile/view_avatar':
      case '/v2/profile/view_cover':
      case '/v2/profile/view_nickname':
      case '/v2/profile/view_signature':
        args.values['account'] = request.optionalPattern(
          'account',
          RegExp(r'^[1-9][0-9]{7}$'),
        );
        if (request.contains('user_ref')) {
          final ref = _federationRef(request, 'user_ref');
          if (args.values['account'] != null ||
              ref.type != ConversationType.direct) {
            throw _validation('user_ref');
          }
          args.values['user_ref'] = ref;
        }
      case '/v2/profile/update_avatar':
        final Map<String, dynamic> source = <String, dynamic>{};
        for (final String key in <String>['path', 'url', 'base64']) {
          if (request.contains(key)) {
            source[key] = request.optionalString(
              key,
              nullable: true,
              allowEmpty: false,
            );
          }
        }
        args.values['avatar_source'] = resolveAvatarSource(source);
      case '/v2/profile/update_cover':
        args.values['cover_bytes'] = _coverBase64(request);
      case '/v2/profile/update_nickname':
        args.values['value'] = normalizeUsername(request.string('value'));
      case '/v2/profile/update_signature':
        args.values['value'] = normalizeSignature(
          request.optionalString('value', nullable: true, allowEmpty: true),
        );
      case '/v2/chat/list_conversations':
        args.values['federation'] = _federationFlag(request);
        args.values['after_account'] =
            request.optionalPattern(
              'after_account',
              RegExp(r'^([1-9][0-9]{7})?$'),
            ) ??
            '';
        args.values['limit'] = request.optionalInteger('limit', 1, 100);
        final Object? order = request.raw['order'] ?? 'account';
        if (request.contains('order') && request.raw['order'] == null || !const <String>{'account', 'recent'}.contains(order)) throw _validation('order');
        args.values['order'] = order;
        args.values['unread_only'] = request.boolean('unread_only', false);
        args.values['cursor'] = request.raw['cursor'] == null ? null : request.opaque('cursor');
        if (args.values['after_account'] != '' && (order != 'account' || args.values['unread_only'] == true || args.values['cursor'] != null)) throw _validation('cursor');
      case '/v2/chat/list_unread_mention_groups':
        args.values['after_conversation_id'] = request.optionalString(
          'after_conversation_id',
          nullable: true,
        );
        final cursor = args.values['after_conversation_id'] as String?;
        if (cursor != null && !isValidConversationId(cursor)) {
          throw _validation('after_conversation_id');
        }
        args.values['limit'] = request.optionalInteger('limit', 1, 100) ?? 50;
      case '/v2/chat/list_unread_mentions':
        args.values['conversation_id'] = request.pattern(
          'conversation_id',
          groupConversationIdPattern,
        );
        args.values['before_position'] = request.nullableInteger(
          'before_position',
          1,
          maxBindingRevision,
        );
        args.values['limit'] = request.optionalInteger('limit', 1, 100) ?? 50;
      case '/v2/chat/list_unread_replies':
        final String conversationId = request.string('conversation_id')!;
        if (!isValidConversationId(conversationId)) {
          throw _validation('conversation_id');
        }
        args.values['conversation_id'] = conversationId;
        args.values['before_position'] = request.nullableInteger(
          'before_position',
          1,
          maxBindingRevision,
        );
        args.values['limit'] = request.optionalInteger('limit', 1, 100) ?? 50;
      case '/v2/chat/list_direct_replies':
        args.values['original_message_id'] = request.pattern(
          'original_message_id',
          messageIdPattern,
        );
        args.values['before_position'] = request.nullableInteger(
          'before_position',
          1,
          maxBindingRevision,
        );
        args.values['limit'] = request.optionalInteger('limit', 1, 100) ?? 50;
      case '/v2/chat/get_message':
        args.values['message_id'] = request.pattern(
          'message_id',
          RegExp(r'^[A-Za-z0-9_-]{1,200}$'),
        );
      case '/v2/chat/get_context':
        args.values['message_id'] = request.pattern(
          'message_id',
          RegExp(r'^[A-Za-z0-9_-]{1,200}$'),
        );
        if (request.raw['conversation'] != null) {
          final ref = request.object('conversation', {'type', 'id'});
          args.values['conversation'] = ConversationRef.fromJson({'type': 'direct', ...ref});
        }
        args.values['before_limit'] = request.optionalInteger(
          'before_limit',
          0,
          49,
        );
        args.values['after_limit'] = request.optionalInteger(
          'after_limit',
          0,
          49,
        );
      case '/v2/chat/list_users':
        args.values['after_account'] = request.optionalString(
          'after_account',
          allowEmpty: true,
        );
        args.values['limit'] = request.optionalInteger('limit', 1, 100);
        args.values['number'] = request.contains('number')
            ? request.account('number')
            : null;
        args.values['federation'] = _federationFlag(request);
        if (args.values['number'] != null &&
            (args.values['after_account'] as String? ?? '').isNotEmpty) {
          throw _validation('after_account');
        }
      case '/v2/chat/send_message':
        final markdown = _markdownFormat(request, args);
        args.values['target_account'] = _chatTarget(
          request,
          args,
          args.expectedIdentity!.account,
          'target_account',
          allowProjected: true,
        );
        args.values['operation_id'] = request.operationId('operation_id');
        args.content = _content(
          request,
          markdown: markdown,
          allowMentions: _isGroupTarget(args),
        );
      case '/v2/chat/send_group_mention':
        final markdown = _markdownFormat(request, args);
        final group = request.object('conversation', {'type', 'id'});
        args.values['target_account'] =
            ConversationRef.fromJson(group, requireGroup: true).id;
        args.values['operation_id'] = request.operationId('operation_id');
        final content = _content(
          request,
          markdown: markdown,
          allowMentions: true,
        );
        if (!content.any((part) => part is OutgoingMention)) {
          throw _validation('content');
        }
        args.content = content;
      case '/v2/chat/send_reply':
        final markdown = _markdownFormat(request, args);
        args.values['target_account'] = _conversationTarget(
          request,
          args.expectedIdentity!.account,
        );
        args.values['reply_to_message_id'] = request.pattern(
          'reply_to_message_id',
          messageIdPattern,
        );
        args.values['operation_id'] = request.operationId('operation_id');
        args.content = _content(
          request,
          markdown: markdown,
          allowMentions: isGroupId(args.values['target_account'] as String),
        );
      case '/v2/chat/send_attachment':
        args.values['target_account'] = _chatTarget(
          request,
          args,
          args.expectedIdentity!.account,
          'target_account',
          allowProjected: true,
        );
        args.values['operation_id'] = request.operationId('operation_id');
        args.attachment = _attachment(request);
      case '/v2/chat/read_messages':
        args.values['unread_only'] = request.boolean('unread_only', false);
        args.values['account'] = _chatTarget(
          request,
          args,
          args.expectedIdentity!.account,
          'account',
          allowProjected: true,
        );
        final int? after = request.nullableInteger(
          'after_position',
          0,
          maxBindingRevision,
        );
        final int? before = request.nullableInteger(
          'before_position',
          1,
          maxBindingRevision,
        );
        if (after != null && before != null) {
          throw _validation('before_position');
        }
        args.values['after_position'] = after;
        args.values['before_position'] = before;
        args.values['limit'] = request.optionalInteger('limit', 1, 100);
      case '/v2/chat/wait_messages':
        args.values['account'] = _chatTarget(
          request,
          args,
          args.expectedIdentity!.account,
          'account',
          allowProjected: true,
        );
        args.values['seen_position'] = request.integer(
          'seen_position',
          0,
          maxBindingRevision,
        );
        args.values['timeout'] = request.timeout();
      case '/v2/chat/ack_messages':
        args.values['account'] = _chatTarget(
          request,
          args,
          args.expectedIdentity!.account,
          'account',
          allowProjected: true,
        );
        args.values['through_position'] = request.integer(
          'through_position',
          0,
          maxBindingRevision,
        );
      case '/v2/chat/consumption':
        args.values['account'] = _chatTarget(
          request,
          args,
          args.expectedIdentity!.account,
          'account',
          allowProjected: true,
        );
      case '/v2/chat/confirm_presentation':
        args.values['attempt_id'] = request.opaque('attempt_id');
        args.values['request_digest'] = request.pattern(
          'request_digest',
          RegExp(r'^[a-f0-9]{64}$'),
        );
        args.values['receipt_ids'] = request.opaqueList('receipt_ids', 1, 100);
      case '/v2/operations/get':
        args.values['operation_id'] = request.operationId('operation_id');
      case '/v2/downloads/start':
        args.values['operation_id'] = request.operationId('operation_id');
        args.values['media_id'] = request.string(
          'media_id',
          minLength: 1,
          maxLength: 200,
        );
        if (request.contains('source_ref')) {
          final MediaResourceRef source;
          try {
            source = MediaResourceRef.fromJson(request.raw['source_ref']);
          } on FormatException {
            throw _validation('source_ref');
          }
          if (source.mediaId != args.values['media_id']) {
            throw _validation('source_ref');
          }
          args.values['source_ref'] = source;
        }
        args.values['directory'] = request.optionalString(
          'directory',
          nullable: true,
        );
      case '/v2/downloads/get':
        args.values['task_id'] = request.opaque('task_id');
      case '/v2/notifications/get':
        break;
      case '/v2/notifications/set':
        if (!request.contains('enabled')) throw _validation('enabled');
        args.values['enabled'] = request.boolean('enabled', true);
      case '/v2/notifications/changes':
        args.values['federation'] = _federationFlag(request);
        final rawRetry = request.contains('retry_cursors')
            ? request.raw['retry_cursors']
            : <dynamic>[];
        if (rawRetry is! List ||
            rawRetry.length > 100 ||
            rawRetry.any((v) => v is! int || v < 1 || v > maxBindingRevision)) {
          throw _validation('retry_cursors');
        }
        args.values['retry_cursors'] = rawRetry.cast<int>();
        args.values['after_cursor'] = request.optionalInteger('after_cursor', 0, maxBindingRevision);
        args.values['through_cursor'] = request.nullableInteger('through_cursor', 0, maxBindingRevision);
        args.values['limit'] = request.optionalInteger('limit', 1, 100);
      case '/v2/events/subscribe':
        final discover = request.boolean('discover', false);
        if (discover &&
            (request.raw['peer_account'] != null ||
                request.raw['conversation'] != null ||
                request.contains('target_ref'))) {
          throw _validation('conversation');
        }
        final target = discover
            ? null
            : _chatTarget(
                request,
                args,
                args.expectedIdentity!.account,
                'peer_account',
                allowProjected: true,
              );
        if (target == args.expectedIdentity!.account) {
          throw _validation('peer_account');
        }
        args.values['peer_account'] = target;
        args.values['discover'] = discover;
      case '/v2/events/read':
        if (request.contains('include_calls') && request.raw['include_calls'] != true) {
          throw _validation('include_calls');
        }
        args.values['include_calls'] = request.contains('include_calls');
        args.values['call_selector'] = _voiceSelector(request, args.expectedIdentity!);
        args.values['federation'] = _federationFlag(request);
        args.values['after_cursor'] = request.optionalInteger(
          'after_cursor',
          0,
          maxBindingRevision,
        );
        args.values['limit'] = request.optionalInteger('limit', 1, 100);
      case '/v2/events/wait':
        if (request.contains('include_calls') && request.raw['include_calls'] != true) {
          throw _validation('include_calls');
        }
        args.values['include_calls'] = request.contains('include_calls');
        args.values['call_selector'] = _voiceSelector(request, args.expectedIdentity!);
        args.values['federation'] = _federationFlag(request);
        args.values['after_cursor'] = request.optionalInteger(
          'after_cursor',
          0,
          maxBindingRevision,
        );
        args.values['limit'] = request.optionalInteger('limit', 1, 100);
        args.values['timeout'] = request.timeout();
      default:
        throw _V2Error(404, 'not_found', _messageByCode['not_found']!);
    }
    return args;
  }

  VoiceEventSelector? _voiceSelector(_Request request, ExpectedIdentity identity) {
    if (!request.contains('include_calls') &&
        (request.contains('peer_account') || request.contains('conversation'))) {
      throw _validation(request.contains('peer_account') ? 'peer_account' : 'conversation');
    }
    final byAccount = request.raw['peer_account'] != null;
    final byConversation = request.raw['conversation'] != null;
    if (!byAccount && !byConversation) return null;
    if (byAccount && byConversation) throw _validation('conversation');
    if (byAccount) {
      final account = request.account('peer_account');
      if (account == identity.account) throw _validation('peer_account');
      return (peerAccount: account, conversation: null);
    }
    try {
      final conversation = ConversationRef.fromJson(
        request.object('conversation', {'type', 'id'}),
      );
      if (!conversation.isDirect ||
          (!opaqueDirectConversationIdPattern.hasMatch(conversation.id) &&
           !conversation.containsDirectAccount(identity.account))) {
        throw _validation('conversation');
      }
      return (peerAccount: null, conversation: conversation);
    } on FormatException {
      throw _validation('conversation');
    }
  }

  ProfileGateway _profileGateway() {
    final ProfileGateway? gateway = profile;
    if (gateway == null) {
      throw _V2Error(
        503,
        'storage_unavailable',
        _messageByCode['storage_unavailable']!,
      );
    }
    return gateway;
  }

  Future<Map<String, dynamic>> _viewFederatedProfile(
    String path,
    ChatService chat,
    AuthIdentity identity,
    FederationRef reference,
  ) async {
    final api = chat.applicationApi;
    final gateway = _profileGateway();
    if (api == null || gateway is! ProfileService) throw upstreamMalformed;
    Future<String> resolveUser() async {
      try {
        final target = await api.resolveDirectoryRef(
          token: identity.token,
          target: reference,
        );
        return target.userId!;
      } on AuthFailure catch (failure) {
        if (failure.status != 422 ||
            await api.directorySelf(
                  token: identity.token,
                  account: identity.account,
                ) !=
                reference) {
          rethrow;
        }
        return api.applicationUserId(token: identity.token);
      }
    }

    final userId = await resolveUser();
    final profile = await gateway.loadProjectedProfile(userId, identity);
    switch (path) {
      case '/v2/profile/view_nickname':
        return {'account': profile.account, 'username': profile.username};
      case '/v2/profile/view_signature':
        return {'account': profile.account, 'signature': profile.signature};
      case '/v2/profile/view_avatar':
        final image = await gateway.loadProjectedAvatar(
          userId,
          profile.account,
          identity,
        );
        return {
          'account': image.account,
          'mime_type': image.mimeType,
          'data': base64Encode(image.bytes),
          'avatar_version': image.version,
        };
      case '/v2/profile/view_cover':
        final image = await gateway.loadProjectedCover(
          userId,
          profile.account,
          identity,
        );
        return {
          'account': image.account,
          'cover_url': image.coverUrl,
          'cover_version': image.version,
          'mime_type': image.mimeType,
          'data': base64Encode(image.bytes),
          'is_default': image.isDefault,
        };
    }
    throw StateError('Invalid profile read');
  }

  ChatService _requireChat() {
    final ChatService? service = chat;
    if (service == null) {
      throw _V2Error(
        503,
        'storage_unavailable',
        _messageByCode['storage_unavailable']!,
      );
    }
    return service;
  }

  AuthIdentity _requireLogin() {
    final AuthIdentity? identity = session.identity;
    if (identity == null) {
      throw unauthenticated;
    }
    return identity;
  }

  _ExpectedAuth _expectedAuth(_Request request) {
    final Map<String, dynamic> value = request.object(
      'expected_auth',
      const <String>{'account', 'auth_generation'},
    );
    return _ExpectedAuth(
      account: _accountValue(value['account'], 'expected_auth'),
      authGeneration: _opaqueValue(value['auth_generation'], 'expected_auth'),
    );
  }

  ExpectedIdentity _expectedIdentity(_Request request) {
    final Map<String, dynamic> value = request.object(
      'expected_identity',
      const <String>{
        'account',
        'auth_generation',
        'consumer_id',
        'binding_revision',
      },
    );
    final Object? revision = value['binding_revision'];
    if (revision is! int ||
        revision < 1 ||
        revision > maxBindingRevision) {
      throw _validation('expected_identity');
    }
    try {
      return ExpectedIdentity(
        account: _accountValue(value['account'], 'expected_identity'),
        authGeneration: _opaqueValue(
          value['auth_generation'],
          'expected_identity',
        ),
        consumerId: _opaqueValue(value['consumer_id'], 'expected_identity'),
        bindingRevision: revision,
      );
    } on FormatException {
      throw _validation('expected_identity');
    }
  }

  String _ownerHash(String? ownerKey) {
    if (ownerKey == null || !isValidOwnerKey(ownerKey)) {
      throw staleBinding('缺少或无效的消费者能力');
    }
    return ownerKeyHash(ownerKey);
  }

  Map<String, dynamic> _binding(ConsumerBinding binding, AuthIdentity current) {
    return <String, dynamic>{
      'identity': binding.identity.toJson(),
      'session_id': binding.sessionId,
      'active':
          binding.account == current.account &&
          binding.authGeneration == current.authGeneration,
    };
  }

  /// Query completion fence.
  ///
  /// Re-reads the full binding snapshot after all asynchronous query/media
  /// work and before any result is exposed. A same-account CAS rebind is a
  /// binding conflict; an account/generation change is a stale identity.
  Future<void> _ensureBindingCurrent(
    ChatService service,
    AuthIdentity captured,
    ConsumerBinding binding,
  ) async {
    final AuthIdentity? current = session.identity;
    if (current == null ||
        current.account != captured.account ||
        current.authGeneration != captured.authGeneration) {
      throw staleIdentity;
    }
    final ConsumerBinding? stored = await service.ledger.bindingById(
      binding.consumerId,
    );
    if (stored == null ||
        stored.account != captured.account ||
        !stored.identity.matches(binding.identity)) {
      throw staleBinding('消费者绑定版本已变化');
    }
  }

  /// Runs a query and guards its result with the completion fence.
  ///
  /// Receipts freshly prepared by a query that becomes stale are discarded, so
  /// they cannot be consumed under the replacement binding. Genuine 401s are
  /// preserved; a 401 caused by a switch during the query maps to the query
  /// contract's stale identity.
  Future<({int status, Map<String, dynamic> body})> _queryReply(
    ExpectedIdentity expected,
    ChatService service,
    AuthIdentity captured,
    ConsumerBinding binding,
    Future<Map<String, dynamic>> Function(Set<String> created) build,
  ) async {
    final Set<String> created = <String>{};
    try {
      final Map<String, dynamic> result = await build(created);
      await _ensureBindingCurrent(service, captured, binding);
      return _reply(expected, result);
    } on AuthFailure catch (failure) {
      await service.ledger.discardUnconfirmedReceipts(
        captured.account,
        created,
      );
      if (failure.code == unauthenticated.code &&
          !session.isCurrent(captured)) {
        throw staleIdentity;
      }
      rethrow;
    } catch (_) {
      await service.ledger.discardUnconfirmedReceipts(
        captured.account,
        created,
      );
      rethrow;
    }
  }

  bool _isGroupTarget(_Args args) =>
      (args.values['target_ref'] as FederationRef?)?.type ==
          ConversationType.group ||
      isGroupId(args.values['target_account'] as String? ?? '');

  Future<void> _guardDirectoryNumber(
    ChatService service,
    AuthIdentity captured,
    String number,
    String field,
  ) async {
    final api = service.applicationApi;
    if (api == null) return;
    try {
      final resolution = await api.resolveDirectoryNumber(
        token: captured.token,
        number: number,
        type: ConversationType.direct,
      );
      if (resolution['multiple'] == true || resolution['incomplete'] == true) {
        throw _V2Error(422, 'validation_error', '号码无法唯一确定，请提供完整身份引用', [field]);
      }
    } on AuthFailure catch (failure) {
      if (failure.status != 404) rethrow;
    }
  }

  String? _chatTarget(
    _Request request,
    _Args args,
    String self,
    String legacy, {
    bool allowProjected = false,
  }) {
    final account = request.raw[legacy];
    final conversation = request.raw['conversation'];
    if (request.contains('target_ref')) {
      if (account != null || conversation != null) {
        throw _validation('target_ref');
      }
      args.values['target_ref'] = _federationRef(request, 'target_ref');
      return null;
    }
    if ((account == null) == (conversation == null)) {
      throw _validation('conversation');
    }
    if (account != null) return request.account(legacy);
    return _conversationTarget(request, self, allowProjected: allowProjected);
  }

  String _conversationTarget(_Request request, String self, {bool allowProjected = false}) {
    final ref = request.object('conversation', {'type', 'id'});
    final id = ref['id'];
    if (id is! String) throw _validation('conversation');
    final parsed = ConversationRef.parseId(id);
    final type = ref.containsKey('type') ? ref['type'] : 'direct';
    if (type != parsed.type.wire) throw _validation('conversation');
    if (parsed.isGroup) return parsed.id;
    if (allowProjected && opaqueDirectConversationIdPattern.hasMatch(parsed.id)) return parsed.id;
    if (!parsed.containsDirectAccount(self)) throw _validation('conversation');
    return parsed.id.split(':').skip(1).firstWhere((member) => member != self);
  }

  String _peerOf(ChatMessage message, String selfAccount) {
    return message.senderAccount == selfAccount
        ? message.targetAccount
        : message.senderAccount;
  }

  Map<String, dynamic> _wireMessage(ChatMessage message) =>
      messageToJson(message)
        ..removeWhere(
          (key, _) =>
              key == 'conversation' && !message.isGroup && !message.isSystem,
        );

  ({int status, Map<String, dynamic> body}) _reply(
    ExpectedIdentity identity,
    Map<String, dynamic> result, {
    int status = 200,
  }) {
    return (
      status: status,
      body: <String, dynamic>{
        'identity': identity.toJson(),
        'result': result,
      },
    );
  }

  Map<String, dynamic> _download(DownloadTask task) {
    final Map<String, dynamic>? originJson = task.originIdentity;
    final ExpectedIdentity? origin = originJson == null
        ? null
        : ExpectedIdentity.tryParse(originJson);
    if (origin == null) {
      // A stored task without a provable origin is corrupt for this protocol.
      // Never re-label it with the caller's new binding.
      throw _V2Error(
        503,
        'storage_unavailable',
        _messageByCode['storage_unavailable']!,
      );
    }
    return <String, dynamic>{
      'task_id': task.taskId,
      'operation_id': task.operationId,
      'origin_identity': origin.toJson(),
      'status': task.status.wire,
      'planned_path': task.plannedPath,
      'actual_path': task.status == DownloadStatus.succeeded
          ? task.actualPath
          : null,
      'error_code': task.errorCode,
      if (task.sourceRef != null) 'source_ref': task.sourceRef!.toJson(),
    };
  }

  Map<String, dynamic> _eventPage(LocalEventPage page, {bool wait = false}) {
    final List<Map<String, dynamic>> items = <Map<String, dynamic>>[];
    for (final LocalEventEntry entry in page.items) {
      items.add(<String, dynamic>{
        'cursor': entry.cursor,
        'event': _event(entry.event),
      });
    }
    return <String, dynamic>{
      'items': items,
      'next_cursor': page.nextCursor,
      'has_more': page.hasMore,
      if (wait) 'reason': _waitReason(page.reason),
    };
  }

  Map<String, dynamic> _event(LocalEvent event) {
    final Map<String, dynamic>? originJson = event.originIdentity;
    final ExpectedIdentity? origin = originJson == null
        ? null
        : ExpectedIdentity.tryParse(originJson);
    if (origin == null) {
      // History without a provable origin cannot be rewritten to a new
      // binding; fail closed instead of inventing an origin.
      throw _V2Error(
        503,
        'storage_unavailable',
        _messageByCode['storage_unavailable']!,
      );
    }
    final String eventId = base64Url
        .encode(utf8.encode(event.eventId))
        .replaceAll('=', '');
    final Map<String, dynamic> base = <String, dynamic>{
      'version': 2,
      'event_id': eventId,
      'origin_identity': origin.toJson(),
    };
    switch (event.type) {
      case LocalEventType.callIncoming:
      case LocalEventType.callChanged:
        return {
          ...base,
          'type': event.type.wire,
          ...event.voiceAddress!.toJson(),
          'call': event.call!.toJson(),
        };
      case LocalEventType.federatedMessageAvailable:
        return {
          ...base,
          'type': event.type.wire,
          'conversation': event.conversation!.toJson(),
          'target_ref': event.targetRef!.toJson(),
          'message_id': event.messageId!,
          'position': event.position!,
          'membership_revision': event.membershipRevision,
        };
      case LocalEventType.profileChanged:
      case LocalEventType.profileAccessRevoked:
      case LocalEventType.spaceChanged:
      case LocalEventType.spaceAccessRevoked:
      case LocalEventType.spaceFollowChanged:
      case LocalEventType.mediaRevoked:
        return {
          ...base,
          'type': event.type.wire,
          'resource': event.resource!,
          'revision': event.resourceRevision!,
        };
      case LocalEventType.messageRecalled:
      case LocalEventType.messageRecallPending:
      case LocalEventType.messageRecallFailed:
        return {
          ...base,
          'type': event.type.wire,
          'conversation': event.conversation!.toJson(),
          'message_id': event.messageId!,
          'error_code': ?event.errorCode,
        };
      case LocalEventType.announcementChanged:
        return {
          ...base,
          'type': event.type.wire,
          'conversation': event.conversation!.toJson(),
          'announcement_id': event.announcementId!,
          'action': event.action!,
        };
      case LocalEventType.conversationAccessChanged:
        return {
          ...base,
          'type': event.type.wire,
          'conversation': groupRef(event.groupId!),
          'active': event.active!,
          'membership_revision': event.membershipRevision!,
          'history_through': event.historyThrough!,
        };
      case LocalEventType.notificationAvailable:
        return {...base, 'type': event.type.wire, 'notification_id': event.notificationId!};
      case LocalEventType.messageAvailable:
        if (event.groupId case final id?) {
          return {
            ...base,
            'type': event.type.wire,
            'conversation': groupRef(id),
            'membership_revision': event.membershipRevision!,
            'position': event.position!,
          };
        }
        final String? peer = event.peerAccount;
        final int? position = event.position;
        if (peer == null || position == null) {
          throw _V2Error(
            503,
            'storage_unavailable',
            _messageByCode['storage_unavailable']!,
          );
        }
        return <String, dynamic>{
          ...base,
          'type': 'message.available',
          'conversation': directConversation(origin.account, peer),
          'peer_account': peer,
          'position': position,
        };
      case LocalEventType.downloadSucceeded:
        final String? taskId = event.taskId;
        final String? operationId = event.operationId;
        final String? path = event.actualPath;
        if (taskId == null || operationId == null || path == null) {
          throw _V2Error(
            503,
            'storage_unavailable',
            _messageByCode['storage_unavailable']!,
          );
        }
        return <String, dynamic>{
          ...base,
          'type': 'download.succeeded',
          'task_id': taskId,
          'operation_id': operationId,
          'actual_path': path,
        };
      case LocalEventType.downloadFailed:
        final String? taskId = event.taskId;
        final String? operationId = event.operationId;
        final String? code = event.errorCode;
        if (taskId == null || operationId == null || code == null) {
          throw _V2Error(
            503,
            'storage_unavailable',
            _messageByCode['storage_unavailable']!,
          );
        }
        return <String, dynamic>{
          ...base,
          'type': 'download.failed',
          'task_id': taskId,
          'operation_id': operationId,
          'error_code': code,
        };
    }
  }

  String _waitReason(String? reason) {
    return switch (reason) {
      'events' => 'events',
      'timeout' => 'timeout',
      'cancelled' || 'logout' => 'cancelled',
      'disconnected' => 'disconnected',
      _ => 'events',
    };
  }

  bool _markdownFormat(_Request request, _Args args) {
    final value = request.raw['body_format'];
    if (value == null) return false;
    if (value != 'markdown') throw _validation('body_format');
    args.values['body_format'] = value;
    return true;
  }

  List<OutgoingPart> _content(
    _Request request, {
    required bool markdown,
    required bool allowMentions,
  }) {
    final List<dynamic> raw = request.list('content', 1, 100);
    final List<OutgoingPart> parts = <OutgoingPart>[];
    for (final Object? entry in raw) {
      if (entry is! Map<String, dynamic>) {
        throw _validation('content');
      }
      final Object? type = entry['type'];
      if (type == 'text') {
        _expectKeys(entry, const <String>{'type', 'text'}, 'content');
        final String text = _textValue(entry['text']);
        parts.add(OutgoingText(text));
        continue;
      }
      if (type == 'mention' && allowMentions) {
        _expectKeys(entry, const <String>{'type', 'account'}, 'content');
        parts.add(OutgoingMention(_accountValue(entry['account'], 'content')));
        continue;
      }
      if (type == 'image') {
        _expectKeys(entry, <String>{
          'type',
          'source',
          if (markdown) ...{'markdown_source', 'timeout_fallback'},
        }, 'content');
        final Object? source = entry['source'];
        if (source is! Map<String, dynamic>) {
          throw _validation('content');
        }
        _expectKeys(
          source,
          const <String>{'base64', 'path', 'url', 'mime_type', 'filename'},
          'content',
        );
        _validateSource(source, 'content');
        final markdownSource = entry.containsKey('markdown_source')
            ? _textValue(entry['markdown_source'])
            : null;
        final timeoutFallback = entry.containsKey('timeout_fallback')
            ? _textValue(entry['timeout_fallback'])
            : null;
        if (timeoutFallback != null && markdownSource == null) {
          throw _validation('content');
        }
        parts.add(
          OutgoingImage(
            MediaSource.fromJson(source),
            markdownSource: markdownSource,
            timeoutFallback: timeoutFallback,
          ),
        );
        continue;
      }
      throw _validation('content');
    }
    return parts;
  }

  OutgoingAttachment _attachment(_Request request) {
    // Shared schema: `cover: Source | None = None`. Omission and explicit null
    // are both valid; a present non-null cover must still be a strict Source.
    final Map<String, dynamic> source = request.object(
      'source',
      const <String>{'base64', 'path', 'url', 'mime_type', 'filename'},
    );
    _validateSource(source, 'source');
    Map<String, dynamic>? cover;
    if (request.raw['cover'] != null) {
      cover = request.object(
        'cover',
        const <String>{'base64', 'path', 'url', 'mime_type', 'filename'},
      );
      _validateSource(cover, 'cover');
    }
    return OutgoingAttachment(
      source: MediaSource.fromJson(source),
      cover: cover == null ? null : MediaSource.fromJson(cover),
    );
  }

  void _validateSource(Map<String, dynamic> source, String field) {
    final bool hasBase64 = source['base64'] is String;
    final bool hasPath = source['path'] is String;
    final bool hasUrl = source['url'] is String;
    if ((hasBase64 ? 1 : 0) + (hasPath ? 1 : 0) + (hasUrl ? 1 : 0) != 1) {
      throw _validation(field);
    }
    for (final String key in <String>['mime_type', 'filename']) {
      final Object? value = source[key];
      if (value is! String || value.isEmpty) {
        throw _validation(field);
      }
    }
  }

  String _textValue(Object? value) {
    if (value is! String || value.isEmpty || value.runes.length > 20000) {
      throw _validation('content');
    }
    return value;
  }

  String _accountValue(Object? value, String field) {
    if (value is! String || !ExpectedIdentity.isValidAccount(value)) {
      throw _validation(field);
    }
    return value;
  }

  String _opaqueValue(Object? value, String field) {
    if (value is! String || !ExpectedIdentity.isValidOpaque(value)) {
      throw _validation(field);
    }
    return value;
  }

  void _expectKeys(Map<String, dynamic> value, Set<String> allowed, String field) {
    if (value.keys.any((String key) => !allowed.contains(key))) {
      throw _validation(field);
    }
  }

  _V2Error _validation(String field) => _V2Error(
    422,
    'validation_error',
    _messageByCode['validation_error']!,
    <String>[field],
  );

  ({int status, Map<String, dynamic> body}) _fromFailure(
    AuthFailure failure,
    String path,
  ) {
    String code = failure.code == 'conflict'
        ? idempotencyConflictCode
        : failure.code;
    if (!_statusByCode.containsKey(code)) {
      code = 'upstream_unavailable';
    }
    final Set<String> known = <String>{
      ...(_fields[path] ?? const <String>{}),
      'body',
    };
    final List<String> fields = <String>[];
    for (final AuthFieldError item in failure.fields) {
      if (known.contains(item.field) && !fields.contains(item.field)) {
        fields.add(item.field);
      }
      if (fields.length >= 20) {
        break;
      }
    }
    return (
      status: _statusByCode[code]!,
      body: _error(
        _V2Error(
          _statusByCode[code]!,
          code,
          _messageByCode[code] ?? '请求未完成',
          fields,
        ),
      ),
    );
  }

  Map<String, dynamic> _error(_V2Error failure) {
    return <String, dynamic>{
      'error': <String, dynamic>{
        'code': failure.code,
        'message': failure.message,
        'fields': failure.fields,
      },
    };
  }
}

FederationRef _federationRef(_Request request, String field) {
  try {
    return FederationRef.fromJson(request.raw[field]);
  } on FormatException {
    throw request._invalid(field);
  }
}

class _V2Error implements Exception {
  const _V2Error(
    this.status,
    this.code,
    this.message, [
    this.fields = const <String>[],
  ]);

  final int status;
  final String code;
  final String message;
  final List<String> fields;
}

class _Args {
  _ExpectedAuth? expectedAuth;
  ExpectedIdentity? expectedIdentity;
  String? consumerId;
  int? revision;
  String? sessionId;
  final Map<String, Object?> values = <String, Object?>{};
  List<OutgoingPart>? content;
  OutgoingAttachment? attachment;
  MediaSource? avatar;
}

class _ExpectedAuth {
  const _ExpectedAuth({required this.account, required this.authGeneration});

  final String account;
  final String authGeneration;
}

/// Strict request accessor: unknown keys and explicit null are rejected.
class _Request {
  _Request(this.raw, this.allowed);

  final Map<String, dynamic> raw;
  final Set<String> allowed;

  bool contains(String field) => raw.containsKey(field);

  bool boolean(String field, bool fallback) {
    if (!contains(field)) return fallback;
    final Object? value = raw[field];
    if (value is! bool) throw _invalid(field);
    return value;
  }

  void check() {
    for (final String key in raw.keys) {
      if (!allowed.contains(key)) {
        throw _V2Error(
          422,
          'validation_error',
          '输入有误',
          <String>['body'],
        );
      }
    }
  }

  Map<String, dynamic> object(String field, Set<String> keys) {
    if (!raw.containsKey(field)) {
      throw _missing(field);
    }
    final Object? value = raw[field];
    if (value is! Map<String, dynamic>) {
      throw _invalid(field);
    }
    for (final String key in value.keys) {
      if (!keys.contains(key)) {
        throw _invalid(field);
      }
    }
    return value;
  }

  List<dynamic> list(String field, int min, int max) {
    if (!raw.containsKey(field)) {
      throw _missing(field);
    }
    final Object? value = raw[field];
    if (value is! List || value.length < min || value.length > max) {
      throw _invalid(field);
    }
    return value;
  }

  String account(String field) {
    final Object? value = raw[field];
    if (value is! String || !ExpectedIdentity.isValidAccount(value)) {
      throw raw.containsKey(field) ? _invalid(field) : _missing(field);
    }
    return value;
  }

  String opaque(String field) {
    final Object? value = raw[field];
    if (value is! String || !ExpectedIdentity.isValidOpaque(value)) {
      throw raw.containsKey(field) ? _invalid(field) : _missing(field);
    }
    return value;
  }

  String operationId(String field) {
    final Object? value = raw[field];
    if (value is! String ||
        value.isEmpty ||
        value.length > 128 ||
        !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value)) {
      throw raw.containsKey(field) ? _invalid(field) : _missing(field);
    }
    return value;
  }

  String pattern(String field, RegExp pattern) {
    final Object? value = raw[field];
    if (value is! String || !pattern.hasMatch(value)) {
      throw raw.containsKey(field) ? _invalid(field) : _missing(field);
    }
    return value;
  }

  String? string(
    String field, {
    bool allowEmpty = false,
    int minLength = 0,
    int? maxLength,
    bool nullable = false,
  }) {
    if (!raw.containsKey(field)) {
      throw _missing(field);
    }
    final Object? value = raw[field];
    if (value == null && nullable) {
      return null;
    }
    if (value is! String ||
        value.length < minLength ||
        (value.isEmpty && !allowEmpty) ||
        (maxLength != null && value.length > maxLength)) {
      throw _invalid(field);
    }
    return value;
  }

  int? integer(String field, int min, int max) {
    if (!raw.containsKey(field)) {
      throw _missing(field);
    }
    final Object? value = raw[field];
    if (value is! int || value < min || value > max) {
      throw _invalid(field);
    }
    return value;
  }

  int? timeout() {
    if (!raw.containsKey('timeout')) {
      return null;
    }
    final Object? value = raw['timeout'];
    if (value is! int || !const <int>{30, 60, 120}.contains(value)) {
      throw _invalid('timeout');
    }
    return value;
  }

  List<String> opaqueList(String field, int min, int max) {
    final List<dynamic> rawList = list(field, min, max);
    final List<String> result = <String>[];
    for (final Object? entry in rawList) {
      if (entry is! String || !ExpectedIdentity.isValidOpaque(entry)) {
        throw _invalid(field);
      }
      result.add(entry);
    }
    return result;
  }

  int? nullableInteger(String field, int min, int max) {
    if (!raw.containsKey(field) || raw[field] == null) {
      return null;
    }
    final Object? value = raw[field];
    if (value is! int || value < min || value > max) {
      throw _invalid(field);
    }
    return value;
  }

  String? optionalPattern(String field, RegExp pattern) {
    if (!raw.containsKey(field) || raw[field] == null) {
      return null;
    }
    final Object? value = raw[field];
    if (value is! String || !pattern.hasMatch(value)) {
      throw _invalid(field);
    }
    return value;
  }

  String? optionalString(
    String field, {
    bool allowEmpty = false,
    bool nullable = false,
  }) {
    if (!raw.containsKey(field)) {
      return null;
    }
    final Object? value = raw[field];
    if (value == null && nullable) {
      return null;
    }
    if (value is! String || (value.isEmpty && !allowEmpty)) {
      throw _invalid(field);
    }
    return value;
  }

  int? optionalInteger(String field, int min, int max) {
    if (!raw.containsKey(field)) {
      return null;
    }
    final Object? value = raw[field];
    if (value is! int || value < min || value > max) {
      throw _invalid(field);
    }
    return value;
  }

  _V2Error _missing(String field) =>
      _V2Error(422, 'validation_error', '输入有误', <String>[field]);

  _V2Error _invalid(String field) =>
      _V2Error(422, 'validation_error', '输入有误', <String>[field]);
}
