import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:bb_client/app.dart';
import 'package:bb_client/models/space_models.dart';
import 'package:bb_client/ui/home_navigation.dart';
import 'package:bb_client/ui/space/profile/space_profile_gateway.dart';
import 'package:bb_client/ui/space/profile/space_profile_posts_module.dart';
import 'package:bb_client/ui/space/space_detail_view.dart';
import 'package:bb_client/ui/space/space_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_space_gateway.dart';
import 'support/fake_space_profile_gateway.dart';
import 'support/profile_test_harness.dart';
import 'support/space_fixtures.dart';
import 'support/space_test_harness.dart';

const String _target = 'reading-post-4';
const DisplayFeature _hinge = DisplayFeature(
  bounds: Rect.fromLTWH(504, 0, 16, 768),
  type: DisplayFeatureType.hinge,
  state: DisplayFeatureState.postureFlat,
);

void main() {
  for (final bool profileSource in <bool>[false, true]) {
    final String source = profileSource ? 'profile' : 'feed';
    for (final (Size viewport, String suffix, DisplayFeature? hinge) in [
      (spacePhone, '', null),
      (spaceFold, '', profileSource ? verticalHinge(512, 768) : _hinge),
      (spaceWide, '', null),
      if (profileSource)
        (
          const Size(790, 880),
          ' with a flat fold',
          const DisplayFeature(
            bounds: Rect.fromLTWH(400, 0, 0, 880),
            type: DisplayFeatureType.fold,
            state: DisplayFeatureState.postureFlat,
          ),
        ),
      if (profileSource) (spaceFold, ' with a 16 px hinge', _hinge),
    ]) {
      testWidgets(
        '$source ${viewport.width.toInt()} returns to the same card and offset$suffix',
        (WidgetTester tester) async {
          final FakeSpaceGateway gateway = _readingGateway();
          final List<DisplayFeature> features = <DisplayFeature>[?hinge];
          if (profileSource) {
            final FakeSpaceProfileGateway profile = FakeSpaceProfileGateway()
              ..putPage(
                items: <SpaceProfileEntry>[
                  for (final SpacePost post in gateway.posts.values)
                    SpaceProfileEntry.fromPost(post),
                ],
              );
            await pumpProfilePage(
              tester,
              profile: profile,
              space: gateway,
              size: viewport,
              features: features,
            );
          } else {
            await pumpSpacePage(
              tester,
              gateway: gateway,
              size: viewport,
              features: features,
            );
          }

          final Finder list = find.byKey(
            profileSource
                ? SpaceProfilePostsModule.listKey
                : SpacePage.feedListKey,
          );
          final Finder card = find.byKey(const Key('space-post-$_target'));
          final Finder open = find.byKey(
            const Key('space-post-expand-$_target'),
          );
          final Finder detail = find.byKey(SpaceDetailView.detailKey);
          final Finder article = find.byKey(SpaceDetailView.articleScrollKey);
          final Finder comments = find.byKey(SpaceDetailView.commentsKey);
          final Finder header = find.byKey(SpaceDetailView.commentsHeaderKey);
          final Finder composer = find.byKey(SpaceDetailView.composerKey);
          final Finder close = find.byKey(SpaceDetailView.closeKey);
          double sourceOffset() =>
              tester.widget<ListView>(list).controller!.offset;
          await tester.scrollUntilVisible(
            card,
            250,
            scrollable: _scrollableIn(list),
          );
          await tester.ensureVisible(open);
          await tester.pumpAndSettle();
          final double initialOffset = sourceOffset();
          final Offset initialAnchor = tester.getTopLeft(open);
          expect(initialOffset, greaterThan(0));
          expect(open.hitTestable(), findsOneWidget);

          for (final bool systemBack in <bool>[false, true]) {
            await tester.tap(open);
            await tester.pumpAndSettle();
            expect(detail, findsOneWidget);
            expect(list.hitTestable(), findsNothing);
            expect(gateway.getPostCalls.last.postId, _target);
            expect(close.hitTestable(), findsOneWidget);
            if (viewport == spacePhone) {
              expect(article, findsNothing);
              expect(
                tester.getTopLeft(header).dy,
                greaterThan(
                  tester.getBottomLeft(find.byKey(SpaceDetailView.bodyKey)).dy,
                ),
              );
              expect(tester.getTopLeft(composer).dx, 0);
            } else {
              expect(article, findsOneWidget);
              final Rect articleRect = tester.getRect(article);
              final Rect commentsRect = tester.getRect(comments);
              if (profileSource) {
                final Rect rail = tester.getRect(
                  find.byType(HomeDesktopNavRail),
                );
                final Rect panel = tester.getRect(
                  find.byKey(SpaceDetailView.discussionPaneKey),
                );
                expect(rail.left, 0);
                expect(rail.width, 72);
                if (hinge != null) {
                  expect(articleRect.left, 72);
                  expect(articleRect.width, hinge.bounds.left - 72);
                  expect(panel.left, hinge.bounds.right);
                  expect(panel.width, viewport.width - hinge.bounds.right);
                } else {
                  expect(articleRect.left, 236);
                  expect(articleRect.width, 640);
                  expect(panel.left, 876);
                  expect(panel.width, 400);
                }
                debugPrint(
                  'DEA573 profile geometry size=$viewport rail=$rail '
                  'article=$articleRect discussion=$panel',
                );
              }
              final double headerY = tester.getTopLeft(header).dy;
              expect(articleRect.right, lessThan(commentsRect.left));
              expect(tester.getTopLeft(composer).dx, commentsRect.left);
              if (hinge != null) {
                expect(articleRect.right, hinge.bounds.left);
                expect(
                  commentsRect.left,
                  greaterThanOrEqualTo(hinge.bounds.right),
                );
              }
              final ScrollPosition articlePosition = _position(tester, article);
              final ScrollPosition commentPosition = _position(
                tester,
                comments,
              );
              await tester.drag(article, const Offset(0, -200));
              await tester.pumpAndSettle();
              expect(articlePosition.pixels, greaterThan(0));
              expect(commentPosition.pixels, 0);
              final double readOffset = articlePosition.pixels;
              await tester.drag(comments, const Offset(0, -220));
              await tester.pumpAndSettle();
              expect(commentPosition.pixels, greaterThan(0));
              expect(articlePosition.pixels, readOffset);
              expect(tester.getTopLeft(header).dy, headerY);
              final Finder jump = find.byKey(SpaceDetailView.jumpToCommentsKey);
              await tester.ensureVisible(jump);
              await tester.pumpAndSettle();
              final double articleBeforeJump = articlePosition.pixels;
              await tester.tap(jump.hitTestable());
              await tester.pumpAndSettle();
              expect(commentPosition.pixels, 0);
              expect(articlePosition.pixels, articleBeforeJump);
            }
            if (profileSource && viewport == spaceWide) {
              final Finder follow = find.byKey(SpaceDetailView.followKey);
              await tester.ensureVisible(follow);
              await tester.pumpAndSettle();
              if (!systemBack) {
                await tester.tap(follow.hitTestable());
                await tester.pumpAndSettle();
                expect(gateway.followStates[spacePeerAccount], isTrue);
              }
              expect(
                find.descendant(of: follow, matching: find.text('已关注')),
                findsOneWidget,
              );
            }
            if (systemBack) {
              await tester.binding.handlePopRoute();
            } else {
              await tester.tap(close);
            }
            await tester.pumpAndSettle();
            expect(detail, findsNothing);
            expect(open.hitTestable(), findsOneWidget);
            expect(sourceOffset(), closeTo(initialOffset, 0.5));
            expect(tester.getTopLeft(open), initialAnchor);
            debugPrint(
              'DEA573 source=$source size=$viewport via=${systemBack ? 'system' : 'header'} '
              'post=$_target offset=${initialOffset.toStringAsFixed(1)}'
              '→${sourceOffset().toStringAsFixed(1)}',
            );
          }
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('enabling reduced motion settles a running discussion jump', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = _readingGateway();
    await pumpSpacePage(tester, gateway: gateway);
    final Finder source = find.byKey(SpacePage.feedListKey);
    final Finder open = find.byKey(const Key('space-post-expand-$_target'));
    await tester.scrollUntilVisible(
      open,
      280,
      scrollable: _scrollableIn(source),
    );
    await tester.ensureVisible(open);
    await tester.pumpAndSettle();
    await tester.tap(open.hitTestable());
    await tester.pumpAndSettle();
    final Finder jump = find.byKey(SpaceDetailView.jumpToCommentsKey);
    final Finder header = find.byKey(SpaceDetailView.commentsHeaderKey);
    final Finder reading = find.byKey(SpaceDetailView.commentsKey);
    await tester.ensureVisible(jump);
    await tester.pumpAndSettle();
    await tester.tap(jump.hitTestable());
    await tester.pump();
    await tester.pump(AppMotion.local ~/ 4);
    expect(
      tester.getTopLeft(header).dy,
      greaterThan(tester.getTopLeft(reading).dy),
    );

    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    await tester.pump();
    expect(
      tester.getTopLeft(header).dy,
      closeTo(tester.getTopLeft(reading).dy, 1),
    );
  });

  testWidgets('compact comment jump works with large text and reduced motion', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = _readingGateway();
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await pumpSpacePage(tester, gateway: gateway, size: const Size(375, 800));
    final Finder source = find.byKey(SpacePage.feedListKey);
    final Finder open = find.byKey(const Key('space-post-expand-$_target'));
    await tester.scrollUntilVisible(
      open,
      280,
      scrollable: _scrollableIn(source),
    );
    await tester.ensureVisible(open);
    await tester.pumpAndSettle();
    await tester.tap(open.hitTestable());
    await tester.pumpAndSettle();

    final Finder jump = find.byKey(SpaceDetailView.jumpToCommentsKey);
    final Finder header = find.byKey(SpaceDetailView.commentsHeaderKey);
    final Finder reading = find.byKey(SpaceDetailView.commentsKey);
    await tester.ensureVisible(jump);
    await tester.pumpAndSettle();
    await tester.tap(jump.hitTestable());
    await tester.pump();
    expect(
      tester.getTopLeft(header).dy,
      closeTo(tester.getTopLeft(reading).dy, 1),
    );
    expect(tester.takeException(), isNull);
  });
}

Finder _scrollableIn(Finder surface) =>
    find.descendant(of: surface, matching: find.byType(Scrollable)).first;

ScrollPosition _position(WidgetTester tester, Finder surface) =>
    tester.state<ScrollableState>(_scrollableIn(surface)).position;

FakeSpaceGateway _readingGateway() {
  final FakeSpaceGateway gateway = FakeSpaceGateway();
  final SpaceAuthor author = spaceAuthor(
    account: spacePeerAccount,
    username: '山坡来信',
  );
  final List<SpaceComment> comments = List<SpaceComment>.generate(12, (
    int index,
  ) {
    return spaceComment(
      commentId: 'reading-comment-$index',
      postId: _target,
      author: author,
      text: '回信 $index。读到这里，想起那天路口的风和潮声。',
    );
  });
  final List<SpacePost> posts = List<SpacePost>.generate(12, (int index) {
    final bool target = index == 4;
    return spacePost(
      postId: 'reading-post-$index',
      author: author,
      text: target
          ? List<String>.filled(12, '今天沿着防波堤走了很久，潮声还停在耳边。').join('\n\n')
          : '第 $index 篇散步记录，雨停以后沿着街往回走。',
      images: target ? <SpaceImage>[spaceImage()] : const <SpaceImage>[],
      commentCount: target ? comments.length : 0,
      rootCount: target ? comments.length : 0,
    );
  });
  gateway.posts.addEntries(
    posts.map((SpacePost post) => MapEntry(post.postId, post)),
  );
  gateway.postPages[''] = spacePagePost(posts);
  gateway.commentPages['$_target||'] = spacePageComment(comments);
  return gateway;
}
