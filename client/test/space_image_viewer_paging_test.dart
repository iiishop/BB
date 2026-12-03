import 'dart:async';
import 'dart:ui' as ui;

import 'package:bb_client/app.dart';
import 'package:bb_client/models/space_models.dart';
import 'package:bb_client/services/space_download_log.dart';
import 'package:bb_client/ui/space/space_image_viewer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_space_gateway.dart';
import 'support/space_fixtures.dart';

/// Three images, all loadable, so paging is possible in both directions.
Future<SpaceImageViewer> buildViewer({
  required TargetPlatform platform,
  int initialIndex = 1,
}) async {
  final FakeSpaceGateway gateway = FakeSpaceGateway();
  final List<SpaceImage> images = <SpaceImage>[];
  for (final String id in <String>['img-1', 'img-2', 'img-3']) {
    gateway.imageBytes[id] = spaceTinyPng;
    images.add(spaceImage(imageId: id));
  }
  return SpaceImageViewer(
    images: images,
    initialIndex: initialIndex,
    loader: SpaceImageLoader(gateway),
  );
}

Future<GlobalKey> _pumpViewerRoute(WidgetTester tester) async {
  final loader = SpaceImageLoader(
    FakeSpaceGateway()..imageBytes['img-1'] = spaceTinyPng,
  );
  addTearDown(loader.dispose);
  final boundary = GlobalKey();
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.white,
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => openSpaceImageViewer(
                context,
                images: [spaceImage()],
                initialIndex: 0,
                loader: loader,
                downloadLog: SpaceDownloadLog(scopeKey: 'route-test'),
              ),
              child: const Text('打开图片'),
            ),
          ),
        ),
      ),
    ),
  );
  return boundary;
}

Future<int> _backgroundRed(WidgetTester tester, GlobalKey boundary) async {
  return (await tester.runAsync(() async {
    final box =
        boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final image = await box.toImage();
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      return bytes!.getUint8(4 * (40 * image.width + 30));
    } finally {
      image.dispose();
    }
  }))!;
}

void _enableReducedMotion(WidgetTester tester) {
  tester.platformDispatcher.accessibilityFeaturesTestValue =
      const FakeAccessibilityFeatures(disableAnimations: true);
  addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
}

void main() {
  final Finder openRoute = find.text('打开图片');
  final Finder closeRoute = find.byKey(SpaceImageViewer.closeKey);

  for (final int percent in <int>[25, 50, 75]) {
    testWidgets(
      'reducing motion at $percent% of close restores the reading surface',
      (WidgetTester tester) async {
        final boundary = await _pumpViewerRoute(tester);
        final int reading = await _backgroundRed(tester, boundary);
        await tester.tap(openRoute);
        await tester.pumpAndSettle();
        final int viewer = await _backgroundRed(tester, boundary);

        await tester.tap(closeRoute);
        await tester.pump();
        await tester.pump(AppMotion.sharedMediaExit * percent ~/ 100);
        final int midway = await _backgroundRed(tester, boundary);
        expect(midway, allOf(greaterThan(viewer), lessThan(reading)));

        _enableReducedMotion(tester);
        await tester.pump();
        expect(
          await _backgroundRed(tester, boundary),
          greaterThanOrEqualTo(midway),
          reason: 'A closing viewer must never cover the revealed reading surface again.',
        );
        await tester.pump(const Duration(milliseconds: 16));
        expect(closeRoute, findsNothing);
        expect(openRoute.hitTestable(), findsOneWidget);
        await tester.pumpAndSettle();
        expect(await _backgroundRed(tester, boundary), reading);
      },
    );
  }

  testWidgets('normal Space viewer fades in and out', (
    WidgetTester tester,
  ) async {
    final boundary = await _pumpViewerRoute(tester);
    final int reading = await _backgroundRed(tester, boundary);
    await tester.tap(openRoute);
    await tester.pump();
    await tester.pump(AppMotion.sharedMedia ~/ 2);
    final int opening = await _backgroundRed(tester, boundary);
    await tester.pumpAndSettle();
    final int viewer = await _backgroundRed(tester, boundary);
    expect(opening, allOf(greaterThan(viewer), lessThan(reading)));

    await tester.tap(closeRoute);
    await tester.pump();
    await tester.pump(AppMotion.sharedMediaExit ~/ 2);
    final int closing = await _backgroundRed(tester, boundary);
    expect(closing, allOf(greaterThan(viewer), lessThan(reading)));
    await tester.pumpAndSettle();
    expect(await _backgroundRed(tester, boundary), reading);
    expect(openRoute.hitTestable(), findsOneWidget);
  });

  testWidgets('Space viewer opens and closes immediately with reduced motion', (
    WidgetTester tester,
  ) async {
    _enableReducedMotion(tester);
    final boundary = await _pumpViewerRoute(tester);
    final int reading = await _backgroundRed(tester, boundary);
    await tester.tap(openRoute);
    await tester.pump();
    expect(await _backgroundRed(tester, boundary), 0);
    expect(closeRoute.hitTestable(), findsOneWidget);
    await tester.tap(closeRoute);
    await tester.pump();
    expect(await _backgroundRed(tester, boundary), reading);
    expect(openRoute.hitTestable(), findsOneWidget);
  });

  testWidgets('reducing motion during open settles the current viewer', (
    WidgetTester tester,
  ) async {
    final boundary = await _pumpViewerRoute(tester);
    await tester.tap(openRoute);
    await tester.pump();
    await tester.pump(AppMotion.sharedMedia ~/ 2);
    expect(await _backgroundRed(tester, boundary), greaterThan(0));

    _enableReducedMotion(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(await _backgroundRed(tester, boundary), 0);
    await tester.tap(closeRoute);
    await tester.pump();
    expect(closeRoute, findsNothing);
    expect(openRoute.hitTestable(), findsOneWidget);
  });

  testWidgets('desktop shows paging arrows and they page the viewer', (
    WidgetTester tester,
  ) async {
    final SpaceImageViewer viewer = await buildViewer(
      platform: TargetPlatform.windows,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.windows),
        home: viewer,
      ),
    );
    await tester.pumpAndSettle();

    // Starts on the middle image, so both arrows are available.
    expect(find.text('2 / 3'), findsOneWidget);
    expect(find.byKey(SpaceImageViewer.previousKey), findsOneWidget);
    expect(find.byKey(SpaceImageViewer.nextKey), findsOneWidget);

    await tester.tap(find.byKey(SpaceImageViewer.nextKey));
    await tester.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);

    // The last image has no further page, so the forward arrow is gone.
    expect(find.byKey(SpaceImageViewer.nextKey), findsNothing);
    expect(find.byKey(SpaceImageViewer.previousKey), findsOneWidget);

    await tester.tap(find.byKey(SpaceImageViewer.previousKey));
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
  });

  testWidgets('mobile keeps swipe only, no arrows', (
    WidgetTester tester,
  ) async {
    final SpaceImageViewer viewer = await buildViewer(
      platform: TargetPlatform.android,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: viewer,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('2 / 3'), findsOneWidget);
    expect(find.byKey(SpaceImageViewer.previousKey), findsNothing);
    expect(find.byKey(SpaceImageViewer.nextKey), findsNothing);
  });

  testWidgets('arrow keys page the viewer', (WidgetTester tester) async {
    final SpaceImageViewer viewer = await buildViewer(
      platform: TargetPlatform.linux,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.linux),
        home: viewer,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('2 / 3'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
  });

  testWidgets('consecutive keys page Space photos without waiting for motion', (
    WidgetTester tester,
  ) async {
    final SpaceImageViewer viewer = await buildViewer(
      platform: TargetPlatform.linux,
      initialIndex: 0,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.linux),
        home: viewer,
      ),
    );
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(find.text('3 / 3'), findsOneWidget);

    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    await tester.tap(find.byKey(SpaceImageViewer.previousKey));
    await tester.pump();
    expect(find.text('2 / 3'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(find.text('1 / 3'), findsOneWidget);
  });

  testWidgets('a pending original keeps its thumbnail until invalidated', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway()
      ..imageBytes['img-1'] = spaceTinyPng;
    final SpaceImageLoader loader = SpaceImageLoader(gateway);
    addTearDown(loader.dispose);
    await loader.load('img-1');
    final Completer<void> original = Completer<void>();
    gateway.imageGate = original;

    await tester.pumpWidget(
      MaterialApp(
        home: SpaceImageViewer(
          images: <SpaceImage>[spaceImage()],
          initialIndex: 0,
          loader: loader,
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(gateway.imageVariants, <String>['thumb:img-1', 'original:img-1']);

    loader.invalidateImage('img-1');
    original.complete();
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(find.text('原图加载失败'), findsOneWidget);
  });

  testWidgets('saving a picture twice asks before the second copy', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    gateway.imageBytes['img-1'] = spaceTinyPng;
    final List<String> saved = <String>[];
    final SpaceDownloadLog log = SpaceDownloadLog(scopeKey: 'test-scope');

    await tester.pumpWidget(
      MaterialApp(
        home: SpaceImageViewer(
          images: <SpaceImage>[spaceImage(imageId: 'img-1')],
          initialIndex: 0,
          loader: SpaceImageLoader(gateway),
          downloadLog: log,
          saver: (SpaceImage image, Uint8List bytes) async {
            saved.add(image.imageId);
            return '/tmp/${image.imageId}.png';
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // First save goes through without a prompt.
    await tester.tap(find.byKey(SpaceImageViewer.saveKey));
    await tester.pumpAndSettle();
    expect(saved.length, 1);
    expect(log.find('img-1'), isNotNull);

    // Second save asks; cancelling leaves the count untouched.
    await tester.tap(find.byKey(SpaceImageViewer.saveKey));
    await tester.pumpAndSettle();
    expect(find.text('这张图保存过'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(saved.length, 1);

    // Confirming saves anyway.
    await tester.tap(find.byKey(SpaceImageViewer.saveKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仍然保存'));
    await tester.pumpAndSettle();
    expect(saved.length, 2);
  });

  testWidgets('a large image asks for the thumbnail first, then the original', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    gateway.imageBytes['img-big'] = spaceTinyPng;
    await tester.pumpWidget(
      MaterialApp(
        home: SpaceImageViewer(
          images: <SpaceImage>[
            spaceImage(imageId: 'img-big', byteSize: 3 * 1024 * 1024),
          ],
          initialIndex: 0,
          loader: SpaceImageLoader(gateway),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // The bounded derivative arrives first and the original stays opt-in, the
    // same rule chat media follows.
    expect(gateway.imageVariants, <String>['thumb:img-big']);
    expect(find.text('原图 3.0 MB'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);

    await tester.tap(find.byKey(SpaceImageViewer.keys.original));
    await tester.pumpAndSettle();

    expect(gateway.imageVariants, <String>[
      'thumb:img-big',
      'original:img-big',
    ]);
    expect(find.text('原图 3.0 MB'), findsNothing);
  });

  testWidgets('a small image never offers the original action', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = FakeSpaceGateway();
    gateway.imageBytes['img-1'] = spaceTinyPng;
    await tester.pumpWidget(
      MaterialApp(
        home: SpaceImageViewer(
          images: <SpaceImage>[spaceImage(imageId: 'img-1')],
          initialIndex: 0,
          loader: SpaceImageLoader(gateway),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(gateway.imageVariants, <String>['original:img-1']);
    expect(find.byKey(SpaceImageViewer.keys.original), findsNothing);
  });
}
