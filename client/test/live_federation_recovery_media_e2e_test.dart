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
import 'package:bb_client/services/session_store.dart';
import 'package:bb_client/ui/chat/federated_chat_pages.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _LiveClientHarness {
  _LiveClientHarness._({
    required this.tempDir,
    required this.user,
    required this.auth,
    required this.profile,
    required this.heartbeat,
    required this.chat,
    required this.groups,
    required this.shared,
  });

  final Directory tempDir;
  final AuthUser user;
  final AuthService auth;
  final ProfileService profile;
  final HeartbeatController heartbeat;
  final ChatService chat;
  final GroupService groups;
  final SharedConversationService shared;

  static Future<_LiveClientHarness> login({
    required Uri baseUri,
    required String account,
    required String password,
    FederatedMediaCache? sharedMediaCache,
    Directory? deviceDirectory,
  }) async {
    final Directory tempDir =
        deviceDirectory ?? await Directory.systemTemp.createTemp('bb_live_s4_');
    final AuthSession session = AuthSession();
    final AuthService auth = AuthService(
      api: AuthApiClient(baseUri: baseUri),
      session: session,
      store: SessionStore(
        File('${tempDir.path}${Platform.pathSeparator}session.json'),
      ),
    );
    final AuthUser user = await auth.login(
      account: account,
      password: password,
    );
    final ProfileService profile = ProfileService(
      api: ProfileApiClient(baseUri: baseUri),
      auth: auth,
      cache: AvatarCache(),
    );
    final HeartbeatController heartbeat = HeartbeatController(auth: auth);
    final ChatService chat = ChatService(
      api: ChatApiClient(baseUri: baseUri),
      session: session,
      ledger: ChatLedger.atPath(
        '${tempDir.path}${Platform.pathSeparator}ledger.json',
      ),
      cacheRoot: tempDir,
    );
    final GroupService groups = GroupService(
      api: GroupApiClient(baseUri: baseUri),
      session: session,
      avatarCache: AvatarCache(),
      federatedMediaCache:
          sharedMediaCache ??
          FederatedMediaCache(
            directory: Directory(
              '${tempDir.path}${Platform.pathSeparator}fed-media-cache',
            ),
          ),
    );
    final SharedConversationService shared = SharedConversationService(
      api: chat.api,
      session: session,
      access: ConversationAccessController(),
      durableChat: chat,
    );
    return _LiveClientHarness._(
      tempDir: tempDir,
      user: user,
      auth: auth,
      profile: profile,
      heartbeat: heartbeat,
      chat: chat,
      groups: groups,
      shared: shared,
    );
  }

  Future<void> dispose({bool keepDeviceDirectory = false}) async {
    shared.dispose();
    heartbeat.stop();
    await chat.dispose();
    if (!keepDeviceDirectory && await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

class _AllowLoopbackHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..idleTimeout = Duration.zero;
}

Future<Map<String, dynamic>> _ctrlGet(Uri ctrlBase, String path) async {
  final HttpClient client = HttpClient();
  try {
    final HttpClientRequest req = await client.getUrl(ctrlBase.resolve(path));
    final HttpClientResponse res = await req.close();
    final String body = await utf8.decoder.bind(res).join();
    if (res.statusCode >= 300) {
      throw StateError('ctrl GET $path -> ${res.statusCode}: $body');
    }
    return jsonDecode(body) as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, dynamic>> _ctrlPost(
  Uri ctrlBase,
  String path, [
  Map<String, dynamic> body = const <String, dynamic>{},
]) async {
  final HttpClient client = HttpClient();
  try {
    final List<int> encoded = utf8.encode(jsonEncode(body));
    final HttpClientRequest req = await client.postUrl(ctrlBase.resolve(path));
    req.headers.contentType = ContentType.json;
    req.contentLength = encoded.length;
    req.add(encoded);
    final HttpClientResponse res = await req.close();
    final String raw = await utf8.decoder.bind(res).join();
    if (res.statusCode >= 300) {
      throw StateError('ctrl POST $path -> ${res.statusCode}: $raw');
    }
    return jsonDecode(raw) as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

Future<void> _settle(WidgetTester tester, {int rounds = 16}) async {
  for (int i = 0; i < rounds; i += 1) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
}

/// Live A-B-C Stage 4 recovery, unpair/re-pair, and chunked media cache E2E.
///
/// Opt-in: requires `BB_LIVE_STAGE4_A_URL`, `BB_LIVE_STAGE4_B_URL`, and
/// `BB_LIVE_STAGE4_CTRL_URL`.
void main() {
  setUpAll(() {
    HttpOverrides.global = _AllowLoopbackHttpOverrides();
  });

  final String? urlA = Platform.environment['BB_LIVE_STAGE4_A_URL']?.trim();
  final String? urlB = Platform.environment['BB_LIVE_STAGE4_B_URL']?.trim();
  final String? urlCtrl = Platform.environment['BB_LIVE_STAGE4_CTRL_URL']
      ?.trim();
  final String account =
      Platform.environment['BB_LIVE_STAGE4_ACCOUNT'] ?? '10000001';
  final String secondAccount =
      Platform.environment['BB_LIVE_STAGE4_SECOND'] ?? '10000002';
  final String password =
      Platform.environment['BB_LIVE_STAGE4_PASSWORD'] ?? 'SyntheticUser123';

  final bool enabled =
      urlA != null &&
      urlA.isNotEmpty &&
      urlB != null &&
      urlB.isNotEmpty &&
      urlCtrl != null &&
      urlCtrl.isNotEmpty;

  testWidgets(
    'live A-B-C Stage 4: chunked media cache hit vs 502 miss & account isolation, offline outbox cancel/recovery, cold-start cached-history, unpair grey-out, and re-pair check',
    (WidgetTester tester) async {
      final Uri uriA = Uri.parse(urlA!);
      final Uri uriB = Uri.parse(urlB!);
      final Uri ctrl = Uri.parse(urlCtrl!);

      final String? fixtureEnv =
          Platform.environment['BB_LIVE_STAGE4_FIXTURE_JSON'];
      final Map<String, dynamic> fixture =
          fixtureEnv != null && fixtureEnv.isNotEmpty
          ? (jsonDecode(fixtureEnv) as Map<String, dynamic>)
          : (await tester.runAsync(
              () => _ctrlPost(ctrl, '/setup_group_and_media'),
            ))!;
      final FederatedGroupRef groupRef = FederatedGroupRef.fromJson(
        fixture['group'],
      );
      final String binMsgId = fixture['bin_msg_id'] as String;
      final String binMediaId = fixture['bin_media_id'] as String;
      final int binByteSize = fixture['bin_byte_size'] as int;
      final String binSha256 = fixture['bin_sha256'] as String;
      final String imgMsgId = fixture['img_msg_id'] as String;
      final String imgMediaId = fixture['img_media_id'] as String;
      final int imgByteSize = fixture['img_byte_size'] as int;

      final Directory sharedDev1CacheDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bb_s4_dev1_cache_'),
      ))!;
      final FederatedMediaCache dev1Cache = FederatedMediaCache(
        directory: sharedDev1CacheDir,
      );

      late _LiveClientHarness aDev1;
      late _LiveClientHarness aDev2;
      late _LiveClientHarness aOtherAccountSameDevice;
      late _LiveClientHarness bOwner;
      await tester.runAsync(() async {
        aDev1 = await _LiveClientHarness.login(
          baseUri: uriA,
          account: account,
          password: password,
          sharedMediaCache: dev1Cache,
        );
        aDev2 = await _LiveClientHarness.login(
          baseUri: uriA,
          account: account,
          password: password,
        );
        aOtherAccountSameDevice = await _LiveClientHarness.login(
          baseUri: uriA,
          account: secondAccount,
          password: password,
          sharedMediaCache: dev1Cache,
        );
        bOwner = await _LiveClientHarness.login(
          baseUri: uriB,
          account: account,
          password: password,
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await aDev1.dispose();
          await aDev2.dispose();
          await aOtherAccountSameDevice.dispose();
          await bOwner.dispose();
          if (await sharedDev1CacheDir.exists()) {
            await sharedDev1CacheDir.delete(recursive: true);
          }
        });
      });

      // 1. Open FederatedGroupChatPage on A Device 1 -> renders mixed text+image
      //    segments and auto-caches PNG, PLUS fetches >256 KiB binary attachment.
      await tester.binding.setSurfaceSize(const Size(390, 844));
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey<String>('s4-initial-group-app'),
          theme: buildAppTheme(),
          home: FederatedGroupChatPage(
            groups: aDev1.groups,
            group: groupRef,
            name: '恢复与媒体实测群',
            onSessionExpired: () {},
          ),
        ),
      );
      await _settle(tester, rounds: 24);
      expect(find.text('图文混排首段'), findsOneWidget);
      expect(find.text('图文混排尾段'), findsOneWidget);
      expect(find.textContaining('photo.png'), findsOneWidget);
      expect(find.textContaining('已完整缓存'), findsOneWidget);

      final binDownload = (await tester.runAsync(
        () => aDev1.groups.loadFederatedGroupMedia(
          group: groupRef,
          messageId: binMsgId,
          mediaId: binMediaId,
          expectedByteSize: binByteSize,
        ),
      ))!;
      expect(binDownload.fromCache, isFalse);
      expect(binDownload.bytes.length, binByteSize);
      expect(sha256.convert(binDownload.bytes).toString(), binSha256);

      // Also fetch group history & cache large.bin for secondAccount BEFORE removal
      // so Server A tracks secondAccount's cached session and revocation purges it on re-pair.
      await tester.runAsync(
        () => aOtherAccountSameDevice.groups.fetchFederatedGroupHistory(
          group: groupRef,
        ),
      );
      final secondPreCache = (await tester.runAsync(
        () => aOtherAccountSameDevice.groups.loadFederatedGroupMedia(
          group: groupRef,
          messageId: binMsgId,
          mediaId: binMediaId,
          expectedByteSize: binByteSize,
        ),
      ))!;
      expect(secondPreCache.fromCache, isFalse);

      // Verify zero relay media files/rows on Server A!
      final Map<String, dynamic> noRelay = (await tester.runAsync(
        () => _ctrlGet(ctrl, '/verify_no_relay_media_on_a'),
      ))!;
      expect(noRelay['db_count'], 0);
      expect(noRelay['files'], isEmpty);

      // Establish a confirmed federated DM while B is online (for later unpair check).
      final FederatedUserSearchResult searchB = (await tester.runAsync(
        () => aDev1.groups.searchFederatedUsers(
          query: account,
          instanceId: groupRef.instanceId,
        ),
      ))!;
      final FederatedUserCard peerB = searchB.pages.first.items.first;
      await tester.runAsync(() async {
        final FederatedQueuedSend dmJob = await aDev1.groups
            .enqueueFederatedDirectOutbox(
              peer: peerB.user,
              clientNonce: 's4-dm-initial',
              text: '解耦前私聊历史',
            );
        if (dmJob.state != FederatedDeliveryState.confirmed) {
          for (int i = 0; i < 40; i += 1) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            final page = await aDev1.groups.listFederatedOutbox(limit: 20);
            if (page.items.any(
              (j) =>
                  j.clientNonce == 's4-dm-initial' &&
                  j.state == FederatedDeliveryState.confirmed,
            )) {
              break;
            }
          }
        }
      });

      // 2. Partition B offline -> verify cache HIT (Dev 1), cache MISS 502 (Dev 2),
      //    and per-account isolation (secondAccount misses img_media_id on Dev 1 cache dir!).
      await tester.runAsync(
        () => _ctrlPost(ctrl, '/partition_b', <String, dynamic>{'down': true}),
      );

      final binOfflineHit = (await tester.runAsync(
        () => aDev1.groups.loadFederatedGroupMedia(
          group: groupRef,
          messageId: binMsgId,
          mediaId: binMediaId,
          expectedByteSize: binByteSize,
        ),
      ))!;
      expect(binOfflineHit.fromCache, isTrue);
      expect(sha256.convert(binOfflineHit.bytes).toString(), binSha256);

      final imgOfflineHit = (await tester.runAsync(
        () => aDev1.groups.loadFederatedGroupMedia(
          group: groupRef,
          messageId: imgMsgId,
          mediaId: imgMediaId,
          expectedByteSize: imgByteSize,
        ),
      ))!;
      expect(imgOfflineHit.fromCache, isTrue);

      AuthFailure? dev2MissErr;
      await tester.runAsync(() async {
        try {
          await aDev2.groups.loadFederatedGroupMedia(
            group: groupRef,
            messageId: binMsgId,
            mediaId: binMediaId,
            expectedByteSize: binByteSize,
          );
        } on AuthFailure catch (e) {
          dev2MissErr = e;
        }
      });
      expect(dev2MissErr?.code, 'federation_media_unavailable');

      AuthFailure? otherAccountMissErr;
      await tester.runAsync(() async {
        try {
          await aOtherAccountSameDevice.groups.loadFederatedGroupMedia(
            group: groupRef,
            messageId: imgMsgId,
            mediaId: imgMediaId,
            expectedByteSize: imgByteSize,
          );
        } on AuthFailure catch (e) {
          otherAccountMissErr = e;
        }
      });
      expect(otherAccountMissErr?.code, 'federation_media_unavailable');

      // 3. While offline: send queued message -> cancel pending; send second queued
      //    message -> verify admin queue-counts == 1 & cold-start recovery -> reconnect!
      await tester.enterText(
        find.byKey(FederatedGroupChatPage.inputKey),
        '离线要取消的发言',
      );
      await tester.tap(find.byKey(FederatedGroupChatPage.sendButtonKey));
      await _settle(tester);
      expect(find.text('排队待发送'), findsOneWidget);
      await tester.tap(find.text('取消排队'));
      await _settle(tester);
      expect(find.text('离线要取消的发言'), findsNothing);

      await tester.enterText(
        find.byKey(FederatedGroupChatPage.inputKey),
        '离线补发确认消息',
      );
      await tester.tap(find.byKey(FederatedGroupChatPage.sendButtonKey));
      await _settle(tester);
      expect(find.text('排队待发送'), findsOneWidget);

      final Map<String, dynamic> queueCounts = (await tester.runAsync(
        () => _ctrlGet(ctrl, '/queue_counts_a'),
      ))!;
      expect(queueCounts['peers'], <Map<String, dynamic>>[
        <String, dynamic>{
          'instance_id': groupRef.instanceId,
          'queued_count': 1,
        },
      ]);

      // Cold-start new session while B is STILL offline -> UsersListView shows session &
      // opening group loads cached-history + offline banner cleanly!
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey<String>('s4-cold-start-app'),
          theme: buildAppTheme(),
          home: HomeView(
            user: aDev2.user,
            profile: aDev2.profile,
            auth: aDev2.auth,
            heartbeat: aDev2.heartbeat,
            chat: aDev2.chat,
            groups: aDev2.groups,
            shared: aDev2.shared,
            onSignedOut: (_) {},
            onSessionExpired: () {},
          ),
        ),
      );
      await _settle(tester, rounds: 18);
      final Finder sessionRow = find.byKey(
        ValueKey<String>('fed-group-bookmark-${groupRef.stableKey}'),
      );
      expect(sessionRow, findsOneWidget);
      await tester.tap(sessionRow);
      await _settle(tester, rounds: 18);
      expect(find.text('图文混排首段'), findsOneWidget);

      // Reconnect B -> Server B receives ONLY '离线补发确认消息' (not the cancelled one).
      await tester.runAsync(
        () => _ctrlPost(ctrl, '/partition_b', <String, dynamic>{'down': false}),
      );
      bool deliveredOnB = false;
      await tester.runAsync(() async {
        for (int i = 0; i < 60; i += 1) {
          final page = await bOwner.groups.fetchFederatedGroupHistory(
            group: groupRef,
          );
          final List<String> texts = page.items.map((m) => m.text).toList();
          if (texts.contains('离线补发确认消息')) {
            expect(texts.contains('离线要取消的发言'), isFalse);
            deliveredOnB = true;
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      });
      expect(deliveredOnB, isTrue);

      // 4. Real admin unpair -> verify DM & group composers disabled/greyed out
      //    while confirmed histories remain readable!
      await tester.runAsync(() => _ctrlPost(ctrl, '/unpair_ab'));
      await tester.tap(find.byKey(FederatedGroupChatPage.refreshKey));
      await _settle(tester, rounds: 18);
      expect(
        find.byKey(FederatedGroupChatPage.unpairedBannerKey),
        findsOneWidget,
      );
      expect(
        tester
            .widget<TextField>(find.byKey(FederatedGroupChatPage.inputKey))
            .enabled,
        isFalse,
      );
      expect(find.text('图文混排首段'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey<String>('s4-unpaired-direct-app'),
          theme: buildAppTheme(),
          home: FederatedDirectChatPage(
            groups: aDev1.groups,
            peer: peerB.user,
            peerCard: peerB,
            onSessionExpired: () {},
          ),
        ),
      );
      await _settle(tester, rounds: 18);
      expect(
        find.byKey(FederatedDirectChatPage.unpairedBannerKey),
        findsOneWidget,
      );
      expect(
        tester
            .widget<TextField>(find.byKey(FederatedDirectChatPage.inputKey))
            .enabled,
        isFalse,
      );
      expect(find.text('解耦前私聊历史'), findsOneWidget);

      // 5. While unpaired: B removes secondAccount & posts missed message;
      //    then re-pair A <-> B -> secondAccount transitions to not_member &
      //    purges cached media, while first account catches up missed message!
      await tester.runAsync(
        () => _ctrlPost(ctrl, '/b_remove_second_and_post', <String, dynamic>{
          'text': '解耦期间群主补发消息',
        }),
      );
      await tester.runAsync(() => _ctrlPost(ctrl, '/repair_ab'));

      bool secondRevoked = false;
      bool firstAvailableAndCaughtUp = false;
      await tester.runAsync(() async {
        for (int i = 0; i < 160; i += 1) {
          final s2 = await aOtherAccountSameDevice.groups
              .fetchFederatedRemoteGroupSessions();
          if (s2.items.isNotEmpty &&
              s2.items.first.sendAccess == FederatedSendAccess.notMember) {
            secondRevoked = true;
          }
          final s1 = await aDev1.groups.fetchFederatedRemoteGroupSessions();
          if (s1.items.isNotEmpty &&
              s1.items.first.sendAccess == FederatedSendAccess.available) {
            final hist = await aDev1.groups.fetchFederatedGroupHistory(
              group: groupRef,
            );
            if (hist.items.any((m) => m.text == '解耦期间群主补发消息')) {
              firstAvailableAndCaughtUp = true;
            }
          }
          if (secondRevoked && firstAvailableAndCaughtUp) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      });
      expect(secondRevoked, isTrue);
      expect(firstAvailableAndCaughtUp, isTrue);

      // Verify secondAccount's pre-cached large.bin was purged upon not_member,
      // while account 10000001's complete file remains intact on dev1Cache!
      final Uint8List? secondAfterPurge = await tester.runAsync<Uint8List?>(
        () => dev1Cache.readComplete(
          account: secondAccount,
          group: groupRef,
          messageId: binMsgId,
          mediaId: binMediaId,
        ),
      );
      expect(secondAfterPurge, isNull);
      final Uint8List? firstStillCached = await tester.runAsync<Uint8List?>(
        () => dev1Cache.readComplete(
          account: account,
          group: groupRef,
          messageId: binMsgId,
          mediaId: binMediaId,
        ),
      );
      expect(firstStillCached, isNotNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, rounds: 4);
      await tester.pump(const Duration(seconds: 7));
    },
    skip: !enabled,
  );

  final String? coldOutboxFixture =
      Platform.environment['BB_LIVE_COLD_OUTBOX_FIXTURE_JSON'];
  for (final String kind in <String>['direct', 'group']) {
    testWidgets('live A-B-C cold outbox: $kind can cancel after reopen', (
      WidgetTester tester,
    ) async {
      final Map<String, dynamic> fixture =
          jsonDecode(coldOutboxFixture!) as Map<String, dynamic>;
      final Uri a = Uri.parse(fixture['a_url'] as String);
      final Uri control = Uri.parse(fixture['control_url'] as String);
      final Map<String, dynamic> rows = fixture[kind] as Map<String, dynamic>;
      final bool direct = kind == 'direct';
      final String prefix = direct
          ? 'fed-direct-session-'
          : 'fed-group-bookmark-';
      Finder row(String key) =>
          find.byKey(ValueKey<String>('$prefix${rows[key]}'));
      final Finder cancel = find.text('取消排队');
      final String draft = 'cancel-after-reopen-$kind';
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      Future<_LiveClientHarness> login(String key, {Directory? dir}) =>
          _LiveClientHarness.login(
            baseUri: a,
            account: fixture[key] as String,
            password: fixture['password'] as String,
            deviceDirectory: dir,
          );

      Future<void> showHome(_LiveClientHarness client) async {
        await tester.pumpWidget(
          MaterialApp(
            key: ObjectKey(client),
            theme: buildAppTheme(),
            home: HomeView(
              user: client.user,
              profile: client.profile,
              auth: client.auth,
              heartbeat: client.heartbeat,
              chat: client.chat,
              groups: client.groups,
              shared: client.shared,
              onSignedOut: (_) {},
              onSessionExpired: () {},
            ),
          ),
        );
        await _settle(tester, rounds: 24);
      }

      Future<void> open(String key, String history) async {
        final Finder conversation = row(key);
        expect(conversation, findsOneWidget);
        await tester.ensureVisible(conversation);
        await tester.tap(conversation);
        await _settle(tester, rounds: 24);
        expect(find.text(history), findsOneWidget);
      }

      try {
        await tester.runAsync(() => _ctrlPost(control, '/offline'));
        final _LiveClientHarness original = (await tester.runAsync(
          () => login('account'),
        ))!;
        bool disposed = false;
        addTearDown(() async {
          if (!disposed) {
            await original.dispose();
          }
          if (await original.tempDir.exists()) {
            await original.tempDir.delete(recursive: true);
          }
        });
        await showHome(original);
        await open('primary', 'old-$kind-primary');
        await tester.enterText(
          find.byKey(
            direct
                ? FederatedDirectChatPage.inputKey
                : FederatedGroupChatPage.inputKey,
          ),
          draft,
        );
        await tester.tap(
          find.byKey(
            direct
                ? FederatedDirectChatPage.sendButtonKey
                : FederatedGroupChatPage.sendButtonKey,
          ),
        );
        await _settle(tester, rounds: 24);
        expect(cancel, findsOneWidget);
        final FederatedQueuedSend job = (await tester.runAsync(() async {
          final FederatedQueuePage queue = await original.groups
              .listFederatedOutbox();
          return queue.items.singleWhere(
            (item) =>
                item.kind == kind &&
                item.state == FederatedDeliveryState.pending,
          );
        }))!;

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => original.dispose(keepDeviceDirectory: true),
        );
        disposed = true;
        final _LiveClientHarness reopened = (await tester.runAsync(
          () => login('account', dir: original.tempDir),
        ))!;
        addTearDown(reopened.dispose);
        await showHome(reopened);
        await open('primary', 'old-$kind-primary');
        expect(
          cancel,
          findsOneWidget,
          reason: 'the same device must recover its pending $kind job',
        );
        expect(find.text(draft), findsOneWidget);

        await tester.pageBack();
        await _settle(tester, rounds: 24);
        await open('decoy', 'old-$kind-decoy');
        expect(cancel, findsNothing);
        expect(find.text(draft), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        final _LiveClientHarness other = (await tester.runAsync(
          () => login('other_account', dir: original.tempDir),
        ))!;
        addTearDown(() => other.dispose(keepDeviceDirectory: true));
        await showHome(other);
        await open('other_account', 'old-$kind-other-account');
        expect(cancel, findsNothing);
        expect(find.text(draft), findsNothing);
        await tester.runAsync(() async {
          final FederatedQueuePage queue = await other.groups
              .listFederatedOutbox();
          expect(queue.items.map((item) => item.id), isNot(contains(job.id)));
        });

        await showHome(reopened);
        await open('primary', 'old-$kind-primary');
        expect(cancel, findsOneWidget);
        await tester.tap(cancel);
        await _settle(tester, rounds: 24);
        expect(cancel, findsNothing);
        expect(find.text(draft), findsNothing);
        await tester.runAsync(() async {
          final FederatedQueuePage queue = await reopened.groups
              .listFederatedOutbox();
          expect(
            queue.items.singleWhere((item) => item.id == job.id).state,
            FederatedDeliveryState.cancelled,
          );
          await _ctrlPost(control, '/restore-$kind');
        });
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, rounds: 4);
        await tester.pump(const Duration(seconds: 7));
      }
    }, skip: coldOutboxFixture == null);
  }

  testWidgets(
    'live A-B-C group catch-up: confirmation preserves earlier history',
    (WidgetTester tester) async {
      final Map<String, dynamic> fixture =
          jsonDecode(coldOutboxFixture!) as Map<String, dynamic>;
      final Uri control = Uri.parse(fixture['control_url'] as String);
      final FederatedGroupRef group = FederatedGroupRef.fromJson(
        fixture['gap_group'],
      );
      final _LiveClientHarness device = (await tester.runAsync(
        () => _LiveClientHarness.login(
          baseUri: Uri.parse(fixture['a_url'] as String),
          account: fixture['account'] as String,
          password: fixture['password'] as String,
        ),
      ))!;
      addTearDown(device.dispose);
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: FederatedGroupChatPage(
            groups: device.groups,
            group: group,
            name: '补收回归群',
            localInstanceId: fixture['local_instance_id'] as String,
          ),
        ),
      );
      await _settle(tester, rounds: 24);
      expect(find.text('gap-last-read'), findsOneWidget);
      await tester.runAsync(() => _ctrlPost(control, '/offline'));
      await tester.enterText(
        find.byKey(FederatedGroupChatPage.inputKey),
        'gap-queued-send',
      );
      await tester.tap(find.byKey(FederatedGroupChatPage.sendButtonKey));
      await _settle(tester, rounds: 24);
      final Finder cancel = find.text('取消排队');
      expect(cancel, findsOneWidget);
      await tester.runAsync(() async {
        await _ctrlPost(control, '/restore-with-group-gap');
        for (int attempt = 0; attempt < 50; attempt += 1) {
          final FederatedQueuePage queue = await device.groups
              .listFederatedOutbox();
          if (queue.items.any(
            (job) =>
                job.targetStableKey == group.stableKey &&
                job.state == FederatedDeliveryState.confirmed,
          )) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        fail('the local outbox did not record the host confirmation');
      });
      for (int refresh = 0; refresh < 3; refresh += 1) {
        await tester.pump(const Duration(seconds: 4));
        await _settle(tester, rounds: 24);
      }
      expect(cancel, findsNothing);
      final Finder missed = find.text('gap-during-offline');
      final Finder confirmed = find.text('gap-queued-send');
      final Finder later = find.text('gap-after-reconnect');
      expect(
        missed,
        findsOneWidget,
        reason: 'the open chat must catch up on position 3',
      );
      expect(confirmed, findsOneWidget);
      expect(later, findsOneWidget);
      expect(
        tester.getTopLeft(missed).dy,
        lessThan(tester.getTopLeft(confirmed).dy),
      );
      expect(
        tester.getTopLeft(confirmed).dy,
        lessThan(tester.getTopLeft(later).dy),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: coldOutboxFixture == null,
  );

  for (final bool unpaired in <bool>[false, true]) {
    testWidgets(
      'live A-B-C cached tail: ${unpaired ? 'unpaired' : 'offline'}',
      (WidgetTester tester) async {
        final Map<String, dynamic> fixture =
            jsonDecode(coldOutboxFixture!) as Map<String, dynamic>;
        final Uri control = Uri.parse(fixture['control_url'] as String);
        final _LiveClientHarness device = (await tester.runAsync(
          () => _LiveClientHarness.login(
            baseUri: Uri.parse(fixture['a_url'] as String),
            account: fixture['account'] as String,
            password: fixture['password'] as String,
          ),
        ))!;
        addTearDown(device.dispose);
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.runAsync(
          () => _ctrlPost(control, unpaired ? '/unpair' : '/offline'),
        );
        try {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildAppTheme(),
              home: FederatedGroupChatPage(
                groups: device.groups,
                group: FederatedGroupRef.fromJson(fixture['tail_group']),
                name: '缓存分页回归群',
                localInstanceId: fixture['local_instance_id'] as String,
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
          expect(find.text('cache-tail-1'), findsOneWidget);
          expect(find.text('cache-before-join'), findsNothing);
          expect(
            find.byKey(
              unpaired
                  ? FederatedGroupChatPage.unpairedBannerKey
                  : FederatedGroupChatPage.offlineBannerKey,
            ),
            findsOneWidget,
          );
          expect(
            tester
                .widget<TextField>(find.byKey(FederatedGroupChatPage.inputKey))
                .enabled,
            !unpaired,
          );

          final Finder scrollable = find
              .descendant(
                of: find.byKey(FederatedGroupChatPage.listKey),
                matching: find.byType(Scrollable),
              )
              .first;
          final Finder last = find.text('cache-tail-501');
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
          expect(find.text('加载更多缓存消息'), findsNothing);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await _settle(tester, rounds: 8);
          if (!unpaired) {
            await tester.runAsync(() => _ctrlPost(control, '/online'));
          }
        }
      },
      skip: coldOutboxFixture == null,
    );
  }

  final String? lifecycleFixture =
      Platform.environment['BB_LIVE_LIFECYCLE_FIXTURE_JSON'];
  testWidgets('live A-B-C lifecycle: reopen after remote deletion', (
    WidgetTester tester,
  ) async {
    final Map<String, dynamic> fixture =
        jsonDecode(lifecycleFixture!) as Map<String, dynamic>;
    final Uri control = Uri.parse(fixture['control_url'] as String);
    final FederatedGroupRef group = FederatedGroupRef.fromJson(
      fixture['group'],
    );
    final FederatedUserRef peer = FederatedUserRef.fromJson(fixture['peer']);
    final Finder groupRow = find.byKey(
      ValueKey<String>('fed-group-bookmark-${group.stableKey}'),
    );
    final Finder directRow = find.byKey(
      ValueKey<String>('fed-direct-session-${fixture['direct_id']}'),
    );
    Future<_LiveClientHarness> login() => _LiveClientHarness.login(
      baseUri: Uri.parse(fixture['a_url'] as String),
      account: fixture['account'] as String,
      password: fixture['password'] as String,
    );
    final _LiveClientHarness device = (await tester.runAsync(login))!;
    addTearDown(device.dispose);

    Future<void> home(_LiveClientHarness client, String key) async {
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey<String>(key),
          theme: buildAppTheme(),
          home: HomeView(
            user: client.user,
            profile: client.profile,
            auth: client.auth,
            heartbeat: client.heartbeat,
            chat: client.chat,
            groups: client.groups,
            shared: client.shared,
            onSignedOut: (_) {},
            onSessionExpired: () {},
          ),
        ),
      );
      await _settle(tester, rounds: 24);
    }

    await home(device, 'lifecycle-first-home');
    expect(groupRow, findsOneWidget);
    expect(directRow, findsOneWidget);
    await tester.tap(groupRow);
    await _settle(tester, rounds: 24);
    expect(find.text('old-group-history'), findsOneWidget);
    expect(device.groups.knownFederatedGroups().single.group, group);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => _ctrlPost(control, '/retire'));
    await home(device, 'lifecycle-offline-reopen');
    expect(groupRow, findsOneWidget);
    expect(directRow, findsOneWidget);
    final FederatedGroupHistoryPage offline = (await tester.runAsync(
      () => device.groups.fetchFederatedCachedGroupHistory(group: group),
    ))!;
    expect(
      offline.items.map((FederatedGroupMessage row) => row.text),
      contains('old-group-history'),
    );
    await tester.tap(directRow);
    await _settle(tester, rounds: 24);
    expect(find.text('old-direct-history'), findsOneWidget);
    final FederatedQueuedSend draft = (await tester.runAsync(
      () => device.groups.enqueueFederatedDirectOutbox(
        peer: peer,
        clientNonce: 'retired-retry',
        text: 'deleted-draft',
      ),
    ))!;
    expect(draft.state, FederatedDeliveryState.pending);

    await tester.runAsync(() async {
      await _ctrlPost(control, '/restore');
      for (int i = 0; i < 100; i += 1) {
        final direct = await device.groups.fetchFederatedDirectSessions();
        final groupPage = await device.groups
            .fetchFederatedRemoteGroupSessions();
        if (direct.items.isEmpty && groupPage.items.isEmpty) {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      fail('deletion did not converge on the reopened client');
    });
    await tester.tap(find.byKey(FederatedDirectChatPage.refreshKey));
    await _settle(tester, rounds: 24);
    expect(find.text('old-direct-history'), findsNothing);
    expect(find.text('对方账号已注销'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(FederatedDirectChatPage.inputKey))
          .enabled,
      isFalse,
    );
    expect(
      device.groups.outboxDraftsForTarget(
        kind: 'direct',
        targetStableKey: peer.stableKey,
      ),
      isEmpty,
    );

    await tester.pageBack();
    await _settle(tester, rounds: 24);
    expect(directRow, findsNothing);
    expect(groupRow, findsNothing);

    await tester.runAsync(() async {
      final rejected = throwsA(
        isA<AuthFailure>().having(
          (AuthFailure value) => value.status,
          'status',
          404,
        ),
      );
      await expectLater(
        device.groups.fetchFederatedCachedGroupHistory(group: group),
        rejected,
      );
      for (int attempt = 0; attempt < 2; attempt += 1) {
        await expectLater(
          device.groups.enqueueFederatedDirectOutbox(
            peer: peer,
            clientNonce: 'retired-retry',
            text: 'deleted-draft',
          ),
          rejected,
        );
        await expectLater(
          device.groups.enqueueFederatedGroupOutbox(
            group: group,
            clientNonce: 'dissolved-retry',
            text: 'deleted-group-draft',
          ),
          rejected,
        );
      }
      expect((await device.groups.listFederatedOutbox()).items, isEmpty);
    });

    final _LiveClientHarness reopened = (await tester.runAsync(login))!;
    addTearDown(reopened.dispose);
    await home(reopened, 'lifecycle-clean-reopen');
    expect(directRow, findsNothing);
    expect(groupRow, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, rounds: 4);
    await tester.pump(const Duration(seconds: 7));
  }, skip: lifecycleFixture == null);
}
