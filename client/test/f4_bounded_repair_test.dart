import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/client_identity.dart';
import 'package:bb_client/services/local_auth_server.dart';
import 'package:bb_client/services/session_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth_backend.dart';

class _RejectingApi extends ChatApiClient {
  _RejectingApi() : super(baseUri: Uri.parse('http://127.0.0.1:1'));

  Completer<void>? entered;
  Completer<void>? release;

  @override
  Future<UserPage> listUsers({
    required String token,
    String afterAccount = '',
    int limit = 50,
  }) async {
    if (entered != null) {
      entered!.complete();
      await release!.future;
    }
    throw unauthenticated;
  }
}

class _PausedClearStore extends SessionStore {
  // ignore: use_super_parameters
  _PausedClearStore(String path) : super.atPath(path);
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> clear() async {
    await super.clear(); // Actual file removal, then pause the completion.
    entered.complete();
    await release.future;
  }
}

void main() {
  late FakeAuthBackend backend;
  late Directory directory;
  late AuthSession session;
  late AuthService auth;
  late _PausedClearStore pausedStore;
  late _RejectingApi api;
  late ChatService chat;
  late LocalAuthServer server;
  late Uri address;
  late String owner;
  late Map<String, dynamic> identity;
  late int unauthorizedCalls;

  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> payload, {
    String? ownerKey,
  }) async {
    final HttpClient client = HttpClient();
    try {
      final HttpClientRequest request = await client.postUrl(
        address.resolve(path),
      );
      request.headers.contentType = ContentType.json;
      if (ownerKey != null) request.headers.set(v2OwnerHeader, ownerKey);
      request.write(jsonEncode(payload));
      final HttpClientResponse response = await request.close();
      final String raw = await utf8.decoder.bind(response).join();
      return <String, dynamic>{
        'status': response.statusCode,
        'body': raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw),
      };
    } finally {
      client.close(force: true);
    }
  }

  setUp(() async {
    backend = await FakeAuthBackend.start();
    directory = await Directory.systemTemp.createTemp('bb-v2-401-');
    session = AuthSession();
    pausedStore = _PausedClearStore('${directory.path}/session.json');
    auth = AuthService(
      api: AuthApiClient(baseUri: backend.baseUri),
      session: session,
      store: pausedStore,
    );
    await auth.login(
      account: backend.validAccount,
      password: backend.validPassword,
    );
    api = _RejectingApi();
    chat = ChatService(
      api: api,
      session: session,
      ledger: ChatLedger.atPath('${directory.path}/ledger.json'),
      cacheRoot: Directory('${directory.path}/cache'),
      webSocketHints: false,
    );
    owner = List<String>.filled(43, 'A').join();
    unauthorizedCalls = 0;
    server = LocalAuthServer(
      service: auth,
      chat: chat,
      port: 0,
      onUnauthorized: (String token) async {
        unauthorizedCalls++;
        if (session.tokenForRequest == token) {
          await auth.signOut();
        }
      },
    );
    address = await server.start();
    final Map<String, dynamic> status = await post(
      '/v2/status',
      <String, dynamic>{},
    );
    final Map<String, dynamic> created = await post(
      '/v2/consumers/create',
      <String, dynamic>{
        'expected_auth': status['body']['auth'],
        'session_id': 'session',
      },
      ownerKey: owner,
    );
    identity = created['body']['identity'] as Map<String, dynamic>;
  });

  tearDown(() async {
    await server.close();
    await chat.dispose();
    await backend.close();
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });

  Map<String, dynamic> expected() => <String, dynamic>{
    'expected_identity': identity,
  };

  test('paused old cleanup cannot overwrite the last of 5 overlapping login replies', () async {
    final oldRequest = post('/v2/chat/list_users', expected(), ownerKey: owner);
    addTearDown(() {
      if (!pausedStore.release.isCompleted) pausedStore.release.complete();
    });
    await pausedStore.entered.future.timeout(const Duration(seconds: 5));
    final replies = <Future<Map<String, dynamic>>>[];
    for (var index = 0; index < 5; index++) {
      final token = 'token-latest-$index';
      backend.issuedToken = token;
      final replied = Completer<void>();
      backend.onLogin = (value) {
        if (value == token) replied.complete();
      };
      replies.add(
        post('/auth/login', {
          'account': backend.validAccount,
          'password': backend.validPassword,
        }),
      );
      await replied.future.timeout(const Duration(seconds: 5));
      expect(session.tokenForRequest, isNot(token));
      expect(await pausedStore.read(), isNull);
    }
    pausedStore.release.complete();
    final responses = await Future.wait(replies);
    for (final reply in responses.take(5 - 1)) {
      expect(reply['status'], 409);
    }
    expect(responses.last['status'], 200);
    expect((await oldRequest)['status'], 401);
    expect(unauthorizedCalls, 1);
    final persisted = await pausedStore.read();
    expect(
      session.tokenForRequest,
      'token-latest-4',
      reason: 'The old 401 must not erase a completed new login',
    );
    expect(
      persisted?.token,
      'token-latest-4',
      reason: 'The new credential must remain on disk',
    );
  });
}
