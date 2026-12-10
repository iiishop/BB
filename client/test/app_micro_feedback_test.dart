import 'dart:async';

import 'package:bb_client/app.dart';
import 'package:bb_client/ui/home_navigation.dart';
import 'package:bb_client/ui/widgets/app_copy_button.dart';
import 'package:bb_client/ui/widgets/app_overlays.dart';
import 'package:bb_client/ui/widgets/app_rolling_counter.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _shell(Widget child, {bool reduced = false}) => MaterialApp(
  theme: buildAppTheme(),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
    child: child!,
  ),
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('ten copies renew the 1.5 second deadline without flashing', (
    tester,
  ) async {
    final writes = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (message) async {
        if (message.method == 'Clipboard.setData') {
          writes.add((message.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      _shell(const AppCopyButton(text: 'dart --version', tooltip: '复制本块')),
    );
    final button = find.byType(IconButton);
    final copy = find.byIcon(Icons.copy_rounded);
    final check = find.byIcon(Icons.check_rounded);
    await tester.tap(button);
    await tester.pump();
    await tester.pump(AppMotion.micro ~/ 2);
    expect(copy, findsOneWidget);
    expect(check, findsOneWidget);
    await tester.pump(AppMotion.micro ~/ 2);
    for (int tap = 1; tap < 10; tap++) {
      await tester.pump(const Duration(milliseconds: 170));
      await tester.tap(button);
      await tester.pump();
      expect(check, findsOneWidget);
      expect(copy, findsNothing);
    }
    expect(writes, List.filled(10, 'dart --version'));

    await tester.pump(const Duration(milliseconds: 1499));
    expect(copy, findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(AppMotion.micro ~/ 2);
    expect(copy, findsOneWidget);
    expect(check, findsOneWidget);
    final opacity = tester
        .widget<Opacity>(
          find.ancestor(of: check, matching: find.byType(Opacity)).first,
        )
        .opacity;
    await tester.tap(button);
    await tester.pump();
    expect(
      tester
          .widget<Opacity>(
            find.ancestor(of: check, matching: find.byType(Opacity)).first,
          )
          .opacity,
      closeTo(opacity, 0.001),
    );
    await tester.pump(AppMotion.micro);
    expect(copy, findsNothing);
    expect(check, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'repeat copy expires from the last tap even with a delayed clipboard acknowledgment',
    (tester) async {
      final ack = Completer<void>();
      int writes = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData' && ++writes == 2) {
            await ack.future;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        _shell(const AppCopyButton(text: 'a', tooltip: '复制'), reduced: true),
      );
      final button = find.byType(IconButton);
      await tester.tap(button);
      await tester.pump();
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(button);
      await tester.pump(const Duration(milliseconds: 400));
      ack.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1099));
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      expect(
        find.byIcon(Icons.copy_rounded),
        findsOneWidget,
        reason: 'last tap + 1500 ms',
      );
    },
  );

  testWidgets(
    'late, failed and stale clipboard writes do not set confirmation',
    (tester) async {
      final first = Completer<void>();
      final stale = Completer<void>();
      final disposed = Completer<void>();
      final pending = [
        () => first.future,
        () => Future<void>.error(PlatformException(code: 'rejected')),
        () => stale.future,
        () => disposed.future,
      ];
      var writes = 0;
      var successes = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') await pending[writes++]();
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      Widget view(String text) => _shell(
        AppCopyButton(text: text, tooltip: '复制', onCopied: () => successes++),
        reduced: true,
      );
      final button = find.byType(IconButton);
      final check = find.byIcon(Icons.check_rounded);
      await tester.pumpWidget(view('a'));
      await tester.tap(button);
      await tester.pump(const Duration(milliseconds: 1500));
      first.complete();
      await tester.pump();
      expect(check, findsNothing);
      expect(successes, 1, reason: 'a slow success still writes the clipboard');

      await tester.tap(button);
      await tester.pump();
      expect(check, findsNothing);
      expect(successes, 1);

      await tester.tap(button);
      await tester.pumpWidget(view('b'));
      stale.complete();
      await tester.pump();
      expect(check, findsNothing);
      expect(successes, 1);

      await tester.tap(button);
      await tester.pumpWidget(const SizedBox.shrink());
      disposed.complete();
      await tester.pump();
      expect(successes, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('copy confirmation changes immediately with reduced motion', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      _shell(const AppCopyButton(text: 'test', tooltip: '复制本块'), reduced: true),
    );
    await tester.tap(find.byType(IconButton));
    await tester.pump();
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    expect(find.byIcon(Icons.copy_rounded), findsNothing);
    await tester.pump(const Duration(milliseconds: 1500));
    expect(find.byIcon(Icons.copy_rounded), findsOneWidget);
  });

  testWidgets(
    'rolling counter preserves unchanged digits and reverses at 50%',
    (tester) async {
      const counter = ValueKey('counter');
      Widget view(int value, {bool reduced = false}) => _shell(
        AppRollingCounter(key: counter, value: value, reserve: '000'),
        reduced: reduced,
      );
      FractionalTranslation glyph(String digit) =>
          tester.widget<FractionalTranslation>(
            find
                .ancestor(
                  of: find.text(digit),
                  matching: find.byType(FractionalTranslation),
                )
                .first,
          );

      await tester.pumpWidget(view(123));
      final initial = tester.getSize(find.byKey(counter));
      await tester.pumpWidget(view(124));
      await tester.pump(AppMotion.state ~/ 2);
      expect(glyph('1').translation.dy, 0);
      expect(glyph('2').translation.dy, 0);
      expect(glyph('3').translation.dy, lessThan(0));
      expect(glyph('4').translation.dy, greaterThan(0));
      final outgoing = glyph('3').translation;
      final incoming = glyph('4').translation;
      await tester.pumpWidget(view(123));
      expect(glyph('3').translation, outgoing);
      expect(glyph('4').translation, incoming);
      await tester.pump(const Duration(milliseconds: 40));
      expect(glyph('3').translation.dy, greaterThan(outgoing.dy));
      expect(glyph('4').translation.dy, greaterThan(incoming.dy));
      expect(tester.getSize(find.byKey(counter)), initial);
      await tester.pumpWidget(view(129, reduced: true));
      expect(find.text('129'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(counter),
          matching: find.byType(FractionalTranslation),
        ),
        findsNothing,
      );
      expect(tester.getSize(find.byKey(counter)), initial);
    },
  );

  testWidgets('capped badge reserves the suffix and adjacent layout', (
    tester,
  ) async {
    String label(int count) => count > 99 ? '99+' : '$count';
    Widget view(int count) =>
        _shell(AppRollingCounter(value: count, format: label, reserve: '00+'));
    await tester.pumpWidget(view(9));
    final bounds = tester.getRect(find.byType(AppRollingCounter));
    await tester.pumpWidget(view(99));
    await tester.pump(AppMotion.state ~/ 2);
    expect(tester.getRect(find.byType(AppRollingCounter)), bounds);
    await tester.pump(AppMotion.state ~/ 2);
    await tester.pumpWidget(view(100));
    await tester.pump(AppMotion.state);
    expect(find.text('99+'), findsOneWidget);
    expect(tester.getRect(find.byType(AppRollingCounter)), bounds);
  });

  testWidgets('zero pending notices keeps the label in place without a badge', (
    tester,
  ) async {
    Widget nav(int count) => MaterialApp(
      home: Scaffold(
        bottomNavigationBar: HomeBottomNavBar(
          items: HomeNavItem.primary(count),
          selectedIndex: 0,
          onSelected: (_) {},
        ),
      ),
    );
    final badge = find.byKey(HomeBottomNavBar.pendingBadgeKey);
    final label = find.text('通知');
    await tester.pumpWidget(nav(0));
    final bounds = tester.getRect(label);
    expect(badge, findsNothing);
    await tester.pumpWidget(nav(12));
    await tester.pump(AppMotion.state ~/ 2);
    expect(badge, findsOneWidget);
    expect(tester.getRect(label), bounds);
    await tester.pumpWidget(nav(0));
    expect(badge, findsNothing);
    expect(tester.getRect(label), bounds);
  });

  testWidgets('toast stack caps at three, follows drag and supports Esc', (
    tester,
  ) async {
    await tester.pumpWidget(
      _shell(
        Builder(
          builder: (context) => TextButton(
            onPressed: () {
              for (int i = 1; i <= 4; i++) {
                showAppToast(context, '提示 $i');
              }
            },
            child: const Text('显示'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('显示'));
    await tester.pump();
    await tester.pump(AppMotion.micro);
    expect(find.text('提示 1'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(3));
    expect(find.byType(BackdropFilter), findsNothing);

    final latest = find.text('提示 4');
    final origin = tester.getCenter(latest);
    final swipe = await tester.startGesture(origin);
    await swipe.moveBy(const Offset(25, 0));
    await swipe.moveBy(const Offset(70, 0));
    await tester.pump();
    expect(tester.getCenter(latest).dx, greaterThan(origin.dx + 55));
    await swipe.cancel();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.getCenter(latest).dx, closeTo(origin.dx, 0.5));

    // A short upward flick dismisses by speed, even below the distance gate.
    final flick = await tester.startGesture(tester.getCenter(latest));
    for (int step = 1; step <= 5; step++) {
      await flick.moveBy(
        const Offset(0, -12),
        timeStamp: Duration(milliseconds: 4 * step),
      );
    }
    await flick.up(timeStamp: const Duration(milliseconds: 22));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump();
    expect(latest, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(AppMotion.pressOut + const Duration(milliseconds: 16));
    await tester.pump();
    expect(find.text('提示 3'), findsNothing);
    await tester.tap(find.byTooltip('关闭提示'));
    await tester.pump();
    await tester.pump(AppMotion.pressOut + const Duration(milliseconds: 16));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('toast leaves the existing bottom controls reachable', (
    tester,
  ) async {
    const nav = Key('bottom-bar');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: const SizedBox(key: nav, height: 55),
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAppToast(context, '已复制'),
              child: const Text('显示'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('显示'));
    await tester.pump();
    await tester.pump(AppMotion.micro);
    final progress = find.byType(LinearProgressIndicator);
    expect(
      tester.getBottomLeft(progress).dy,
      lessThan(tester.getTopLeft(find.byKey(nav)).dy),
    );
  });

  testWidgets(
    'toast auto-dismiss uses an 80 ms fade without reduced geometry',
    (tester) async {
      await tester.pumpWidget(
        _shell(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showAppToast(
                context,
                '短提示',
                duration: const Duration(milliseconds: 500),
              ),
              child: const Text('显示'),
            ),
          ),
          reduced: true,
        ),
      );
      final toast = find.text('短提示');
      double opacity() => tester
          .widget<Opacity>(
            find.ancestor(of: toast, matching: find.byType(Opacity)).first,
          )
          .opacity;
      await tester.tap(find.text('显示'));
      await tester.pump();
      final position = tester.getCenter(toast);
      await tester.pump(AppMotion.reducedFade ~/ 2);
      expect(opacity(), closeTo(0.5, 0.01));
      expect(tester.getCenter(toast), position);
      await tester.pump(AppMotion.reducedFade ~/ 2);
      expect(opacity(), 1);
      await tester.pump(const Duration(milliseconds: 220));
      final progress = tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value;
      expect(progress, closeTo(0.4, 0.02));
      await tester.pump(const Duration(milliseconds: 201));
      await tester.pump();
      await tester.pump(AppMotion.reducedFade ~/ 2);
      expect(opacity(), closeTo(0.5, 0.01));
      expect(tester.getCenter(toast), position);
      await tester.pump(
        AppMotion.reducedFade ~/ 2 + const Duration(milliseconds: 1),
      );
      await tester.pump();
      expect(toast, findsNothing);
    },
  );
}
