import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/widget_previews.dart';

import '../../app.dart';
import '../../models/conversation_models.dart';
import '../../models/os_notification.dart';
import '../../services/notification_preferences.dart';
import '../../services/notification_runtime.dart';

class NotificationScope extends InheritedWidget {
  const NotificationScope({
    super.key,
    required this.runtime,
    required super.child,
  });
  final NotificationRuntime? runtime;

  static NotificationRuntime? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<NotificationScope>()?.runtime;

  @override
  bool updateShouldNotify(NotificationScope oldWidget) =>
      runtime != oldWidget.runtime;
}

class OsNotificationSettingsPage extends StatelessWidget {
  const OsNotificationSettingsPage({super.key, required this.runtime});
  final NotificationRuntime runtime;

  @override
  Widget build(BuildContext context) {
    final preferences = runtime.preferences;
    return Scaffold(
      backgroundColor: AppColors.paper,
      appBar: AppBar(
        title: const Text('通知设置'),
        backgroundColor: AppColors.paper,
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListenableBuilder(
              listenable: preferences,
              builder: (context, _) {
                if (!preferences.settingsLoaded &&
                    preferences.settingsError == null) {
                  return const Center(child: CircularProgressIndicator());
                }
                return ListView(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  children: [
                    if (preferences.settingsError case final error?)
                      ListTile(
                        title: Text(error),
                        trailing: TextButton(
                          onPressed: preferences.settingsLoaded
                              ? null
                              : preferences.loadSettings,
                          child: const Text('重试'),
                        ),
                      ),
                    if (preferences.settingsLoaded)
                      NotificationSettingsControls(
                        settings: preferences.settings,
                        pending: preferences.savingSettings,
                        onChanged: preferences.saveSettings,
                      ),
                    AndroidNotificationGuidance(
                      runtime: runtime,
                      embedded: false,
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class NotificationSettingsControls extends StatelessWidget {
  const NotificationSettingsControls({
    super.key,
    required this.settings,
    required this.pending,
    required this.onChanged,
  });

  final NotificationSettings settings;
  final bool pending;
  final ValueChanged<NotificationSettings> onChanged;

  Widget _category(NotifyCategory category) => SwitchListTile(
    title: Text(category.label),
    value: !settings.disabled.contains(category),
    onChanged:
        pending ||
            !settings.enabled ||
            (category.isSpace && !settings.spaceEnabled)
        ? null
        : (enabled) {
            final disabled = {...settings.disabled};
            if (enabled) {
              disabled.remove(category);
            } else {
              disabled.add(category);
            }
            onChanged(
              NotificationSettings(
                enabled: settings.enabled,
                hideDetails: settings.hideDetails,
                spaceEnabled: settings.spaceEnabled,
                disabled: disabled,
              ),
            );
          },
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SwitchListTile(
        title: const Text('系统通知'),
        value: settings.enabled,
        onChanged: pending
            ? null
            : (enabled) => onChanged(
                NotificationSettings(
                  enabled: enabled,
                  hideDetails: settings.hideDetails,
                  spaceEnabled: settings.spaceEnabled,
                  disabled: settings.disabled,
                ),
              ),
      ),
      SwitchListTile(
        title: const Text('隐藏通知详情'),
        subtitle: const Text('系统通知只显示类型'),
        value: settings.hideDetails,
        onChanged: pending
            ? null
            : (hidden) => onChanged(
                NotificationSettings(
                  enabled: settings.enabled,
                  hideDetails: hidden,
                  spaceEnabled: settings.spaceEnabled,
                  disabled: settings.disabled,
                ),
              ),
      ),
      const SizedBox(height: AppSpacing.lg),
      for (final category in NotifyCategory.values.where(
        (category) => !category.isSpace,
      ))
        _category(category),
      SwitchListTile(
        title: const Text('BB 空间互动'),
        value: settings.spaceEnabled,
        onChanged: pending || !settings.enabled
            ? null
            : (enabled) {
                onChanged(
                  NotificationSettings(
                    enabled: settings.enabled,
                    hideDetails: settings.hideDetails,
                    spaceEnabled: enabled,
                    disabled: settings.disabled,
                  ),
                );
              },
      ),
      for (final category in NotifyCategory.values.where(
        (category) => category.isSpace,
      ))
        _category(category),
    ],
  );
}

@Preview(name: '通知设置', size: Size(390, 844))
Widget previewNotificationSettings() => MaterialApp(
  theme: buildAppTheme(),
  home: Scaffold(
    appBar: AppBar(title: const Text('通知设置')),
    body: const SingleChildScrollView(child: _NotificationSettingsPreview()),
  ),
);

class _NotificationSettingsPreview extends StatefulWidget {
  const _NotificationSettingsPreview();
  @override
  State<_NotificationSettingsPreview> createState() =>
      _NotificationSettingsPreviewState();
}

class _NotificationSettingsPreviewState
    extends State<_NotificationSettingsPreview> {
  NotificationSettings settings = const NotificationSettings();
  @override
  Widget build(BuildContext context) => NotificationSettingsControls(
    settings: settings,
    pending: false,
    onChanged: (value) => setState(() => settings = value),
  );
}

class ConversationMuteControl extends StatefulWidget {
  const ConversationMuteControl({
    super.key,
    required this.preferences,
    required this.conversation,
  });
  final NotificationPreferences preferences;
  final ConversationRef conversation;

  @override
  State<ConversationMuteControl> createState() =>
      _ConversationMuteControlState();
}

class _ConversationMuteControlState extends State<ConversationMuteControl> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(widget.preferences.load(widget.conversation, refresh: true));
      }
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.preferences,
    builder: (context, _) {
      final preferences = widget.preferences;
      final ref = widget.conversation;
      final error = preferences.error(ref);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            title: const Text('消息免打扰'),
            subtitle: error != null
                ? Text(error)
                : !preferences.loaded(ref)
                ? const Text('正在读取设置…')
                : null,
            value: preferences.muted(ref),
            onChanged: !preferences.loaded(ref) || preferences.loading(ref)
                ? null
                : (muted) => unawaited(preferences.setMuted(ref, muted)),
          ),
          if (error != null && !preferences.loaded(ref))
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                onPressed: () => unawaited(preferences.load(ref)),
                child: const Text('重试'),
              ),
            ),
        ],
      );
    },
  );
}

class AndroidNotificationGuidance extends StatelessWidget {
  const AndroidNotificationGuidance({
    super.key,
    required this.runtime,
    this.embedded = true,
  });
  final NotificationRuntime runtime;
  final bool embedded;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: runtime.permissionChanges,
    builder: (context, _, child) {
      final permissions = runtime.permissionState;
      if (permissions == null ||
          permissions.isEmpty ||
          (embedded &&
              (runtime.guidanceDismissed ||
                  permissions.values.every((granted) => granted)))) {
        return const SizedBox.shrink();
      }
      return Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Android 通知权限',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: AppSpacing.xs),
            const Text('可为后台消息和锁屏来电开启系统权限。部分设备还需在应用设置中允许自启动。'),
            Wrap(
              spacing: AppSpacing.sm,
              children: [
                if (permissions['notifications'] != true)
                  TextButton(
                    onPressed: () => runtime.platform.requestAndroidPermission(
                      'notifications',
                    ),
                    child: const Text('允许通知'),
                  ),
                if (permissions['fullscreen'] != true)
                  TextButton(
                    onPressed: () =>
                        runtime.platform.requestAndroidPermission('fullscreen'),
                    child: const Text('锁屏来电'),
                  ),
                if (permissions['battery'] != true)
                  TextButton(
                    onPressed: () =>
                        runtime.platform.requestAndroidPermission('battery'),
                    child: const Text('电池优化'),
                  ),
                TextButton(
                  onPressed: () =>
                      runtime.platform.requestAndroidPermission('app'),
                  child: const Text('应用设置'),
                ),
                if (embedded)
                  TextButton(
                    onPressed: runtime.dismissGuidance,
                    child: const Text('暂时跳过'),
                  ),
              ],
            ),
          ],
        ),
      );
    },
  );
}
