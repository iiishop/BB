import 'package:flutter/material.dart';

import '../../app.dart';
import '../widgets/app_primary_button.dart';
import '../widgets/app_status.dart';
import 'release_notes_view.dart';
import 'update_ui_state.dart';

/// Settings surface for client self-update.
///
/// Presentation only: every action is a callback supplied by
/// [UpdateSettingsHost], which maps Forge's shared update contract. No widget
/// here starts a network request, writes a file or launches the installer by
/// itself, which keeps the "one update at a time", checksum and draft/in-flight
/// gates in one place.
class UpdateSettingsPage extends StatelessWidget {
  const UpdateSettingsPage({
    super.key,
    required this.state,
    this.laneSelector,
    this.onCheck,
    this.onDownload,
    this.onInstall,
    this.onCancelDownload,
    this.onRetry,
    this.onOpenInstallPermissionSettings,
    this.onResumeSystemInstaller,
    this.onReviewPendingWork,
    this.onOpenLink,
  });

  final UpdateUiState state;
  final Widget? laneSelector;

  /// Start/retry a manual check. Also used by the idle and up-to-date phases.
  final VoidCallback? onCheck;

  /// Download the pinned release asset and verify it; installation is separate.
  final VoidCallback? onDownload;

  /// Start the install transaction after the file is verified.
  final VoidCallback? onInstall;
  final VoidCallback? onCancelDownload;

  /// Retry the failed step (check or download) after a visible error.
  final VoidCallback? onRetry;

  /// Open the Android "install unknown apps" screen for this app.
  final VoidCallback? onOpenInstallPermissionSettings;

  /// Re-open the system installer when the previous window was dismissed
  /// without a decision.
  final VoidCallback? onResumeSystemInstaller;

  /// Send the user to the draft / in-flight send surface when an install is
  /// paused. Optional: the notice is still complete without it.
  final VoidCallback? onReviewPendingWork;

  /// Called with an `https` target after the user explicitly asks to open a
  /// link in the release body. The host asks for confirmation first.
  final void Function(String url)? onOpenLink;

  static const Key checkButtonKey = Key('update-check');
  static const Key downloadButtonKey = Key('update-download');
  static const Key installButtonKey = Key('update-install');
  static const Key cancelButtonKey = Key('update-cancel');
  static const Key retryButtonKey = Key('update-retry');
  static const Key permissionButtonKey = Key('update-permission');
  static const Key resumeInstallerButtonKey = Key('update-resume-installer');
  static const Key reviewPendingButtonKey = Key('update-review-pending');
  static const Key progressKey = Key('update-progress');
  static const Key currentVersionKey = Key('update-current-version');
  static const Key latestVersionKey = Key('update-latest-version');
  static const Key errorKey = Key('update-error');
  static const Key blockedKey = Key('update-blocked');
  static const Key upToDateKey = Key('update-up-to-date');
  static const Key readyKey = Key('update-ready');
  static const Key installedKey = Key('update-installed');
  static const Key unsupportedKey = Key('update-unsupported');

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool compact = constraints.maxWidth < 720;
        final TextTheme text = Theme.of(context).textTheme;
        final Widget info = _versionInfo(context, text);
        final Widget actions = _actionArea(text, compact: compact);
        return Scaffold(
          backgroundColor: AppColors.paper,
          appBar: AppBar(
            backgroundColor: AppColors.paper,
            surfaceTintColor: Colors.transparent,
            scrolledUnderElevation: 0,
            title: Text('设置', style: text.headlineSmall),
          ),
          body: SafeArea(
            top: false,
            bottom: !compact,
            minimum: compact
                ? const EdgeInsets.symmetric(horizontal: AppSpacing.lg)
                : EdgeInsets.zero,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(
                        top: AppSpacing.xs,
                        bottom: AppSpacing.sm,
                      ),
                      child: compact
                          ? info
                          : Container(
                              padding: const EdgeInsets.all(AppSpacing.md),
                              decoration: BoxDecoration(
                                color: AppColors.surface,
                                borderRadius: BorderRadius.circular(
                                  AppRadius.card,
                                ),
                                border: Border.all(color: AppColors.border),
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Expanded(child: info),
                                  const SizedBox(width: AppSpacing.lg),
                                  SizedBox(width: 236, child: actions),
                                ],
                              ),
                            ),
                    ),
                    Expanded(
                      child: ListView(
                        padding: const EdgeInsets.only(
                          top: AppSpacing.xs,
                          bottom: AppSpacing.lg,
                        ),
                        children: <Widget>[
                          if (state.releaseNotes.trim().isNotEmpty ||
                              state.phase == UpdateUiPhase.available ||
                              state.phase == UpdateUiPhase.ready)
                            ReleaseNotesView(
                              key: ValueKey(state.latestVersion),
                              body: state.releaseNotes,
                              releaseVersion: state.latestVersion,
                              onOpenLink: onOpenLink,
                            ),
                          ?laneSelector,
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          bottomNavigationBar: compact
              ? DecoratedBox(
                  decoration: const BoxDecoration(
                    color: AppColors.navShelf,
                    border: Border(
                      top: BorderSide(color: AppColors.navShelfBorder),
                    ),
                  ),
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.lg,
                        vertical: AppSpacing.smPlus,
                      ),
                      child: actions,
                    ),
                  ),
                )
              : null,
        );
      },
    );
  }

  Widget _versionInfo(BuildContext context, TextTheme text) {
    final String? version = state.latestVersion;
    final (
      String label,
      IconData icon,
      Color color,
      Key? key,
    ) = switch (state.phase) {
      UpdateUiPhase.idle => (
        '尚未检查更新',
        Icons.schedule,
        AppColors.inkMuted,
        null,
      ),
      UpdateUiPhase.checking => ('正在检查更新…', Icons.sync, AppColors.info, null),
      UpdateUiPhase.upToDate => (
        '已是最新版本',
        Icons.check_circle_outline,
        AppColors.success,
        upToDateKey,
      ),
      UpdateUiPhase.available => (
        version == null || version.isEmpty ? '发现新版本' : '发现新版本 $version',
        Icons.system_update_alt,
        AppColors.accentDeep,
        latestVersionKey,
      ),
      UpdateUiPhase.downloading => (
        version == null ? '正在下载更新…' : '正在下载 $version…',
        Icons.download_rounded,
        AppColors.info,
        null,
      ),
      UpdateUiPhase.verifying => (
        '正在校验下载完整性…',
        Icons.sync,
        AppColors.info,
        null,
      ),
      UpdateUiPhase.ready => (
        version == null ? '更新已下载并通过校验' : '$version 已下载并通过校验',
        Icons.verified_outlined,
        AppColors.success,
        readyKey,
      ),
      UpdateUiPhase.permissionRequired => (
        '需要允许 BB 安装应用',
        Icons.shield_outlined,
        AppColors.warning,
        null,
      ),
      UpdateUiPhase.installing => (
        '等待系统安装确认',
        Icons.system_update_alt,
        AppColors.info,
        null,
      ),
      UpdateUiPhase.installed => (
        version == null ? '更新已安装' : '已安装 $version',
        Icons.check_circle_outline,
        AppColors.success,
        installedKey,
      ),
      UpdateUiPhase.failed => (
        '更新未完成',
        Icons.error_outline,
        AppColors.danger,
        null,
      ),
      UpdateUiPhase.blocked => (
        '暂时不能安装更新',
        Icons.pause_circle_outline,
        AppColors.warning,
        blockedKey,
      ),
      UpdateUiPhase.unsupported => (
        '当前平台暂不支持应用内更新',
        Icons.info_outline,
        AppColors.inkMuted,
        unsupportedKey,
      ),
    };
    final bool downloading = state.phase == UpdateUiPhase.downloading;
    final bool loading =
        downloading ||
        state.phase == UpdateUiPhase.checking ||
        state.phase == UpdateUiPhase.verifying;
    final double? progress = downloading ? state.downloadProgress : null;
    final bool showStaticProgress =
        loading && progress == null && AppMotion.isReduced(context);
    final List<Widget> details = _statusDetails(text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '软件更新',
          style: text.labelMedium?.copyWith(color: AppColors.accentDeep),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text('BB 客户端', key: currentVersionKey, style: text.titleLarge),
        Text('当前版本 ${state.currentVersion}', style: text.bodySmall),
        const SizedBox(height: AppSpacing.smPlus),
        Semantics(
          liveRegion: true,
          child: Row(
            key: key,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showStaticProgress)
                AppBusyIndicator(
                  key: downloading ? progressKey : null,
                  color: color,
                  size: AppSpacing.lgPlus,
                )
              else
                Icon(icon, color: color, size: AppSpacing.lgPlus),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  label,
                  style: text.titleMedium?.copyWith(color: color),
                ),
              ),
            ],
          ),
        ),
        for (final Widget detail in details) ...<Widget>[
          SizedBox(
            height: state.phase == UpdateUiPhase.failed
                ? AppSpacing.sm
                : AppSpacing.xs,
          ),
          detail,
        ],
        if (loading && !showStaticProgress) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          LinearProgressIndicator(
            key: downloading ? progressKey : null,
            value: progress,
            color: AppColors.accent,
            backgroundColor: AppColors.accentSoft,
            borderRadius: BorderRadius.circular(AppRadius.micro),
            minHeight: 4,
          ),
        ],
      ],
    );
  }

  List<Widget> _statusDetails(TextTheme text) {
    if (state.phase == UpdateUiPhase.failed) {
      return [
        AppStatusBanner.error(
          key: errorKey,
          message: state.errorMessage ?? '发生了未知错误，请稍后重试。',
        ),
      ];
    }
    final String? detail = switch (state.phase) {
      UpdateUiPhase.idle => '每次启动会在后台检查一次更新；有新版本时这里会显示版本号和原始更新说明。',
      UpdateUiPhase.upToDate => '同版本或更旧的版本不会提示，也不会降级。',
      UpdateUiPhase.downloading =>
        state.downloadProgress == null
            ? _formatBytes(state.receivedBytes)
            : '${_formatBytes(state.receivedBytes)} / '
                  '${_formatBytes(state.totalBytes!)}',
      UpdateUiPhase.ready =>
        state.receivedBytes > 0
            ? '${_formatBytes(state.receivedBytes)} · SHA-256 已核对'
            : null,
      UpdateUiPhase.permissionRequired =>
        'Android 要求在此来源安装应用前由你授予“安装未知应用”权限。'
            '授权后回到这里点击“重试安装”；取消该授权不会安装任何东西。',
      UpdateUiPhase.installing =>
        '已在系统安装界面中打开 ${state.latestVersion ?? '更新包'}。'
            '安装由系统完成，BB 不会静默安装，也不会卸载当前应用；'
            '取消安装时旧版本保持可用。',
      UpdateUiPhase.installed => '重新打开应用后运行的就是新版本。',
      UpdateUiPhase.blocked =>
        state.blockedReason ??
            '还有未完成的草稿或正在进行的发送/上传。安装前需要先处理它们，'
                '更新不会自行丢弃或替你取消这些操作。',
      _ => null,
    };
    return <Widget>[
      if (detail != null) Text(detail, style: text.bodySmall),
      if (state.phase == UpdateUiPhase.blocked)
        Text('更新包已下载并通过校验，处理完成后即可继续安装。', style: text.bodySmall),
    ];
  }

  Widget _actionArea(TextTheme text, {required bool compact}) {
    final List<Widget> buttons = switch (state.phase) {
      UpdateUiPhase.idle => <Widget>[
        AppPrimaryButton(
          key: checkButtonKey,
          onPressed: onCheck,
          label: '检查更新',
        ),
      ],
      UpdateUiPhase.upToDate || UpdateUiPhase.installed => <Widget>[
        OutlinedButton(
          key: checkButtonKey,
          onPressed: onCheck,
          child: const Text('重新检查'),
        ),
      ],
      UpdateUiPhase.available => <Widget>[
        FilledButton.icon(
          key: downloadButtonKey,
          onPressed: onDownload,
          icon: const Icon(Icons.download_rounded, size: 18),
          label: const Text('下载更新'),
        ),
      ],
      UpdateUiPhase.downloading => <Widget>[
        OutlinedButton(
          key: cancelButtonKey,
          onPressed: onCancelDownload,
          child: const Text('取消下载'),
        ),
      ],
      UpdateUiPhase.ready => <Widget>[
        FilledButton.icon(
          key: installButtonKey,
          onPressed: onInstall,
          icon: const Icon(Icons.system_update, size: 18),
          label: const Text('安装更新'),
        ),
      ],
      UpdateUiPhase.permissionRequired => <Widget>[
        AppPrimaryButton(
          key: permissionButtonKey,
          onPressed: onOpenInstallPermissionSettings,
          label: '打开安装权限设置',
        ),
        OutlinedButton(
          key: installButtonKey,
          onPressed: onInstall,
          child: const Text('重试安装'),
        ),
      ],
      UpdateUiPhase.installing when onResumeSystemInstaller != null => <Widget>[
        OutlinedButton(
          key: resumeInstallerButtonKey,
          onPressed: onResumeSystemInstaller,
          child: const Text('重新打开安装界面'),
        ),
      ],
      UpdateUiPhase.failed when state.canRetry => <Widget>[
        AppPrimaryButton(key: retryButtonKey, onPressed: onRetry, label: '重试'),
      ],
      UpdateUiPhase.blocked when onReviewPendingWork != null => <Widget>[
        AppPrimaryButton(
          key: reviewPendingButtonKey,
          onPressed: onReviewPendingWork,
          label: '去处理未完成的操作',
        ),
      ],
      _ => const <Widget>[],
    };
    final String? message = switch (state.phase) {
      UpdateUiPhase.idle => '手动检查不会中断聊天，也不会自动下载或退出应用。',
      UpdateUiPhase.checking => '正在后台检查，这不会阻塞登录、聊天或收发消息。',
      UpdateUiPhase.available => '下载完成并校验通过后才会出现安装按钮；不会静默下载或自动退出。',
      UpdateUiPhase.downloading => '取消只停止本次下载，不会影响当前正在使用的版本。',
      UpdateUiPhase.verifying => '校验通过后才会出现安装入口。',
      UpdateUiPhase.ready => '安装由系统安装界面完成；BB 不会静默安装，也不会卸载当前应用。',
      UpdateUiPhase.installing => '安装完成后重新打开应用即可使用新版本。',
      UpdateUiPhase.failed => '当前版本仍可正常使用。',
      UpdateUiPhase.blocked when buttons.isEmpty => '等待未完成的操作处理完毕。',
      UpdateUiPhase.unsupported => '首批仅支持 Windows 和 Android。其他平台请按发布页说明手动安装。',
      _ => null,
    };
    final Widget? helper = message == null
        ? null
        : Text(message, style: text.bodySmall);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpacing.sm,
      children: <Widget>[
        if (compact && helper != null) helper,
        ...buttons,
        if (!compact && helper != null) helper,
      ],
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
