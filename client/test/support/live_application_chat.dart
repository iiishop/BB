import 'dart:convert';
import 'dart:io';

import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/group_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/group_api_client.dart';
import 'package:bb_client/services/group_service.dart';
import 'package:bb_client/services/session_store.dart';

class LiveApplicationChat {
  LiveApplicationChat._(this.chat, this.groups, this.root);
  final ChatService chat;
  final GroupService groups;
  final Directory root;

  String get token => chat.session.identity!.token;
  SharedConversationService get shared => chat.sharedConversations;

  static Future<LiveApplicationChat> connect(
    String url,
    String account,
    String password, {
    DateTime Function()? clock,
  }) async {
    final Directory root = await Directory.systemTemp.createTemp(
      'bb-app-chat-',
    );
    final Uri base = Uri.parse(url);
    if (!const ['127.0.0.1', 'localhost', '::1'].contains(base.host)) {
      await root.delete(recursive: true);
      throw ArgumentError(
        'Use isolated loopback instances for live chat tests',
      );
    }
    try {
      final AuthSession session = AuthSession();
      await AuthService(
        api: AuthApiClient(baseUri: base),
        session: session,
        store: SessionStore.atPath('${root.path}/session.json'),
      ).login(account: account, password: password);
      final ChatService chat = ChatService(
        api: ChatApiClient(baseUri: base, application: true),
        session: session,
        ledger: ChatLedger.atPath('${root.path}/ledger.json'),
        cacheRoot: root,
        clock: clock,
      );
      final GroupService groups = GroupService(
        api: GroupApiClient(baseUri: base, application: true),
        session: session,
        access: chat.sharedConversations.access,
      );
      return LiveApplicationChat._(chat, groups, root);
    } catch (_) {
      await root.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> close() async {
    await chat.dispose();
    await root.delete(recursive: true);
  }

  Future<List<ChatUser>> search(String query, {int limit = 1}) async {
    final List<ChatUser> result = [];
    final Set<String> cursors = {};
    String? cursor;
    do {
      final UserPage page = await chat.searchUsers(
        query: query,
        limit: limit,
        cursor: cursor,
      );
      result.addAll(page.items);
      cursor = page.nextCursor;
      if (cursor != null && !cursors.add(cursor)) {
        throw StateError('Directory cursor repeated');
      }
    } while (cursor != null);
    return result;
  }

  Future<List<SharedConversation>> conversations() async {
    final List<SharedConversation> result = [];
    final Set<String> cursors = {};
    String cursor = '';
    while (true) {
      final page = await shared.listSharedConversations(
        afterId: cursor,
        limit: 2,
      );
      result.addAll(page.items);
      final String? next = page.nextCursor;
      if (next == null) return result;
      if (!cursors.add(next)) throw StateError('Conversation cursor repeated');
      cursor = next;
    }
  }

  Future<List<ChatMessage>> history(
    ConversationRef ref, {
    int limit = 2,
  }) async {
    final List<ChatMessage> result = [];
    int position = 0;
    while (true) {
      final MessagePage page = await shared.loadConversationHistory(
        conversation: ref,
        afterPosition: position,
        limit: limit,
      );
      result.addAll(page.items);
      if (!page.hasMore) return result;
      if (page.nextPosition <= position) {
        throw StateError('History cursor repeated');
      }
      position = page.nextPosition;
    }
  }

  Future<Notice> waitForNotice(String type, GroupProfile group) async {
    return waitFor(() async {
      final page = await groups.listNotices(limit: 100);
      for (final Notice notice in page.items) {
        if (notice.type == type &&
            notice.isPending &&
            (notice.link?.id == group.groupNumber ||
                notice.link?.conversation == group.conversation ||
                notice.text.contains(group.name))) {
          return notice;
        }
      }
      return null;
    });
  }
}

Future<T> waitFor<T>(Future<T?> Function() read) async {
  for (int attempt = 0; attempt < 40; attempt += 1) {
    final T? value = await read();
    if (value != null) return value;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  throw StateError('Isolated instances did not converge within 10 seconds');
}

Future<Map<String, dynamic>> control(
  String base,
  String path, [
  Map<String, dynamic> body = const {},
]) async {
  final Uri url = Uri.parse(base).resolve(path);
  if (!const ['127.0.0.1', 'localhost', '::1'].contains(url.host)) {
    throw ArgumentError('Use isolated loopback controls');
  }
  final HttpClient client = HttpClient();
  try {
    final HttpClientRequest request = await client.postUrl(url);
    final List<int> encoded = utf8.encode(jsonEncode(body));
    request.headers.contentType = ContentType.json;
    request.contentLength = encoded.length;
    request.add(encoded);
    final HttpClientResponse response = await request.close();
    final String raw = await utf8.decoder.bind(response).join();
    if (response.statusCode >= 300) {
      throw StateError('Control $path failed with ${response.statusCode}');
    }
    return raw.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}
