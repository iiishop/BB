import 'dart:convert';
import 'dart:io';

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
import 'package:bb_client/services/group_api_client.dart';
import 'package:bb_client/services/group_service.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/services/profile_api_client.dart';
import 'package:bb_client/services/profile_service.dart';
import 'package:bb_client/ui/chat/federated_chat_pages.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/profile/federated_directory_ui.dart';
import 'package:bb_client/ui/profile/group_profile_host.dart';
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
  bool groupActive = true;
  int groupVisibleAfter = 1;
  bool removeSelfAsRemoteOwnerTest = false;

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
  final List<Map<String, dynamic>> decideCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> leaveCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> removeCalls = <Map<String, dynamic>>[];

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final String path = request.uri.path;
    final String rawBody = await utf8.decoder.bind(request).join();
    final Map<String, dynamic>? body = rawBody.isEmpty
        ? null
        : (jsonDecode(rawBody) as Map<String, dynamic>);

    if (path == '/auth/me') {
      await _json(request, 200, <String, dynamic>{
        'account': '10000401',
        'username': 'Alice',
        'signature': '本服测试账号',
        'avatar_url': '/avatars/10000401.png',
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
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          if (directMessages.isNotEmpty)
            <String, dynamic>{
              'peer': _remotePeer.toJson(),
              'conversation_id': _directConversationId,
              'last_position': directMessages.last['position'],
            },
        ],
        'next_after_conversation_id': null,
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
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'user': _localUser.toJson(),
            'account': '10000401',
            'username': 'Alice',
            'role': removeSelfAsRemoteOwnerTest ? 'owner' : 'member',
          },
          <String, dynamic>{
            'user': _remotePeer.toJson(),
            'account': '10000401',
            'username': 'Bob@Owl',
            'role': removeSelfAsRemoteOwnerTest ? 'member' : 'owner',
          },
        ],
        'next_user': null,
      });
      return;
    }
    if (path == '/chat/federation/groups/history') {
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
          'active': true,
          'revision': 1,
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
  });
}
