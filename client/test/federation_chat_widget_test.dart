import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/federation_chat_models.dart';
import 'package:bb_client/models/federation_directory_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/avatar_cache.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/conversation_access.dart';
import 'package:bb_client/services/federated_media_cache.dart';
import 'package:bb_client/services/group_api_client.dart';
import 'package:bb_client/services/group_service.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/services/profile_api_client.dart';
import 'package:bb_client/services/profile_service.dart';
import 'package:bb_client/ui/chat/federated_chat_pages.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/profile/federated_directory_ui.dart';
import 'package:bb_client/ui/profile/group_profile_host.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _AllowLoopbackHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..idleTimeout = Duration.zero;
}

Future<void> _settle(WidgetTester tester, {int rounds = 12}) async {
  for (int i = 0; i < rounds; i += 1) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
}

const String _localInstanceId =
    '1111111111111111111111111111111111111111111111111111111111111111';
const String _peerBInstanceId =
    '2222222222222222222222222222222222222222222222222222222222222222';
const String _remoteGroupId = 'group:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const String _directConversationId =
    'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';

const FederatedUserRef _localUser = FederatedUserRef(
  instanceId: _localInstanceId,
  userId: 'a0000000000000000000000000000001',
);
const FederatedUserRef _remotePeer = FederatedUserRef(
  instanceId: _peerBInstanceId,
  userId: 'b0000000000000000000000000000001',
);

class _Stage3MockServer {
  _Stage3MockServer._(this._server);

  static Future<_Stage3MockServer> start() async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final _Stage3MockServer instance = _Stage3MockServer._(server);
    server.listen(instance._handle);
    return instance;
  }

  final HttpServer _server;
  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}');

  bool failNextDirectSend = false;
  bool peerPaired = true;
  String groupSendAccess = 'available';
  bool queueNextAsPending = false;
  bool confirmPendingOnList = false;
  bool groupHistoryUnavailable = false;
  int? missingCachedGroupPosition;
  final List<int> cachedForwardCursors = <int>[];
  bool requireCachedHistoryReverification = false;
  bool mediaUnavailable = false;
  bool corruptNextMediaChunk = false;
  bool groupActive = true;
  int groupVisibleAfter = 1;
  int groupGrantRevision = 1;
  bool removeSelfAsRemoteOwnerTest = false;
  String activeAccount = '10000401';
  Map<String, FederatedUserRef>? directSessionPeers;
  List<FederatedGroupMember>? groupRoster;

  final List<FederatedGroupRef> remoteGroupSessions = <FederatedGroupRef>[
    const FederatedGroupRef(
      instanceId: _peerBInstanceId,
      groupId: _remoteGroupId,
    ),
  ];

  final Map<String, ({String mimeType, String filename, Uint8List bytes})>
  mediaBlobs =
      <String, ({String mimeType, String filename, Uint8List bytes})>{};

  final List<Map<String, dynamic>> outboxJobs = <Map<String, dynamic>>[];
  final Map<String, Map<String, dynamic>> _outboxPayloadById =
      <String, Map<String, dynamic>>{};
  int _outboxSeq = 0;

  final List<Map<String, dynamic>> directMessages = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'dm-1',
      'conversation_id': _directConversationId,
      'position': 1,
      'created_at': '2026-11-28T21:00:00Z',
      'sender': _remotePeer.toJson(),
      'recipient': _localUser.toJson(),
      'text': '你好（更早记录）',
    },
    <String, dynamic>{
      'id': 'dm-2',
      'conversation_id': _directConversationId,
      'position': 2,
      'created_at': '2026-11-28T21:01:00Z',
      'sender': _remotePeer.toJson(),
      'recipient': _localUser.toJson(),
      'text': '最新跨服私聊消息',
    },
  ];

  final List<Map<String, dynamic>> groupMessages = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 'gm-1',
      'position': 1,
      'created_at': '2026-11-28T20:50:00Z',
      'author': _remotePeer.toJson(),
      'kind': 'text',
      'text': '入群前的旧消息',
      'reply_to': null,
      'mentions': <Map<String, dynamic>>[],
    },
    <String, dynamic>{
      'id': 'gm-2',
      'position': 2,
      'created_at': '2026-11-28T21:05:00Z',
      'author': _remotePeer.toJson(),
      'kind': 'text',
      'text': '欢迎来到潮汐自习室',
      'reply_to': null,
      'mentions': <Map<String, dynamic>>[],
    },
    <String, dynamic>{
      'id': 'gm-3',
      'position': 3,
      'created_at': '2026-11-28T21:06:00Z',
      'author': _remotePeer.toJson(),
      'kind': 'attachment',
      'text': 'notes.pdf',
      'reply_to': null,
      'mentions': <Map<String, dynamic>>[],
    },
  ];

  final List<Map<String, dynamic>> directSendCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> groupSendCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> outboxCancelCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> decideCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> leaveCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> removeCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> mediaChunkCalls = <Map<String, dynamic>>[];

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final String path = request.uri.path;
    final String rawBody = await utf8.decoder.bind(request).join();
    final Map<String, dynamic>? body = rawBody.isEmpty
        ? null
        : (jsonDecode(rawBody) as Map<String, dynamic>);

    if (path == '/auth/me') {
      await _json(request, 200, <String, dynamic>{
        'account': activeAccount,
        'username': activeAccount == '10000401' ? 'Alice' : 'BobLocal',
        'signature': '本服测试账号',
        'avatar_url': '/avatars/$activeAccount.png',
        'avatar_version': 'u1',
      });
      return;
    }
    if (path == '/users') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'next_cursor': null,
      });
      return;
    }
    if (path == '/chat/conversations') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'next_cursor': null,
      });
      return;
    }
    if (path == '/chat/unread_summary' || path == '/chat/unread') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'total': 0,
      });
      return;
    }
    if (path == '/chat/alerts/summary') {
      await _json(request, 200, <String, dynamic>{'items': <dynamic>[]});
      return;
    }
    if (path == '/chat/notices/list') {
      await _json(request, 200, <String, dynamic>{
        'items': <dynamic>[],
        'next_cursor': null,
        'unread_count': 0,
        'pending_count': 0,
      });
      return;
    }
    if (path == '/chat/federation/users/search') {
      await _json(request, 200, <String, dynamic>{
        'local_instance_id': _localInstanceId,
        'pages': <Map<String, dynamic>>[
          <String, dynamic>{
            'origin': <String, dynamic>{
              'instance_id': _localInstanceId,
              'domain': 'alpha.bb.test',
            },
            'items': <Map<String, dynamic>>[
              <String, dynamic>{
                'user': _localUser.toJson(),
                'account': '10000401',
                'username': '林小满',
              },
            ],
            'next_after_account': null,
          },
          <String, dynamic>{
            'origin': <String, dynamic>{
              'instance_id': _peerBInstanceId,
              'domain': 'owl.im',
            },
            'items': <Map<String, dynamic>>[
              <String, dynamic>{
                'user': _remotePeer.toJson(),
                'account': '10000401',
                'username': '林小满',
              },
            ],
            'next_after_account': null,
          },
        ],
        'unavailable': <dynamic>[],
      });
      return;
    }
    if (path == '/chat/federation/direct/sessions') {
      final Map<String, FederatedUserRef> sessions =
          directSessionPeers ??
          <String, FederatedUserRef>{
            if (directMessages.isNotEmpty) _directConversationId: _remotePeer,
          };
      final String? after = body?['after_conversation_id'] as String?;
      final int limit = body?['limit'] as int? ?? 20;
      final List<MapEntry<String, FederatedUserRef>> rows = sessions.entries
          .where((entry) => after == null || entry.key.compareTo(after) > 0)
          .take(limit + 1)
          .toList();
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          for (final MapEntry<String, FederatedUserRef> row in rows.take(limit))
            <String, dynamic>{
              'peer': row.value.toJson(),
              'conversation_id': row.key,
              'last_position': directMessages.isEmpty
                  ? 1
                  : directMessages.last['position'],
            },
        ],
        'next_after_conversation_id': rows.length > limit
            ? rows[limit - 1].key
            : null,
      });
      return;
    }
    if (path == '/chat/federation/direct/history') {
      final int? before = body?['before_position'] as int?;
      if (directMessages.isEmpty) {
        await _json(request, 404, <String, dynamic>{
          'error': <String, dynamic>{
            'code': 'not_found',
            'message': '会话尚未建立',
            'fields': <dynamic>[],
          },
        });
        return;
      }
      final List<Map<String, dynamic>> matching = directMessages
          .where((m) => before == null || (m['position'] as int) < before)
          .toList();
      final List<Map<String, dynamic>> slice =
          matching.length > 1 && before == null
          ? matching.sublist(matching.length - 1)
          : matching;
      final int? nextBefore =
          slice.isNotEmpty &&
              (slice.first['position'] as int) >
                  (directMessages.first['position'] as int)
          ? slice.first['position'] as int
          : null;
      await _json(request, 200, <String, dynamic>{
        'peer': body!['peer'],
        'conversation_id': _directConversationId,
        'items': slice,
        'next_before_position': nextBefore,
      });
      return;
    }
    if (path == '/chat/federation/direct/send') {
      directSendCalls.add(body!);
      if (failNextDirectSend) {
        failNextDirectSend = false;
        await _json(request, 503, <String, dynamic>{
          'error': <String, dynamic>{
            'code': 'peer_unavailable',
            'message': '对端临时离线',
            'fields': <dynamic>[],
          },
        });
        return;
      }
      final int nextPos = directMessages.isEmpty
          ? 1
          : (directMessages.last['position'] as int) + 1;
      final Map<String, dynamic> msg = <String, dynamic>{
        'id': 'dm-$nextPos',
        'conversation_id': _directConversationId,
        'position': nextPos,
        'created_at': '2026-11-28T21:10:00Z',
        'sender': _localUser.toJson(),
        'recipient': body['peer'],
        'text': body['text'],
      };
      directMessages.add(msg);
      await _json(request, 200, <String, dynamic>{'message': msg});
      return;
    }
    if (path == '/chat/federation/peers/access') {
      await _json(request, 200, <String, dynamic>{
        'instance_id': body!['instance_id'],
        'paired': peerPaired,
      });
      return;
    }
    if (path == '/chat/federation/outbox/enqueue') {
      final String kind = body!['kind'] as String;
      final Map<String, dynamic> msgPayload =
          body['message'] as Map<String, dynamic>;
      final Object? target = msgPayload[kind == 'direct' ? 'peer' : 'group'];
      final String clientNonce = msgPayload['client_nonce'] as String;
      if (kind == 'direct') {
        directSendCalls.add(msgPayload);
        if (failNextDirectSend) {
          failNextDirectSend = false;
          await _json(request, 503, <String, dynamic>{
            'error': <String, dynamic>{
              'code': 'peer_unavailable',
              'message': '对端临时离线',
              'fields': <dynamic>[],
            },
          });
          return;
        }
        if (!peerPaired) {
          await _json(request, 403, <String, dynamic>{
            'error': <String, dynamic>{
              'code': 'peer_unpaired',
              'message': '双方已解除跨服互联',
              'fields': <dynamic>[],
            },
          });
          return;
        }
      } else if (kind == 'group') {
        groupSendCalls.add(msgPayload);
        if (groupSendAccess == 'unpaired') {
          await _json(request, 403, <String, dynamic>{
            'error': <String, dynamic>{
              'code': 'peer_unpaired',
              'message': '双方已解除跨服互联',
              'fields': <dynamic>[],
            },
          });
          return;
        }
      }

      for (final Map<String, dynamic> existing in outboxJobs) {
        if (existing['kind'] == kind &&
            jsonEncode(existing['target']) == jsonEncode(target) &&
            existing['client_nonce'] == clientNonce) {
          await _json(request, 202, existing);
          return;
        }
      }

      _outboxSeq += 1;
      final String id = _outboxSeq.toString().padLeft(32, '0');
      final bool pending = queueNextAsPending;
      queueNextAsPending = false;
      final Map<String, dynamic> sendObj = <String, dynamic>{
        'id': id,
        'kind': kind,
        'client_nonce': clientNonce,
        'target': target,
        'draft': pending
            ? <String, dynamic>{
                if (kind == 'group') ...<String, dynamic>{
                  'reply_to': null,
                  'mentions': <Object>[],
                },
                ...msgPayload,
              }
            : null,
        'state': pending ? 'pending' : 'confirmed',
        'error_code': null,
        'result': pending ? null : _confirmOutboxPayload(kind, msgPayload),
      };
      _outboxPayloadById[id] = msgPayload;
      outboxJobs.add(sendObj);
      await _json(request, 202, sendObj);
      return;
    }
    if (path == '/chat/federation/outbox/list') {
      if (confirmPendingOnList) {
        confirmPendingOnList = false;
        for (int i = 0; i < outboxJobs.length; i += 1) {
          final Map<String, dynamic> job = outboxJobs[i];
          if (job['state'] == 'pending') {
            final Map<String, dynamic> payload =
                _outboxPayloadById[job['id'] as String]!;
            outboxJobs[i] = <String, dynamic>{
              ...job,
              'draft': null,
              'state': 'confirmed',
              'error_code': null,
              'result': _confirmOutboxPayload(job['kind'] as String, payload),
            };
          }
        }
      }
      await _json(request, 200, <String, dynamic>{
        'items': outboxJobs,
        'next_after_sequence': _outboxSeq,
        'has_more': false,
      });
      return;
    }
    if (path == '/chat/federation/outbox/cancel') {
      outboxCancelCalls.add(body!);
      final String targetId = body['id'] as String;
      for (int i = 0; i < outboxJobs.length; i += 1) {
        if (outboxJobs[i]['id'] == targetId) {
          outboxJobs[i] = <String, dynamic>{
            ...outboxJobs[i],
            'draft': null,
            'state': 'cancelled',
          };
          await _json(request, 200, outboxJobs[i]);
          return;
        }
      }
      await _json(request, 404, <String, dynamic>{
        'error': <String, dynamic>{
          'code': 'not_found',
          'message': 'not_found',
          'fields': <dynamic>[],
        },
      });
      return;
    }
    if (path == '/chat/federation/groups/sessions') {
      final Object? after = body?['after_group'];
      final String? afterKey = after == null
          ? null
          : FederatedGroupRef.fromJson(after).stableKey;
      final int limit = body?['limit'] as int? ?? 20;
      final List<FederatedGroupRef> rows = remoteGroupSessions
          .where(
            (group) =>
                afterKey == null || group.stableKey.compareTo(afterKey) > 0,
          )
          .take(limit + 1)
          .toList();
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          for (final FederatedGroupRef group in rows.take(limit))
            <String, dynamic>{
              'group': group.toJson(),
              'name': group.groupId == _remoteGroupId ? '潮汐自习室' : group.groupId,
              'grant': <String, dynamic>{
                'active': groupActive,
                'revision': groupGrantRevision,
                'visible_after': groupVisibleAfter,
              },
              'cached_through': groupMessages.last['position'],
              'send_access': groupSendAccess,
            },
        ],
        'next_after_group': rows.length > limit
            ? rows[limit - 1].toJson()
            : null,
      });
      return;
    }
    if (path == '/chat/federation/groups/cached-history') {
      if (requireCachedHistoryReverification) {
        await _json(request, 409, <String, dynamic>{
          'error': <String, dynamic>{
            'code': 'membership_verification_required',
            'message': 'membership_verification_required',
            'fields': <dynamic>[],
          },
        });
        return;
      }
      final int? after = body?['after_position'] as int?;
      final int? before = body?['before_position'] as int?;
      final int limit = body?['limit'] as int? ?? 20;
      if (before == null) {
        cachedForwardCursors.add(after ?? 0);
      }
      final int minPos = (after != null && after > groupVisibleAfter)
          ? after
          : groupVisibleAfter;
      final List<Map<String, dynamic>> visible = groupMessages
          .where(
            (m) =>
                (m['position'] as int) > minPos &&
                m['position'] != missingCachedGroupPosition &&
                (before == null || (m['position'] as int) < before),
          )
          .toList();
      final int start = before == null || visible.length <= limit
          ? 0
          : visible.length - limit;
      final List<Map<String, dynamic>> page = visible
          .skip(start)
          .take(limit)
          .toList();
      final int cursor = page.isEmpty
          ? before ?? minPos
          : (before == null ? page.last : page.first)['position'] as int;
      await _json(request, 200, <String, dynamic>{
        'grant': <String, dynamic>{
          'active': groupActive,
          'revision': groupGrantRevision,
          'visible_after': groupVisibleAfter,
        },
        'items': page,
        'next_position': cursor,
        'has_more': visible.length > limit,
      });
      return;
    }
    if (path == '/chat/federation/groups/media') {
      mediaChunkCalls.add(body!);
      if (mediaUnavailable) {
        await _json(request, 502, <String, dynamic>{
          'error': <String, dynamic>{
            'code': 'federation_media_unavailable',
            'message': '来源服务器离线，无法读取分块',
            'fields': <dynamic>[],
          },
        });
        return;
      }
      final String mediaId = body['media_id'] as String;
      final int offset = body['offset'] as int? ?? 0;
      final blob = mediaBlobs[mediaId];
      if (blob == null) {
        await _json(request, 404, <String, dynamic>{
          'error': <String, dynamic>{
            'code': 'not_found',
            'message': 'not_found',
            'fields': <dynamic>[],
          },
        });
        return;
      }
      const int chunkSize = 256 * 1024;
      final int end = (offset + chunkSize > blob.bytes.length)
          ? blob.bytes.length
          : offset + chunkSize;
      final Uint8List slice = Uint8List.sublistView(blob.bytes, offset, end);
      String digest = sha256.convert(slice).toString();
      if (corruptNextMediaChunk) {
        corruptNextMediaChunk = false;
        digest = '0' * 64;
      }
      await _json(request, 200, <String, dynamic>{
        'media': <String, dynamic>{
          'media_id': mediaId,
          'media_type': 'image',
          'mime_type': blob.mimeType,
          'filename': blob.filename,
          'byte_size': blob.bytes.length,
        },
        'offset': offset,
        'complete': end >= blob.bytes.length,
        'sha256': digest,
        'base64': base64Encode(slice),
      });
      return;
    }
    if (path == '/chat/federation/groups/inbox') {
      await _json(request, 200, <String, dynamic>{
        'local_instance_id': _localInstanceId,
        'pages': <Map<String, dynamic>>[
          <String, dynamic>{
            'origin': <String, dynamic>{
              'instance_id': _peerBInstanceId,
              'domain': 'owl.im',
            },
            'items': <Map<String, dynamic>>[
              <String, dynamic>{
                'request_id': '66666666666666666666666666666666',
                'group': <String, dynamic>{
                  'instance_id': _peerBInstanceId,
                  'group_id': _remoteGroupId,
                },
                'user': _localUser.toJson(),
                'actor': _remotePeer.toJson(),
                'kind': 'invitation',
                'group_name': '潮汐自习室',
                'created_at': '2026-11-28T20:55:00Z',
              },
            ],
            'next_before_request_id': null,
          },
        ],
        'unavailable': <dynamic>[],
      });
      return;
    }
    if (path == '/chat/federation/groups/decide') {
      decideCalls.add(body!);
      await _json(request, 200, <String, dynamic>{
        'request': <String, dynamic>{
          'request_id': body['request_id'],
          'group': body['group'],
          'user': _localUser.toJson(),
          'actor': _remotePeer.toJson(),
          'kind': 'invitation',
          'group_name': '潮汐自习室',
          'created_at': '2026-11-28T20:55:00Z',
        },
        'state': (body['accept'] as bool) ? 'accepted' : 'rejected',
      });
      return;
    }
    if (path == '/chat/federation/groups/members') {
      if (!groupActive) {
        await _json(request, 404, <String, dynamic>{
          'error': <String, dynamic>{
            'code': 'not_found',
            'message': 'not_found',
            'fields': <dynamic>[],
          },
        });
        return;
      }
      final List<FederatedGroupMember> roster =
          groupRoster ??
          <FederatedGroupMember>[
            FederatedGroupMember(
              user: _localUser,
              account: '10000401',
              username: 'Alice',
              role: removeSelfAsRemoteOwnerTest
                  ? FederatedGroupMemberRole.owner
                  : FederatedGroupMemberRole.member,
            ),
            FederatedGroupMember(
              user: _remotePeer,
              account: '10000401',
              username: 'Bob@Owl',
              role: removeSelfAsRemoteOwnerTest
                  ? FederatedGroupMemberRole.member
                  : FederatedGroupMemberRole.owner,
            ),
          ];
      final Object? after = body?['after_user'];
      final String? afterKey = after == null
          ? null
          : FederatedUserRef.fromJson(after).stableKey;
      final int limit = body?['limit'] as int? ?? 20;
      final List<FederatedGroupMember> rows = roster
          .where(
            (member) =>
                afterKey == null ||
                member.user.stableKey.compareTo(afterKey) > 0,
          )
          .take(limit + 1)
          .toList();
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          for (final FederatedGroupMember row in rows.take(limit))
            <String, dynamic>{
              'user': row.user.toJson(),
              'account': row.account,
              'username': row.username,
              'role': row.role.wire,
            },
        ],
        'next_user': rows.length > limit ? rows[limit - 1].user.toJson() : null,
      });
      return;
    }
    if (path == '/chat/federation/groups/history') {
      if (groupHistoryUnavailable) {
        await _json(request, 502, <String, dynamic>{
          'error': <String, dynamic>{
            'code': 'peer_unavailable',
            'message': '群主服暂时离线',
            'fields': <dynamic>[],
          },
        });
        return;
      }
      if (!groupActive) {
        await _json(request, 404, <String, dynamic>{
          'error': <String, dynamic>{
            'code': 'not_found',
            'message': 'not_found',
            'fields': <dynamic>[],
          },
        });
        return;
      }
      final int? after = body?['after_position'] as int?;
      final int? before = body?['before_position'] as int?;
      final int minPos = (after != null && after > groupVisibleAfter)
          ? after
          : groupVisibleAfter;
      final List<Map<String, dynamic>> visible = groupMessages
          .where(
            (m) =>
                (m['position'] as int) > minPos &&
                (before == null || (m['position'] as int) < before),
          )
          .toList();
      final int cursor = visible.isNotEmpty
          ? visible.last['position'] as int
          : minPos;
      await _json(request, 200, <String, dynamic>{
        'grant': <String, dynamic>{
          'active': groupActive,
          'revision': groupGrantRevision,
          'visible_after': groupVisibleAfter,
        },
        'items': visible,
        'next_position': cursor,
        'has_more': false,
      });
      return;
    }
    if (path == '/chat/federation/groups/send') {
      groupSendCalls.add(body!);
      final int nextPos = (groupMessages.last['position'] as int) + 1;
      final Map<String, dynamic> msg = <String, dynamic>{
        'id': 'gm-$nextPos',
        'position': nextPos,
        'created_at': '2026-11-28T21:15:00Z',
        'author': _localUser.toJson(),
        'kind': 'text',
        'text': body['text'],
        'reply_to': body['reply_to'],
        'mentions': body['mentions'] ?? <dynamic>[],
      };
      groupMessages.add(msg);
      await _json(request, 200, msg);
      return;
    }
    if (path == '/chat/federation/groups/leave') {
      leaveCalls.add(body!);
      groupActive = false;
      await _json(request, 200, <String, dynamic>{
        'active': false,
        'revision': 2,
        'visible_after': 3,
      });
      return;
    }
    if (path == '/chat/federation/groups/remove') {
      removeCalls.add(body!);
      await _json(request, 200, <String, dynamic>{
        'active': false,
        'revision': 2,
        'visible_after': 3,
      });
      return;
    }
    await _json(request, 404, <String, dynamic>{
      'error': <String, dynamic>{
        'code': 'not_found',
        'message': 'not_found',
        'fields': <dynamic>[],
      },
    });
  }

  Map<String, dynamic> _confirmOutboxPayload(
    String kind,
    Map<String, dynamic> body,
  ) {
    if (kind == 'direct') {
      final int nextPos = directMessages.isEmpty
          ? 1
          : (directMessages.last['position'] as int) + 1;
      final Map<String, dynamic> msg = <String, dynamic>{
        'id': 'dm-$nextPos',
        'conversation_id': _directConversationId,
        'position': nextPos,
        'created_at': '2026-11-28T21:10:00Z',
        'sender': _localUser.toJson(),
        'recipient': body['peer'],
        'text': body['text'],
      };
      directMessages.add(msg);
      return <String, dynamic>{'message': msg};
    }
    final int nextPos = (groupMessages.last['position'] as int) + 1;
    final Map<String, dynamic> msg = <String, dynamic>{
      'id': 'gm-$nextPos',
      'position': nextPos,
      'created_at': '2026-11-28T21:15:00Z',
      'author': _localUser.toJson(),
      'kind': 'text',
      'text': body['text'],
      'reply_to': body['reply_to'],
      'mentions': body['mentions'] ?? <dynamic>[],
    };
    groupMessages.add(msg);
    return msg;
  }

  Future<void> _json(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}

void main() {
  test(
    'Stage 3 models and GroupService client validation enforce contract rules',
    () async {
      final Directory dir = await Directory.systemTemp.createTemp('bb_s3_val_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final AuthSession session = AuthSession()
        ..establish(
          token: 'tok',
          user: const AuthUser(account: '10000401', username: 'Alice'),
        );
      final GroupService groups = GroupService(
        api: GroupApiClient(baseUri: Uri.parse('http://127.0.0.1:1')),
        session: session,
        avatarCache: AvatarCache(),
      );

      expect(
        () => groups.sendFederatedDirectMessage(
          peer: _remotePeer,
          clientNonce: 'n1',
          text: '',
        ),
        throwsA(isA<AuthFailure>()),
      );
      expect(
        () => groups.sendFederatedDirectMessage(
          peer: _remotePeer,
          clientNonce: 'n2',
          text: 'a' * (maxFederatedChatTextLength + 1),
        ),
        throwsA(isA<AuthFailure>()),
      );
      expect(
        () => groups.sendFederatedGroupMessage(
          group: const FederatedGroupRef(
            instanceId: _peerBInstanceId,
            groupId: _remoteGroupId,
          ),
          clientNonce: 'g1',
          text: 'hi',
          mentions: const <FederatedUserRef>[_remotePeer, _remotePeer],
        ),
        throwsA(isA<AuthFailure>()),
      );
    },
  );

  group('Stage 3 federated DM & group UI flows', () {
    late _Stage3MockServer server;
    late Directory tempDir;
    late AuthService auth;
    late ProfileService profile;
    late HeartbeatController heartbeat;
    late ChatService chat;
    late GroupService groups;
    late SharedConversationService shared;

    setUpAll(() {
      HttpOverrides.global = _AllowLoopbackHttpOverrides();
    });

    setUp(() async {
      server = await _Stage3MockServer.start();
      tempDir = await Directory.systemTemp.createTemp('bb_s3_ui_');
      final AuthSession session = AuthSession()
        ..establish(
          token: 'test-token',
          user: const AuthUser(account: '10000401', username: 'Alice'),
        );
      auth = AuthService(
        api: AuthApiClient(baseUri: server.baseUri),
        session: session,
      );
      profile = ProfileService(
        api: ProfileApiClient(baseUri: server.baseUri),
        auth: auth,
        cache: AvatarCache(),
      );
      heartbeat = HeartbeatController(auth: auth);
      chat = ChatService(
        api: ChatApiClient(baseUri: server.baseUri),
        session: session,
        ledger: ChatLedger.atPath('${tempDir.path}/ledger.json'),
        cacheRoot: tempDir,
      );
      groups = GroupService(
        api: GroupApiClient(baseUri: server.baseUri),
        session: session,
        avatarCache: AvatarCache(),
        federatedMediaCache: FederatedMediaCache(
          directory: Directory('${tempDir.path}/fed-media-cache'),
        ),
      );
      shared = SharedConversationService(
        api: chat.api,
        session: session,
        access: ConversationAccessController(),
        durableChat: chat,
      );
    });

    tearDown(() async {
      shared.dispose();
      heartbeat.stop();
      await chat.dispose();
      await server.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    testWidgets(
      'direct chat opens from 3B search & sessions list, paginates older, and retries failed send with same client_nonce',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: HomeView(
              user: const AuthUser(account: '10000401', username: 'Alice'),
              profile: profile,
              auth: auth,
              heartbeat: heartbeat,
              chat: chat,
              groups: groups,
              shared: shared,
              onSignedOut: (_) {},
              onSessionExpired: () {},
            ),
          ),
        );
        await _settle(tester);

        // UsersListView shows existing federated DM session row from /direct/sessions.
        expect(
          find.byKey(
            const ValueKey<String>('fed-direct-session-$_directConversationId'),
          ),
          findsOneWidget,
        );

        // Search -> pick remote -> 3B picker -> opens FederatedDirectChatPage directly.
        await tester.tap(find.byKey(HomeView.findUserKey));
        await _settle(tester);
        await tester.enterText(
          find.byKey(FederatedUserSearchSheet.queryInputKey),
          '林小满',
        );
        await tester.tap(find.byKey(FederatedUserSearchSheet.searchSubmitKey));
        await _settle(tester);
        await tester.tap(
          find.byKey(ValueKey<String>('fed-user-row-${_remotePeer.stableKey}')),
        );
        await _settle(tester);
        await tester.tap(find.byKey(FederatedUserSearchSheet.sendMessageKey));
        await _settle(tester);
        await tester.tap(
          find.byKey(
            ValueKey<String>('same-number-pick-${_remotePeer.stableKey}'),
          ),
        );
        await _settle(tester);

        expect(find.byType(FederatedDirectChatPage), findsOneWidget);
        expect(find.text('最新跨服私聊消息'), findsOneWidget);

        // Load older message via before_position.
        await tester.tap(find.byKey(FederatedDirectChatPage.loadOlderKey));
        await _settle(tester);
        expect(find.text('你好（更早记录）'), findsOneWidget);

        // Fail once -> retry reuses identical client_nonce.
        server.failNextDirectSend = true;
        await tester.enterText(
          find.byKey(FederatedDirectChatPage.inputKey),
          '离线重发测试',
        );
        await tester.tap(find.byKey(FederatedDirectChatPage.sendButtonKey));
        await _settle(tester);

        expect(find.text('重试发送'), findsOneWidget);
        expect(server.directSendCalls, hasLength(1));
        final String nonce =
            server.directSendCalls.first['client_nonce'] as String;

        await tester.tap(find.text('重试发送'));
        await _settle(tester);
        expect(server.directSendCalls, hasLength(2));
        expect(server.directSendCalls.last['client_nonce'], nonce);
        expect(find.text('离线重发测试'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );

    testWidgets(
      'inbox decision accepts invitation -> opens FederatedGroupChatPage -> sends reply & mention -> leaves group (revoked)',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: NotificationCenterHost(
              groups: groups,
              chat: chat,
              profile: profile,
              onSessionExpired: () {},
            ),
          ),
        );
        await _settle(tester);

        await tester.ensureVisible(
          find.byKey(
            const ValueKey<String>(
              'fed-inbox-66666666666666666666666666666666-accept',
            ),
          ),
        );
        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'fed-inbox-66666666666666666666666666666666-accept',
            ),
          ),
        );
        await _settle(tester);
        expect(server.decideCalls.single['accept'], true);

        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'fed-inbox-66666666666666666666666666666666-open-chat',
            ),
          ),
        );
        await _settle(tester);

        expect(find.byType(FederatedGroupChatPage), findsOneWidget);
        // Only post-visible_after messages render (gm-1 hidden, gm-2 & attachment placeholder gm-3 shown).
        expect(find.text('入群前的旧消息'), findsNothing);
        expect(find.text('欢迎来到潮汐自习室'), findsOneWidget);
        expect(find.textContaining('notes.pdf'), findsOneWidget);

        // Pick mention & reply to gm-2, then send.
        await tester.tap(
          find.byKey(const ValueKey<String>('fed-gm-reply-btn-gm-2')),
        );
        await _settle(tester);
        await tester.tap(find.byKey(FederatedGroupChatPage.mentionButtonKey));
        await _settle(tester);
        await tester.tap(
          find.byKey(
            ValueKey<String>('fed-mention-pick-${_remotePeer.stableKey}'),
          ),
        );
        await _settle(tester);

        await tester.enterText(
          find.byKey(FederatedGroupChatPage.inputKey),
          '收到，感谢邀请',
        );
        await tester.tap(find.byKey(FederatedGroupChatPage.sendButtonKey));
        await _settle(tester);

        expect(server.groupSendCalls.single['reply_to'], 'gm-2');
        expect(server.groupSendCalls.single['mentions'], <Map<String, dynamic>>[
          _remotePeer.toJson(),
        ]);
        expect(find.text('收到，感谢邀请'), findsOneWidget);

        // Open members sheet & leave group -> transitions to revoked state & clears view.
        await tester.tap(find.byKey(FederatedGroupChatPage.membersButtonKey));
        await _settle(tester);
        await tester.tap(find.byKey(const Key('fed-group-leave-button')));
        await _settle(tester);

        expect(server.leaveCalls, hasLength(1));
        expect(find.byKey(FederatedGroupChatPage.revokedKey), findsOneWidget);
        expect(find.text('收到，感谢邀请'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );

    for (final bool direct in <bool>[true, false]) {
      testWidgets(
        'Stage 4 ${direct ? 'direct' : 'group'} outbox survives client reopen',
        (WidgetTester tester) async {
          await tester.binding.setSurfaceSize(const Size(390, 844));
          final GroupService reopened = GroupService(
            api: groups.api,
            session: groups.session,
            avatarCache: AvatarCache(),
          );
          const FederatedGroupRef group = FederatedGroupRef(
            instanceId: _peerBInstanceId,
            groupId: _remoteGroupId,
          );
          const String text = '重开后取消';
          Future<FederatedQueuedSend> enqueue({required bool decoy}) {
            server.queueNextAsPending = true;
            return direct
                ? groups.enqueueFederatedDirectOutbox(
                    peer: decoy
                        ? const FederatedUserRef(
                            instanceId: _peerBInstanceId,
                            userId: 'b0000000000000000000000000000002',
                          )
                        : _remotePeer,
                    clientNonce: 'cold',
                    text: decoy ? '另一会话' : text,
                  )
                : groups.enqueueFederatedGroupOutbox(
                    group: decoy
                        ? const FederatedGroupRef(
                            instanceId: _peerBInstanceId,
                            groupId: 'group:cccccccccccccccccccccccccccccccc',
                          )
                        : group,
                    clientNonce: 'cold',
                    text: decoy ? '另一会话' : text,
                  );
          }

          final FederatedQueuedSend? job = await tester.runAsync(() async {
            await enqueue(decoy: true);
            return enqueue(decoy: false);
          });
          expect(job!.state, FederatedDeliveryState.pending);
          await tester.pumpWidget(
            MaterialApp(
              theme: buildAppTheme(),
              home: direct
                  ? FederatedDirectChatPage(groups: reopened, peer: _remotePeer)
                  : FederatedGroupChatPage(
                      groups: reopened,
                      group: group,
                      name: '潮汐自习室',
                      localInstanceId: _localInstanceId,
                    ),
            ),
          );
          await _settle(tester);
          expect(find.text(text), findsOneWidget);
          expect(find.text('另一会话'), findsNothing);
          await tester.tap(find.text('取消排队'));
          await _settle(tester);
          expect(server.outboxCancelCalls.single['id'], job.id);
          expect(find.text(text), findsNothing);
          expect(server.outboxJobs.first['state'], 'pending');
          await tester.pumpWidget(const SizedBox.shrink());
          await _settle(tester, rounds: 4);
        },
      );
    }

    testWidgets(
      'Stage 4 outbox queues (202), cancels pending without duplicate, and confirms on sync',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: FederatedDirectChatPage(
              peer: _remotePeer,
              origin: const FederatedOrigin(
                instanceId: _peerBInstanceId,
                domain: 'owl.im',
              ),
              groups: groups,
              onSessionExpired: () {},
            ),
          ),
        );
        await _settle(tester);

        // First send enters pending queue; cancel removes it before delivery.
        server.queueNextAsPending = true;
        await tester.enterText(
          find.byKey(FederatedDirectChatPage.inputKey),
          '准备取消的离线消息',
        );
        await tester.tap(find.byKey(FederatedDirectChatPage.sendButtonKey));
        await _settle(tester);

        expect(find.text('准备取消的离线消息'), findsOneWidget);
        expect(find.text('排队待发送'), findsOneWidget);
        expect(find.text('取消排队'), findsOneWidget);

        await tester.tap(find.text('取消排队'));
        await _settle(tester);
        expect(server.outboxCancelCalls, hasLength(1));
        expect(find.text('准备取消的离线消息'), findsNothing);

        // Second send queues as pending, then reconnects and confirms on refresh without duplicate.
        server.queueNextAsPending = true;
        await tester.enterText(
          find.byKey(FederatedDirectChatPage.inputKey),
          '排队后补发确认消息',
        );
        await tester.tap(find.byKey(FederatedDirectChatPage.sendButtonKey));
        await _settle(tester);

        expect(find.text('排队待发送'), findsOneWidget);
        server.confirmPendingOnList = true;
        await tester.tap(find.byKey(FederatedDirectChatPage.refreshKey));
        await _settle(tester);

        expect(find.text('排队待发送'), findsNothing);
        expect(find.text('排队后补发确认消息'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );

    testWidgets(
      'Stage 4 group confirmation cannot skip catch-up or duplicate history',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        server.groupMessages.removeLast();

        Future<void> openGroup() async {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildAppTheme(),
              home: FederatedGroupChatPage(
                groups: groups,
                group: const FederatedGroupRef(
                  instanceId: _peerBInstanceId,
                  groupId: _remoteGroupId,
                ),
                name: '潮汐自习室',
                localInstanceId: _localInstanceId,
              ),
            ),
          );
          await _settle(tester);
        }

        void hostSends(String text) {
          server._confirmOutboxPayload('group', <String, dynamic>{
            'text': text,
          })['author'] = _remotePeer
              .toJson();
        }

        Future<void> poll() async {
          await tester.pump(const Duration(seconds: 3));
          await _settle(tester);
        }

        final Finder preceding = find.text('离线期间的群消息');
        final Finder sent = find.text('本机排队的群消息');
        final Finder following = find.text('重连后的群消息');
        void expectOrdered() {
          for (final Finder message in <Finder>[preceding, sent, following]) {
            expect(message, findsOneWidget);
          }
          expect(
            tester.getTopLeft(preceding).dy,
            lessThan(tester.getTopLeft(sent).dy),
          );
          expect(
            tester.getTopLeft(sent).dy,
            lessThan(tester.getTopLeft(following).dy),
          );
        }

        await openGroup();
        server.queueNextAsPending = true;
        await tester.enterText(
          find.byKey(FederatedGroupChatPage.inputKey),
          '本机排队的群消息',
        );
        await tester.tap(find.byKey(FederatedGroupChatPage.sendButtonKey));
        await _settle(tester);
        expect(find.text('取消排队'), findsOneWidget);

        hostSends('离线期间的群消息');
        server.groupHistoryUnavailable = true;
        server.confirmPendingOnList = true;
        await poll();
        expect(sent, findsOneWidget);
        expect(find.text('取消排队'), findsNothing);
        expect(preceding, findsNothing);

        hostSends('重连后的群消息');
        server.groupHistoryUnavailable = false;
        await poll();
        expectOrdered();
        await poll();
        expectOrdered();

        await tester.pumpWidget(const SizedBox.shrink());
        server.missingCachedGroupPosition = 3;
        await openGroup();
        expectOrdered();
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final (String mode, int count) in <(String, int)>[
      ('offline', 501),
      ('unpaired', 501),
      ('unpaired', 500),
    ]) {
      testWidgets('Stage 4 reads all $count cached group messages when $mode', (
        WidgetTester tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        server.groupSendAccess = mode;
        server.groupHistoryUnavailable = true;
        server.groupMessages
          ..clear()
          ..addAll(<Map<String, dynamic>>[
            for (int position = 1; position <= count + 1; position += 1)
              <String, dynamic>{
                'id': 'gm-$position',
                'position': position,
                'created_at': '2026-11-28T21:00:00Z',
                'author': _remotePeer.toJson(),
                'kind': 'text',
                'text': 'cached-$position',
                'mentions': <Object>[],
              },
          ]);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: FederatedGroupChatPage(
              groups: groups,
              group: const FederatedGroupRef(
                instanceId: _peerBInstanceId,
                groupId: _remoteGroupId,
              ),
              name: '缓存群聊',
              localInstanceId: _localInstanceId,
            ),
          ),
        );
        final Finder refresh = find.byKey(FederatedGroupChatPage.refreshKey);
        for (
          int wait = 0;
          wait < 30 && tester.widget<IconButton>(refresh).onPressed == null;
          wait += 1
        ) {
          await _settle(tester, rounds: 6);
        }
        expect(tester.widget<IconButton>(refresh).onPressed, isNotNull);
        expect(find.text('cached-1'), findsNothing);
        expect(find.text('cached-2'), findsOneWidget);
        expect(server.cachedForwardCursors, hasLength(25));
        expect(
          tester
              .widget<TextField>(find.byKey(FederatedGroupChatPage.inputKey))
              .enabled,
          mode != 'unpaired',
        );

        final Finder scrollable = find
            .descendant(
              of: find.byKey(FederatedGroupChatPage.listKey),
              matching: find.byType(Scrollable),
            )
            .first;
        final Finder last = find.text('cached-${count + 1}');
        for (int drag = 0; drag < 160 && last.evaluate().isEmpty; drag += 1) {
          await tester.drag(scrollable, const Offset(0, -600));
          await tester.pump(const Duration(milliseconds: 30));
          final ScrollPosition position = tester
              .state<ScrollableState>(scrollable)
              .position;
          if (position.extentAfter <= position.viewportDimension) {
            await _settle(tester, rounds: 3);
          }
        }
        expect(last, findsOneWidget);
        expect(
          server.cachedForwardCursors.where((cursor) => cursor == 501),
          hasLength(count > 500 ? 1 : 0),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 8);
      });
    }

    for (final int count in <int>[500, 501]) {
      testWidgets('Stage 4 HomeView can reach all $count direct sessions', (
        WidgetTester tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        server.peerPaired = false;
        server.groupSendAccess = 'unpaired';
        server.directSessionPeers = <String, FederatedUserRef>{
          for (int rank = 1; rank <= count; rank += 1)
            rank.toRadixString(16).padLeft(64, '0'): FederatedUserRef(
              instanceId: _peerBInstanceId,
              userId: rank.toRadixString(16).padLeft(32, '0'),
            ),
        };
        Finder row(String id) =>
            find.byKey(ValueKey<String>('fed-direct-session-$id'));
        final Finder first = row(server.directSessionPeers!.keys.first);
        final Finder last = row(server.directSessionPeers!.keys.last);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: HomeView(
              user: const AuthUser(account: '10000401', username: 'Alice'),
              profile: profile,
              auth: auth,
              heartbeat: heartbeat,
              chat: chat,
              groups: groups,
              shared: shared,
              onSignedOut: (_) {},
              onSessionExpired: () {},
            ),
          ),
        );
        for (int wait = 0; wait < 40 && first.evaluate().isEmpty; wait += 1) {
          await _settle(tester, rounds: 6);
        }
        expect(first, findsOneWidget);
        await tester.scrollUntilVisible(
          last,
          600,
          scrollable: find
              .descendant(
                of: find.byKey(UsersListView.listKey),
                matching: find.byType(Scrollable),
              )
              .first,
          maxScrolls: 160,
        );
        expect(last, findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 8);
        await tester.pump(const Duration(seconds: 7));
      });

      testWidgets(
        'Stage 4 roster and mention picker can reach all $count members',
        (WidgetTester tester) async {
          await tester.binding.setSurfaceSize(const Size(390, 844));
          server.groupRoster = <FederatedGroupMember>[
            for (int rank = 1; rank <= count; rank += 1)
              FederatedGroupMember(
                user: FederatedUserRef(
                  instanceId: _peerBInstanceId,
                  userId: rank.toRadixString(16).padLeft(32, '0'),
                ),
                account: (20000000 + rank).toString(),
                username: 'Member $rank',
                role: FederatedGroupMemberRole.member,
              ),
          ];
          final FederatedGroupMember last = server.groupRoster!.last;
          await tester.pumpWidget(
            MaterialApp(
              theme: buildAppTheme(),
              home: FederatedGroupChatPage(
                groups: groups,
                group: const FederatedGroupRef(
                  instanceId: _peerBInstanceId,
                  groupId: _remoteGroupId,
                ),
                name: '潮汐自习室',
                localInstanceId: _localInstanceId,
              ),
            ),
          );
          final Finder ready = find.byKey(FederatedGroupChatPage.refreshKey);
          for (
            int wait = 0;
            wait < 40 && tester.widget<IconButton>(ready).onPressed == null;
            wait += 1
          ) {
            await _settle(tester, rounds: 6);
          }
          expect(tester.widget<IconButton>(ready).onPressed, isNotNull);
          await tester.tap(find.byKey(FederatedGroupChatPage.membersButtonKey));
          final Finder title = find.textContaining('跨服群成员 ·');
          for (int wait = 0; wait < 40 && title.evaluate().isEmpty; wait += 1) {
            await _settle(tester, rounds: 6);
          }
          expect(find.text('跨服群成员 · $count'), findsOneWidget);
          final Finder scroller = find
              .descendant(
                of: find.byType(BottomSheet),
                matching: find.byType(Scrollable),
              )
              .first;
          final Finder lastMember = find.byKey(
            ValueKey<String>('fed-member-row-${last.user.stableKey}'),
          );
          await tester.scrollUntilVisible(
            lastMember,
            600,
            scrollable: scroller,
            maxScrolls: 160,
          );
          expect(lastMember, findsOneWidget);
          Navigator.of(tester.element(title)).pop();
          await _settle(tester);
          await tester.tap(find.byKey(FederatedGroupChatPage.mentionButtonKey));
          await _settle(tester);
          final Finder lastMention = find.byKey(
            ValueKey<String>('fed-mention-pick-${last.user.stableKey}'),
          );
          await tester.scrollUntilVisible(
            lastMention,
            600,
            scrollable: scroller,
            maxScrolls: 160,
          );
          await tester.tap(lastMention);
          await _settle(tester);
          expect(find.text('@${last.username}'), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
          await _settle(tester, rounds: 12);
        },
      );
    }

    testWidgets('Stage 4 opens the 501st unpaired group from HomeView', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      server.groupSendAccess = 'unpaired';
      server.groupHistoryUnavailable = true;
      server.remoteGroupSessions
        ..clear()
        ..addAll(<FederatedGroupRef>[
          for (int rank = 1; rank <= 501; rank += 1)
            FederatedGroupRef(
              instanceId: _peerBInstanceId,
              groupId: 'group:${rank.toRadixString(16).padLeft(32, '0')}',
            ),
        ]);
      Finder row(FederatedGroupRef ref) =>
          find.byKey(ValueKey<String>('fed-group-bookmark-${ref.stableKey}'));
      final Finder first = row(server.remoteGroupSessions.first);
      final Finder last = row(server.remoteGroupSessions.last);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: HomeView(
            user: const AuthUser(account: '10000401', username: 'Alice'),
            profile: profile,
            auth: auth,
            heartbeat: heartbeat,
            chat: chat,
            groups: groups,
            shared: shared,
            onSignedOut: (_) {},
            onSessionExpired: () {},
          ),
        ),
      );
      for (int wait = 0; wait < 40 && first.evaluate().isEmpty; wait += 1) {
        await _settle(tester, rounds: 6);
      }
      expect(first, findsOneWidget);
      final Finder scroller = find
          .descendant(
            of: find.byKey(UsersListView.listKey),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        last,
        600,
        scrollable: scroller,
        maxScrolls: 160,
      );
      await tester.tap(last);
      final Finder banner = find.byKey(
        FederatedGroupChatPage.unpairedBannerKey,
      );
      for (int wait = 0; wait < 40 && banner.evaluate().isEmpty; wait += 1) {
        await _settle(tester, rounds: 6);
      }
      expect(banner, findsOneWidget);
      await _settle(tester, rounds: 6);
      expect(find.text('欢迎来到潮汐自习室'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(FederatedGroupChatPage.inputKey))
            .enabled,
        isFalse,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, rounds: 8);
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('Stage 4 cached history alone cannot enable group input', (
      WidgetTester tester,
    ) async {
      server.remoteGroupSessions.clear();
      server.groupHistoryUnavailable = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: FederatedGroupChatPage(
            groups: groups,
            group: const FederatedGroupRef(
              instanceId: _peerBInstanceId,
              groupId: _remoteGroupId,
            ),
            name: '潮汐自习室',
            localInstanceId: _localInstanceId,
          ),
        ),
      );
      await _settle(tester);
      expect(find.text('欢迎来到潮汐自习室'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(FederatedGroupChatPage.inputKey))
            .enabled,
        isFalse,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, rounds: 8);
    });

    testWidgets(
      'Stage 4 cold-start recovers /groups/sessions + /cached-history (409 re-pair) and unpair greys out DM/Group composers while preserving confirmed history',
      (WidgetTester tester) async {
        server.requireCachedHistoryReverification = true;
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: HomeView(
              user: const AuthUser(account: '10000401', username: 'Alice'),
              profile: profile,
              auth: auth,
              heartbeat: heartbeat,
              chat: chat,
              groups: groups,
              shared: shared,
              onSignedOut: (_) {},
              onSessionExpired: () {},
            ),
          ),
        );
        await _settle(tester);

        // Cold-start UsersListView recovers remote group from /groups/sessions without inbox prompt.
        final Finder groupBookmark = find.byKey(
          ValueKey<String>(
            'fed-group-bookmark-${const FederatedGroupRef(instanceId: _peerBInstanceId, groupId: _remoteGroupId).stableKey}',
          ),
        );
        expect(groupBookmark, findsOneWidget);
        await tester.tap(groupBookmark);
        await _settle(tester);

        // Handles 409 membership_verification_required on cached-history and loads live history.
        expect(find.byType(FederatedGroupChatPage), findsOneWidget);
        expect(find.text('欢迎来到潮汐自习室'), findsOneWidget);

        // Transition to unpaired: composer disabled/greyed out, history preserved.
        server.groupSendAccess = 'unpaired';
        await tester.tap(find.byKey(FederatedGroupChatPage.refreshKey));
        await _settle(tester);

        expect(
          find.byKey(FederatedGroupChatPage.unpairedBannerKey),
          findsOneWidget,
        );
        final TextField groupInput = tester.widget<TextField>(
          find.byKey(FederatedGroupChatPage.inputKey),
        );
        expect(groupInput.enabled, isFalse);
        expect(find.text('欢迎来到潮汐自习室'), findsOneWidget);

        // Back to direct chat under unpaired peer access -> input & retry disabled, history stays readable.
        await tester.pageBack();
        await _settle(tester);
        server.peerPaired = false;
        await tester.tap(
          find.byKey(
            const ValueKey<String>('fed-direct-session-$_directConversationId'),
          ),
        );
        await _settle(tester);

        expect(
          find.byKey(FederatedDirectChatPage.unpairedBannerKey),
          findsOneWidget,
        );
        final TextField dmInput = tester.widget<TextField>(
          find.byKey(FederatedDirectChatPage.inputKey),
        );
        expect(dmInput.enabled, isFalse);
        expect(find.text('最新跨服私聊消息'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );

    testWidgets(
      'Stage 4 chunked media downloads with SHA-256 verification, serves offline device cache hit, returns 502 miss for other account, rejects corrupt chunk, and purges on revocation',
      (WidgetTester tester) async {
        // 300 KiB deterministic payload forces 2 chunks (> 256 KiB).
        final Uint8List largeBytes = Uint8List.fromList(
          List<int>.generate(300 * 1024, (int i) => (i * 31) & 0xff),
        );
        // Valid 1x1 PNG for widget rendering check.
        final Uint8List png1x1 = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+Xl7sAAAAASUVORK5CYII=',
        );
        const FederatedGroupRef groupRef = FederatedGroupRef(
          instanceId: _peerBInstanceId,
          groupId: _remoteGroupId,
        );
        const String mediaBigId = '33333333333333333333333333333331';
        const String mediaImgId = '33333333333333333333333333333332';
        const String mediaMissingId = '33333333333333333333333333333333';
        server.mediaBlobs[mediaBigId] = (
          mimeType: 'application/octet-stream',
          filename: 'bundle.bin',
          bytes: largeBytes,
        );
        server.mediaBlobs[mediaImgId] = (
          mimeType: 'image/png',
          filename: 'photo.png',
          bytes: png1x1,
        );
        server.groupMessages.add(<String, dynamic>{
          'id': 'gm-media-seg',
          'position': 4,
          'created_at': '2026-11-28T21:20:00Z',
          'author': _remotePeer.toJson(),
          'kind': 'attachment',
          'text': '看这张照片和附件',
          'segments': <Map<String, dynamic>>[
            <String, dynamic>{'type': 'text', 'text': '图文第一段'},
            <String, dynamic>{
              'type': 'media',
              'media': <String, dynamic>{
                'media_id': mediaImgId,
                'media_type': 'image',
                'mime_type': 'image/png',
                'filename': 'photo.png',
                'byte_size': png1x1.length,
              },
            },
          ],
          'reply_to': null,
          'mentions': <Map<String, dynamic>>[],
        });

        // 1. Corrupt chunk digest fails closed without committing to device cache.
        server.corruptNextMediaChunk = true;
        AuthFailure? corruptErr;
        await tester.runAsync(() async {
          try {
            await groups.loadFederatedGroupMedia(
              group: groupRef,
              messageId: 'gm-big',
              mediaId: mediaBigId,
              expectedByteSize: largeBytes.length,
            );
          } on AuthFailure catch (e) {
            corruptErr = e;
          }
        });
        expect(corruptErr?.code, 'federation_media_corrupt');
        expect(
          await tester.runAsync(
            () => groups.federatedMediaCache.readComplete(
              account: '10000401',
              group: groupRef,
              messageId: 'gm-big',
              mediaId: mediaBigId,
            ),
          ),
          isNull,
        );

        // 2. Multi-chunk (>256 KiB) download verifies both slices and commits complete file.
        server.mediaChunkCalls.clear();
        final firstFetch = (await tester.runAsync(
          () => groups.loadFederatedGroupMedia(
            group: groupRef,
            messageId: 'gm-big',
            mediaId: mediaBigId,
            expectedByteSize: largeBytes.length,
          ),
        ))!;
        expect(firstFetch.fromCache, isFalse);
        expect(firstFetch.bytes, largeBytes);
        expect(
          server.mediaChunkCalls
              .where((c) => c['media_id'] == mediaBigId)
              .length,
          2,
        );

        // 3. Render group UI -> auto-loads image segment, then take origin offline!
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: FederatedGroupChatPage(
              group: groupRef,
              name: '潮汐自习室',
              groups: groups,
              onSessionExpired: () {},
            ),
          ),
        );
        await _settle(tester, rounds: 24);
        expect(find.text('图文第一段'), findsOneWidget);
        expect(find.textContaining('photo.png'), findsOneWidget);
        expect(find.textContaining('已完整缓存'), findsOneWidget);

        // Take origin offline -> Account 10000401 hits complete device cache offline!
        server.mediaUnavailable = true;
        final cachedHit = (await tester.runAsync(
          () => groups.loadFederatedGroupMedia(
            group: groupRef,
            messageId: 'gm-big',
            mediaId: mediaBigId,
            expectedByteSize: largeBytes.length,
          ),
        ))!;
        expect(cachedHit.fromCache, isTrue);
        expect(cachedHit.bytes, largeBytes);

        final cachedImgHit = (await tester.runAsync(
          () => groups.loadFederatedGroupMedia(
            group: groupRef,
            messageId: 'gm-media-seg',
            mediaId: mediaImgId,
            expectedByteSize: png1x1.length,
          ),
        ))!;
        expect(cachedImgHit.fromCache, isTrue);

        // 4. Another account on the EXACT same cache directory gets MISS -> 502!
        server.activeAccount = '10000402';
        final AuthSession otherSession = AuthSession()
          ..establish(
            token: 'test-token-2',
            user: const AuthUser(account: '10000402', username: 'BobLocal'),
          );
        final GroupService otherAccountGroups = GroupService(
          api: GroupApiClient(baseUri: server.baseUri),
          session: otherSession,
          avatarCache: AvatarCache(),
          federatedMediaCache: groups.federatedMediaCache,
        );
        AuthFailure? missErr;
        await tester.runAsync(() async {
          try {
            await otherAccountGroups.loadFederatedGroupMedia(
              group: groupRef,
              messageId: 'gm-big',
              mediaId: mediaBigId,
              expectedByteSize: largeBytes.length,
            );
          } on AuthFailure catch (e) {
            missErr = e;
          }
        });
        expect(missErr?.code, 'federation_media_unavailable');

        // Check UI unavailable fallback renders cleanly for uncached media when origin offline.
        server.groupMessages.add(<String, dynamic>{
          'id': 'gm-uncached',
          'position': 5,
          'created_at': '2026-11-28T21:21:00Z',
          'author': _remotePeer.toJson(),
          'kind': 'attachment',
          'text': 'missing.png',
          'segments': <Map<String, dynamic>>[
            <String, dynamic>{
              'type': 'media',
              'media': <String, dynamic>{
                'media_id': mediaMissingId,
                'media_type': 'image',
                'mime_type': 'image/png',
                'filename': 'missing.png',
                'byte_size': 123,
              },
            },
          ],
          'reply_to': null,
          'mentions': <Map<String, dynamic>>[],
        });
        await tester.tap(find.byKey(FederatedGroupChatPage.refreshKey));
        await _settle(tester);
        expect(
          find.byKey(
            const ValueKey<String>(
              'fed-media-unavailable-gm-uncached-$mediaMissingId',
            ),
          ),
          findsOneWidget,
        );

        // 5. Revocation (grant.revision bump or !active) purges Account 10000401's group media cache!
        server.activeAccount = '10000401';
        server.groupActive = false;
        server.groupGrantRevision = 2;
        await tester.tap(find.byKey(FederatedGroupChatPage.refreshKey));
        await _settle(tester);
        expect(
          await tester.runAsync(
            () => groups.federatedMediaCache.readComplete(
              account: '10000401',
              group: groupRef,
              messageId: 'gm-big',
              mediaId: mediaBigId,
            ),
          ),
          isNull,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );
  });
}
