import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/ui/profile/profile_artwork.dart';
import 'package:bb_client/ui/space/space_detail_view.dart';
import 'package:bb_client/ui/space/space_format.dart';
import 'package:bb_client/ui/space/profile/space_profile_gateway.dart';
import 'package:bb_client/ui/space/profile/space_profile_month_directory.dart';
import 'package:bb_client/ui/space/profile/space_profile_page.dart';
import 'package:bb_client/ui/space/profile/space_profile_posts_module.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_profile_gateway.dart';
import 'support/fake_space_gateway.dart';
import 'support/fake_space_profile_gateway.dart';
import 'support/profile_test_harness.dart';

const SpaceProfileMonth _nov = SpaceProfileMonth(year: 2026, month: 11);
const SpaceProfileMonth _oct = SpaceProfileMonth(year: 2026, month: 10);
const SpaceProfileMonth _sep = SpaceProfileMonth(year: 2026, month: 9);

void main() {
  testWidgets('renders identity and the reused post cards', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
    await _pumpProfile(tester, gateway: gateway);

    expect(find.byKey(SpaceProfilePage.pageKey), findsOneWidget);
    expect(find.text('bob'), findsOneWidget);
    expect(find.text('在海边写代码。'), findsOneWidget);
    expect(find.byKey(const Key('space-post-post-nov-1')), findsOneWidget);
    expect(find.byKey(SpaceProfilePostsModule.listKey), findsOneWidget);
    // The author-scoped timeline is requested, not the global feed.
    expect(gateway.calls.single.userId, gateway.account);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'requests the subject cover and keeps the cover on a read error',
    (WidgetTester tester) async {
      final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
      final FakeProfileGateway artwork = FakeProfileGateway()
        ..coverFailure = const AuthFailure(
          status: 503,
          code: 'upstream_unavailable',
          message: 'offline',
        );
      await pumpProfilePage(tester, profile: gateway, profileArtwork: artwork);

      expect(artwork.coverViewAccounts, <String>[gateway.account]);
      expect(find.byKey(ProfileSeaCover.defaultCoverKey), findsOneWidget);
      expect(tester.getSize(find.byKey(ProfileSeaCover.coverKey)).height, 164);
      expect(find.byKey(const Key('space-post-post-nov-1')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cover collapses and expands with the timeline in reduced motion',
    (WidgetTester tester) async {
      final FakeSpaceProfileGateway gateway = FakeSpaceProfileGateway();
      gateway.putPage(items: _scrollingHistory());
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await _pumpProfile(tester, gateway: gateway);
      final Finder cover = find.byKey(ProfileSeaCover.coverKey);
      final Finder list = find.byKey(SpaceProfilePostsModule.listKey);
      final Finder follow = find.byKey(SpaceProfilePage.followKey);
      final Finder back = find.byKey(SpaceProfilePage.backKey);
      final ScrollController scroll = tester.widget<ListView>(list).controller!;

      expect(tester.getSize(cover).height, 164);
      await tester.drag(list, const Offset(0, -220));
      await tester.pump();
      expect(tester.getSize(cover).height, 54);
      expect(follow.hitTestable(), findsOneWidget);
      expect(back.hitTestable(), findsOneWidget);
      expect(
        find.byKey(SpaceProfilePage.dateButtonKey).hitTestable(),
        findsOneWidget,
      );
      expect(find.text(gateway.identityResult.signature!), findsNothing);
      expect(scroll.offset, greaterThan(16));

      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(tester.getSize(cover).height, 164);
      expect(find.text(gateway.identityResult.signature!), findsOneWidget);
    },
  );

  testWidgets('timeline pagination keeps an accessible loading label', (
    WidgetTester tester,
  ) async {
    final gateway = FakeSpaceProfileGateway()
      ..putPage(items: _shortHistory(1), nextCursor: 'c1', hasMore: true)
      ..putPage(
        cursor: 'c1',
        items: [
          profileEntry(postId: 'older', timelineAt: '2026-10-01T12:00:00Z'),
        ],
      );
    final semantics = tester.ensureSemantics();
    try {
      await _pumpProfile(tester, gateway: gateway);
      final Finder button = find.byKey(SpaceProfilePostsModule.loadMoreKey);
      expect(tester.getSemantics(button).label, '加载更早的说说');

      gateway.holdTimeline = true;
      await tester.tap(button);
      await tester.pump();
      expect(tester.getSemantics(button).label, '正在加载更早的说说');
      expect(tester.widget<TextButton>(button).onPressed, isNull);
      gateway.timelineGates.single.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('space-post-older')), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('short phone timeline keeps its last action reachable', (
    WidgetTester tester,
  ) async {
    final List<SpaceProfileEntry> entries = _shortHistory(3);
    final FakeSpaceGateway space = FakeSpaceGateway()
      ..posts['post-2'] = entries.last.post;
    final FakeSpaceProfileGateway gateway = FakeSpaceProfileGateway()
      ..putPage(items: entries);
    await pumpProfilePage(
      tester,
      profile: gateway,
      space: space,
      size: const Size(390, 844),
    );

    final Finder cover = find.byKey(ProfileSeaCover.coverKey);
    final Finder list = find.byKey(SpaceProfilePostsModule.listKey);
    final Finder visitors = find.byKey(const Key('space-post-visitors-post-2'));
    final ScrollPosition position = tester
        .widget<ListView>(list)
        .controller!
        .position;
    expect(position.maxScrollExtent, greaterThan(16));
    for (int attempt = 0; attempt < 2; attempt++) {
      await tester.drag(list, const Offset(0, -420));
      await tester.pumpAndSettle();
      expect(visitors.hitTestable(), findsOneWidget);
      expect(position.extentAfter, lessThan(1));
      expect(tester.getSize(cover).height, 54);
    }

    final Offset lastActionCenter = tester.getCenter(visitors);
    final double lastScrollOffset = position.pixels;
    await tester.tap(visitors);
    await tester.pumpAndSettle();
    expect(space.getPostCalls.single.postId, 'post-2');
    await tester.tap(find.byKey(SpaceDetailView.closeKey));
    await tester.pumpAndSettle();
    expect(visitors.hitTestable(), findsOneWidget);
    expect(tester.getCenter(visitors), lastActionCenter);
    expect(position.pixels, lastScrollOffset);

    expect(position.pixels, position.minScrollExtent);
    await tester.drag(list, const Offset(0, 56));
    await tester.pumpAndSettle();
    expect(tester.getSize(cover).height, 164);
    expect(tester.takeException(), isNull);
  });

  for (final int count in <int>[3, 4, 5]) {
    for (final double step in <double>[60, 600]) {
      testWidgets(
        'desktop wheel restores identity with $count posts at $step px',
        (WidgetTester tester) async {
          final FakeSpaceProfileGateway gateway = FakeSpaceProfileGateway()
            ..putPage(items: _shortHistory(count));
          await _pumpProfile(
            tester,
            gateway: gateway,
            size: const Size(1440, 900),
          );
          final Finder list = find.byKey(SpaceProfilePostsModule.listKey);
          final Finder cover = find.byKey(ProfileSeaCover.coverKey);
          final Finder signature = find.text(gateway.identityResult.signature!);
          final ScrollPosition position = tester
              .widget<ListView>(list)
              .controller!
              .position;

          Future<void> wheel(Offset delta) async {
            await tester.sendEventToBinding(
              PointerScrollEvent(
                kind: PointerDeviceKind.mouse,
                position: tester.getCenter(list),
                scrollDelta: delta,
              ),
            );
            await tester.pumpAndSettle();
          }

          expect(tester.getSize(cover).height, 212);
          await wheel(Offset(0, step));
          expect(tester.getSize(cover).height, 54);
          expect(signature, findsNothing);
          if (count == 3) {
            expect(position.maxScrollExtent, position.minScrollExtent);
            await wheel(Offset(0, step));
            await wheel(Offset(-step, 0));
            expect(tester.getSize(cover).height, 54);
          } else {
            expect(
              position.maxScrollExtent,
              greaterThan(position.minScrollExtent),
            );
          }
          await wheel(Offset(0, -step));
          if (count == 3) {
            expect(tester.getSize(cover).height, 212);
          }
          await wheel(Offset(0, -step));
          expect(position.pixels, position.minScrollExtent);
          expect(tester.getSize(cover).height, 212);
          expect(signature, findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  for (final Size viewport in const <Size>[
    Size(320, 720),
    Size(390, 844),
    Size(1024, 768),
    Size(1440, 900),
  ]) {
    testWidgets(
      'long identity fits ${viewport.width.toInt()} px at 200 percent text size',
      (WidgetTester tester) async {
        const String longName = '阿坡的海边手记这是一个很长而且需要折行的个人昵称';
        const String signature = '在海边写代码，偶尔拍照，记下沿岸每一段灯火和潮声。';
        final FakeSpaceProfileGateway gateway = FakeSpaceProfileGateway(
          identity: const SpaceProfileIdentity(
            account: '10000002',
            username: longName,
            signature: signature,
          ),
        );
        gateway.monthList.add(_nov);
        gateway.putPage(items: _scrollingHistory());
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await _pumpProfile(
          tester,
          gateway: gateway,
          size: viewport,
          features: viewport.width == 1024
              ? const <DisplayFeature>[
                  DisplayFeature(
                    bounds: Rect.fromLTWH(512, 0, 1, 768),
                    type: DisplayFeatureType.fold,
                    state: DisplayFeatureState.postureFlat,
                  ),
                ]
              : const <DisplayFeature>[],
        );
        final Finder identity = find.byKey(SpaceProfilePage.identityKey);
        final Finder follow = find.byKey(SpaceProfilePage.followKey);
        final Finder date = find.byKey(
          viewport.width < 840
              ? SpaceProfilePage.dateButtonKey
              : SpaceMonthDirectory.monthKey(2026, 11),
        );
        final Finder list = find.byKey(SpaceProfilePostsModule.listKey);
        final Text nickname = tester.widget<Text>(identity);
        expect(nickname.data, longName);
        expect(nickname.maxLines, 2);
        expect(nickname.overflow, TextOverflow.ellipsis);
        expect(
          tester.getRect(follow).overlaps(tester.getRect(identity)),
          isFalse,
        );
        if (viewport.width <= 390) {
          expect(
            tester.getRect(follow).top,
            greaterThan(tester.getRect(identity).bottom),
          );
        }
        expect(follow.hitTestable(), findsOneWidget);
        expect(date.hitTestable(), findsOneWidget);
        expect(tester.getRect(list).height, greaterThan(200));
        expect(tester.takeException(), isNull);
        await tester.drag(list, const Offset(0, -300));
        await tester.pumpAndSettle();
        expect(tester.widget<Text>(identity).maxLines, 1);
        expect(follow.hitTestable(), findsOneWidget);
        expect(date.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a repost row is displayed and archived by the repost time', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = FakeSpaceProfileGateway();
    // Reposted in November; the original was published in August.
    final SpaceProfileEntry entry = profileEntry(
      postId: 'post-repost',
      timelineAt: '2026-11-10T12:00:00Z',
      postCreatedAt: '2026-08-10T12:00:00Z',
      text: '转发了八月的一条原文',
    );
    gateway.putPage(items: <SpaceProfileEntry>[entry]);
    await _pumpProfile(tester, gateway: gateway);

    expect(
      find.text(spaceRelativeTime(entry.timelineAt)),
      findsOneWidget,
      reason:
          'the card must show the timeline time, not the original post time',
    );
    expect(find.text(spaceRelativeTime(entry.post.createdAt)), findsNothing);
    expect(_dateLabel(tester), '2026 年 11 月');
  });

  testWidgets('narrow layout opens a month drawer, jumps and closes', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
    await _pumpProfile(tester, gateway: gateway);

    expect(find.byKey(SpaceProfilePage.sideDirectoryKey), findsNothing);
    expect(_dateLabel(tester), '2026 年 11 月');

    await tester.tap(find.byKey(SpaceProfilePage.dateButtonKey));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('space-profile-directory')), findsOneWidget);
    expect(find.text('2026 年'), findsOneWidget);
    expect(find.text('2025 年'), findsOneWidget);
    // The empty August 2026 month is absent because the server did not list it.
    expect(find.byKey(SpaceMonthDirectory.monthKey(2026, 8)), findsNothing);

    await tester.tap(find.byKey(SpaceMonthDirectory.monthKey(2026, 10)));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('space-profile-directory')), findsNothing);
    expect(gateway.calls.last.month, _oct);
    expect(find.byKey(const Key('space-post-post-oct-1')), findsOneWidget);
    expect(_dateLabel(tester), '2026 年 10 月');
    expect(tester.takeException(), isNull);
  });

  testWidgets('profile directory uses the reduced-motion sheet on reopen', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
    await _pumpProfile(tester, gateway: gateway);
    final Finder date = find.byKey(SpaceProfilePage.dateButtonKey);
    final Finder sheetPage = find.byKey(const Key('space-profile-directory'));

    await tester.tap(date);
    await tester.pump();
    await tester.pump(AppMotion.sheetEnter ~/ 4);
    final double enteringY = tester.getTopLeft(sheetPage).dy;
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(sheetPage).dy, lessThan(enteringY));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(gateway.calls.single.month, isNull);

    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    await tester.tap(date);
    await tester.pump();
    expect(
      find.byKey(SpaceMonthDirectory.monthKey(2026, 10)).hitTestable(),
      findsOneWidget,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(sheetPage, findsNothing);
    expect(date.hitTestable(), findsOneWidget);
    expect(gateway.calls.single.month, isNull);
  });

  testWidgets('drawer "回到最新" reloads the newest page', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
    await _pumpProfile(tester, gateway: gateway);

    await tester.tap(find.byKey(SpaceProfilePage.dateButtonKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(SpaceMonthDirectory.monthKey(2026, 9)));
    await tester.pumpAndSettle();
    expect(gateway.calls.last.month, _sep);

    await tester.tap(find.byKey(SpaceProfilePage.dateButtonKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(SpaceMonthDirectory.latestKey));
    await tester.pumpAndSettle();

    expect(gateway.calls.last.month, isNull);
    expect(_dateLabel(tester), '2026 年 11 月');
    expect(find.byKey(const Key('space-post-post-nov-1')), findsOneWidget);
  });

  testWidgets('wide layout puts the directory beside the list', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
    await _pumpProfile(tester, gateway: gateway, size: const Size(1440, 900));

    expect(find.byKey(SpaceProfilePage.sideDirectoryKey), findsOneWidget);
    expect(find.byKey(SpaceProfilePage.dateButtonKey), findsNothing);
    final Offset directory = tester.getTopLeft(
      find.byKey(SpaceProfilePage.sideDirectoryKey),
    );
    expect(directory.dx, greaterThan(1000));
    expect(directory.dx, lessThan(1200));
    expect(tester.getSize(find.byKey(ProfileSeaCover.coverKey)).height, 212);
    expect(find.byKey(const Key('space-post-post-nov-1')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('flat fold puts the directory in the second pane', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
    await _pumpProfile(
      tester,
      gateway: gateway,
      size: const Size(1024, 768),
      features: <DisplayFeature>[
        DisplayFeature(
          bounds: const Rect.fromLTWH(512, 0, 1, 768),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureFlat,
        ),
      ],
    );

    expect(find.byKey(SpaceProfilePage.sideDirectoryKey), findsOneWidget);
    final Offset directory = tester.getTopLeft(
      find.byKey(SpaceProfilePage.sideDirectoryKey),
    );
    expect(directory.dx, greaterThan(512));
    expect(tester.getSize(find.byKey(ProfileSeaCover.coverKey)).height, 204);
    expect(
      tester.getRect(find.byKey(SpaceProfilePage.followKey)).right,
      lessThan(512),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the visible month follows scrolling', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = FakeSpaceProfileGateway();
    gateway.putPage(items: _scrollingHistory());
    await _pumpProfile(tester, gateway: gateway);
    expect(_dateLabel(tester), '2026 年 11 月');

    await tester.drag(
      find.byKey(SpaceProfilePostsModule.listKey),
      const Offset(0, -2600),
    );
    await tester.pumpAndSettle();

    expect(_dateLabel(tester), isNot('2026 年 11 月'));
    expect(<String>['2026 年 10 月', '2026 年 9 月'], contains(_dateLabel(tester)));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed first page offers a retry that really reloads', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
    gateway.timelineFailure = const AuthFailure(
      status: 503,
      code: 'upstream_unavailable',
      message: 'offline',
    );
    await _pumpProfile(tester, gateway: gateway);

    expect(find.byKey(SpaceProfilePostsModule.retryKey), findsOneWidget);
    expect(find.byKey(SpaceProfilePostsModule.listKey), findsNothing);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.byKey(SpaceProfilePostsModule.listKey), findsOneWidget);
    expect(find.byKey(const Key('space-post-post-nov-1')), findsOneWidget);
  });

  testWidgets('a month with no visible entries shows its own empty state', (
    WidgetTester tester,
  ) async {
    final FakeSpaceProfileGateway gateway = _gatewayWithHistory();
    gateway.putPage(month: _sep, items: <SpaceProfileEntry>[]);
    await _pumpProfile(tester, gateway: gateway);

    await tester.tap(find.byKey(SpaceProfilePage.dateButtonKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(SpaceMonthDirectory.monthKey(2026, 9)));
    await tester.pumpAndSettle();

    expect(find.byKey(SpaceProfilePostsModule.emptyKey), findsOneWidget);
    expect(find.text('这个月份没有可见内容，换个日期看看。'), findsOneWidget);
  });
}

FakeSpaceProfileGateway _gatewayWithHistory() {
  final FakeSpaceProfileGateway gateway = FakeSpaceProfileGateway();
  gateway.monthList.addAll(<SpaceProfileMonth>[
    _nov,
    _oct,
    _sep,
    const SpaceProfileMonth(year: 2025, month: 12),
  ]);
  gateway.putPage(
    items: <SpaceProfileEntry>[
      profileEntry(postId: 'post-nov-1', timelineAt: '2026-11-10T12:00:00Z'),
    ],
  );
  gateway.putPage(
    month: _oct,
    items: <SpaceProfileEntry>[
      profileEntry(postId: 'post-oct-1', timelineAt: '2026-10-10T12:00:00Z'),
    ],
  );
  gateway.putPage(
    month: _sep,
    items: <SpaceProfileEntry>[
      profileEntry(postId: 'post-sep-1', timelineAt: '2026-09-10T12:00:00Z'),
    ],
  );
  return gateway;
}

List<SpaceProfileEntry> _shortHistory(int count) =>
    List<SpaceProfileEntry>.generate(
      count,
      (int index) => profileEntry(
        postId: 'post-$index',
        text: index == 2 ? '第一行\n第二行\n第三行\n第四行' : '这是一条说说。',
        timelineAt: '2026-11-01T12:00:00Z',
      ),
    );

List<SpaceProfileEntry> _scrollingHistory() {
  final List<SpaceProfileEntry> entries = <SpaceProfileEntry>[];
  for (int i = 0; i < 12; i++) {
    entries.add(
      profileEntry(
        postId: 'post-nov-$i',
        timelineAt: '2026-11-${(15 - i).toString().padLeft(2, '0')}T12:00:00Z',
      ),
    );
  }
  for (int i = 0; i < 12; i++) {
    entries.add(
      profileEntry(
        postId: 'post-oct-$i',
        timelineAt: '2026-10-${(15 - i).toString().padLeft(2, '0')}T12:00:00Z',
      ),
    );
  }
  for (int i = 0; i < 12; i++) {
    entries.add(
      profileEntry(
        postId: 'post-sep-$i',
        timelineAt: '2026-09-${(15 - i).toString().padLeft(2, '0')}T12:00:00Z',
      ),
    );
  }
  return entries;
}

Future<void> _pumpProfile(
  WidgetTester tester, {
  required FakeSpaceProfileGateway gateway,
  Size size = const Size(390, 844),
  List<DisplayFeature> features = const <DisplayFeature>[],
  int displayOffsetMinutes = 0,
}) async {
  await pumpProfilePage(
    tester,
    profile: gateway,
    size: size,
    features: features,
    displayOffsetMinutes: displayOffsetMinutes,
  );
}

String _dateLabel(WidgetTester tester) {
  final Finder button = find.byKey(SpaceProfilePage.dateButtonKey);
  if (button.evaluate().isEmpty) {
    return '';
  }
  final Finder label = find.descendant(of: button, matching: find.byType(Text));
  return tester.widget<Text>(label.first).data ?? '';
}
