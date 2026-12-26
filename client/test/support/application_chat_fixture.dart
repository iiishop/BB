import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/conversation_models.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/group_api_client.dart';
import 'package:bb_client/services/group_service.dart';
import 'package:bb_client/services/http_transport.dart';
import 'package:bb_client/services/profile_api_client.dart';
import 'package:bb_client/services/profile_service.dart';

import 'avatar_fixtures.dart';

const appLocalGroup = 'group:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const appOtherGroup = 'group:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const appDirect =
    'dm:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
const appSelfAccount = '10000001';
const appSelfId =
    '1111111111111111111111111111111111111111111111111111111111111111';
const appOtherUser =
    '2222222222222222222222222222222222222222222222222222222222222222';
const appLocalUser =
    '3333333333333333333333333333333333333333333333333333333333333333';
const appLocalDirect = 'dm:10000001:10000002';
const appStatusText = '当前连接已解除，暂时无法发送消息。';

class ApplicationChatFixture extends HttpTransport {
  ApplicationChatFixture({
    this.latestDirectMine = false,
    this.includeSameNumberLocal = false,
  }) {
    final AuthSession session = AuthSession()
      ..establish(
        token: 'test-token',
        user: const AuthUser(account: appSelfAccount, username: 'Viewer'),
      );
    final Uri base = Uri.parse('http://127.0.0.1:8088');
    chat = ChatService(
      api: ChatApiClient(baseUri: base, transport: this, application: true),
      session: session,
      ledger: ChatLedger.inMemory(),
      cacheRoot: Directory.systemTemp,
      webSocketHints: false,
    );
    groups = GroupService(
      api: GroupApiClient(baseUri: base, transport: this, application: true),
      session: session,
      access: chat.sharedConversations.access,
    );
    profile = ProfileService(
      api: ProfileApiClient(baseUri: base, transport: this),
      auth: AuthService(
        api: AuthApiClient(baseUri: base),
        session: session,
      ),
    );
  }

  late final ChatService chat;
  late final GroupService groups;
  late final ProfileService profile;
  SharedConversationService get shared => chat.sharedConversations;

  final bool latestDirectMine;
  final bool includeSameNumberLocal;
  final Map<String, String> disabled = <String, String>{};
  final Set<String> unavailable = <String>{};
  final Set<String> gone = <String>{};
  final List<({String method, Uri url, Map<String, dynamic> body})> requests =
      [];
  Future<void> Function()? beforeConversations;
  Future<void> Function(String)? beforeAvatar;
  bool includeDirect = false;
  bool denyNextSend = false;
  bool noticeApproved = false;
  int historySize = 1;
  List<({String text, bool mine})> otherGroupTranscript = const [];
  bool mediaUnavailable = false;
  final List<String> mediaUploads = <String>[];
  static const mediaId = 'app-media-one';
  static const mediaBytes = [85, 88, 96, 100];
  static const attachment = {
    'media_id': mediaId,
    'media_type': 'other',
    'filename': 'sample.bin',
    'mime_type': 'application/octet-stream',
    'byte_size': 4,
  };

  Map<String, dynamic> reference(String id) => {
    'type': id.startsWith('group:') ? 'group' : 'direct',
    'id': id,
  };

  Map<String, dynamic> capability(String id) {
    final String? reason = disabled[id];
    return {
      'can_send': reason == null,
      'reason': reason,
      'message': switch (reason) {
        null => null,
        'unpaired' => appStatusText,
        'not_member' => '你已不在群内，暂时无法发送消息。',
        _ => '该会话暂时无法发送消息。',
      },
    };
  }

  Map<String, dynamic> group(String id) => {
    'conversation': reference(id),
    'display_name': id == appLocalGroup ? '青柚读书会' : '纸舟读书会',
    'name': id == appLocalGroup ? '青柚读书会' : '纸舟读书会',
    'group_number': '83100461',
    'description': '星期五读书会',
    'last_activity_at': '2026-04-09T10:45:00Z',
    'latest_position': historySize,
    'history_through': 0,
    'membership_revision': 1,
    'avatar_url': '',
    'avatar_version': '',
    'status': 'active',
    'role': 'member',
    'can_invite': true,
    'last_message': message(id),
    'send_capability': capability(id),
  };

  Map<String, dynamic> user(String id) => {
    'account': id != appSelfId && includeSameNumberLocal
        ? '10000002'
        : appSelfAccount,
    'user_id': id,
    'username': switch (id) {
      appSelfId => 'Viewer',
      appLocalUser => '本机联系人',
      _ => '同号联系人',
    },
    'avatar_url': '',
    'avatar_version': '',
    'presence': 'offline',
    'conversation': id == appSelfId
        ? null
        : reference(id == appLocalUser ? appLocalDirect : appDirect),
  };

  Map<String, dynamic> message(
    String id, {
    int position = 1,
    bool mine = false,
    String? text,
  }) => {
    'id':
        '${id == appLocalGroup
            ? 'local'
            : id == appOtherGroup
            ? 'other'
            : 'direct'}-$position',
    'position': position,
    'created_at': '2026-04-09T10:45:00Z',
    'kind': 'body',
    'sender_account': appSelfAccount,
    'sender_id': mine ? appSelfId : appOtherUser,
    'sender_username': mine ? 'Viewer' : '林麦',
    if (id == appDirect || id == appLocalDirect)
      'target_account': includeSameNumberLocal ? '10000002' : appSelfAccount,
    if (id == appDirect) 'target_user_id': mine ? appOtherUser : appSelfId,
    if (id != appDirect && id != appLocalDirect) 'conversation': reference(id),
    'content': [
      {'type': 'text', 'text': text ?? '今晚七点见'},
    ],
  };

  Map<String, dynamic> get notice => {
    'id': 'notice-one',
    'type': 'group_invitation',
    'title': '群聊邀请',
    'text': '林麦邀请你加入纸舟读书会',
    'created_at': '2026-04-09T10:45:00Z',
    'read': noticeApproved,
    'state': noticeApproved ? 'processed' : 'pending',
    'actions': [
      {'id': 'accept', 'label': '接受邀请', 'available': !noticeApproved},
    ],
    'link': {
      'type': 'conversation',
      'id': appOtherGroup.replaceFirst(':', '_'),
    },
  };

  TransportResponse _json(Object value, {int status = 200}) =>
      TransportResponse(
        status,
        Uint8List.fromList(utf8.encode(jsonEncode(value))),
        {HttpHeaders.contentTypeHeader: 'application/json'},
      );

  @override
  Future<TransportResponse> send(
    String method,
    Uri url, {
    required String service,
    required Duration timeout,
    required int maxBytes,
    Map<String, String> headers = const {},
    List<int>? body,
    RequestCancellation? cancellation,
    void Function(int received, int? total)? onProgress,
    bool recoverable = false,
    bool retryRead = false,
  }) async {
    final String path = url.path;
    if (method == 'POST' && path == '/chat/app/groups/announcements') {
      final request = jsonDecode(utf8.decode(body!)) as Map<String, dynamic>;
      final command = request['command'] as Map<String, dynamic>;
      final conversation = ConversationRef.fromJson(
        request['conversation'],
        requireGroup: true,
      );
      if (command['action'] != 'list' ||
          command['limit'] != 1 ||
          !const {appLocalGroup, appOtherGroup}.contains(conversation.id)) {
        throw StateError('Unexpected announcement list request');
      }
      return _json({'type': 'page', 'items': [], 'next_cursor': null});
    }
    if (method == 'POST' && path == '/chat/app/media') {
      mediaUploads.add(utf8.decode(body!, allowMalformed: true));
      return _json(attachment);
    }
    if (method == 'GET' && path == '/chat/app/media/$mediaId') {
      requests.add((method: method, url: url, body: const {}));
      if (mediaUnavailable) {
        return _json({
          'error': {
            'code': 'media_unavailable',
            'message': '暂不可下载',
            'fields': [],
          },
        }, status: 502);
      }
      return TransportResponse(200, Uint8List.fromList(mediaBytes), {
        HttpHeaders.contentTypeHeader: 'application/octet-stream',
        HttpHeaders.contentLengthHeader: '${mediaBytes.length}',
      });
    }
    final Map<String, dynamic> json = body == null
        ? <String, dynamic>{}
        : jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    requests.add((method: method, url: url, body: json));
    if (method == 'GET' && path == '/chat/app/me') {
      return _json({'user_id': appSelfId});
    }
    if (method == 'GET' && path == '/chat/app/users') {
      return _json({
        'items': [
          if (includeSameNumberLocal) user(appLocalUser),
          user(appOtherUser),
        ],
        'next_cursor': null,
      });
    }
    final List<String> segments = url.pathSegments;
    if (method == 'GET' &&
        segments.length == 5 &&
        segments[0] == 'chat' &&
        segments[1] == 'app' &&
        segments[2] == 'users') {
      final String userId = segments[3];
      if (userId != appLocalUser && userId != appOtherUser) {
        throw StateError('Unexpected profile user ID: $userId');
      }
      final bool local = userId == appLocalUser;
      if (segments.last == 'avatar' && includeDirect) {
        await beforeAvatar?.call(userId);
        return TransportResponse(
          200,
          local ? peerReplacedAvatar : peerIdenticon,
          {
            HttpHeaders.contentTypeHeader: 'image/png',
            HttpHeaders.etagHeader: '"$userId-thumb"',
          },
        );
      }
      if (segments.last == 'profile') {
        final card = user(userId);
        return _json({
          'account': card['account'],
          'username': card['username'],
          'avatar_url': card['avatar_url'],
          'avatar_version': card['avatar_version'],
          'signature': local ? '我是二号成员' : null,
        });
      }
      if (segments.last == 'cover') {
        final String tag = local ? '"custom-cover"' : '"default-cover"';
        final String? previous = headers[HttpHeaders.ifNoneMatchHeader];
        if (previous != null && previous != tag) {
          throw StateError('Cover ETag was shared across user IDs');
        }
        return TransportResponse(
          previous == tag ? 304 : 200,
          previous == tag
              ? Uint8List(0)
              : (local ? peerReplacedAvatar : peerIdenticon),
          {
            HttpHeaders.contentTypeHeader: 'image/png',
            HttpHeaders.etagHeader: tag,
            'x-bb-cover-default': local ? 'false' : 'true',
          },
        );
      }
    }
    if (method == 'POST' && path == '/chat/app/users/search') {
      if (json['query'] is! String || json['query'] == '') {
        throw StateError('Expected a unified user search query');
      }
      return _json({
        'items': [user(appSelfId), user(appOtherUser)],
        'next_cursor': null,
      });
    }
    if (method == 'GET' && path == '/chat/app/conversations') {
      await beforeConversations?.call();
      return _json({
        'items': [
          if (includeDirect)
            for (final id in [appDirect, appLocalDirect])
              {
                'conversation': reference(id),
                'peer_account': '10000002',
                'peer_user_id': id == appDirect ? appOtherUser : appLocalUser,
                'last_activity_at': '2026-04-09T10:45:00Z',
                'latest_position': 1,
                'last_message': message(id),
              },
          for (final String id in [appLocalGroup, appOtherGroup])
            if (!gone.contains(id)) group(id),
        ],
        'next_cursor': null,
      });
    }
    if (method == 'GET' &&
        segments.length == 5 &&
        segments[0] == 'chat' &&
        segments[1] == 'app' &&
        segments[2] == 'conversations' &&
        segments.last == 'messages') {
      final String id = segments[3];
      if (gone.contains(id)) {
        return _json({
          'error': {'code': 'not_found', 'message': '会话已删除', 'fields': []},
        }, status: 404);
      }
      final int after =
          int.tryParse(url.queryParameters['after_position'] ?? '') ?? 0;
      final int before =
          int.tryParse(url.queryParameters['before_position'] ?? '') ??
          historySize + 1;
      // Deliberately cap pages below the client request, including backward pages.
      final List<int> positions = [
        for (int p = 1; p <= historySize; p += 1)
          if (p > after && p < before) p,
      ];
      final bool newest = url.queryParameters.containsKey('before_position');
      final List<int> page = newest
          ? positions.reversed.take(63).toList().reversed.toList()
          : positions.take(63).toList();
      final transcript = id == appOtherGroup ? otherGroupTranscript : const [];
      return _json({
        'items': [
          for (final int p in page)
            message(
              id,
              position: p,
              mine: transcript.isEmpty
                  ? id == appDirect && latestDirectMine
                  : transcript[p - 1].mine,
              text: transcript.isEmpty ? null : transcript[p - 1].text,
            ),
        ],
        'next_position': page.isEmpty ? after : page.last,
        'has_more': positions.length > page.length,
        'send_capability': capability(id),
      });
    }
    final Object? address = json['conversation'];
    final String? id = address is Map<String, dynamic>
        ? address['id'] as String?
        : null;
    if (method == 'POST' && path == '/chat/app/messages' && id != null) {
      if (denyNextSend) {
        denyNextSend = false;
        disabled[id] = 'unpaired';
      }
      if (disabled.containsKey(id)) {
        return _json({
          'error': {
            'code': 'send_unavailable',
            'message': capability(id)['message'],
            'fields': [],
          },
          'send_capability': capability(id),
        }, status: 409);
      }
      if (unavailable.contains(id)) {
        return _json({
          'error': {
            'code': 'upstream_unavailable',
            'message': '暂时无法连接，请稍后重试。',
            'fields': [],
          },
        }, status: 503);
      }
      return _json(
        message(
          id,
          position: historySize + 1,
          mine: true,
          text: id == appDirect
              ? '已发送'
              : (json['content'] as List).first['text'] as String?,
        ),
      );
    }
    if (method == 'POST' && path == '/chat/app/groups/search') {
      return _json({
        'items': [group(appLocalGroup), group(appOtherGroup)],
      });
    }
    if (method == 'POST' && path == '/chat/app/directory/resolve-number') {
      if (json['kind'] != 'group' || json['number'] != '83100461') {
        throw StateError('Expected an exact group number');
      }
      Map<String, dynamic> candidate(
        String groupId,
        String instance,
        String source,
      ) => {
        'ref': {'instance_id': instance, 'group_id': groupId},
        'number': '83100461',
        'name': group(groupId)['name'],
        'conversation': {'type': 'group', 'id': groupId},
        'origin': {'instance_id': instance, 'domain': source},
        'source_label': source,
        'short_instance_id': instance.substring(0, 8),
        'stale': false,
      };
      return _json({
        'candidates': [
          candidate(appLocalGroup, 'a' * 64, 'local.example'),
          candidate(appOtherGroup, 'b' * 64, 'peer.example'),
        ],
        'multiple': true,
        'incomplete': false,
        'unavailable': [],
      });
    }
    if (method == 'POST' && path == '/chat/app/groups/profile' && id != null) {
      return _json(group(id));
    }
    if (method == 'POST' && path == '/chat/app/groups/members' && id != null) {
      return _json({
        'items': [
          {...user(appOtherUser), 'role': 'member'},
        ],
        'next_cursor': null,
        'counts': {'total': 1, 'online': 0},
      });
    }
    if (method == 'POST' && path == '/chat/notices/list') {
      return _json({
        'items': [notice],
        'unread_count': noticeApproved ? 0 : 1,
        'pending_count': noticeApproved ? 0 : 1,
        'next_cursor': null,
      });
    }
    if (method == 'POST' && path == '/chat/notices/execute_action') {
      if (json['notification_id'] != 'notice-one' ||
          json['action_id'] != 'accept') {
        throw StateError('Expected the ordinary notice action');
      }
      noticeApproved = true;
      return _json(notice);
    }
    if (method == 'POST' && path == '/chat/app/alerts/summary') {
      return _json({'items': [], 'next_cursor': null});
    }
    if (method == 'GET' && path.startsWith('/operations/')) {
      return _json({}, status: 404);
    }
    throw StateError('Unexpected request $method $url');
  }
}
