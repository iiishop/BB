import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';
import '../../models/voice_call.dart';
import '../../services/voice_call_controller.dart';
import '../../services/voice_media.dart';
import '../widgets/app_rolling_counter.dart';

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
  DialogRoute<void>? _panel;
  ({bool ringing, String? id})? _presentation;
  bool _syncQueued = false;

  NavigatorState? get _navigator =>
      widget.navigator?.currentState ?? Navigator.maybeOf(context);

  static AnimationStyle _animation(BuildContext context) =>
      AppMotion.isReduced(context)
      ? AnimationStyle.noAnimation
      : const AnimationStyle(
          duration: AppMotion.dialogEnter,
          reverseDuration: AppMotion.dialogExit,
        );

  void _queueSync() {
    if (_syncQueued) return;
    _syncQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncQueued = false;
      if (mounted) _syncRoute();
    });
  }

  void _syncRoute() {
    final nav = _navigator;
    if (nav == null) return;
    final calls = widget.calls;
    final mobile = MediaQuery.sizeOf(context).width < 700;
    final ringing =
        calls.inviting || calls.call?.state == VoiceCallState.ringing;
    final detail = calls.call != null && !ringing && !calls.collapsed;
    final next = detail || (mobile && ringing)
        ? (ringing: ringing, id: ringing ? null : calls.call!.id)
        : null;
    if (_presentation == next) return;
    _presentation = next;
    _remove(_panel);
    _panel = null;
    if (next == null) return;

    final route = DialogRoute<void>(
      context: context,
      barrierColor: next.ringing ? Colors.black26 : Colors.transparent,
      barrierDismissible: false,
      traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
      animationStyle: _animation(context),
      builder: (_) => ListenableBuilder(
        listenable: calls,
        builder: (context, _) {
          if (next.ringing) {
            return PopScope(
              canPop: false,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  key: const Key('voice-ringing'),
                  width: double.infinity,
                  child: _RingCard(calls: calls, mobile: true),
                ),
              ),
            );
          }
          if (calls.call?.id != next.id) return const SizedBox.shrink();
          final mobile = MediaQuery.sizeOf(context).width < 700;
          return CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): () {
                if (ModalRoute.isCurrentOf(context) == true) {
                  unawaited(Navigator.maybePop(context));
                }
              },
            },
            child: Padding(
              padding: mobile
                  ? EdgeInsets.zero
                  : EdgeInsets.fromLTRB(
                      AppSpacing.md,
                      MediaQuery.sizeOf(context).height < 440
                          ? AppSpacing.md
                          : AppSpacing.xxxl,
                      AppSpacing.md,
                      AppSpacing.md,
                    ),
              child: Align(
                alignment: mobile
                    ? Alignment.center
                    : const Alignment(0.44, -1),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: mobile ? double.infinity : 410,
                  ),
                  child: _CallPanel(
                    key: const Key('voice-expanded'),
                    calls: calls,
                    mobile: mobile,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
    _panel = route;
    unawaited(
      nav.push(route).whenComplete(() {
        if (!mounted || !identical(_panel, route)) return;
        _panel = null;
        _presentation = null;
        if (!next.ringing && calls.call?.id == next.id) {
          calls.setCollapsed(true);
        }
      }),
    );
  }

  void _remove(Route<dynamic>? route) {
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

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
    child: Overlay.wrap(
      child: ListenableBuilder(
        listenable: widget.calls,
        child: widget.child,
        builder: (context, child) {
          _queueSync();
          final calls = widget.calls;
          final mobile = MediaQuery.sizeOf(context).width < 700;
          final ringing =
              calls.inviting || calls.call?.state == VoiceCallState.ringing;
          final safe = MediaQuery.paddingOf(context);
          final collapsed = calls.collapsed && !ringing;
          return Column(
            children: [
              if (collapsed)
                SafeArea(bottom: false, child: VoiceCallStrip(calls: calls)),
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    MediaQuery.removePadding(
                      context: context,
                      removeTop: collapsed,
                      child: child!,
                    ),
                    if (!mobile && ringing)
                      Positioned(
                        key: const Key('voice-ringing'),
                        top:
                            safe.top +
                            (MediaQuery.sizeOf(context).height * 0.25)
                                .clamp(0, 80)
                                .toDouble(),
                        right: 20,
                        child: _CallEntrance(
                          mobile: false,
                          quiet: AppMotion.isReduced(context),
                          child: _RingCard(calls: calls, mobile: false),
                        ),
                      ),
                    if (calls.call == null || collapsed)
                      if (calls.error case final message?)
                        Positioned(
                          left: 16,
                          right: 16,
                          bottom: safe.bottom + 16,
                          child: Align(
                            alignment: Alignment.bottomCenter,
                            child: _CallError(message: message, calls: calls),
                          ),
                        ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    ),
  );
}

class _CallError extends StatelessWidget {
  const _CallError({required this.message, required this.calls});

  final String message;
  final VoiceCallController calls;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Material(
      color: AppColors.warningSurface,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.only(left: 12),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(child: Text(message)),
            IconButton(
              tooltip: '关闭通话提示',
              onPressed: calls.dismissError,
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      ),
    ),
  );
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

class _DevicePicker extends StatefulWidget {
  const _DevicePicker({
    super.key,
    required this.calls,
    required this.outputs,
    required this.onSelected,
  });
  final VoiceCallController calls;
  final bool outputs;
  final ValueChanged<VoiceDevice> onSelected;

  @override
  State<_DevicePicker> createState() => _DevicePickerState();
}

class _DevicePickerState extends State<_DevicePicker> {
  late Future<List<VoiceDevice>> _devices = widget.calls.devices();

  @override
  Widget build(BuildContext context) => Material(
    key: const Key('voice-inline-devices'),
    color: AppColors.navShelf,
    borderRadius: BorderRadius.circular(AppRadius.media),
    clipBehavior: Clip.antiAlias,
    child: SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.all(AppSpacing.sm),
      child: FutureBuilder<List<VoiceDevice>>(
        future: _devices,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Row(
              children: [
                SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(),
                ),
                SizedBox(width: 12),
                Flexible(child: Text('正在读取音频设备')),
              ],
            );
          }
          if (snapshot.hasError) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('无法读取音频设备'),
                TextButton(
                  onPressed: () =>
                      setState(() => _devices = widget.calls.devices()),
                  child: const Text('重试'),
                ),
              ],
            );
          }
          final devices = snapshot.data!.where(
            (device) => !widget.outputs || !device.input,
          );
          if (devices.isEmpty) return const Text('没有可切换的音频设备');
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final device in devices)
                ListTile(
                  selected: widget.calls.isSelectedDevice(device),
                  title: Text(
                    '${device.input ? '输入' : '输出'} · ${device.name.isEmpty ? '系统设备' : device.name}',
                  ),
                  trailing: widget.calls.isSelectedDevice(device)
                      ? const Icon(Icons.check, semanticLabel: '已选')
                      : null,
                  onTap: () => widget.onSelected(device),
                ),
            ],
          );
        },
      ),
    ),
  );
}

class _CallPanel extends StatefulWidget {
  const _CallPanel({super.key, required this.calls, required this.mobile});

  final VoiceCallController calls;
  final bool mobile;

  @override
  State<_CallPanel> createState() => _CallPanelState();
}

class _CallPanelState extends State<_CallPanel>
    with SingleTickerProviderStateMixin {
  final _deviceFocus = FocusNode();
  final _outputFocus = FocusNode();
  late final AnimationController _picker = AnimationController(
    vsync: this,
    duration: AppMotion.local,
    reverseDuration: AppMotion.popoverExit,
  );
  late final Animation<double> _pickerProgress = _picker.drive(
    CurveTween(curve: AppMotion.out),
  );
  bool _devicesOpen = false;
  bool _outputs = false;

  VoiceCallController get calls => widget.calls;
  bool get mobile => widget.mobile;
  FocusNode get _trigger => _outputs ? _outputFocus : _deviceFocus;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.isReduced(context)) _picker.value = _devicesOpen ? 1 : 0;
  }

  void _devices({required bool outputs}) {
    if (_devicesOpen && _outputs == outputs) {
      _closeDevices();
      return;
    }
    setState(() {
      _outputs = outputs;
      _devicesOpen = true;
    });
    _trigger.requestFocus();
    if (AppMotion.isReduced(context)) {
      _picker.value = 1;
    } else {
      _picker.forward();
    }
  }

  void _closeDevices() {
    setState(() => _devicesOpen = false);
    _trigger.requestFocus();
    if (AppMotion.isReduced(context)) {
      _picker.value = 0;
    } else {
      _picker.reverse();
    }
  }

  @override
  void dispose() {
    _picker.dispose();
    _deviceFocus.dispose();
    _outputFocus.dispose();
    super.dispose();
  }

  Widget _inlineDevices(double maxHeight, {required int flex}) =>
      AnimatedBuilder(
        key: const Key('voice-inline-device-slot'),
        animation: _picker,
        child: ExcludeFocus(
          excluding: !_devicesOpen,
          child: IgnorePointer(
            ignoring: !_devicesOpen,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: _DevicePicker(
                key: ValueKey(_outputs),
                calls: calls,
                outputs: _outputs,
                onSelected: (device) {
                  _closeDevices();
                  unawaited(calls.select(device));
                },
              ),
            ),
          ),
        ),
        builder: (context, child) {
          if (_picker.isDismissed && !_devicesOpen) {
            return const SizedBox.shrink();
          }
          // Allocate the picker after the dock and hang-up control have been measured.
          return Flexible(
            flex: flex,
            child: SizeTransition(
              key: const Key('voice-inline-device-transition'),
              sizeFactor: _pickerProgress,
              alignment: Alignment.topCenter,
              child: FadeTransition(opacity: _pickerProgress, child: child),
            ),
          );
        },
      );

  Widget _controlDock(double contentWidth, {required bool compact}) {
    final controls = <Widget>[
      _Control(
        Icons.mic_none,
        Icons.mic_off_outlined,
        calls.muted ? '取消静音' : '静音',
        calls.toggleMute,
        active: calls.muted,
        compact: compact,
      ),
      _Control(
        Icons.volume_up_outlined,
        Icons.volume_up,
        '扬声器',
        !calls.audioReady || calls.routingAudio
            ? null
            : calls.canSwitchSpeaker
            ? calls.toggleSpeaker
            : () => _devices(outputs: true),
        focusNode: _outputFocus,
        active: calls.speaker,
        compact: compact,
      ),
      _Control(
        Icons.headphones_outlined,
        Icons.headphones,
        '音频设备',
        calls.audioReady && !calls.routingAudio
            ? () => _devices(outputs: false)
            : null,
        focusNode: _deviceFocus,
        compact: compact,
      ),
      if (compact) ...[
        IconButton(
          tooltip: '收起通话面板',
          onPressed: () => calls.setCollapsed(true),
          icon: const Icon(Icons.keyboard_arrow_down),
        ),
        IconButton.filled(
          tooltip: '挂断',
          onPressed: calls.end,
          style: IconButton.styleFrom(backgroundColor: AppColors.danger),
          icon: const Icon(Icons.call_end_rounded),
        ),
      ],
    ];
    final width = (contentWidth - 14) / 3;
    return Wrap(
      spacing: 7,
      runSpacing: 7,
      children: [
        for (final control in controls)
          if (!compact && mobile && width >= 90)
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
    final theme = Theme.of(context).textTheme;
    final duration = _Duration(calls, status);
    return PopScope<void>(
      canPop: !_devicesOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _devicesOpen) _closeDevices();
      },
      child: Material(
        color: color,
        elevation: mobile ? 0 : 5,
        borderRadius: mobile ? null : BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // Leave room for the labeled actions and a readable details area at 2×.
            final compact =
                constraints.maxHeight < 224 || constraints.maxWidth < 320;
            final bool short = constraints.maxHeight < 320;
            final padding = short ? AppSpacing.sm : AppSpacing.md;
            final collapse = IconButton(
              tooltip: '收起通话面板',
              onPressed: () => calls.setCollapsed(true),
              icon: const Icon(Icons.keyboard_arrow_down),
            );
            final hangUp = FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.danger,
                foregroundColor: AppColors.onAccent,
                minimumSize: const Size(48, 48),
              ),
              icon: const Icon(Icons.call_end_rounded),
              label: const Text('挂断'),
              onPressed: calls.end,
            );
            return Padding(
              padding: EdgeInsets.all(padding),
              child: Column(
                mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!compact && !short)
                    Row(
                      children: [
                        const Expanded(child: Text('语音通话')),
                        collapse,
                      ],
                    ),
                  Flexible(
                    fit: mobile ? FlexFit.tight : FlexFit.loose,
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (calls.error case final error?)
                            _CallError(message: error, calls: calls),
                          if (!calls.audioReady) const Text('正在准备音频设备'),
                          if (calls.routingAudio) const Text('正在切换音频设备'),
                          _CallIdentity(
                            name: calls.name,
                            detail:
                                call.peerDomain ??
                                (call.crossServer ? '跨服' : '同服'),
                            size: mobile ? 72 : 50,
                          ),
                          const SizedBox(height: 12),
                          duration,
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              if (calls.encrypted)
                                const _CallChip(
                                  Icons.verified_user_outlined,
                                  'DTLS-SRTP 已加密',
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
                              if (calls.isListenOnly)
                                const _CallChip(Icons.hearing, '仅收听'),
                            ],
                          ),
                          if ((mobile ? calls.recentMessage : null)
                              case final message?) ...[
                            const Divider(height: 24),
                            Text('最近一条消息', style: theme.labelMedium),
                            Text(
                              message,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                          if (calls.micUnavailable) ...[
                            const SizedBox(height: 8),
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
                          if (calls.weak || calls.relay)
                            Text(
                              calls.weak ? '网络较弱，声音可能断续。' : '服务器转发加密后的媒体流。',
                              style: theme.labelMedium,
                            ),
                          if (calls.publicTurnAvailable)
                            Text(
                              VoiceCallController.publicTurnNotice,
                              style: theme.labelMedium,
                            ),
                          if (!mobile)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Text(
                                calls.deviceSummary,
                                style: theme.labelMedium,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  _controlDock(
                    constraints.maxWidth - padding * 2,
                    compact: compact,
                  ),
                  _inlineDevices(
                    constraints.maxHeight * 0.40,
                    flex: constraints.maxHeight < 420 ? 3 : 1,
                  ),
                  if (!compact) ...[
                    const SizedBox(height: AppSpacing.sm),
                    if (short)
                      Row(
                        children: [
                          Expanded(child: hangUp),
                          const SizedBox(width: AppSpacing.sm),
                          collapse,
                        ],
                      )
                    else
                      hangUp,
                  ],
                ],
              ),
            );
          },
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
  });

  final String name;
  final String detail;
  final double size;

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
      AppRollingCounter(
        value: calls.durationSeconds,
        format: voiceDuration,
        reserve: '000:00',
        style: Theme.of(context).textTheme.headlineSmall
            ?.copyWith(fontSize: 28, fontWeight: FontWeight.w700),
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
    this.focusNode,
    this.compact = false,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final VoidCallback? onTap;
  final bool active;
  final FocusNode? focusNode;
  final bool compact;

  @override
  Widget build(BuildContext context) => compact
      ? IconButton.filledTonal(
          focusNode: focusNode,
          style: IconButton.styleFrom(
            backgroundColor: active ? AppColors.accentSoft : AppColors.navShelf,
            foregroundColor: active ? AppColors.accentDeep : AppColors.ink,
          ),
          tooltip: label,
          onPressed: onTap,
          isSelected: active,
          icon: Icon(icon),
          selectedIcon: Icon(activeIcon),
        )
      : OutlinedButton(
          focusNode: focusNode,
          onPressed: onTap,
          style: OutlinedButton.styleFrom(
            backgroundColor: active ? AppColors.accentSoft : AppColors.navShelf,
            side: BorderSide.none,
            minimumSize: const Size(68, 54),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(13),
            ),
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

class VoiceCallStrip extends StatelessWidget {
  const VoiceCallStrip({super.key, required this.calls});

  final VoiceCallController calls;

  @override
  Widget build(BuildContext context) => Material(
    color: AppColors.navShelf,
    child: Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xs,
      ),
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.media),
              onTap: () => calls.setCollapsed(false),
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xs),
                child: Row(
                  children: [
                    _CallAvatar(name: calls.name, size: 32),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            calls.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          Wrap(
                            spacing: AppSpacing.xs,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Icon(
                                calls.encrypted
                                    ? Icons.verified_user_outlined
                                    : Icons.call_outlined,
                                color: calls.encrypted
                                    ? AppColors.success
                                    : AppColors.inkMuted,
                                size: AppSpacing.md,
                                semanticLabel: calls.encrypted
                                    ? '通话中，已加密'
                                    : calls.call?.connectedAt == null
                                    ? '正在连接'
                                    : '正在重连',
                              ),
                              AppRollingCounter(
                                value: calls.durationSeconds,
                                format: voiceDuration,
                                reserve: '000:00',
                                style: Theme.of(context).textTheme.labelMedium,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          IconButton.filledTonal(
            tooltip: calls.muted ? '取消静音' : '静音',
            onPressed: calls.toggleMute,
            isSelected: calls.muted,
            icon: const Icon(Icons.mic_none),
            selectedIcon: const Icon(Icons.mic_off_outlined),
          ),
          const SizedBox(width: AppSpacing.xs),
          IconButton.filled(
            tooltip: '挂断',
            style: IconButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: calls.end,
            icon: const Icon(Icons.call_end_rounded),
          ),
          IconButton(
            tooltip: '展开通话',
            autofocus: true,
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
