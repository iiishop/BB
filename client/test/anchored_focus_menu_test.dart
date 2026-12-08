import 'package:bb_client/config/app_motion.dart';
import 'package:bb_client/ui/widgets/anchored_focus_menu.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _trigger = Key('trigger');
const _object = Key('object');
const _first = Key('first operation');
const _second = Key('second operation');
const _sub = Key('subpanel');
const _outside = Key('outside');
const _underlying = Key('underlying page');

void main() {
  testWidgets('enter reverses in place at 50% and can reopen during exit', (
    tester,
  ) async {
    await _mount(tester);
    final Rect rest = tester.getRect(find.byKey(_object));
    await tester.tap(find.byKey(_trigger));
    await tester.pump();
    expect(_opacity(tester), 0);

    await tester.pump(AppMotion.popoverEnter ~/ 2);
    final double halfway = _opacity(tester);
    expect(halfway, allOf(greaterThan(0), lessThan(1)));
    expect(tester.getTopLeft(find.byKey(_object)).dy, lessThan(rest.top));
    expect(tester.getSize(find.byKey(_object)), rest.size);

    await tester.tapAt(const Offset(12, 12));
    await tester.pump();
    expect(_opacity(tester), closeTo(halfway, 0.001));
    await tester.pump(const Duration(milliseconds: 30));
    final double reversing = _opacity(tester);
    expect(reversing, allOf(greaterThan(0), lessThan(halfway)));

    await tester.tap(find.byKey(_trigger));
    await tester.pump();
    expect(_opacity(tester), closeTo(reversing, 0.001));
    await tester.pump(AppMotion.popoverEnter);
    expect(_opacity(tester), 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(AppMotion.popoverExit);
    expect(find.byKey(_first).hitTestable(), findsNothing);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byKey(_first), findsNothing);
    expect(tester.getRect(find.byKey(_object)), rest);
  });

  testWidgets('panel grows in the same surface and reverses at 50%', (
    tester,
  ) async {
    await _mount(tester);
    await _open(tester);
    final Finder surface = find.byType(AnimatedSize);
    final Rect initial = tester.getRect(surface);
    await tester.tap(find.byKey(_first));
    await tester.pump();
    expect(tester.getRect(surface), initial);
    await tester.pump(AppMotion.local ~/ 2);
    final Rect halfway = tester.getRect(surface);
    expect(halfway.topLeft, initial.topLeft);
    expect(halfway.height, greaterThan(initial.height));

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(tester.getRect(surface), halfway);
    await tester.pump(AppMotion.local);
    expect(tester.getRect(surface), initial);
    expect(find.byKey(_sub), findsNothing);
    expect(find.byKey(_first).hitTestable(), findsOneWidget);
  });

  testWidgets('390×844 flips up and respects asymmetric system safe areas', (
    tester,
  ) async {
    const padding = FakeViewPadding(left: 29, top: 51, right: 47, bottom: 89);
    tester.view.padding = padding;
    tester.view.viewPadding = padding;
    await _mount(
      tester,
      alignment: Alignment.bottomRight,
      margin: const EdgeInsets.only(bottom: 16),
      inSafeArea: true,
    );
    await _open(tester);
    final Finder surface = find.byType(AnimatedSize);
    final Rect root = tester.getRect(surface);
    expect(root.bottom, lessThan(tester.getTopLeft(find.byKey(_trigger)).dy));
    expect(root.right, lessThanOrEqualTo(390 - padding.right));
    expect(root.left, greaterThanOrEqualTo(padding.left));

    await tester.tap(find.byKey(_first));
    await tester.pump();
    await tester.pump(AppMotion.local);
    final Rect sub = tester.getRect(surface);
    expect(sub.bottomRight, root.bottomRight);
    expect(sub.top, greaterThanOrEqualTo(padding.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('gesture menu follows a subpixel-clipped horizontal anchor', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              height: 128,
              child: ListView(
                scrollDirection: Axis.horizontal,
                controller: scroll,
                children: [
                  AnchoredFocusMenu<String>.gesture(
                    label: 'Object actions',
                    focusRadius: BorderRadius.circular(16),
                    gestureBuilder: (_, focus, menu) => Focus(
                      focusNode: focus,
                      child: GestureDetector(
                        key: _object,
                        behavior: HitTestBehavior.opaque,
                        onSecondaryTapDown: (details) =>
                            menu.open(globalPosition: details.globalPosition),
                        child: const SizedBox(width: 80),
                      ),
                    ),
                    panelBuilder: (_, _, menu) => TextButton(
                      key: _first,
                      onPressed: menu.dismiss,
                      child: const Text('Close'),
                    ),
                  ),
                  const SizedBox(width: 2000),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final action = find.byKey(_first);
    await tester.tap(
      find.byKey(_object),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await tester.pump(AppMotion.popoverEnter);
    expect(action.hitTestable(), findsOneWidget);
    final initial = tester.getRect(_menuSurface());

    for (final visible in [1.0, 0.5, 0.25]) {
      scroll.jumpTo(80 - visible);
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '$visible dp visible');
      expect(action.hitTestable(), findsOneWidget);
      expect(tester.getRect(_menuSurface()), initial);
    }

    scroll.jumpTo(81);
    await tester.pump();
    expect(action.hitTestable(), findsNothing);
    await tester.pump(AppMotion.popoverExit);
    await tester.pump();
    expect(action, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Tab wraps, and Escape and platform Back close one layer at a time',
    (tester) async {
      final trigger = FocusNode();
      final first = FocusNode();
      final second = FocusNode();
      final outside = FocusNode();
      for (final node in [trigger, first, second, outside]) {
        addTearDown(node.dispose);
      }
      await _mount(
        tester,
        trigger: trigger,
        first: first,
        second: second,
        outside: outside,
        pushed: true,
      );
      await _open(tester);
      expect(first.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(second.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(first.hasPrimaryFocus, isTrue);
      expect(outside.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(AppMotion.local);
      expect(find.byKey(_sub), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(AppMotion.local);
      expect(find.byKey(_first).hitTestable(), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byKey(_sub), findsNothing);
      expect(first.hasPrimaryFocus, isTrue);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(AppMotion.popoverExit);
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        find.byKey(_first),
        findsNothing,
        reason: find.byKey(_first).evaluate().isEmpty
            ? null
            : 'Remaining present at opacity ${_opacity(tester)}, scheduled ${tester.binding.hasScheduledFrame}',
      );
      expect(find.byKey(_object), findsOneWidget);
      expect(trigger.hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(AppMotion.popoverEnter);
      expect(find.byKey(_first).hitTestable(), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(AppMotion.popoverExit);
      await tester.pump(const Duration(milliseconds: 16));
      expect(trigger.hasFocus, isTrue);
      expect(find.byKey(_object), findsOneWidget);
      final route = ModalRoute.of(tester.element(find.byKey(_object)))!;
      expect(route.willHandlePopInternally, isFalse);
      await tester.binding.handlePopRoute();
      expect(route.isCurrent, isFalse);
      await tester.pumpAndSettle();
      expect(find.byKey(_object), findsNothing);
      expect(find.byKey(_underlying), findsOneWidget);
    },
  );

  testWidgets('reduced motion fades over 80 ms without repositioning', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _mount(tester);
    final Rect rest = tester.getRect(find.byKey(_object));
    await tester.tap(find.byKey(_trigger));
    await tester.pump();
    final Rect firstFrame = tester.getRect(_menuSurface());
    expect(_opacity(tester), 0);
    await tester.pump(AppMotion.reducedFade ~/ 2);
    expect(_opacity(tester), allOf(greaterThan(0), lessThan(1)));
    expect(tester.getRect(find.byKey(_object)), rest);
    expect(tester.getRect(_menuSurface()), firstFrame);
    await tester.pump(AppMotion.reducedFade ~/ 2);
    expect(_opacity(tester), 1);

    await tester.tapAt(const Offset(12, 12));
    await tester.pump();
    await tester.pump(AppMotion.reducedFade ~/ 2);
    expect(_opacity(tester), allOf(greaterThan(0), lessThan(1)));
    await tester.pump(AppMotion.reducedFade ~/ 2);
    expect(find.byKey(_first).hitTestable(), findsNothing);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byKey(_first), findsNothing);
    expect(tester.getRect(find.byKey(_object)), rest);
  });
}

Future<void> _mount(
  WidgetTester tester, {
  Alignment alignment = Alignment.center,
  EdgeInsets margin = EdgeInsets.zero,
  FocusNode? trigger,
  FocusNode? first,
  FocusNode? second,
  FocusNode? outside,
  bool pushed = false,
  bool inSafeArea = false,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final Widget page = Scaffold(
    body: Stack(
      fit: StackFit.expand,
      children: [
        Align(
          alignment: Alignment.topLeft,
          child: TextButton(
            key: _outside,
            focusNode: outside,
            onPressed: () {},
            child: const Text('Outside'),
          ),
        ),
        Padding(
          padding: margin,
          child: Align(
            alignment: alignment,
            child: AnchoredFocusMenu<String>(
              label: 'Object actions',
              focusRadius: BorderRadius.circular(16),
              objectBuilder: (_, trigger, _) => SizedBox(
                key: _object,
                width: 160,
                height: 76,
                child: ColoredBox(
                  color: Colors.white,
                  child: Align(alignment: Alignment.topRight, child: trigger),
                ),
              ),
              triggerBuilder: (_, menuFocus, menu) => Focus(
                focusNode: trigger,
                skipTraversal: true,
                child: IconButton(
                  key: _trigger,
                  focusNode: menuFocus,
                  onPressed: menu.toggle,
                  icon: const Icon(Icons.more_horiz),
                ),
              ),
              panelBuilder: (_, panel, menu) => panel == null
                  ? Column(
                      children: [
                        TextButton(
                          key: _first,
                          focusNode: first,
                          onPressed: () => menu.showPanel('sub'),
                          child: const Text('Details'),
                        ),
                        TextButton(
                          key: _second,
                          focusNode: second,
                          onPressed: menu.dismiss,
                          child: const Text('Close'),
                        ),
                      ],
                    )
                  : SizedBox(
                      key: _sub,
                      height: 190,
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: TextButton(
                          onPressed: menu.back,
                          child: const Text('Back'),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ],
    ),
  );
  final navigator = GlobalKey<NavigatorState>();
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: navigator,
      theme: ThemeData(platform: TargetPlatform.android),
      home: pushed
          ? const Scaffold(key: _underlying)
          : inSafeArea
          ? SafeArea(child: page)
          : page,
    ),
  );
  if (pushed) {
    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => page));
    await tester.pumpAndSettle();
  }
}

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.byKey(_trigger));
  await tester.pump();
  await tester.pump(AppMotion.popoverEnter);
}

double _opacity(WidgetTester tester) => tester
    .widget<FadeTransition>(
      find
          .ancestor(of: _menuSurface(), matching: find.byType(FadeTransition))
          .first,
    )
    .opacity
    .value;

Finder _menuSurface() => find.byWidgetPredicate(
  (widget) =>
      widget is Semantics && widget.properties.label == 'Object actions',
);
