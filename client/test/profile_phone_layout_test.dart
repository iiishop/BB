import 'dart:async';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/profile_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/profile/profile_artwork.dart';
import 'package:bb_client/ui/profile/profile_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth_gateway.dart';
import 'support/fake_profile_gateway.dart';
import 'support/phone_profile.dart';

const AuthUser _user = AuthUser(account: '40218765', username: 'muse.tester');

class _DeferredTextSaveGateway extends FakeProfileGateway {
  final Completer<void> firstResponse = Completer<void>();
  int saveStarts = 0;

  @override
  Future<Profile> saveProfile(
    ProfilePatch patch, {
    AuthIdentity? captured,
  }) async {
    if (++saveStarts == 1) await firstResponse.future;
    return super.saveProfile(patch, captured: captured);
  }
}

/// DEA-492 phone Profile page: cover layout, avatar flight, ring sweep and the
/// retained entry points.
void main() {
  late FakeProfileGateway gateway;
  late ProfilePanelResult? lastResult;

  setUp(() {
    gateway = FakeProfileGateway();
    lastResult = null;
  });

  Widget host({
    double textScale = 1,
    bool disableAnimations = false,
    ValueNotifier<bool>? motion,
  }) {
    return MaterialApp(
      theme: buildAppTheme(),
      builder: (BuildContext context, Widget? child) {
        Widget withMotion(bool reduced) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: reduced,
          ),
          child: child!,
        );
        return motion == null
            ? withMotion(disableAnimations)
            : ValueListenableBuilder<bool>(
                valueListenable: motion,
                builder: (_, reduced, _) => withMotion(reduced),
              );
      },
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                lastResult = await openProfilePanel(
                  context,
                  gateway: gateway,
                  user: _user,
                  onLogout: () async {
                    await gateway.logout();
                    return const LogoutResult(serverNotified: true);
                  },
                );
              },
              child: const Text('open-profile'),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> pumpPhone(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double textScale = 1,
    bool disableAnimations = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      host(textScale: textScale, disableAnimations: disableAnimations),
    );
    await tester.tap(find.text('open-profile'));
    await tester.pumpAndSettle();
    expect(find.byType(ProfilePanel), findsOneWidget);
    expect(
      tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
      ProfilePanelMode.mobile,
    );
  }

  testWidgets('the sea cover takes about a quarter of a portrait phone', (
    WidgetTester tester,
  ) async {
    await pumpPhone(tester);

    final Rect cover = tester.getRect(find.byKey(ProfileSeaCover.coverKey));
    expect(cover.top, 0);
    expect(cover.width, closeTo(390, 0.1));
    expect(cover.height, closeTo(844 * 0.25, 0.5));
    expect(
      cover.height / 844,
      closeTo(0.25, 0.02),
      reason: 'the issue fixes the cover at roughly a quarter of the screen',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('avatar straddles the cover seam and the name sits beside it', (
    WidgetTester tester,
  ) async {
    await pumpPhone(tester);

    final Rect cover = tester.getRect(find.byKey(ProfileSeaCover.coverKey));
    final Rect photo = tester.getRect(find.byKey(ScallopedAvatar.photoKey));
    expect(
      photo.top,
      lessThan(cover.bottom),
      reason: 'the avatar must start inside the cover',
    );
    expect(
      photo.bottom,
      greaterThan(cover.bottom),
      reason: 'the avatar must reach into the plain body',
    );

    final Rect nickname = tester.getRect(
      find.byKey(ProfilePanel.nicknameValueKey),
    );
    final Rect account = tester.getRect(
      find.byKey(ProfilePanel.accountValueKey),
    );
    expect(nickname.top, greaterThanOrEqualTo(cover.bottom));
    expect(
      nickname.left,
      greaterThan(photo.right - 2),
      reason: 'name belongs in the plain area beside the avatar',
    );
    expect(account.left, greaterThan(photo.right - 2));
    expect(find.text('muse.tester'), findsOneWidget);
    expect(find.text('40218765'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('signature has its own line below the avatar', (
    WidgetTester tester,
  ) async {
    await pumpPhone(tester);

    final Rect photo = tester.getRect(find.byKey(ScallopedAvatar.photoKey));
    final Rect signature = tester.getRect(
      find.byKey(ProfilePanel.signatureValueKey),
    );
    expect(signature.top, greaterThan(photo.bottom));
    expect(find.text('签名'), findsOneWidget);
    expect(find.text('把日子过成自己的节奏。'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('long nickname and signature wrap above the action buttons', (
    WidgetTester tester,
  ) async {
    gateway.profile = const Profile(
      account: '40218765',
      username: '一二三四五六七八九十一二三四五六七八九十',
      signature: '这一行签名写得很长很长，用来确认它会换行显示，并且不会盖住下面的编辑资料按钮和个人主页按钮。',
      avatarUrl: '/avatars/40218765.png',
      avatarVersion: 'v1',
    );
    await pumpPhone(tester, size: const Size(360, 800), textScale: 2);

    expect(tester.takeException(), isNull);
    final Rect signature = tester.getRect(
      find.byKey(ProfilePanel.signatureValueKey),
    );
    final Rect editButton = tester.getRect(
      find.byKey(ProfilePanel.editProfileKey),
    );
    final Rect homeButton = tester.getRect(
      find.byKey(ProfilePanel.homeButtonKey),
    );
    expect(
      editButton.top,
      greaterThan(signature.bottom),
      reason: 'wrapped text must push the buttons down, never overlap them',
    );
    expect(homeButton.top, greaterThan(signature.bottom));
    expect(find.text('一二三四五六七八九十一二三四五六七八九十'), findsOneWidget);
  });

  testWidgets(
    'default avatar, nothing-written state and the two main actions',
    (WidgetTester tester) async {
      gateway.profile = const Profile(
        account: '40218765',
        username: 'muse.tester',
        signature: null,
        avatarUrl: '/avatars/40218765.png',
        avatarVersion: 'identicon-v1',
      );
      await pumpPhone(tester);

      expect(find.text('还没有签名'), findsOneWidget);
      expect(find.byKey(ScallopedAvatar.photoKey), findsOneWidget);
      expect(find.text('编辑资料'), findsOneWidget);
      expect(find.text('个人主页'), findsOneWidget);

      await tester.tap(find.byKey(ProfilePanel.homeButtonKey));
      await tester.pumpAndSettle();
      expect(lastResult?.openHomeAccount, '40218765');
    },
  );

  testWidgets('edit sheet keeps avatar, nickname and signature reachable', (
    WidgetTester tester,
  ) async {
    await pumpPhone(tester);
    await openProfileEditSheet(tester);

    expect(find.text('更换头像'), findsOneWidget);
    expect(find.byKey(ProfilePanel.removeAvatarKey), findsOneWidget);
    expect(find.byKey(ProfilePanel.editNicknameKey), findsOneWidget);
    expect(find.byKey(ProfilePanel.editSignatureKey), findsOneWidget);

    await tester.tap(find.byKey(ProfilePanel.editNicknameKey));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('profile-edit-field')),
      '  新昵称  ',
    );
    await tester.tap(find.byKey(const Key('profile-edit-save')));
    await tester.pumpAndSettle();

    expect(gateway.patches.single.username, '新昵称');
    expect(
      tester.widget<Text>(find.byKey(ProfilePanel.nicknameValueKey)).data,
      '新昵称',
      reason: 'saving must update the cover page behind the sheet',
    );
  });

  testWidgets('avatar removal stays reachable from the edit sheet', (
    WidgetTester tester,
  ) async {
    await pumpPhone(tester);
    await openProfileEditSheet(tester);

    await tester.tap(find.byKey(ProfilePanel.removeAvatarKey));
    await tester.pumpAndSettle();

    expect(gateway.profile.avatarVersion, 'v-identicon');
    expect(find.text('已恢复默认头像'), findsOneWidget);
  });

  testWidgets('settings, other accounts and logout remain reachable', (
    WidgetTester tester,
  ) async {
    await pumpPhone(tester);

    await tester.tap(find.byKey(ProfilePanel.settingsButtonKey));
    await tester.pumpAndSettle();
    expect(lastResult?.openSettings, isTrue);

    await pumpPhone(tester);
    await tester.tap(find.byKey(ProfilePanel.otherProfileKey));
    await tester.pumpAndSettle();
    expect(find.text('查看其他账号'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(ProfilePanel.logoutButtonKey));
    await tester.pumpAndSettle();
    expect(gateway.logoutCalls, 1);
    expect(find.byType(ProfilePanel), findsNothing);
    expect(lastResult?.signedOut, isTrue);
  });

  testWidgets(
    'edit sheet settles when motion changes and restores its opener',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final ValueNotifier<bool> motion = ValueNotifier<bool>(false);
      addTearDown(motion.dispose);
      await tester.pumpWidget(host(motion: motion));
      await tester.tap(find.text('open-profile'));
      await tester.pumpAndSettle();
      final Finder edit = find.byKey(ProfilePanel.editProfileKey);
      final Finder sheet = find.byKey(ProfilePanel.editSheetKey);
      final FocusNode focus = Focus.of(tester.element(find.text('编辑资料')));
      focus.requestFocus();
      await tester.pump();

      for (final int progress in <int>[25, 50, 75]) {
        await tester.tap(edit);
        await tester.pump();
        await tester.pump(AppMotion.sheetEnter * (progress / 100));
        final ModalRoute<Object?> route = ModalRoute.of(tester.element(sheet))!;
        expect(route.animation!.value, closeTo(progress / 100, 0.03));
        expect(route.transitionDuration, AppMotion.sheetEnter);
        expect(route.reverseTransitionDuration, AppMotion.sheetExit);

        Navigator.of(tester.element(sheet)).pop();
        await tester.pump();
        expect(route.animation!.status, AnimationStatus.reverse);
        motion.value = true;
        await tester.pump();
        await tester.pump();
        expect(sheet, findsNothing);
        expect(focus.hasPrimaryFocus, isTrue);
        motion.value = false;
        await tester.pump();
      }

      motion.value = true;
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      await tester.pump();
      expect(sheet, findsOneWidget);
      expect(
        find.byKey(ProfilePanel.editNicknameKey).hitTestable(),
        findsOneWidget,
      );
      final ModalRoute<Object?> route = ModalRoute.of(tester.element(sheet))!;
      expect(route.transitionDuration, Duration.zero);
      final Rect sheetRect = tester.getRect(sheet);
      await tester.dragFrom(
        Offset(sheetRect.center.dx, sheetRect.top - 12),
        const Offset(0, 420),
      );
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
      expect(focus.hasPrimaryFocus, isTrue);
      expect(gateway.patches, isEmpty);
    },
  );

  testWidgets(
    'signature survives a failed save and can be retried or canceled',
    (WidgetTester tester) async {
      await pumpPhone(tester);
      gateway.saveFailure = const AuthFailure(
        status: 503,
        code: 'temporarily_unavailable',
        message: '暂时无法保存',
      );
      await openProfileEditSheet(tester);
      await tester.tap(find.byKey(ProfilePanel.editSignatureKey));
      await tester.pumpAndSettle();
      final Finder field = find.byKey(const Key('profile-edit-field'));
      final Finder save = find.byKey(const Key('profile-edit-save'));
      const String draft = '旧金山 SF 🌉';
      await tester.enterText(field, draft);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.text('暂时无法保存'), findsOneWidget);
      expect(tester.widget<TextField>(field).controller!.text, draft);
      expect(gateway.profile.signature, isNot(draft));

      gateway.saveFailure = null;
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(field, findsNothing);
      expect(gateway.patches.map((patch) => patch.signature), <String>[
        draft,
        draft,
      ]);
      expect(gateway.profile.signature, draft);

      await openProfileEditSheet(tester);
      await tester.tap(find.byKey(ProfilePanel.editSignatureKey));
      await tester.pumpAndSettle();
      await tester.enterText(field, '取消本次编辑');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(gateway.patches, hasLength(2));
      expect(gateway.profile.signature, draft);
    },
  );

  final dismissals = <String, Future<void> Function(WidgetTester)>{
    'Cancel': (tester) => tester.tap(find.text('取消')),
    'Escape': (tester) async {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    },
    'platform Back': (tester) async {
      await tester.binding.handlePopRoute();
    },
    'barrier': (tester) => tester.tapAt(const Offset(10, 100)),
  };
  for (final (label, editKey) in [
    ('nickname', ProfilePanel.editNicknameKey),
    ('signature', ProfilePanel.editSignatureKey),
  ]) {
    for (final dismissal in dismissals.entries) {
      testWidgets('$label keeps a late save failure after ${dismissal.key}', (
        WidgetTester tester,
      ) async {
        final pending = _DeferredTextSaveGateway()
          ..saveFailure = const AuthFailure(
            status: 503,
            code: 'temporarily_unavailable',
            message: '暂时无法保存',
          );
        gateway = pending;
        await pumpPhone(tester);
        await openProfileEditSheet(tester);
        await tester.tap(find.byKey(editKey));
        await tester.pumpAndSettle();
        final Finder field = find.byKey(const Key('profile-edit-field'));
        final Finder save = find.byKey(const Key('profile-edit-save'));
        const String draft = '林晓 Lin';
        await tester.enterText(field, draft);
        await tester.tap(save);
        await tester.pump();
        expect(pending.saveStarts, 1);
        expect(tester.widget<FilledButton>(save).onPressed, isNull);

        await dismissal.value(tester);
        await tester.pump();
        // A barrier dismissal also exercises a reply during the exit transition.
        if (dismissal.key != 'barrier') {
          await tester.pump(AppMotion.dialogEnter + AppMotion.dialogExit);
          await tester.pump();
          expect(field, findsNothing);
        }
        pending.firstResponse.complete();
        await tester.pumpAndSettle();
        expect(field, findsNothing);
        expect(find.text('暂时无法保存'), findsOneWidget);
        expect(pending.saveStarts, 1);

        pending.saveFailure = null;
        await tester.tap(find.widgetWithText(SnackBarAction, '重试'));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(field).controller!.text, draft);
        expect(pending.saveStarts, 1);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(field, findsNothing);
        expect(pending.saveStarts, 2);
        expect(
          label == 'nickname'
              ? pending.profile.username
              : pending.profile.signature,
          draft,
        );
      });
    }
  }

  testWidgets('only the outline turns and it comes to rest', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(host());

    await tester.tap(find.text('open-profile'));
    await tester.pump();
    final Finder ring = find.byKey(ScallopedAvatar.ringRotationKey);
    final List<double> samples = <double>[];
    for (int frame = 0; frame < 36; frame += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      if (ring.evaluate().isNotEmpty) {
        samples.add(tester.widget<RotationTransition>(ring).turns.value);
      }
    }
    expect(samples.first, lessThan(0));
    expect(samples, contains(inInclusiveRange(samples.first + 0.001, -0.001)));
    expect(
      find.ancestor(of: find.byKey(ScallopedAvatar.photoKey), matching: ring),
      findsNothing,
      reason: 'the photo must never rotate with the rim',
    );
    await tester.pumpAndSettle();
    expect(tester.widget<RotationTransition>(ring).turns.value, 0);
    expect(
      tester.binding.transientCallbackCount,
      0,
      reason: 'the sweep is one-shot; nothing may keep animating',
    );
  });

  testWidgets('reduced motion renders the resting outline immediately', (
    WidgetTester tester,
  ) async {
    await pumpPhone(tester, disableAnimations: true);
    final RotationTransition ring = tester.widget<RotationTransition>(
      find.byKey(ScallopedAvatar.ringRotationKey),
    );
    expect(ring.turns.value, 0);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('the avatar flies from the messages entry and returns', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final HeartbeatController heartbeat = HeartbeatController(
      auth: AuthService(
        api: AuthApiClient(baseUri: Uri.parse('http://127.0.0.1:1')),
        session: AuthSession()..establish(token: 'test-token', user: _user),
      ),
    );
    addTearDown(heartbeat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: HomeView(
          user: _user,
          profile: gateway,
          auth: FakeAuthGateway(),
          heartbeat: heartbeat,
          onSignedOut: (LogoutResult? _) {},
          onSessionExpired: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Rect entryRect = tester.getRect(find.byKey(HomeView.avatarEntryKey));
    await tester.tap(find.byKey(HomeView.avatarEntryKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(
      find.byKey(ProfilePanel.avatarFlightKey),
      findsOneWidget,
      reason: 'the avatar must be in flight between the two pages',
    );
    final Rect flight = tester.getRect(
      find.byKey(ProfilePanel.avatarFlightKey),
    );

    await tester.pumpAndSettle();
    expect(find.byKey(ProfilePanel.avatarFlightKey), findsNothing);
    final Rect landed = tester.getRect(find.byKey(ScallopedAvatar.photoKey));
    // The entry sits in the messages header and the cover is further down the
    // page, so the flight must travel between the two and never jump elsewhere.
    final double lowerDy = entryRect.center.dy < landed.center.dy
        ? entryRect.center.dy
        : landed.center.dy;
    final double upperDy = entryRect.center.dy < landed.center.dy
        ? landed.center.dy
        : entryRect.center.dy;
    expect(flight.center.dy, inInclusiveRange(lowerDy, upperDy));
    expect(flight.center.dx, isNot(0));
    expect(landed.height, greaterThan(entryRect.height));

    await tester.tap(find.byKey(ProfilePanel.closeButtonKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(
      find.byKey(ProfilePanel.avatarFlightKey),
      findsOneWidget,
      reason: 'the avatar must travel back to its entry',
    );
    await tester.pumpAndSettle();
    expect(find.byType(ProfilePanel), findsNothing);
    final Rect restored = tester.getRect(find.byKey(HomeView.avatarEntryKey));
    expect(restored.center, entryRect.center);
    expect(restored.size, entryRect.size);
  });

  Future<void> pumpSignedInWithMotion(
    WidgetTester tester, {
    required bool reduced,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        FakeAccessibilityFeatures(disableAnimations: reduced);
    final HeartbeatController heartbeat = HeartbeatController(
      auth: AuthService(
        api: AuthApiClient(baseUri: Uri.parse('http://127.0.0.1:1')),
        session: AuthSession(),
      ),
    );
    addTearDown(heartbeat.dispose);
    await tester.pumpWidget(
      BbClientApp(
        authGateway: FakeAuthGateway()..restoreResult = _user,
        profile: gateway,
        heartbeat: heartbeat,
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'system reduced motion opens and returns without an avatar flight',
    (WidgetTester tester) async {
      await pumpSignedInWithMotion(tester, reduced: true);
      final Finder entry = find.byKey(HomeView.avatarEntryKey);
      final Finder coverPhoto = find.byKey(ScallopedAvatar.photoKey);
      final Finder flight = find.byKey(ProfilePanel.avatarFlightKey);
      expect(
        Theme.of(tester.element(entry))
            .filledButtonTheme
            .style!
            .animationDuration,
        Duration.zero,
      );
      await tester.tap(entry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 8));
      expect(flight, findsNothing);
      expect(coverPhoto.hitTestable(), findsOneWidget);

      await tester.tap(find.byKey(ProfilePanel.closeButtonKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 8));
      expect(flight, findsNothing);
      expect(find.byType(ProfilePanel), findsNothing);
      expect(entry.hitTestable(), findsOneWidget);
    },
  );

  for (final bool opening in <bool>[true, false]) {
    testWidgets(
      'enabling reduced motion lands an active avatar flight (opening=$opening)',
      (WidgetTester tester) async {
        await pumpSignedInWithMotion(tester, reduced: false);
        final Finder entry = find.byKey(HomeView.avatarEntryKey);
        final Finder close = find.byKey(ProfilePanel.closeButtonKey);
        final Finder flight = find.byKey(ProfilePanel.avatarFlightKey);
        final Finder coverPhoto = find.byKey(ScallopedAvatar.photoKey);
        await tester.tap(entry);
        if (!opening) {
          await tester.pumpAndSettle();
          await tester.tap(close);
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));
        expect(flight, findsOneWidget);

        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 8));
        expect(flight, findsNothing);
        if (opening) {
          expect(coverPhoto.hitTestable(), findsOneWidget);
          await tester.tap(close);
          await tester.pump();
          expect(flight, findsNothing);
        }
        expect(entry.hitTestable(), findsOneWidget);
        expect(find.byType(ProfilePanel), findsNothing);

        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures();
        await tester.pump();
        await tester.tap(entry);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));
        expect(flight, findsOneWidget);
        await tester.pumpAndSettle();
        expect(coverPhoto.hitTestable(), findsOneWidget);

        // On the reduced return the source avatar already has a Hero placeholder
        // from the completed normal entrance. The entry must become visible again.
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        await tester.pump();
        await tester.tap(close);
        await tester.pump();
        expect(flight, findsNothing);
        expect(entry.hitTestable(), findsOneWidget);
      },
    );
  }

  testWidgets('a quick enter and exit never blocks the page', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final HeartbeatController heartbeat = HeartbeatController(
      auth: AuthService(
        api: AuthApiClient(baseUri: Uri.parse('http://127.0.0.1:1')),
        session: AuthSession()..establish(token: 'test-token', user: _user),
      ),
    );
    addTearDown(heartbeat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: HomeView(
          user: _user,
          profile: gateway,
          auth: FakeAuthGateway(),
          heartbeat: heartbeat,
          onSignedOut: (LogoutResult? _) {},
          onSessionExpired: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(HomeView.avatarEntryKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    await tester.tap(find.byKey(ProfilePanel.closeButtonKey));
    await tester.pumpAndSettle();

    expect(find.byType(ProfilePanel), findsNothing);
    expect(find.byKey(HomeView.avatarEntryKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
