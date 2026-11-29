import 'dart:io';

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
import 'package:bb_client/services/session_store.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/profile/federated_directory_ui.dart';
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
      'bb_live_fed_client_',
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

/// Live A-B-C federated directory & group request verification against real
/// isolated `bb-server` processes and loopback HTTPS ingress.
///
/// Opt-in: requires `BB_LIVE_FEDERATION_A_URL` and `BB_LIVE_FEDERATION_B_URL`.
void main() {
  setUpAll(() {
    HttpOverrides.global = _AllowLoopbackHttpOverrides();
  });
  final String? urlA = Platform.environment['BB_LIVE_FEDERATION_A_URL']?.trim();
  final String? urlB = Platform.environment['BB_LIVE_FEDERATION_B_URL']?.trim();
  final String password =
      Platform.environment['BB_LIVE_FEDERATION_PASSWORD'] ?? 'SyntheticUser123';
  final String sameAccount =
      Platform.environment['BB_LIVE_FEDERATION_SAME_ACCOUNT'] ?? '10000401';
  final String localOnlyAccount =
      Platform.environment['BB_LIVE_FEDERATION_LOCAL_ONLY_ACCOUNT'] ??
      '10000112';
  final String collidingGroup =
      Platform.environment['BB_LIVE_FEDERATION_COLLIDING_GROUP'] ?? '30000001';
  final String uniqueBGroup =
      Platform.environment['BB_LIVE_FEDERATION_UNIQUE_B_GROUP'] ?? '74199020';
  final String cOnlyGroup =
      Platform.environment['BB_LIVE_FEDERATION_C_ONLY_GROUP'] ?? '30000099';

  final bool enabled =
      urlA != null && urlA.isNotEmpty && urlB != null && urlB.isNotEmpty;

  testWidgets(
    'live A-B-C federated search, 3B disambiguation, group lookup, apply, invite, and inbox',
    (WidgetTester tester) async {
      final Uri uriA = Uri.parse(urlA!);
      final Uri uriB = Uri.parse(urlB!);
      late _LiveClientHarness clientA;
      late _LiveClientHarness clientASecond;
      late _LiveClientHarness clientB;

      await tester.runAsync(() async {
        clientA = await _LiveClientHarness.login(
          baseUri: uriA,
          account: sameAccount,
          password: password,
        );
        clientASecond = await _LiveClientHarness.login(
          baseUri: uriA,
          account: localOnlyAccount,
          password: password,
        );
        clientB = await _LiveClientHarness.login(
          baseUri: uriB,
          account: sameAccount,
          password: password,
        );
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await clientA.dispose();
          await clientASecond.dispose();
          await clientB.dispose();
        });
      });

      // 1. Verify one-hop user search boundary (A sees A + B, never C).
      final FederatedUserSearchResult userSearch = await tester.runAsync(
        () => clientA.groups.searchFederatedUsers(query: '林小满'),
      ) as FederatedUserSearchResult;
      final List<FederatedUserCard> allFound = userSearch.pages
          .expand((FederatedUserOriginPage p) => p.items)
          .toList();
      expect(userSearch.pages.length, 2);
      expect(allFound.where((c) => c.account == sameAccount).length, 2);
      expect(
        allFound.map((c) => c.user.userId).toSet().length,
        allFound.length,
      );

      // 2. Verify HomeView user search + 3B disambiguation sheet + local chat.
      final List<FederatedDirectChatSelection> preservedDirect =
          <FederatedDirectChatSelection>[];
      await tester.binding.setSurfaceSize(const Size(390, 844));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: HomeView(
            user: clientA.user,
            profile: clientA.profile,
            auth: clientA.auth,
            heartbeat: clientA.heartbeat,
            chat: clientA.chat,
            groups: clientA.groups,
            shared: clientA.shared,
            onSelectFederatedDirectChat: preservedDirect.add,
            onSignedOut: (_) {},
            onSessionExpired: () {},
          ),
        ),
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

      expect(find.text('同名同号'), findsNWidgets(2));
      final FederatedUserOriginPage remotePage = userSearch.pages.firstWhere(
        (p) => p.origin.instanceId != userSearch.localInstanceId,
      );
      final FederatedUserCard remoteSameUser = remotePage.items.firstWhere(
        (c) => c.account == sameAccount,
      );
      await tester.tap(
        find.byKey(
          ValueKey<String>('fed-user-row-${remoteSameUser.user.stableKey}'),
        ),
      );
      await _settle(tester);
      await tester.tap(find.byKey(FederatedUserSearchSheet.sendMessageKey));
      await _settle(tester);
      expect(
        find.byKey(FederatedUserSearchSheet.disambiguationSheetKey),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(
          ValueKey<String>('same-number-pick-${remoteSameUser.user.stableKey}'),
        ),
      );
      await _settle(tester);
      expect(
        find.byKey(FederatedUserSearchSheet.pendingRemoteCardKey),
        findsOneWidget,
      );
      expect(preservedDirect.single.user, remoteSameUser.user);

      // Local unique account (10000112) opens real ChatPage without 3B sheet.
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await _settle(tester);
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await _settle(tester);
      final FederatedUserOriginPage localPage = userSearch.pages.firstWhere(
        (p) => p.origin.instanceId == userSearch.localInstanceId,
      );
      final FederatedUserCard localUniqueUser = localPage.items.firstWhere(
        (c) => c.account == localOnlyAccount,
      );
      await tester.tap(
        find.byKey(
          ValueKey<String>('fed-user-row-${localUniqueUser.user.stableKey}'),
        ),
      );
      await _settle(tester);
      await tester.tap(find.byKey(FederatedUserSearchSheet.sendMessageKey));
      await _settle(tester);
      expect(find.byType(ChatPage), findsOneWidget);

      // 3. Group search: C-only -> none; B-unique -> direct remote profile + apply; colliding -> multiple.
      final FederatedGroupSearchResult cOnly = await tester.runAsync(
        () => clientA.groups.searchFederatedGroups(cOnlyGroup),
      ) as FederatedGroupSearchResult;
      expect(cOnly.match, FederatedGroupSearchMatch.none);

      final FederatedGroupSearchResult multiple = await tester.runAsync(
        () => clientA.groups.searchFederatedGroups(collidingGroup),
      ) as FederatedGroupSearchResult;
      expect(multiple.match, FederatedGroupSearchMatch.multiple);
      expect(multiple.matches.length, 2);

      // Unique remote group via UI -> opens profile -> apply.
      Navigator.of(tester.element(find.byType(ChatPage))).pop();
      await _settle(tester, rounds: 30);
      expect(find.byType(ChatPage), findsNothing);
      await tester.tap(find.byKey(HomeView.groupMenuKey));
      await _settle(tester);
      await tester.tap(find.text('申请加入群'));
      await _settle(tester);
      await tester.enterText(
        find.byKey(const Key('find-group-number-input')),
        uniqueBGroup,
      );
      await tester.tap(find.byKey(const Key('find-group-submit')));
      await _settle(tester);
      expect(find.text('潮汐自习室'), findsOneWidget);
      await tester.tap(find.byKey(FederatedGroupProfileSheet.applyButtonKey));
      await _settle(tester);
      expect(
        find.byKey(FederatedGroupProfileSheet.appliedBannerKey),
        findsOneWidget,
      );
      await tester.tap(find.byType(CloseButton));
      await _settle(tester);

      // 4. B invites A's localOnlyAccount to B's unique group -> A sees invitation & B sees application in NotificationCenterHost.
      final FederatedGroupSearchResult bSelfSearch = await tester.runAsync(
        () => clientB.groups.searchFederatedGroups(uniqueBGroup),
      ) as FederatedGroupSearchResult;
      final FederatedGroupRef bUniqueGroupRef = bSelfSearch.profile!.group;
      await tester.runAsync(
        () => clientB.groups.inviteFederatedUser(
          group: bUniqueGroupRef,
          user: localUniqueUser.user,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: NotificationCenterHost(
            key: const Key('live-a-inbox'),
            groups: clientASecond.groups,
            chat: clientASecond.chat,
            profile: clientASecond.profile,
            onSessionExpired: () {},
          ),
        ),
      );
      await _settle(tester);
      expect(find.byKey(const Key('federated-inbox-section')), findsOneWidget);
      expect(find.text('跨服入群邀请'), findsOneWidget);
      expect(find.textContaining('潮汐自习室'), findsAtLeastNWidgets(1));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: NotificationCenterHost(
            key: const Key('live-b-inbox'),
            groups: clientB.groups,
            chat: clientB.chat,
            profile: clientB.profile,
            onSessionExpired: () {},
          ),
        ),
      );
      await _settle(tester);
      expect(find.byKey(const Key('federated-inbox-section')), findsOneWidget);
      expect(find.text('跨服入群申请'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, rounds: 4);
      await tester.pump(const Duration(seconds: 6));
    },
    skip: !enabled,
  );
}
