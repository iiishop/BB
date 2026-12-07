import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';
import '../../models/voice_call.dart';
import '../../services/voice_call_controller.dart';
import '../../services/voice_media.dart';

class VoiceCallScope extends InheritedNotifier<VoiceCallController> {
  const VoiceCallScope({
    super.key,
    required VoiceCallController calls,
    required super.child,
  }) : super(notifier: calls);

  static VoiceCallController? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<VoiceCallScope>()?.notifier;
}

class VoiceCallLayer extends StatefulWidget {
  const VoiceCallLayer({
    super.key,
    required this.calls,
    required this.child,
    this.navigator,
  });

  final VoiceCallController calls;
  final Widget child;
  final GlobalKey<NavigatorState>? navigator;

  @override
  State<VoiceCallLayer> createState() => _VoiceCallLayerState();
}

class _VoiceCallLayerState extends State<VoiceCallLayer>
    with WidgetsBindingObserver {
  String? _rung;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.calls.addListener(_ring);
  }

  void _ring() {
    final calls = widget.calls;
    final id = calls.incoming && calls.call?.state == VoiceCallState.ringing
        ? calls.call?.id
        : null;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      if (id == null) _rung = null;
      return;
    }
    if (id != null && _rung != id) {
      // The operating system owns audible notification preferences.
      unawaited(SystemSound.play(SystemSoundType.alert));
    }
    _rung = id;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Flutter reports a system permission dialog as inactive. Leave the call
    // in place until the app actually leaves the visible foreground.
    if (state == AppLifecycleState.resumed) {
      widget.calls.setVisible(true);
      _ring();
    }
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      widget.calls.setVisible(false);
    }
  }

  @override
  void dispose() {
    widget.calls.removeListener(_ring);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => VoiceCallScope(
    calls: widget.calls,
    child: ListenableBuilder(
      listenable: widget.calls,
      child: widget.child,
      builder: (context, child) {
        final calls = widget.calls;
        final call = calls.call;
        final mobile = MediaQuery.sizeOf(context).width < 700;
        final ringing = call?.state == VoiceCallState.ringing || calls.inviting;
        final expanded = call != null && !calls.collapsed && !ringing;
        final showRing = ringing && (call != null || calls.inviting);
        final safe = MediaQuery.paddingOf(context);
        final quiet = AppMotion.isReduced(context);
        return CallbackShortcuts(
          bindings: {
            if (expanded)
              const SingleActivator(LogicalKeyboardKey.escape): () =>
                  calls.setCollapsed(true),
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              child!,
              if (mobile && showRing)
                const ModalBarrier(dismissible: false, color: Colors.black26),
              if (showRing)
                Positioned(
                  key: const Key('voice-ringing'),
                  top: mobile ? null : safe.top + 80,
                  bottom: mobile ? safe.bottom : null,
                  right: mobile ? 0 : 20,
                  left: mobile ? 0 : null,
                  child: _CallEntrance(
                    mobile: mobile,
                    quiet: quiet,
                    child: _RingCard(calls: calls, mobile: mobile),
                  ),
                ),
              if (expanded)
                Positioned.fill(
                  key: const Key('voice-expanded'),
                  child: _CallEntrance(
                    mobile: mobile,
                    quiet: quiet,
                    child: mobile
                        ? _CallPanel(
                            calls: calls,
                            mobile: true,
                            navigator: widget.navigator,
                          )
                        : Align(
                            alignment: const Alignment(0.44, 0.10),
                            child: SizedBox(
                              width: 378,
                              height: _desktopPanelHeight(context, calls),
                              child: _CallPanel(
                                calls: calls,
                                mobile: false,
                                navigator: widget.navigator,
                              ),
                            ),
                          ),
                  ),
                ),
              if (calls.collapsed && !calls.hasInlineStrip)
                Positioned(
                  top: safe.top,
                  left: mobile ? 0 : null,
                  right: 0,
                  width: mobile ? null : 390,
                  child: VoiceCallStrip(calls: calls, inline: false),
                ),
              if (calls.error case final error?)
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: safe.bottom + 16,
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: Material(
                      color: AppColors.warningSurface,
                      elevation: 2,
                      borderRadius: BorderRadius.circular(16),
                      child: Padding(
                        padding: const EdgeInsets.only(left: 16),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(child: Text(error)),
                            Semantics(
                              label: '关闭通话提示',
                              child: IconButton(
                                onPressed: calls.dismissError,
                                icon: const Icon(Icons.close),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    ),
  );

  double _desktopPanelHeight(BuildContext context, VoiceCallController calls) {
    final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
    final desired =
        (calls.micUnavailable || calls.weak || calls.relay ? 422 : 330) +
        (scale - 1) * 157;
    return desired
        .clamp(220, (MediaQuery.sizeOf(context).height - 40).clamp(220, 650))
        .toDouble();
  }
}

class _CallEntrance extends StatelessWidget {
  const _CallEntrance({
    required this.mobile,
    required this.quiet,
    required this.child,
  });

  final bool mobile;
  final bool quiet;
  final Widget child;

  @override
  Widget build(BuildContext context) => quiet
      ? child
      : TweenAnimationBuilder(
          duration: AppMotion.frequentState,
          curve: Curves.easeOutCubic,
          tween: Tween<double>(begin: 0, end: 1),
          child: child,
          builder: (context, value, child) => Opacity(
            opacity: value,
            child: Transform.translate(
              offset: Offset(0, (mobile ? 12 : 5) * (1 - value)),
              child: child,
            ),
          ),
        );
}

class _RingCard extends StatelessWidget {
  const _RingCard({required this.calls, required this.mobile});

  final VoiceCallController calls;
  final bool mobile;

  @override
  Widget build(BuildContext context) {
    final inbound = calls.incoming;
    final state = inbound ? '加密语音来电' : '正在呼叫';
    final content = _CallIdentity(
      name: calls.name,
      detail: [state, ?calls.call?.peerDomain].join(' · '),
      size: mobile ? 72 : 40,
    );
    final actions = [
      if (!calls.inviting)
        IconButton.filledTonal(
          tooltip: inbound ? '拒绝来电' : '取消呼叫',
          onPressed: calls.end,
          style: IconButton.styleFrom(
            backgroundColor: AppColors.dangerSurface,
            foregroundColor: AppColors.danger,
          ),
          icon: const Icon(Icons.call_end_rounded),
        ),
      if (inbound)
        FilledButton.icon(
          onPressed: calls.answering ? null : calls.accept,
          icon: const Icon(Icons.call),
          label: const Text('接听'),
        ),
      if (calls.inviting)
        const SizedBox.square(
          dimension: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
    ];
    final height = MediaQuery.sizeOf(context).height;
    return Semantics(
      container: true,
      liveRegion: true,
      label: state,
      child: Material(
        color: AppColors.surface,
        elevation: 4,
        borderRadius: BorderRadius.vertical(
          top: const Radius.circular(22),
          bottom: mobile ? Radius.zero : const Radius.circular(22),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: mobile ? double.infinity : 370,
            maxHeight: height * (mobile ? 0.62 : 0.6),
          ),
          child: SingleChildScrollView(
            padding: EdgeInsets.all(mobile ? 24 : 12),
            child: mobile
                ? ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: (height * 0.49 - 48).clamp(0, double.infinity),
                    ),
                    child: IntrinsicHeight(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            state,
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                          const SizedBox(height: 18),
                          content,
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              const _CallChip(
                                Icons.verified_user_outlined,
                                'DTLS-SRTP',
                              ),
                              if (calls.call?.crossServer == true)
                                const _CallChip(Icons.language, '跨服'),
                            ],
                          ),
                          const Spacer(),
                          const SizedBox(height: 20),
                          if (calls.inviting)
                            const Center(child: CircularProgressIndicator())
                          else
                            Row(
                              children: [
                                Expanded(
                                  child: FilledButton.icon(
                                    onPressed: calls.end,
                                    style: FilledButton.styleFrom(
                                      minimumSize: const Size(48, 50),
                                      backgroundColor: AppColors.dangerSurface,
                                      foregroundColor: AppColors.danger,
                                    ),
                                    icon: const Icon(Icons.call_end_rounded),
                                    label: Text(inbound ? '拒绝' : '取消呼叫'),
                                  ),
                                ),
                                if (inbound) ...[
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: FilledButton.icon(
                                      onPressed: calls.answering
                                          ? null
                                          : calls.accept,
                                      style: FilledButton.styleFrom(
                                        minimumSize: const Size(48, 50),
                                      ),
                                      icon: const Icon(Icons.call),
                                      label: const Text('接听'),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          const SizedBox(height: 8),
                          Text(
                            inbound ? '接听后媒体流由 DTLS-SRTP 保护。' : '等待对方接听，可随时取消。',
                            style: Theme.of(context).textTheme.labelMedium,
                          ),
                        ],
                      ),
                    ),
                  )
                : Row(
                    children: [
                      Expanded(child: content),
                      const SizedBox(width: 8),
                      ...actions,
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

class _CallPanel extends StatelessWidget {
  const _CallPanel({required this.calls, required this.mobile, this.navigator});

  final VoiceCallController calls;
  final bool mobile;
  final GlobalKey<NavigatorState>? navigator;

  Future<void> _devices(BuildContext context, {bool outputs = false}) async {
    final callId = calls.call?.id;
    List<VoiceDevice> devices;
    try {
      devices = await calls.devices();
    } catch (_) {
      devices = [];
    }
    if (!context.mounted || calls.call?.id != callId || callId == null) return;
    if (outputs) devices = devices.where((device) => !device.input).toList();
    final selected = await showDialog<VoiceDevice>(
      context: navigator?.currentState?.overlay?.context ?? context,
      builder: (context) => SimpleDialog(
        title: const Text('音频设备'),
        children: [
          if (devices.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              child: Text('没有可切换的音频设备'),
            ),
          for (final device in devices)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, device),
              child: Text(
                '${device.input ? '输入' : '输出'} · ${device.name.isEmpty ? '系统设备' : device.name}',
              ),
            ),
        ],
      ),
    );
    if (selected != null && calls.call?.id == callId) {
      await calls.select(selected);
    }
  }

  Widget _controlDock(BuildContext context, double contentWidth) {
    final controls = <Widget>[
      _Control(
        Icons.mic_none,
        Icons.mic_off_outlined,
        calls.muted ? '取消静音' : '静音',
        calls.toggleMute,
        active: calls.muted,
      ),
      _Control(
        Icons.volume_up_outlined,
        Icons.volume_up,
        '扬声器',
        calls.canSwitchSpeaker
            ? calls.toggleSpeaker
            : () => _devices(context, outputs: true),
        active: calls.speaker,
      ),
      _Control(
        Icons.headphones_outlined,
        Icons.headphones,
        '音频设备',
        () => _devices(context),
      ),
      if (!mobile)
        const _Control(
          Icons.videocam_outlined,
          Icons.videocam_outlined,
          '视频 · 待上线',
          null,
        ),
    ];
    final width = (contentWidth - 14) / 3;
    return Wrap(
      spacing: 7,
      runSpacing: 7,
      children: [
        for (final control in controls)
          if (mobile && width >= 90)
            SizedBox(width: width, child: control)
          else
            control,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final call = calls.call!;
    final status = call.state == VoiceCallState.active && calls.encrypted
        ? '通话中'
        : (call.connectedAt == null ? '正在连接' : '正在重连');
    final color = mobile ? AppColors.paper : AppColors.surface;
    return Material(
      color: color,
      elevation: mobile ? 0 : 5,
      borderRadius: mobile ? null : BorderRadius.circular(22),
      child: SafeArea(
        top: mobile,
        bottom: mobile,
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: EdgeInsets.all(mobile ? 22 : 16),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: mobile
                    ? (constraints.maxHeight - 44).clamp(0, double.infinity)
                    : 0,
              ),
              child: IntrinsicHeight(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (mobile)
                      Row(
                        children: [
                          TextButton.icon(
                            onPressed: () => calls.setCollapsed(true),
                            icon: const Icon(Icons.keyboard_arrow_down),
                            label: const Text('收起'),
                          ),
                          const Expanded(
                            child: Text(
                              '加密语音通话',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (calls.encrypted)
                            const Tooltip(
                              message: 'DTLS-SRTP 已加密',
                              child: Icon(
                                Icons.verified_user_outlined,
                                color: AppColors.accent,
                              ),
                            ),
                        ],
                      ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: _CallIdentity(
                            name: calls.name,
                            detail:
                                call.peerDomain ??
                                (call.crossServer ? '跨服' : '同服'),
                            size: mobile ? 116 : 50,
                            extra: mobile ? _Duration(calls, status) : null,
                          ),
                        ),
                        if (!mobile) ...[
                          IconButton(
                            tooltip: '通话更多选项',
                            onPressed: () => _devices(context),
                            icon: const Icon(Icons.more_horiz),
                          ),
                          IconButton(
                            tooltip: '收起通话面板',
                            onPressed: () => calls.setCollapsed(true),
                            icon: const Icon(Icons.keyboard_arrow_down),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _CallChip(
                          Icons.verified_user_outlined,
                          calls.encrypted ? 'DTLS-SRTP 已加密' : 'DTLS-SRTP',
                        ),
                        if (call.crossServer)
                          const _CallChip(Icons.language, '跨服'),
                        if (calls.encrypted)
                          _CallChip(
                            calls.relay ? Icons.alt_route : Icons.link,
                            calls.relay ? '经中继' : '直连',
                          ),
                        if (calls.weak)
                          const _CallChip(
                            Icons.signal_cellular_alt_1_bar,
                            '弱网',
                          ),
                      ],
                    ),
                    if (!mobile) ...[
                      const SizedBox(height: 12),
                      _Duration(calls, status),
                    ],
                    if ((mobile ? calls.recentMessage : null)
                        case final message?) ...[
                      const Divider(height: 30),
                      Text(
                        '最近一条消息',
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                      Text(
                        message,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                    if (calls.micUnavailable)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Material(
                          color: AppColors.warningSurface,
                          borderRadius: BorderRadius.circular(12),
                          child: Padding(
                            padding: const EdgeInsets.all(10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('麦克风未获授权或设备不可用。请在系统设置中检查权限。'),
                                Wrap(
                                  children: [
                                    TextButton(
                                      onPressed: calls.retryMicrophone,
                                      child: const Text('重新授权'),
                                    ),
                                    TextButton(
                                      onPressed: calls.listenOnly,
                                      child: const Text('仅收听'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    if (calls.weak || calls.relay)
                      Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Text(
                          calls.weak ? '网络较弱，声音可能断续。' : '服务器转发加密后的媒体流。',
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                      ),
                    if (calls.publicTurnAvailable)
                      Padding(
                        padding: const EdgeInsets.only(top: AppSpacing.sm),
                        child: Text(
                          VoiceCallController.publicTurnNotice,
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                      ),
                    if (mobile) const Spacer(),
                    const SizedBox(height: 12),
                    _controlDock(
                      context,
                      constraints.maxWidth - (mobile ? 44 : 32),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.danger,
                          foregroundColor: AppColors.onAccent,
                          minimumSize: const Size(48, 48),
                        ),
                        icon: const Icon(Icons.call_end_rounded),
                        label: const Text('挂断'),
                        onPressed: calls.end,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (!mobile)
                      Text(
                        calls.deviceSummary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                    Text(
                      mobile ? '挂断后会保存一条通话记录到聊天。' : '媒体流由 DTLS-SRTP 保护。',
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CallIdentity extends StatelessWidget {
  const _CallIdentity({
    required this.name,
    required this.detail,
    required this.size,
    this.extra,
  });

  final String name;
  final String detail;
  final double size;
  final Widget? extra;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      _CallAvatar(name: name, size: size),
      const SizedBox(width: 10),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Tooltip(
              message: name,
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            Tooltip(
              message: detail,
              child: Text(
                detail,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
            ?extra,
          ],
        ),
      ),
    ],
  );
}

class _CallAvatar extends StatelessWidget {
  const _CallAvatar({required this.name, required this.size});

  final String name;
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: CircleAvatar(
      backgroundColor: AppColors.accentSoft,
      foregroundColor: AppColors.accentDeep,
      child: name.isEmpty
          ? const Icon(Icons.person)
          : FittedBox(
              child: Text(
                name.characters.first,
                style: TextStyle(
                  fontSize: size * 0.38,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
    ),
  );
}

class _Duration extends StatelessWidget {
  const _Duration(this.calls, this.status);

  final VoiceCallController calls;
  final String status;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text(
        voiceDuration(calls.durationSeconds),
        style: Theme.of(context).textTheme.headlineSmall?.copyWith(
          fontSize: 28,
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      Text(status, style: Theme.of(context).textTheme.labelMedium),
    ],
  );
}

class _CallChip extends StatelessWidget {
  const _CallChip(this.icon, this.label);

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: AppColors.accentSoft,
      borderRadius: BorderRadius.circular(16),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 8),
      child: Text.rich(
        TextSpan(
          children: [
            WidgetSpan(
              child: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Icon(icon, size: 13, color: AppColors.accentDeep),
              ),
            ),
            TextSpan(text: label),
          ],
        ),
        style: Theme.of(context).textTheme.labelMedium,
      ),
    ),
  );
}

class _Control extends StatelessWidget {
  const _Control(
    this.icon,
    this.activeIcon,
    this.label,
    this.onTap, {
    this.active = false,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final VoidCallback? onTap;
  final bool active;

  @override
  Widget build(BuildContext context) => OutlinedButton(
    onPressed: onTap,
    style: OutlinedButton.styleFrom(
      backgroundColor: active ? AppColors.accentSoft : AppColors.surface,
      side: const BorderSide(color: AppColors.border),
      minimumSize: const Size(68, 54),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(active ? activeIcon : icon, size: 19),
        const SizedBox(height: 3),
        Text(label, style: Theme.of(context).textTheme.labelSmall),
      ],
    ),
  );
}

class VoiceCallStrip extends StatefulWidget {
  const VoiceCallStrip({super.key, required this.calls, this.inline = true});

  final VoiceCallController calls;
  final bool inline;

  @override
  State<VoiceCallStrip> createState() => _VoiceCallStripState();
}

class _VoiceCallStripState extends State<VoiceCallStrip> {
  bool _registered = false;
  VoiceCallController get calls => widget.calls;

  @override
  void initState() {
    super.initState();
    if (widget.inline) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _registered = true;
        calls.inlineStripMounted(true);
      });
    }
  }

  @override
  void dispose() {
    if (_registered) {
      final owner = calls;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        owner.inlineStripMounted(false);
      });
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Material(
    color: AppColors.surface,
    child: SizedBox(
      height: 48,
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: () => calls.setCollapsed(false),
              child: Row(
                children: [
                  const SizedBox(width: 10),
                  const Icon(Icons.circle, color: AppColors.success, size: 7),
                  const SizedBox(width: 6),
                  _CallAvatar(name: calls.name, size: 26),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      calls.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    voiceDuration(calls.durationSeconds),
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                  const SizedBox(width: 5),
                  if (calls.encrypted)
                    const Tooltip(
                      message: '已加密',
                      child: Icon(Icons.verified_user_outlined, size: 15),
                    ),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: calls.muted ? '取消静音' : '静音',
            onPressed: calls.toggleMute,
            icon: Icon(calls.muted ? Icons.mic_off_outlined : Icons.mic_none),
          ),
          IconButton(
            tooltip: '挂断',
            color: AppColors.danger,
            onPressed: calls.end,
            icon: const Icon(Icons.call_end_rounded),
          ),
          IconButton(
            tooltip: '展开通话',
            onPressed: () => calls.setCollapsed(false),
            icon: const Icon(Icons.keyboard_arrow_up),
          ),
        ],
      ),
    ),
  );
}

class VoiceRecordBubble extends StatelessWidget {
  const VoiceRecordBubble({
    super.key,
    required this.record,
    required this.time,
    required this.onCall,
  });

  final VoiceCallRecord record;
  final String time;
  final VoidCallback? onCall;

  @override
  Widget build(BuildContext context) {
    final reason = switch (record.reason) {
      VoiceCallEnd.completed => '已接通',
      VoiceCallEnd.missed => record.outgoing ? '未接听' : '未接来电',
      VoiceCallEnd.rejected => record.outgoing ? '对方已拒绝' : '已拒绝',
      VoiceCallEnd.cancelled => '已取消',
    };
    final label = '${record.outgoing ? '呼出' : '呼入'} · $reason';
    final shape = BorderRadius.circular(17);
    return Align(
      alignment: record.outgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
        child: Material(
          color: record.outgoing ? AppColors.bubbleMine : AppColors.bubblePeer,
          borderRadius: shape,
          child: InkWell(
            borderRadius: shape,
            onTap: onCall,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 5,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Icon(
                          record.outgoing
                              ? Icons.call_made
                              : Icons.call_received,
                          size: 15,
                        ),
                        Text(
                          label,
                          style: Theme.of(context).textTheme.labelLarge,
                        ),
                        if (record.duration case final duration?)
                          Text(
                            voiceDuration(duration),
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                        if (onCall != null)
                          const Tooltip(
                            message: '回拨',
                            child: Icon(Icons.call_outlined, size: 16),
                          ),
                      ],
                    ),
                    Text(
                      record.duration == null ? time : 'DTLS-SRTP 已加密 · $time',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String voiceDuration(int seconds) =>
    '${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
