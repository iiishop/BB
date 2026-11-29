import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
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
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/user_directory_picker.dart';
import 'package:bb_client/ui/chat/user_identity_row.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/profile/federated_directory_ui.dart';
import 'package:bb_client/ui/profile/group_profile_host.dart';
import 'package:bb_client/ui/profile/group_profile_panel.dart';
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

final Uint8List _png1x1 = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
);

const String _localInstanceId =
    '1111111111111111111111111111111111111111111111111111111111111111';
const String _peerBInstanceId =
    '2222222222222222222222222222222222222222222222222222222222222222';
const String _peerCInstanceId =
    '3333333333333333333333333333333333333333333333333333333333333333';

const String _localGroupId = 'group:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const String _remoteGroupBCollidingId =
    'group:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const String _remoteGroupBUniqueId = 'group:cccccccccccccccccccccccccccccccc';

const String _avatarV1 =
    'sha256-0000000000000000000000000000000000000000000000000000000000000001';
const String _avatarV2 =
    'sha256-0000000000000000000000000000000000000000000000000000000000000002';

class _FederationMockServer {
  _FederationMockServer._(this._server);

  static Future<_FederationMockServer> start() async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final _FederationMockServer instance = _FederationMockServer._(server);
    server.listen(instance._handle);
    return instance;
  }

  final HttpServer _server;
  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}');

  bool peerCUnavailableOnUserSearch = false;
  bool peerBUnavailableOnGroupSearch = false;
  bool peerBUnavailableOnInbox = false;
  bool paginateUsersOnB = false;
  bool paginateInboxOnB = false;

  final List<Map<String, dynamic>> localInviteRequests =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> federatedInviteRequests =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> localApplyRequests =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> federatedApplyRequests =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> federatedProfileRequests =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> federatedUserSearchRequests =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> federatedInboxRequests =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> federatedDecideRequests =
      <Map<String, dynamic>>[];

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final String path = request.uri.path;
    final String rawBody = await utf8.decoder.bind(request).join();
    final Map<String, dynamic>? body = rawBody.isEmpty
        ? null
        : (jsonDecode(rawBody) as Map<String, dynamic>);

    if (path == '/auth/me') {
      await _json(request, 200, <String, dynamic>{
        'account': '10000001',
        'username': 'Alice',
        'signature': '本服测试账号',
        'avatar_url': '/avatars/10000001.png',
        'avatar_version': 'u1',
      });
      return;
    }
    if (path.startsWith('/avatars/')) {
      request.response.statusCode = 200;
      request.response.headers.set('etag', '"u1"');
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.add(_png1x1);
      await request.response.close();
      return;
    }
    if (path == '/users') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'account': '10000001',
            'username': 'Alice',
            'avatar_url': '/avatars/10000001.png',
            'avatar_version': 'u1',
            'presence': 'online',
          },
          <String, dynamic>{
            'account': '10000112',
            'username': '林小满',
            'avatar_url': '/avatars/10000112.png',
            'avatar_version': 'u2',
            'presence': 'online',
          },
          <String, dynamic>{
            'account': '10000401',
            'username': '林小满',
            'avatar_url': '/avatars/10000401.png',
            'avatar_version': 'u3',
            'presence': 'online',
          },
        ],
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
    if (path == '/chat/events') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'next_event_id': 0,
        'has_more': false,
      });
      return;
    }
    if (path == '/chat/history') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'has_more': false,
      });
      return;
    }
    if (path == '/chat/presence' && request.method == 'POST') {
      await _json(request, 200, <String, dynamic>{
        'account': body?['account'] ?? '10000401',
        'presence': 'online',
      });
      return;
    }
    if (path == '/chat/directory/list') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'account': '10000112',
            'username': '林小满',
            'avatar_url': '/avatars/10000112.png',
            'avatar_version': 'u2',
            'presence': 'online',
          },
        ],
        'next_cursor': null,
      });
      return;
    }
    if (path == '/chat/groups/find') {
      final String num = body!['group_number'] as String;
      await _json(request, 200, _localGroupProfileJson(num));
      return;
    }
    if (path == '/chat/groups/members') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'account': '10000001',
            'username': 'Alice',
            'avatar_url': '/avatars/10000001.png',
            'avatar_version': 'u1',
            'presence': 'online',
            'role': 'owner',
          },
        ],
        'next_cursor': null,
        'counts': <String, dynamic>{'online': 1, 'total': 1},
      });
      return;
    }
    if (path == '/chat/groups/invite') {
      localInviteRequests.add(body!);
      await _json(request, 200, <String, dynamic>{
        'request_ids': <String>['req-local-1'],
      });
      return;
    }
    if (path == '/chat/groups/apply') {
      localApplyRequests.add(body!);
      await _json(request, 200, <String, dynamic>{
        'request_ids': <String>['req-local-apply-1'],
      });
      return;
    }
    if (path == '/chat/notices/list') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'local-notice-1',
            'type': 'group_member_joined',
            'title': '同服群通知',
            'text': '林小满 已加入本服群',
            'created_at': '2026-11-28T20:00:00Z',
            'read': false,
            'state': 'informational',
            'actions': <Map<String, dynamic>>[],
            'link': <String, dynamic>{'type': 'group', 'id': '30000001'},
          },
        ],
        'next_cursor': null,
        'unread_count': 1,
        'pending_count': 0,
      });
      return;
    }
    if (path == '/chat/federation/users/search') {
      federatedUserSearchRequests.add(body!);
      final String? after = body['after_account'] as String?;
      final String? originId = body['instance_id'] as String?;
      if (originId == _peerBInstanceId && after == '10000401') {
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
                  'user': <String, dynamic>{
                    'instance_id': _peerBInstanceId,
                    'user_id': 'b0000000000000000000000000000002',
                  },
                  'account': '10000409',
                  'username': '林小满·分页',
                },
              ],
              'next_after_account': null,
            },
          ],
          'unavailable': <Map<String, dynamic>>[],
        });
        return;
      }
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
                'user': <String, dynamic>{
                  'instance_id': _localInstanceId,
                  'user_id': 'a0000000000000000000000000000001',
                },
                'account': '10000401',
                'username': '林小满',
              },
              <String, dynamic>{
                'user': <String, dynamic>{
                  'instance_id': _localInstanceId,
                  'user_id': 'a0000000000000000000000000000002',
                },
                'account': '10000112',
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
                'user': <String, dynamic>{
                  'instance_id': _peerBInstanceId,
                  'user_id': 'b0000000000000000000000000000001',
                },
                'account': '10000401',
                'username': '林小满',
              },
            ],
            'next_after_account': paginateUsersOnB ? '10000401' : null,
          },
          if (!peerCUnavailableOnUserSearch)
            <String, dynamic>{
              'origin': <String, dynamic>{
                'instance_id': _peerCInstanceId,
                'domain': 'pine.im',
              },
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'user': <String, dynamic>{
                    'instance_id': _peerCInstanceId,
                    'user_id': 'c0000000000000000000000000000001',
                  },
                  'account': '10000401',
                  'username': '张同号',
                },
              ],
              'next_after_account': null,
            },
        ],
        'unavailable': peerCUnavailableOnUserSearch
            ? <Map<String, dynamic>>[
                <String, dynamic>{
                  'instance_id': _peerCInstanceId,
                  'domain': 'pine.im',
                },
              ]
            : <Map<String, dynamic>>[],
      });
      return;
    }
    if (path == '/chat/federation/groups/search') {
      final String num = body!['group_number'] as String;
      if (num == '30000099') {
        await _json(request, 200, <String, dynamic>{
          'local_instance_id': _localInstanceId,
          'match': 'none',
          'profile': null,
          'matches': <Map<String, dynamic>>[],
          'unavailable': <Map<String, dynamic>>[],
        });
        return;
      }
      if (num == '30000003') {
        await _json(request, 200, <String, dynamic>{
          'local_instance_id': _localInstanceId,
          'match': 'unique',
          'profile': <String, dynamic>{
            'group': <String, dynamic>{
              'instance_id': _localInstanceId,
              'group_id': _localGroupId,
            },
            'group_number': '30000003',
            'name': '本服唯一群',
            'description': '本服群简介',
            'avatar_version': _avatarV1,
            'origin': <String, dynamic>{
              'instance_id': _localInstanceId,
              'domain': 'alpha.bb.test',
            },
          },
          'matches': <Map<String, dynamic>>[],
          'unavailable': <Map<String, dynamic>>[],
        });
        return;
      }
      if (num == '74199020') {
        await _json(request, 200, <String, dynamic>{
          'local_instance_id': _localInstanceId,
          'match': 'unique',
          'profile': <String, dynamic>{
            'group': <String, dynamic>{
              'instance_id': _peerBInstanceId,
              'group_id': _remoteGroupBUniqueId,
            },
            'group_number': '74199020',
            'name': '潮汐自习室',
            'description': '每周排班、自习打卡',
            'avatar_version': _avatarV2,
            'origin': <String, dynamic>{
              'instance_id': _peerBInstanceId,
              'domain': 'owl.im',
            },
          },
          'matches': <Map<String, dynamic>>[],
          'unavailable': <Map<String, dynamic>>[],
        });
        return;
      }
      if (peerBUnavailableOnGroupSearch) {
        await _json(request, 200, <String, dynamic>{
          'local_instance_id': _localInstanceId,
          'match': 'incomplete',
          'profile': null,
          'matches': <Map<String, dynamic>>[
            <String, dynamic>{
              'group': <String, dynamic>{
                'instance_id': _localInstanceId,
                'group_id': _localGroupId,
              },
              'group_number': num,
              'name': '甲服重号群',
              'avatar_version': _avatarV1,
              'origin': <String, dynamic>{
                'instance_id': _localInstanceId,
                'domain': 'alpha.bb.test',
              },
            },
          ],
          'unavailable': <Map<String, dynamic>>[
            <String, dynamic>{
              'instance_id': _peerBInstanceId,
              'domain': 'owl.im',
            },
          ],
        });
        return;
      }
      await _json(request, 200, <String, dynamic>{
        'local_instance_id': _localInstanceId,
        'match': 'multiple',
        'profile': null,
        'matches': <Map<String, dynamic>>[
          <String, dynamic>{
            'group': <String, dynamic>{
              'instance_id': _localInstanceId,
              'group_id': _localGroupId,
            },
            'group_number': num,
            'name': '甲服重号群',
            'avatar_version': _avatarV1,
            'origin': <String, dynamic>{
              'instance_id': _localInstanceId,
              'domain': 'alpha.bb.test',
            },
          },
          <String, dynamic>{
            'group': <String, dynamic>{
              'instance_id': _peerBInstanceId,
              'group_id': _remoteGroupBCollidingId,
            },
            'group_number': num,
            'name': '乙服重号群',
            'avatar_version': _avatarV2,
            'origin': <String, dynamic>{
              'instance_id': _peerBInstanceId,
              'domain': 'owl.im',
            },
          },
        ],
        'unavailable': <Map<String, dynamic>>[],
      });
      return;
    }
    if (path == '/chat/federation/groups/profile') {
      federatedProfileRequests.add(body!);
      final Map<String, dynamic> group = body['group'] as Map<String, dynamic>;
      final String gid = group['group_id'] as String;
      final String iid = group['instance_id'] as String;
      await _json(request, 200, <String, dynamic>{
        'group': group,
        'group_number': iid == _localInstanceId
            ? '30000001'
            : (gid == _remoteGroupBUniqueId ? '74199020' : '30000001'),
        'name': iid == _localInstanceId
            ? '甲服重号群'
            : (gid == _remoteGroupBUniqueId ? '潮汐自习室' : '乙服重号群'),
        'description': iid == _localInstanceId ? '甲服简介' : '乙服远端简介',
        'avatar_version': iid == _localInstanceId ? _avatarV1 : _avatarV2,
        'origin': <String, dynamic>{
          'instance_id': iid,
          'domain': iid == _localInstanceId ? 'alpha.bb.test' : 'owl.im',
        },
      });
      return;
    }
    if (path == '/chat/federation/groups/avatar') {
      await _json(request, 200, <String, dynamic>{
        'mime_type': 'image/png',
        'base64': base64Encode(_png1x1),
        'avatar_version': _avatarV2,
      });
      return;
    }
    if (path == '/chat/federation/groups/apply') {
      federatedApplyRequests.add(body!);
      await _json(request, 200, <String, dynamic>{
        'request_id': '11111111111111111111111111111111',
        'group': body['group'],
        'user': <String, dynamic>{
          'instance_id': _localInstanceId,
          'user_id': 'a0000000000000000000000000000099',
        },
        'actor': <String, dynamic>{
          'instance_id': _localInstanceId,
          'user_id': 'a0000000000000000000000000000099',
        },
        'kind': 'application',
        'group_name': '乙服重号群',
        'created_at': '2026-11-28T21:10:00Z',
      });
      return;
    }
    if (path == '/chat/federation/groups/invite') {
      federatedInviteRequests.add(body!);
      await _json(request, 200, <String, dynamic>{
        'request_id': '22222222222222222222222222222222',
        'group': body['group'],
        'user': body['user'],
        'actor': <String, dynamic>{
          'instance_id': _localInstanceId,
          'user_id': 'a0000000000000000000000000000099',
        },
        'kind': 'invitation',
        'group_name': '甲服重号群',
        'created_at': '2026-11-28T21:11:00Z',
      });
      return;
    }
    if (path == '/chat/federation/groups/decide') {
      federatedDecideRequests.add(body!);
      final String requestId = body['request_id'] as String;
      final bool accept = body['accept'] as bool;
      await _json(request, 200, <String, dynamic>{
        'request': <String, dynamic>{
          'request_id': requestId,
          'group': body['group'],
          'user': <String, dynamic>{
            'instance_id': _peerBInstanceId,
            'user_id': 'b0000000000000000000000000000001',
          },
          'actor': <String, dynamic>{
            'instance_id': _peerBInstanceId,
            'user_id': 'b0000000000000000000000000000001',
          },
          'kind': 'application',
          'group_name': '甲服重号群',
          'created_at': '2026-11-28T21:12:00Z',
        },
        'state': accept ? 'accepted' : 'rejected',
      });
      return;
    }
    if (path == '/chat/federation/direct/sessions') {
      await _json(request, 200, <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'next_after_conversation_id': null,
      });
      return;
    }
    if (path == '/chat/federation/groups/inbox') {
      federatedInboxRequests.add(body ?? <String, dynamic>{});
      final String? before = body?['before_request_id'] as String?;
      final String? originId = body?['instance_id'] as String?;
      if (originId == _peerBInstanceId &&
          before == '33333333333333333333333333333333') {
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
                  'request_id': '44444444444444444444444444444444',
                  'group': <String, dynamic>{
                    'instance_id': _peerBInstanceId,
                    'group_id': _remoteGroupBUniqueId,
                  },
                  'user': <String, dynamic>{
                    'instance_id': _localInstanceId,
                    'user_id': 'a0000000000000000000000000000099',
                  },
                  'actor': <String, dynamic>{
                    'instance_id': _peerBInstanceId,
                    'user_id': 'b0000000000000000000000000000088',
                  },
                  'kind': 'invitation',
                  'group_name': '潮汐自习室',
                  'created_at': '2026-11-28T19:00:00Z',
                },
              ],
              'next_before_request_id': null,
            },
          ],
          'unavailable': <Map<String, dynamic>>[],
        });
        return;
      }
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
                'request_id': '55555555555555555555555555555555',
                'group': <String, dynamic>{
                  'instance_id': _localInstanceId,
                  'group_id': _localGroupId,
                },
                'user': <String, dynamic>{
                  'instance_id': _peerBInstanceId,
                  'user_id': 'b0000000000000000000000000000001',
                },
                'actor': <String, dynamic>{
                  'instance_id': _peerBInstanceId,
                  'user_id': 'b0000000000000000000000000000001',
                },
                'kind': 'application',
                'group_name': '甲服重号群',
                'created_at': '2026-11-28T20:30:00Z',
              },
            ],
            'next_before_request_id': null,
          },
          if (!peerBUnavailableOnInbox)
            <String, dynamic>{
              'origin': <String, dynamic>{
                'instance_id': _peerBInstanceId,
                'domain': 'owl.im',
              },
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'request_id': '33333333333333333333333333333333',
                  'group': <String, dynamic>{
                    'instance_id': _peerBInstanceId,
                    'group_id': _remoteGroupBCollidingId,
                  },
                  'user': <String, dynamic>{
                    'instance_id': _localInstanceId,
                    'user_id': 'a0000000000000000000000000000099',
                  },
                  'actor': <String, dynamic>{
                    'instance_id': _peerBInstanceId,
                    'user_id': 'b0000000000000000000000000000001',
                  },
                  'kind': 'invitation',
                  'group_name': '乙服重号群',
                  'created_at': '2026-11-28T20:15:00Z',
                },
              ],
              'next_before_request_id': paginateInboxOnB
                  ? '33333333333333333333333333333333'
                  : null,
            },
        ],
        'unavailable': peerBUnavailableOnInbox
            ? <Map<String, dynamic>>[
                <String, dynamic>{
                  'instance_id': _peerBInstanceId,
                  'domain': 'owl.im',
                },
              ]
            : <Map<String, dynamic>>[],
      });
      return;
    }
    await _json(request, 404, <String, dynamic>{
      'error': <String, dynamic>{'code': 'not_found', 'message': 'not found'},
    });
  }

  Map<String, dynamic> _localGroupProfileJson(String num) => <String, dynamic>{
    'conversation': <String, dynamic>{'type': 'group', 'id': _localGroupId},
    'group_number': num,
    'name': num == '30000003' ? '本服唯一群' : '甲服重号群',
    'description': '本服群简介',
    'avatar_url': '',
    'avatar_version': _avatarV1,
    'status': 'active',
    'role': 'owner',
    'can_invite': true,
    'allow_member_invites': true,
  };

  Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  }
}

void main() {
  group('Federation directory models and service validation', () {
    test(
      'rejects invalid refs and enforces service validation rules',
      () async {
        expect(
          () => FederatedUserRef.fromJson(<String, dynamic>{
            'instance_id': 'bad',
            'user_id': 'a0000000000000000000000000000001',
          }),
          throwsFormatException,
        );
        expect(
          () => FederatedGroupRef.fromJson(<String, dynamic>{
            'instance_id': _localInstanceId,
            'group_id': 'dm:10000001:10000002',
          }),
          throwsFormatException,
        );

        final _FederationMockServer server =
            await _FederationMockServer.start();
        addTearDown(server.close);
        final AuthSession session = AuthSession()
          ..establish(
            token: 'tok-1',
            user: const AuthUser(account: '10000001', username: 'Alice'),
          );
        final GroupService groups = GroupService(
          api: GroupApiClient(baseUri: server.baseUri),
          session: session,
          avatarCache: AvatarCache(),
        );

        await expectLater(
          groups.searchFederatedUsers(query: '   '),
          throwsA(isA<AuthFailure>().having((f) => f.status, 'status', 422)),
        );
        await expectLater(
          groups.searchFederatedUsers(query: '林', afterAccount: '10000001'),
          throwsA(isA<AuthFailure>().having((f) => f.status, 'status', 422)),
        );
        await expectLater(
          groups.searchFederatedGroups('01234567'),
          throwsA(isA<AuthFailure>().having((f) => f.status, 'status', 422)),
        );
        await expectLater(
          groups.fetchFederatedInbox(beforeRequestId: 'a' * 32),
          throwsA(isA<AuthFailure>().having((f) => f.status, 'status', 422)),
        );
      },
    );
  });

  group('Federation directory UI integration', () {
    late _FederationMockServer server;
    late Directory tempDir;
    late AuthSession session;
    late ChatService chat;
    late GroupService groups;
    late ProfileService profile;
    late HeartbeatController heartbeat;
    late AuthService auth;
    late SharedConversationService shared;

    setUpAll(() {
      HttpOverrides.global = _AllowLoopbackHttpOverrides();
    });

    setUp(() async {
      server = await _FederationMockServer.start();
      tempDir = await Directory.systemTemp.createTemp('bb_fed_widget_test_');
      session = AuthSession()
        ..establish(
          token: 'tok-1',
          user: const AuthUser(account: '10000001', username: 'Alice'),
        );
      auth = AuthService(
        api: AuthApiClient(baseUri: server.baseUri),
        session: session,
      );
      chat = ChatService(
        api: ChatApiClient(baseUri: server.baseUri),
        session: session,
        ledger: ChatLedger.atPath(
          '${tempDir.path}${Platform.pathSeparator}ledger.json',
        ),
        cacheRoot: tempDir,
      );
      groups = GroupService(
        api: GroupApiClient(baseUri: server.baseUri),
        session: session,
        avatarCache: AvatarCache(),
      );
      profile = ProfileService(
        api: ProfileApiClient(baseUri: server.baseUri),
        auth: auth,
        cache: AvatarCache(),
      );
      heartbeat = HeartbeatController(auth: auth);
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

    Widget buildHome({
      ValueChanged<FederatedDirectChatSelection>? onSelectFederatedDirectChat,
    }) => MaterialApp(
      theme: buildAppTheme(),
      home: HomeView(
        user: const AuthUser(account: '10000001', username: 'Alice'),
        profile: profile,
        auth: auth,
        heartbeat: heartbeat,
        chat: chat,
        groups: groups,
        shared: shared,
        onSelectFederatedDirectChat: onSelectFederatedDirectChat,
        onSignedOut: (_) {},
        onSessionExpired: () {},
      ),
    );

    testWidgets(
      '3B user search: distinguishes by UserRef, disambiguates ONLY same name+number, preserves remote ref, opens local chat, shows unavailable & paginates',
      (WidgetTester tester) async {
        server.peerCUnavailableOnUserSearch = true;
        server.paginateUsersOnB = true;
        final List<FederatedDirectChatSelection> preserved =
            <FederatedDirectChatSelection>[];

        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          buildHome(onSelectFederatedDirectChat: preserved.add),
        );
        await _settle(tester);

        await tester.tap(find.byKey(HomeView.findUserKey));
        await _settle(tester);

        await tester.enterText(
          find.byKey(FederatedUserSearchSheet.queryInputKey),
          '林小满',
        );
        await tester.tap(find.byKey(FederatedUserSearchSheet.searchSubmitKey));
        await _settle(tester);

        expect(
          find.byKey(FederationUnavailableBanner.bannerKey),
          findsOneWidget,
        );
        expect(find.textContaining('pine.im'), findsOneWidget);
        // Only the two 林小满(10000401) rows get the 同名同号 chip.
        expect(find.text('同名同号'), findsNWidgets(2));
        expect(find.text('BB号 10000112'), findsOneWidget);

        // Per-origin pagination for owl.im.
        await tester.tap(
          find.byKey(ValueKey<String>('fed-user-more-$_peerBInstanceId')),
        );
        await _settle(tester);
        expect(find.text('林小满·分页'), findsOneWidget);
        expect(server.federatedUserSearchRequests.last, <String, dynamic>{
          'query': '林小满',
          'limit': 15,
          'instance_id': _peerBInstanceId,
          'after_account': '10000401',
        });

        // Open remote 林小满(10000401) -> tapping 发消息 triggers 3B sheet.
        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'fed-user-row-$_peerBInstanceId:b0000000000000000000000000000001',
            ),
          ),
        );
        await _settle(tester);
        await tester.tap(find.byKey(FederatedUserSearchSheet.sendMessageKey));
        await _settle(tester);

        expect(
          find.byKey(FederatedUserSearchSheet.disambiguationSheetKey),
          findsOneWidget,
        );
        expect(find.text('发消息给哪一位？'), findsOneWidget);

        // Choose owl.im -> preserves exact remote UserRef & shows Stage 3 pending card.
        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'same-number-pick-$_peerBInstanceId:b0000000000000000000000000000001',
            ),
          ),
        );
        await _settle(tester);
        expect(
          find.byKey(FederatedUserSearchSheet.pendingRemoteCardKey),
          findsOneWidget,
        );
        expect(preserved, hasLength(1));
        expect(
          preserved.single.user,
          const FederatedUserRef(
            instanceId: _peerBInstanceId,
            userId: 'b0000000000000000000000000000001',
          ),
        );

        // Go back to profile -> trigger sheet again -> pick local 本站 -> opens real ChatPage.
        await tester.tap(find.byIcon(Icons.arrow_back_rounded));
        await _settle(tester);
        await tester.tap(find.byKey(FederatedUserSearchSheet.sendMessageKey));
        await _settle(tester);
        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'same-number-pick-$_localInstanceId:a0000000000000000000000000000001',
            ),
          ),
        );
        await _settle(tester);
        expect(find.byType(ChatPage), findsOneWidget);
        expect(find.text('林小满'), findsAtLeastNWidgets(1));
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );

    testWidgets(
      '3B non-collision: same BB number with different nickname does NOT open pre-send picker',
      (WidgetTester tester) async {
        server.peerCUnavailableOnUserSearch = false;
        final List<FederatedDirectChatSelection> preserved =
            <FederatedDirectChatSelection>[];

        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          buildHome(onSelectFederatedDirectChat: preserved.add),
        );
        await _settle(tester);

        await tester.tap(find.byKey(HomeView.findUserKey));
        await _settle(tester);
        await tester.enterText(
          find.byKey(FederatedUserSearchSheet.queryInputKey),
          '10000401',
        );
        await tester.tap(find.byKey(FederatedUserSearchSheet.searchSubmitKey));
        await _settle(tester);

        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'fed-user-row-$_peerCInstanceId:c0000000000000000000000000000001',
            ),
          ),
        );
        await _settle(tester);
        await tester.tap(find.byKey(FederatedUserSearchSheet.sendMessageKey));
        await _settle(tester);

        expect(
          find.byKey(FederatedUserSearchSheet.disambiguationSheetKey),
          findsNothing,
        );
        expect(
          find.byKey(FederatedUserSearchSheet.pendingRemoteCardKey),
          findsOneWidget,
        );
        expect(preserved.single.user.instanceId, _peerCInstanceId);
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );

    testWidgets(
      'group search handles unique remote, multiple selection, incomplete warning, and local direct',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(buildHome());
        await _settle(tester);

        // 1. Unique remote group -> direct to remote profile -> apply.
        await tester.tap(find.byKey(HomeView.groupMenuKey));
        await _settle(tester);
        await tester.tap(find.text('申请加入群'));
        await _settle(tester);

        await tester.enterText(
          find.byKey(const Key('find-group-number-input')),
          '74199020',
        );
        await tester.tap(find.byKey(const Key('find-group-submit')));
        await _settle(tester);

        expect(find.text('潮汐自习室'), findsOneWidget);
        expect(find.text('owl.im'), findsAtLeastNWidgets(1));
        await tester.tap(find.byKey(FederatedGroupProfileSheet.applyButtonKey));
        await _settle(tester);
        expect(
          find.byKey(FederatedGroupProfileSheet.appliedBannerKey),
          findsOneWidget,
        );
        expect(server.federatedApplyRequests.single['group'], <String, dynamic>{
          'instance_id': _peerBInstanceId,
          'group_id': _remoteGroupBUniqueId,
        });

        await tester.tap(find.byType(CloseButton));
        await _settle(tester);

        // 2. Multiple hit -> pick remote hit -> calls /groups/profile -> apply.
        await tester.tap(find.byKey(HomeView.groupMenuKey));
        await _settle(tester);
        await tester.tap(find.text('申请加入群'));
        await _settle(tester);

        await tester.enterText(
          find.byKey(const Key('find-group-number-input')),
          '30000001',
        );
        await tester.tap(find.byKey(const Key('find-group-submit')));
        await _settle(tester);

        expect(find.text('甲服重号群'), findsOneWidget);
        expect(find.text('乙服重号群'), findsOneWidget);
        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'group-hit-$_peerBInstanceId:$_remoteGroupBCollidingId',
            ),
          ),
        );
        await _settle(tester);
        expect(server.federatedProfileRequests.last['group'], <String, dynamic>{
          'instance_id': _peerBInstanceId,
          'group_id': _remoteGroupBCollidingId,
        });
        expect(find.text('乙服远端简介'), findsOneWidget);

        await tester.tap(find.byType(CloseButton));
        await _settle(tester);

        // 3. Incomplete hit -> shows unavailable banner AND local hit -> tapping opens local GroupProfilePanel.
        server.peerBUnavailableOnGroupSearch = true;
        await tester.tap(find.byKey(HomeView.groupMenuKey));
        await _settle(tester);
        await tester.tap(find.text('申请加入群'));
        await _settle(tester);

        await tester.enterText(
          find.byKey(const Key('find-group-number-input')),
          '30000001',
        );
        await tester.tap(find.byKey(const Key('find-group-submit')));
        await _settle(tester);

        expect(
          find.byKey(FederationUnavailableBanner.bannerKey),
          findsOneWidget,
        );
        expect(find.textContaining('owl.im'), findsOneWidget);
        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'group-hit-$_localInstanceId:$_localGroupId',
            ),
          ),
        );
        await _settle(tester);
        expect(find.byType(GroupProfilePanel), findsOneWidget);
        expect(find.text('甲服重号群'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );

    testWidgets(
      'group invite picker separates local /chat/groups/invite and federated /chat/federation/groups/invite',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Builder(
              builder: (BuildContext context) => Scaffold(
                body: Center(
                  child: FilledButton(
                    onPressed: () => unawaited(
                      openGroupProfileByNumber(
                        context,
                        groupNumber: '30000001',
                        groups: groups,
                        chat: chat,
                        profile: profile,
                      ),
                    ),
                    child: const Text('open-group'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open-group'));
        await _settle(tester);

        await tester.tap(find.byKey(GroupProfilePanel.inviteButtonKey));
        await _settle(tester);

        await tester.enterText(
          find.byKey(UserDirectoryPicker.searchKey),
          '林小满',
        );
        await _settle(tester);

        // Select local 林小满(10000112) AND remote 林小满(10000401 on owl.im).
        await tester.tap(find.byKey(UserIdentityRow.rowKey('10000112')));
        await tester.pump();
        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'fed-invite-row-$_peerBInstanceId:b0000000000000000000000000000001',
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.byKey(UserDirectoryPicker.confirmKey));
        await _settle(tester);

        expect(server.localInviteRequests.single['accounts'], <String>[
          '10000112',
        ]);
        expect(server.federatedInviteRequests.single, <String, dynamic>{
          'group': <String, dynamic>{
            'instance_id': _localInstanceId,
            'group_id': _localGroupId,
          },
          'user': <String, dynamic>{
            'instance_id': _peerBInstanceId,
            'user_id': 'b0000000000000000000000000000001',
          },
        });
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );

    testWidgets(
      'notification center displays federated inbox, unavailable banner, pagination, and preserves Stage 3 decision refs',
      (WidgetTester tester) async {
        server.paginateInboxOnB = true;
        final List<FederatedPendingDecisionSelection> decisions =
            <FederatedPendingDecisionSelection>[];

        await tester.binding.setSurfaceSize(const Size(390, 844));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: NotificationCenterHost(
              groups: groups,
              chat: chat,
              profile: profile,
              onSelectFederatedInboxDecision: decisions.add,
              onSessionExpired: () {},
            ),
          ),
        );
        await _settle(tester);

        expect(find.text('同服群通知'), findsOneWidget);
        expect(
          find.byKey(const Key('federated-inbox-section')),
          findsOneWidget,
        );
        expect(find.text('跨服入群申请'), findsOneWidget);
        expect(find.text('跨服入群邀请'), findsOneWidget);

        // Load next page for owl.im.
        await tester.ensureVisible(
          find.byKey(
            const ValueKey<String>('fed-inbox-more-$_peerBInstanceId'),
          ),
        );
        await tester.tap(
          find.byKey(
            const ValueKey<String>('fed-inbox-more-$_peerBInstanceId'),
          ),
        );
        await _settle(tester);
        expect(find.textContaining('潮汐自习室'), findsOneWidget);
        expect(server.federatedInboxRequests.last, <String, dynamic>{
          'instance_id': _peerBInstanceId,
          'limit': 15,
          'before_request_id': '33333333333333333333333333333333',
        });

        // Submit real Stage 3 approval decision via /chat/federation/groups/decide.
        await tester.ensureVisible(
          find.byKey(
            const ValueKey<String>(
              'fed-inbox-55555555555555555555555555555555-accept',
            ),
          ),
        );
        await tester.tap(
          find.byKey(
            const ValueKey<String>(
              'fed-inbox-55555555555555555555555555555555-accept',
            ),
          ),
        );
        await _settle(tester);
        expect(server.federatedDecideRequests.single, <String, dynamic>{
          'group': <String, dynamic>{
            'instance_id': _localInstanceId,
            'group_id': _localGroupId,
          },
          'request_id': '55555555555555555555555555555555',
          'accept': true,
        });
        expect(
          find.byKey(
            const ValueKey<String>(
              'fed-inbox-decided-55555555555555555555555555555555',
            ),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(
            const ValueKey<String>(
              'fed-inbox-55555555555555555555555555555555-open-chat',
            ),
          ),
          findsOneWidget,
        );
        expect(decisions.single.action, 'accept');
        expect(
          decisions.single.request.requestId,
          '55555555555555555555555555555555',
        );

        // Verify unavailable origin warning appears when peer B is offline.
        server.peerBUnavailableOnInbox = true;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: NotificationCenterHost(
              key: const Key('inbox-unavailable-reload'),
              groups: groups,
              chat: chat,
              profile: profile,
              onSessionExpired: () {},
            ),
          ),
        );
        await _settle(tester);
        expect(
          find.byKey(FederationUnavailableBanner.bannerKey),
          findsOneWidget,
        );
        expect(find.textContaining('owl.im'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
      },
    );
  });
}
