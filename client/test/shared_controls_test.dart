import 'package:bb_client/app.dart';
import 'package:bb_client/ui/widgets/app_menu_button.dart';
import 'package:bb_client/ui/widgets/app_overlays.dart';
import 'package:bb_client/ui/widgets/app_status.dart';
import 'package:bb_client/ui/widgets/app_tooltip.dart';
import 'package:bb_client/ui/widgets/auth_widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('adjacent tooltip replaces the visible tooltip immediately', (
    tester,
  ) async {
    const first = Key('first');
    const second = Key('second');
    int activations = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: Center(
            child: AppTooltipGroup(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AppTooltip(
                    message: '查找 search',
                    child: IconButton(
                      key: first,
                      icon: const Icon(Icons.search_rounded),
                      onPressed: () {},
                    ),
                  ),
                  AppTooltip(
                    message: '添加 add',
                    child: IconButton(
                      key: second,
                      icon: const Icon(Icons.add_rounded),
                      onPressed: () => activations++,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.byKey(first)));
    await tester.pump(const Duration(milliseconds: 499));
    expect(find.text('查找 search'), findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(AppMotion.tooltipEnter);
    final firstTip = tester.getCenter(find.text('查找 search'));
    expect(firstTip.dx, closeTo(tester.getCenter(find.byKey(first)).dx, 1));

    await mouse.moveTo(tester.getCenter(find.byKey(second)));
    await tester.pump();
    expect(find.text('查找 search'), findsNothing);
    final secondTip = tester.getCenter(find.text('添加 add'));
    expect(secondTip.dx, closeTo(tester.getCenter(find.byKey(second)).dx, 1));
    final fade = find.ancestor(
      of: find.text('添加 add'),
      matching: find.byType(FadeTransition),
    );
    expect(tester.widget<FadeTransition>(fade.first).opacity.value, 1);

    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(find.text('添加 add'), findsNothing);
    await mouse.moveTo(tester.getCenter(find.byKey(second)));
    await tester.pump(const Duration(milliseconds: 499));
    expect(find.text('添加 add'), findsNothing);
    await mouse.moveTo(Offset.zero);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.text('查找 search'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.text('添加 add'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(activations, 1);
    expect(find.text('添加 add'), findsNothing);

    await tester.longPress(find.byKey(second));
    await tester.pump(AppMotion.tooltipEnter);
    expect(activations, 1);
    expect(find.text('添加 add'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('添加 add'), findsNothing);
  });

  testWidgets(
    'keyboard tooltip survives a visit to the adjacent mouse target',
    (tester) async {
      final focus = FocusNode();
      final adjacentFocus = FocusNode();
      addTearDown(focus.dispose);
      addTearDown(adjacentFocus.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: AppTooltipGroup(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AppTooltip(
                      message: '找用户',
                      child: IconButton(
                        focusNode: focus,
                        icon: const Icon(Icons.search),
                        onPressed: () {},
                      ),
                    ),
                    AppTooltip(
                      message: '添加',
                      child: IconButton(
                        focusNode: adjacentFocus,
                        icon: const Icon(Icons.add),
                        onPressed: () {},
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue);
      expect(find.text('找用户'), findsOneWidget);
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.add)));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(find.text('添加'), findsOneWidget);
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue);
      expect(find.text('添加'), findsNothing);
      expect(find.text('找用户'), findsOneWidget);

      // Leaving before the next dwell finishes cannot clear the focus tip.
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.add)));
      await tester.pump(const Duration(milliseconds: 499));
      expect(find.text('找用户'), findsOneWidget);
      expect(find.text('添加'), findsNothing);
      await mouse.moveTo(Offset.zero);
      await tester.pump(const Duration(milliseconds: 125));
      expect(find.text('找用户'), findsOneWidget);
      expect(find.text('添加'), findsNothing);

      // Activation clears both the visible hover and the stored keyboard tip.
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.add)));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(find.text('添加'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue);
      expect(find.text('找用户'), findsNothing);
      expect(find.text('添加'), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(adjacentFocus.hasPrimaryFocus, isTrue);
      expect(find.text('添加'), findsOneWidget);
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.search)));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(find.text('找用户'), findsOneWidget);
      adjacentFocus.unfocus();
      await tester.pump();
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(adjacentFocus.hasPrimaryFocus, isFalse);
      expect(find.text('找用户'), findsNothing);
      expect(find.text('添加'), findsNothing);
    },
  );

  for (final int hoverMs in [499, 700]) {
    testWidgets('Tab takes priority after ${hoverMs}ms of mouse hover', (
      tester,
    ) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      final mouse = await _pumpTooltipToolbar(tester, focus: focus);
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.add)));
      await tester.pump(Duration(milliseconds: hoverMs));
      if (hoverMs >= 500) await tester.pumpAndSettle();
      expect(find.text('添加'), hoverMs >= 500 ? findsOneWidget : findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(focus.hasPrimaryFocus, isTrue);
      expect(find.text('找用户'), findsOneWidget);
      expect(find.text('添加'), findsNothing);

      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('找用户'), findsOneWidget);
      expect(find.text('添加'), findsNothing);
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue);
      expect(find.text('找用户'), findsOneWidget);
      expect(find.text('添加'), findsNothing);
    });
  }

  for (final key in [
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.space,
    LogicalKeyboardKey.escape,
    null,
  ]) {
    testWidgets(
      '${key?.keyLabel ?? 'Mouse click'} clears both tooltip requests',
      (tester) async {
        final focus = FocusNode();
        addTearDown(focus.dispose);
        int activations = 0;
        final mouse = await _pumpTooltipToolbar(
          tester,
          focus: focus,
          onPressed: () => activations++,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(focus.hasPrimaryFocus, isTrue);
        expect(find.text('找用户'), findsOneWidget);

        final Offset adjacent = tester.getCenter(find.byIcon(Icons.add));
        await mouse.moveTo(adjacent);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        expect(find.text('添加'), findsOneWidget);

        if (key == null) {
          await mouse.down(adjacent);
        } else {
          await tester.sendKeyEvent(key);
        }
        await tester.pump();
        expect(find.text('找用户'), findsNothing);
        expect(find.text('添加'), findsNothing);
        if (key == null) await mouse.up();
        await mouse.moveTo(Offset.zero);
        await tester.pumpAndSettle();
        expect(find.text('找用户'), findsNothing);
        expect(find.text('添加'), findsNothing);
        expect(activations, key == LogicalKeyboardKey.escape ? 0 : 1);
      },
    );
  }

  testWidgets(
    'anchored menu dismisses, redirects and restores keyboard focus',
    (tester) async {
      int choices = 0;
      int outsideTaps = 0;
      final reduce = ValueNotifier(false);
      final outsideFocus = FocusNode();
      addTearDown(reduce.dispose);
      addTearDown(outsideFocus.dispose);
      const trigger = Key('menu-trigger');
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          builder: (context, child) => ValueListenableBuilder(
            valueListenable: reduce,
            child: child,
            builder: (context, value, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: value),
              child: child!,
            ),
          ),
          home: Scaffold(
            body: Stack(
              children: [
                Align(
                  alignment: Alignment.bottomLeft,
                  child: TextButton(
                    focusNode: outsideFocus,
                    onPressed: () => outsideTaps++,
                    child: const Text('outside'),
                  ),
                ),
                Align(
                  alignment: Alignment.topRight,
                  child: AppTooltipGroup(
                    child: AppTooltip(
                      message: '添加',
                      child: AppMenuButton(
                        key: trigger,
                        icon: Icons.add_rounded,
                        actions: [
                          (label: 'disabled choice', onPressed: null),
                          (label: 'enabled choice', onPressed: () => choices++),
                          (
                            label: 'third choice',
                            onPressed: () => choices += 5,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final Finder menu = find.byKey(trigger);
      final Finder item = find.text('enabled choice');
      final Finder button = find.descendant(
        of: menu,
        matching: find.byType(IconButton),
      );
      final FocusNode focus = tester.widget<IconButton>(button).focusNode!;
      FocusScopeNode menuFocus() => FocusScope.of(tester.element(item));
      double opacity() => tester
          .widget<FadeTransition>(
            find
                .ancestor(of: item, matching: find.byType(FadeTransition))
                .first,
          )
          .opacity
          .value;

      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(AppMotion.popoverEnter ~/ 2);
      expect(menuFocus().hasFocus, isTrue);
      expect(opacity(), inExclusiveRange(0, 1));
      expect(
        tester.getRect(item).right,
        lessThan(tester.view.physicalSize.width),
      );
      expect(
        tester.getRect(item).top,
        greaterThan(tester.getRect(button).bottom),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(choices, 5);
      expect(focus.hasFocus, isTrue);
      final double duringExit = opacity();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(opacity(), closeTo(duringExit, 0.01));
      await tester.pumpAndSettle();
      expect(menuFocus().hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(focus.hasFocus, isTrue);
      await tester.pump(AppMotion.popoverExit);
      if (item.evaluate().isNotEmpty) {
        expect(opacity(), closeTo(0, 0.001));
        expect(item.hitTestable(), findsNothing);
      }
      await tester.pumpAndSettle();
      expect(item, findsNothing);
      expect(focus.hasFocus, isTrue);

      outsideFocus.requestFocus();
      await tester.pump();
      final TestGesture mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      final Offset center = tester.getCenter(button);
      await mouse.moveTo(center);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(find.text('添加'), findsOneWidget);
      await mouse.down(center);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(item, findsOneWidget);
      expect(find.text('添加'), findsNothing);
      await tester.tap(find.text('outside'));
      await tester.pumpAndSettle();
      expect(outsideTaps, 0);
      expect(item, findsNothing);

      await tester.tap(button);
      await tester.pump();
      await tester.pump(AppMotion.popoverEnter ~/ 4);
      reduce.value = true;
      await tester.pumpAndSettle();
      expect(opacity(), 1);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(item, findsNothing);
      expect(focus.hasFocus, isTrue);
      expect(choices, 5);
    },
  );

  testWidgets('sheet and dialog take the shared timing and settle on reduce', (
    tester,
  ) async {
    final reduce = ValueNotifier(false);
    final opener = FocusNode();
    String? result;
    addTearDown(reduce.dispose);
    addTearDown(opener.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        builder: (context, child) => ValueListenableBuilder(
          valueListenable: reduce,
          child: child,
          builder: (context, value, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: value),
            child: child!,
          ),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  focusNode: opener,
                  onPressed: () async {
                    result = await showAppDialog<String>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: const Text('确认 confirm'),
                        actions: [
                          FilledButton(
                            onPressed: () => Navigator.pop(dialogContext, 'ok'),
                            child: const Text('确认'),
                          ),
                        ],
                      ),
                    );
                  },
                  child: const Text('dialog'),
                ),
                TextButton(
                  onPressed: () => showAppSheet<void>(
                    context: context,
                    builder: (_) => const SizedBox(
                      height: 240,
                      child: Center(child: Text('sheet content')),
                    ),
                  ),
                  child: const Text('sheet'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    opener.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(AppMotion.dialogEnter ~/ 2);
    final dialog = tester.element(find.byType(AlertDialog));
    final Route<dynamic> dialogRoute = ModalRoute.of(dialog)!;
    expect(
      (dialogRoute as TransitionRoute).reverseTransitionDuration,
      AppMotion.dialogExit,
    );
    expect(dialogRoute.animation!.value, closeTo(0.5, 0.01));
    reduce.value = true;
    await tester.pump();
    expect(dialogRoute.animation!.isCompleted, isTrue);
    await tester.pump();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(result, 'ok');
    expect(opener.hasFocus, isTrue);

    reduce.value = false;
    await tester.pump();
    await tester.tap(find.text('sheet'));
    await tester.pump();
    await tester.pump(AppMotion.sheetEnter ~/ 2);
    final sheetContext = tester.element(find.text('sheet content'));
    final sheet = ModalRoute.of(sheetContext)!;
    expect(sheet.transitionDuration, AppMotion.sheetEnter);
    expect(sheet.reverseTransitionDuration, AppMotion.sheetExit);
    expect(sheet.animation!.value, closeTo(0.5, 0.01));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(AppMotion.sheetExit ~/ 4);
    reduce.value = true;
    await tester.pumpAndSettle();
    expect(find.text('sheet content'), findsNothing);
  });

  testWidgets(
    'narrow 200% feedback preserves retry and suppresses busy animation',
    (tester) async {
      int retries = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(reduceMotion: true),
          home: Scaffold(
            body: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  disableAnimations: true,
                  textScaler: const TextScaler.linear(2),
                ),
                child: Center(
                  child: SizedBox(
                    width: 220,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AuthNotice(
                          message: '服务不可用 Server offline 👋',
                          onRetry: () => retries++,
                        ),
                        AuthPrimaryButton(
                          label: '登录',
                          busy: true,
                          onPressed: () => fail('busy button must not submit'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(AppBusyIndicator), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.tap(find.text('重试验证'));
      await tester.pump();
      expect(retries, 1);
    },
  );
}

Future<TestGesture> _pumpTooltipToolbar(
  WidgetTester tester, {
  required FocusNode focus,
  VoidCallback? onPressed,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: AppTooltipGroup(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppTooltip(
                  message: '找用户',
                  child: IconButton(
                    focusNode: focus,
                    icon: const Icon(Icons.search),
                    onPressed: onPressed ?? () {},
                  ),
                ),
                AppTooltip(
                  message: '添加',
                  child: IconButton(
                    icon: const Icon(Icons.add),
                    onPressed: onPressed ?? () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: Offset.zero);
  addTearDown(mouse.removePointer);
  return mouse;
}
