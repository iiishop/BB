import 'package:bb_client/app.dart';
import 'package:bb_client/ui/updates/update_settings_page.dart';
import 'package:bb_client/ui/updates/update_ui_state.dart';
import 'package:bb_client/updates/android_update_installer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final String _longNotes = <String>[
  '## BB 0.4.4',
  for (int i = 0; i < 55; i++) '- 本次更新第 $i 项：聊天支持发送文件，超长文本会转为待发送附件。',
  '### 测试与验证',
  '```text',
  '## BB 0.4.0',
  '```',
  '## BB 0.4.3',
  '- 旧版说明：支持从局域网访问管理后台。',
  '## BB 0.4.2',
  '- 旧版说明：新增跨服互联。',
].join('\r\n');

void main() {
  Future<void> pumpPage(
    WidgetTester tester,
    UpdateUiState state, {
    VoidCallback? onCheck,
    VoidCallback? onDownload,
    VoidCallback? onInstall,
    VoidCallback? onCancelDownload,
    VoidCallback? onRetry,
    VoidCallback? onOpenInstallPermissionSettings,
    VoidCallback? onResumeSystemInstaller,
    VoidCallback? onReviewPendingWork,
    Size size = const Size(390, 844),
    double bottomInset = 0,
    bool reduceMotion = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.view.padding = FakeViewPadding(bottom: bottomInset);
    tester.view.viewPadding = FakeViewPadding(bottom: bottomInset);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewPadding);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(reduceMotion: reduceMotion),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: reduceMotion),
          child: child!,
        ),
        home: UpdateSettingsPage(
          state: state,
          onCheck: onCheck,
          onDownload: onDownload,
          onInstall: onInstall,
          onCancelDownload: onCancelDownload,
          onRetry: onRetry,
          onOpenInstallPermissionSettings: onOpenInstallPermissionSettings,
          onResumeSystemInstaller: onResumeSystemInstaller,
          onReviewPendingWork: onReviewPendingWork,
        ),
      ),
    );
  }

  testWidgets('空闲态提供手动检查，点击触发回调', (WidgetTester tester) async {
    int checks = 0;
    await pumpPage(
      tester,
      const UpdateUiState(currentVersion: '0.0.1+2'),
      onCheck: () => checks += 1,
    );

    expect(find.textContaining('0.0.1+2'), findsOneWidget);
    expect(find.text('检查更新'), findsOneWidget);
    await tester.tap(find.byKey(UpdateSettingsPage.checkButtonKey));
    expect(checks, 1);
  });

  testWidgets('检查中不显示可重复点击的检查按钮', (WidgetTester tester) async {
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.checking,
      ),
      onCheck: () {},
    );

    expect(find.text('正在检查更新…'), findsOneWidget);
    expect(find.byKey(UpdateSettingsPage.checkButtonKey), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  testWidgets('已是最新版本不提供下载按钮', (WidgetTester tester) async {
    int checks = 0;
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.upToDate,
      ),
      onCheck: () => checks += 1,
    );

    expect(find.byKey(UpdateSettingsPage.upToDateKey), findsOneWidget);
    expect(find.byKey(UpdateSettingsPage.downloadButtonKey), findsNothing);
    await tester.tap(find.byKey(UpdateSettingsPage.checkButtonKey));
    expect(checks, 1);
  });

  testWidgets('有新版本时显示版本号、原始正文和下载安装按钮', (WidgetTester tester) async {
    int downloads = 0;
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.available,
        latestVersion: '0.1.0+3',
        releaseNotes: '## 更新内容\n- 新增自更新\n',
      ),
      onDownload: () => downloads += 1,
    );

    expect(find.byKey(UpdateSettingsPage.latestVersionKey), findsOneWidget);
    expect(find.textContaining('0.1.0+3'), findsOneWidget);
    expect(find.text('更新内容'), findsOneWidget);
    expect(find.textContaining('新增自更新'), findsWidgets);
    await tester.tap(find.byKey(UpdateSettingsPage.downloadButtonKey));
    expect(downloads, 1);
  });

  testWidgets('空 Release 正文显示占位而不是空白卡片', (WidgetTester tester) async {
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.available,
        latestVersion: '0.1.0+3',
        releaseNotes: '',
      ),
      onDownload: () {},
    );

    expect(find.text('此版本未提供更新说明'), findsOneWidget);
  });

  testWidgets('下载中显示进度、字节数与取消入口', (WidgetTester tester) async {
    int cancels = 0;
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.downloading,
        latestVersion: '0.1.0+3',
        receivedBytes: 1024 * 1024,
        totalBytes: 4 * 1024 * 1024,
      ),
      onCancelDownload: () => cancels += 1,
    );

    final LinearProgressIndicator progress = tester.widget(
      find.byKey(UpdateSettingsPage.progressKey),
    );
    expect(progress.value, closeTo(0.25, 0.0001));
    expect(find.textContaining('1.0 MB / 4.0 MB'), findsOneWidget);
    await tester.tap(find.byKey(UpdateSettingsPage.cancelButtonKey));
    expect(cancels, 1);
    // One update at a time: a second download cannot be started here.
    expect(find.byKey(UpdateSettingsPage.downloadButtonKey), findsNothing);
  });

  testWidgets('总大小未知时显示不确定进度但不显示假百分比', (WidgetTester tester) async {
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.downloading,
        latestVersion: '0.1.0+3',
        receivedBytes: 2048,
      ),
      onCancelDownload: () {},
    );

    final LinearProgressIndicator progress = tester.widget(
      find.byKey(UpdateSettingsPage.progressKey),
    );
    expect(progress.value, isNull);
    expect(find.text('2.0 KB'), findsOneWidget);
  });

  testWidgets('减弱动效仅停用未知进度动画，仍显示状态与真实下载进度', (tester) async {
    final UpdateUiState downloading = const UpdateUiState(
      currentVersion: '0.0.1+2',
      latestVersion: '0.1.0+3',
      phase: UpdateUiPhase.downloading,
      receivedBytes: 2048,
    );
    final Finder progress = find.byKey(UpdateSettingsPage.progressKey);
    await pumpPage(tester, downloading, reduceMotion: true);
    expect(find.text('正在下载 0.1.0+3…'), findsOneWidget);
    expect(find.text('2.0 KB'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(progress, findsOneWidget);

    await pumpPage(
      tester,
      downloading.copyWith(totalBytes: 8192),
      reduceMotion: true,
    );
    expect(tester.widget<LinearProgressIndicator>(progress).value, 0.25);

    for (final phase in [UpdateUiPhase.checking, UpdateUiPhase.verifying]) {
      await pumpPage(
        tester,
        downloading.copyWith(phase: phase, totalBytes: 8192),
        reduceMotion: true,
      );
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byIcon(Icons.hourglass_top_rounded), findsOneWidget);
    }
  });

  testWidgets('校验阶段不提前打开安装界面', (WidgetTester tester) async {
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.verifying,
        latestVersion: '0.1.0+3',
      ),
      onDownload: () {},
    );

    expect(find.text('正在校验下载完整性…'), findsOneWidget);
    expect(find.byKey(UpdateSettingsPage.downloadButtonKey), findsNothing);
    expect(find.byKey(UpdateSettingsPage.permissionButtonKey), findsNothing);
  });

  testWidgets('Android 缺少安装未知应用权限时给出授权引导', (WidgetTester tester) async {
    int opened = 0;
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.permissionRequired,
        latestVersion: '0.1.0+3',
      ),
      onOpenInstallPermissionSettings: () => opened += 1,
    );

    expect(find.textContaining('安装未知应用'), findsWidgets);
    await tester.tap(find.byKey(UpdateSettingsPage.permissionButtonKey));
    expect(opened, 1);
  });

  testWidgets('等待系统安装时可重新打开安装界面，且不承诺静默安装', (WidgetTester tester) async {
    int resumed = 0;
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.installing,
        latestVersion: '0.1.0+3',
      ),
      onResumeSystemInstaller: () => resumed += 1,
    );

    expect(find.text('等待系统安装确认'), findsOneWidget);
    expect(find.textContaining('不会静默安装'), findsOneWidget);
    await tester.tap(find.byKey(UpdateSettingsPage.resumeInstallerButtonKey));
    expect(resumed, 1);
  });

  testWidgets('安装完成展示新版本', (WidgetTester tester) async {
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.installed,
        latestVersion: '0.1.0+3',
      ),
    );

    expect(find.byKey(UpdateSettingsPage.installedKey), findsOneWidget);
    expect(find.textContaining('0.1.0+3'), findsOneWidget);
  });

  testWidgets('失败时显示原因并可重试；不可重试时不显示按钮', (WidgetTester tester) async {
    int retries = 0;
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.failed,
        errorMessage: '校验和不匹配，已停止安装。',
      ),
      onRetry: () => retries += 1,
    );
    expect(find.byKey(UpdateSettingsPage.errorKey), findsOneWidget);
    expect(find.text('校验和不匹配，已停止安装。'), findsOneWidget);
    await tester.tap(find.byKey(UpdateSettingsPage.retryButtonKey));
    expect(retries, 1);

    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.failed,
        errorMessage: '当前平台不支持。',
        canRetry: false,
      ),
    );
    expect(find.byKey(UpdateSettingsPage.retryButtonKey), findsNothing);
  });

  testWidgets('草稿/在途操作未处理时阻止安装并给出处理入口', (WidgetTester tester) async {
    int reviewed = 0;
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.blocked,
        latestVersion: '0.1.0+3',
        blockedReason: '有 1 条消息正在发送、1 份上传未完成。',
      ),
      onReviewPendingWork: () => reviewed += 1,
    );

    expect(find.byKey(UpdateSettingsPage.blockedKey), findsOneWidget);
    expect(find.text('有 1 条消息正在发送、1 份上传未完成。'), findsOneWidget);
    expect(find.byKey(UpdateSettingsPage.downloadButtonKey), findsNothing);
    expect(find.byKey(UpdateSettingsPage.permissionButtonKey), findsNothing);
    await tester.tap(find.byKey(UpdateSettingsPage.reviewPendingButtonKey));
    expect(reviewed, 1);
  });

  testWidgets('非首批平台明确说明不支持应用内更新', (WidgetTester tester) async {
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.unsupported,
      ),
    );

    expect(find.byKey(UpdateSettingsPage.unsupportedKey), findsOneWidget);
    expect(find.byKey(UpdateSettingsPage.downloadButtonKey), findsNothing);
  });

  testWidgets('桌面宽度下页面内容保持可读的最大宽度', (WidgetTester tester) async {
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.0.1+2',
        phase: UpdateUiPhase.available,
        latestVersion: '0.1.0+3',
        releaseNotes: '## 更新内容\n- 新增自更新\n',
      ),
      onDownload: () {},
      size: const Size(1600, 900),
    );

    expect(tester.takeException(), isNull);
    final Rect notes = tester.getRect(find.byType(ListView));
    expect(notes.width, 680);
    expect(notes.center.dx, 800);
  });

  for (final Size size in <Size>[const Size(390, 844), const Size(1600, 900)]) {
    for (final UpdateUiPhase phase in <UpdateUiPhase>[
      UpdateUiPhase.ready,
      UpdateUiPhase.available,
    ]) {
      testWidgets('${phase.name} ${size.width.toInt()} 首屏可以直接点击主操作', (
        WidgetTester tester,
      ) async {
        int clicks = 0;
        await pumpPage(
          tester,
          UpdateUiState(
            currentVersion: '0.4.3+32',
            latestVersion: '0.4.4',
            phase: phase,
            releaseNotes: _longNotes,
          ),
          size: size,
          bottomInset: size.width < 720 ? 26 : 0,
          onInstall: () => clicks++,
          onDownload: () => clicks++,
        );
        final Finder button = find.byKey(
          phase == UpdateUiPhase.ready
              ? UpdateSettingsPage.installButtonKey
              : UpdateSettingsPage.downloadButtonKey,
        );
        final Rect notes = tester.getRect(find.byType(ListView));
        final Rect action = tester.getRect(button);
        if (size.width < 720) {
          expect(action.top, greaterThanOrEqualTo(notes.bottom));
          expect(action.bottom, lessThanOrEqualTo(size.height - 26));
        } else {
          final Rect header = tester.getRect(
            find.byKey(UpdateSettingsPage.currentVersionKey),
          );
          expect(action.bottom, lessThanOrEqualTo(notes.top));
          expect(action.left, greaterThan(header.right));
          expect(
            tester.widget<Scaffold>(find.byType(Scaffold)).bottomNavigationBar,
            isNull,
          );
        }
        expect(button.hitTestable(), findsOneWidget);
        await tester.tap(button);
        expect(clicks, 1);
      });
    }

    testWidgets('${size.width.toInt()} 日志独立滚动，历史默认收起并可反复切换', (
      WidgetTester tester,
    ) async {
      await pumpPage(
        tester,
        UpdateUiState(
          currentVersion: '0.4.3+32',
          latestVersion: '0.4.4',
          phase: UpdateUiPhase.ready,
          releaseNotes: _longNotes,
        ),
        size: size,
        onInstall: () {},
      );
      final Finder status = find.byKey(UpdateSettingsPage.readyKey);
      final Finder action = find.byKey(UpdateSettingsPage.installButtonKey);
      final Finder history = find.text('更早的更新（2）');
      final Finder olderVersion = find.text('BB 0.4.3');
      final Finder vertical = find.byWidgetPredicate(
        (Widget widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.down,
      );
      final Rect statusBefore = tester.getRect(status);
      final Rect actionBefore = tester.getRect(action);
      expect(find.text('0.4.4 更新说明').hitTestable(), findsOneWidget);
      expect(history.hitTestable(), findsNothing);
      expect(olderVersion, findsNothing);
      await tester.scrollUntilVisible(
        history.hitTestable(),
        280,
        scrollable: vertical,
      );
      await tester.pumpAndSettle();
      expect(history.hitTestable(), findsOneWidget);
      expect(find.text('## BB 0.4.0'), findsOneWidget);
      await tester.tap(history);
      await tester.pumpAndSettle();
      expect(olderVersion, findsOneWidget);
      expect(find.text('BB 0.4.2'), findsOneWidget);
      expect(tester.getRect(status), statusBefore);
      expect(tester.getRect(action), actionBefore);
      expect(action.hitTestable(), findsOneWidget);
      await tester.tap(history);
      await tester.pumpAndSettle();
      expect(olderVersion, findsNothing);
      await tester.tap(history);
      await tester.pumpAndSettle();
      expect(olderVersion, findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('${size.width.toInt()} 所有阶段均可渲染且保留动作或状态位', (
      WidgetTester tester,
    ) async {
      const Map<UpdateUiPhase, Key> actions = <UpdateUiPhase, Key>{
        UpdateUiPhase.idle: UpdateSettingsPage.checkButtonKey,
        UpdateUiPhase.upToDate: UpdateSettingsPage.checkButtonKey,
        UpdateUiPhase.available: UpdateSettingsPage.downloadButtonKey,
        UpdateUiPhase.downloading: UpdateSettingsPage.cancelButtonKey,
        UpdateUiPhase.ready: UpdateSettingsPage.installButtonKey,
        UpdateUiPhase.permissionRequired:
            UpdateSettingsPage.permissionButtonKey,
        UpdateUiPhase.installing: UpdateSettingsPage.resumeInstallerButtonKey,
        UpdateUiPhase.installed: UpdateSettingsPage.checkButtonKey,
        UpdateUiPhase.failed: UpdateSettingsPage.retryButtonKey,
        UpdateUiPhase.blocked: UpdateSettingsPage.reviewPendingButtonKey,
      };
      const Map<UpdateUiPhase, String> statuses = <UpdateUiPhase, String>{
        UpdateUiPhase.checking: '正在后台检查，这不会阻塞登录、聊天或收发消息。',
        UpdateUiPhase.verifying: '校验通过后才会出现安装入口。',
        UpdateUiPhase.unsupported: '首批仅支持 Windows 和 Android。其他平台请按发布页说明手动安装。',
      };
      for (final UpdateUiPhase phase in UpdateUiPhase.values) {
        await pumpPage(
          tester,
          UpdateUiState(
            currentVersion: '0.4.3+32',
            latestVersion: '0.4.4',
            phase: phase,
            releaseNotes: _longNotes,
          ),
          size: size,
          onCheck: () {},
          onDownload: () {},
          onInstall: () {},
          onCancelDownload: () {},
          onRetry: () {},
          onOpenInstallPermissionSettings: () {},
          onResumeSystemInstaller: () {},
          onReviewPendingWork: () {},
        );
        expect(tester.takeException(), isNull, reason: phase.name);
        final Key? key = actions[phase];
        final Finder slot = key == null
            ? find.text(statuses[phase]!)
            : find.byKey(key);
        final Rect notes = tester.getRect(find.byType(ListView));
        final Rect rect = tester.getRect(slot);
        if (size.width < 720) {
          expect(
            rect.top,
            greaterThanOrEqualTo(notes.bottom),
            reason: phase.name,
          );
        } else {
          expect(rect.bottom, lessThanOrEqualTo(notes.top), reason: phase.name);
        }
        if (key != null) expect(slot.hitTestable(), findsOneWidget);
        if (phase == UpdateUiPhase.permissionRequired) {
          final Finder retryInstall = find.byKey(
            UpdateSettingsPage.installButtonKey,
          );
          expect(retryInstall.hitTestable(), findsOneWidget);
          expect(tester.getTopLeft(retryInstall).dy, greaterThan(rect.bottom));
        }
      }
    });
  }

  testWidgets('窗口达到 720 即切换到顶部动作，支持键盘触发', (WidgetTester tester) async {
    int installs = 0;
    await pumpPage(
      tester,
      const UpdateUiState(
        currentVersion: '0.4.3',
        latestVersion: '0.4.4',
        phase: UpdateUiPhase.ready,
      ),
      size: const Size(719, 844),
      onInstall: () => installs++,
    );
    final Finder page = find.byType(Scaffold);
    final Finder notes = find.byType(ListView);
    final Finder action = find.byKey(UpdateSettingsPage.installButtonKey);
    expect(tester.widget<Scaffold>(page).bottomNavigationBar, isNotNull);
    expect(
      tester.getTopLeft(action).dy,
      greaterThan(tester.getBottomLeft(notes).dy),
    );
    tester.view.physicalSize = const Size(720, 844);
    await tester.pump();
    expect(tester.widget<Scaffold>(page).bottomNavigationBar, isNull);
    expect(tester.getSize(notes).width, 680);
    expect(
      tester.getBottomLeft(action).dy,
      lessThan(tester.getTopLeft(notes).dy),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(installs, 1);
  });

  testWidgets('每个安装拒绝原因都有针对性的用户文案', (WidgetTester tester) async {
    final Set<String> messages = <String>{};
    for (final ApkInstallRejection rejection in ApkInstallRejection.values) {
      final String message = apkInstallRejectionMessage(rejection);
      expect(message, isNotEmpty, reason: rejection.code);
      messages.add(message);
    }
    expect(
      messages.length,
      ApkInstallRejection.values.length,
      reason: '不同拒绝原因不应共用同一句模糊文案',
    );
  });
}
