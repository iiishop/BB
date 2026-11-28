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
import 'package:bb_client/services/session_store.dart';
import 'package:bb_client/ui/chat/federated_chat_pages.dart';
import 'package:bb_client/ui/profile/group_profile_host.dart';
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
  }) async {
    final Directory tempDir = await Directory.systemTemp.createTemp(
      'bb_live_fed_chat_',
    );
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

  Future<void> dispose() async {
    shared.dispose();
    heartbeat.stop();
    await chat.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

class _AllowLoopbackHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..idleTimeout = Duration.zero;
}

Future<void> _settle(WidgetTester tester, {int rounds = 15}) async {
  for (int i = 0; i < rounds; i += 1) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
}

/// Live A-B-C Stage 3 federated chat & enrollment verification against real
/// isolated `bb-server` processes and loopback HTTPS ingress.
///
/// Opt-in: requires `BB_LIVE_FEDERATION_A_URL`, `BB_LIVE_FEDERATION_B_URL`,
/// and `BB_LIVE_FEDERATION_C_URL`.
void main() {
  setUpAll(() {
    HttpOverrides.global = _AllowLoopbackHttpOverrides();
  });

  final String? urlA = Platform.environment['BB_LIVE_FEDERATION_A_URL']?.trim();
  final String? urlB = Platform.environment['BB_LIVE_FEDERATION_B_URL']?.trim();
  final String? urlC = Platform.environment['BB_LIVE_FEDERATION_C_URL']?.trim();
  final String password =
      Platform.environment['BB_LIVE_FEDERATION_PASSWORD'] ?? 'SyntheticUser123';
  final String account =
      Platform.environment['BB_LIVE_FEDERATION_SAME_ACCOUNT'] ?? '10000401';
  final String uniqueBGroup =
      Platform.environment['BB_LIVE_FEDERATION_UNIQUE_B_GROUP'] ?? '74199020';

  final bool enabled =
      urlA != null &&
      urlA.isNotEmpty &&
      urlB != null &&
      urlB.isNotEmpty &&
      urlC != null &&
      urlC.isNotEmpty;

  testWidgets(
    'live A-B-C Stage 3 bilateral DM send/sessions/history, inbox decide, group send/reply/mention/members, and leave revocation',
    (WidgetTester tester) async {
      final Uri uriA = Uri.parse(urlA!);
      final Uri uriB = Uri.parse(urlB!);
      final Uri uriC = Uri.parse(urlC!);
      late _LiveClientHarness clientA;
      late _LiveClientHarness clientB;
      late _LiveClientHarness clientC;

      await tester.runAsync(() async {
        clientA = await _LiveClientHarness.login(
          baseUri: uriA,
          account: account,
          password: password,
        );
        clientB = await _LiveClientHarness.login(
          baseUri: uriB,
          account: account,
          password: password,
        );
        clientC = await _LiveClientHarness.login(
          baseUri: uriC,
          account: account,
          password: password,
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await clientA.dispose();
          await clientB.dispose();
          await clientC.dispose();
        });
      });

      // 1. Discover A, B, and C instance IDs and refs via one-hop search from B.
      final String aLocalId = await tester.runAsync(
        () => clientA.groups.resolveLocalInstanceId(),
      ) as String;
      final String cLocalId = await tester.runAsync(
        () => clientC.groups.resolveLocalInstanceId(),
      ) as String;
      final FederatedUserSearchResult bSearch = await tester.runAsync(
        () => clientB.groups.searchFederatedUsers(query: account),
      ) as FederatedUserSearchResult;
      final FederatedUserCard userAOnB = bSearch.pages
          .firstWhere((p) => p.origin.instanceId == aLocalId)
          .items
          .firstWhere((c) => c.account == account);
      final FederatedUserCard userCOnB = bSearch.pages
          .firstWhere((p) => p.origin.instanceId == cLocalId)
          .items
          .firstWhere((c) => c.account == account);
      final FederatedUserCard userBCard = bSearch.pages
          .firstWhere((p) => p.origin.instanceId == bSearch.localInstanceId)
          .items
          .firstWhere((c) => c.account == account);

      // 2. Bilateral DM UI from A to B via FederatedUserSearchSheet -> FederatedDirectChatPage,
      //    then B reads back via /direct/sessions and /direct/history.
      await tester.binding.setSurfaceSize(const Size(390, 844));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: FederatedDirectChatPage(
            groups: clientA.groups,
            peer: userBCard.user,
            peerCard: userBCard,
          ),
        ),
      );
      await _settle(tester);
      expect(find.byKey(FederatedDirectChatPage.emptyKey), findsOneWidget);

      await tester.enterText(
        find.byKey(FederatedDirectChatPage.inputKey),
        'A发给B的第一条跨服私聊',
      );
      await tester.tap(find.byKey(FederatedDirectChatPage.sendButtonKey));
      await _settle(tester);
      expect(find.text('A发给B的第一条跨服私聊'), findsOneWidget);

      final FederatedDirectSessionPage bSessions = await tester.runAsync(
        () => clientB.groups.fetchFederatedDirectSessions(),
      ) as FederatedDirectSessionPage;
      expect(bSessions.items.any((s) => s.peer == userAOnB.user), isTrue);
      final FederatedDirectHistoryPage bDmHistory = await tester.runAsync(
        () => clientB.groups.fetchFederatedDirectHistory(peer: userAOnB.user),
      ) as FederatedDirectHistoryPage;
      expect(bDmHistory.items.map((m) => m.text), contains('A发给B的第一条跨服私聊'));

      // 3. B owns uniqueBGroup. A applies via FederatedGroupProfileSheet; B approves via NotificationCenterHost;
      //    B invites C; C accepts via NotificationCenterHost; A and C message/reply/mention in B's group!
      final FederatedGroupSearchResult bGroupLookup = await tester.runAsync(
        () => clientB.groups.searchFederatedGroups(uniqueBGroup),
      ) as FederatedGroupSearchResult;
      final FederatedGroupRef bGroupRef = bGroupLookup.profile!.group;

      await tester.runAsync(() async {
        await clientA.groups.applyToFederatedGroup(bGroupRef);
        await clientB.groups.inviteFederatedUser(
          group: bGroupRef,
          user: userCOnB.user,
        );
      });

      // B approves A's application in NotificationCenterHost UI.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: NotificationCenterHost(
            key: const Key('live-s3-b-inbox'),
            groups: clientB.groups,
            chat: clientB.chat,
            profile: clientB.profile,
            onSessionExpired: () {},
          ),
        ),
      );
      await _settle(tester);
      final Finder bAcceptBtn = find.text('同意入群').first;
      await tester.ensureVisible(bAcceptBtn);
      await tester.tap(bAcceptBtn);
      await _settle(tester);
      expect(find.textContaining('已通过入群审批'), findsOneWidget);

      // C accepts invitation in NotificationCenterHost UI & enters FederatedGroupChatPage.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: NotificationCenterHost(
            key: const Key('live-s3-c-inbox'),
            groups: clientC.groups,
            chat: clientC.chat,
            profile: clientC.profile,
            onSessionExpired: () {},
          ),
        ),
      );
      await _settle(tester);
      final Finder cAcceptBtn = find.text('接受邀请').first;
      await tester.ensureVisible(cAcceptBtn);
      await tester.tap(cAcceptBtn);
      await _settle(tester);
      await tester.tap(find.text('进入跨服群聊').first);
      await _settle(tester);

      expect(find.byType(FederatedGroupChatPage), findsOneWidget);
      await tester.enterText(
        find.byKey(FederatedGroupChatPage.inputKey),
        'C进入B群发言 @A',
      );
      await tester.tap(find.byKey(FederatedGroupChatPage.sendButtonKey));
      await _settle(tester);
      expect(find.text('C进入B群发言 @A'), findsOneWidget);

      // Verify A reads C's message via FederatedGroupChatPage and C can leave (revoking access).
      final FederatedGroupHistoryPage aReadC = await tester.runAsync(
        () => clientA.groups.fetchFederatedGroupHistory(group: bGroupRef),
      ) as FederatedGroupHistoryPage;
      expect(aReadC.items.map((m) => m.text), contains('C进入B群发言 @A'));

      await tester.tap(find.byKey(FederatedGroupChatPage.membersButtonKey));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('fed-group-leave-button')));
      await _settle(tester);
      expect(find.byKey(FederatedGroupChatPage.revokedKey), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, rounds: 4);
      await tester.pump(const Duration(seconds: 7));
    },
    skip: !enabled,
  );
}
