import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../models/profile_models.dart';
import '../../services/profile_service.dart';
import '../../services/avatar_reads.dart';
import '../widgets/app_status.dart';
import '../widgets/profile_avatar.dart';
import 'profile_artwork.dart';
import 'profile_panel.dart';

/// Content shared by group details and fallback details surfaces.
class ProfileDetails extends StatelessWidget {
  const ProfileDetails({
    super.key,
    required this.title,
    required this.name,
    required this.numberLabel,
    required this.number,
    required this.description,
    this.avatar,
    this.children = const <Widget>[],
  });

  final String title;
  final String name;
  final String numberLabel;
  final String number;
  final String description;
  final Uint8List? avatar;
  final List<Widget> children;

  static const Key closeButtonKey = Key('profile-details-close');

  @override
  Widget build(BuildContext context) {
    final List<Widget> bodyItems = <Widget>[
      Align(
        alignment: Alignment.centerLeft,
        child: ProfileAvatar(
          bytes: avatar,
          size: 80,
          semanticLabel: '$title头像',
        ),
      ),
      const SizedBox(height: AppSpacing.lg),
      Text(name, style: Theme.of(context).textTheme.headlineMedium),
      const SizedBox(height: AppSpacing.sm),
      SelectableText(
        '$numberLabel $number',
        style: Theme.of(context).textTheme.bodySmall,
      ),
      const SizedBox(height: AppSpacing.lg),
      Text(description.isEmpty ? '暂无介绍' : description),
      for (final Widget child in children) ...<Widget>[
        const SizedBox(height: AppSpacing.md),
        child,
      ],
    ];

    return Material(
      color: AppColors.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppBar(
            title: Text(title),
            leading: CloseButton(
              key: closeButtonKey,
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              children: bodyItems,
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> openPersonProfile(
  BuildContext context, {
  required String account,
  required ProfileGateway gateway,
  ChatUser? directoryUser,
  Widget? conversationPreference,
}) => openProfileSurface<void>(
  context,
  label: '个人资料',
  underStatusBar: true,
  slideFromLeftOnMobile: true,
  dialogTransitionDuration: AppMotion.dialogEnter,
  dialogReverseTransitionDuration: AppMotion.dialogExit,
  dialogBarrierColor:
      resolveProfilePanelMode(context) == ProfilePanelMode.desktop
      ? AppColors.ink.withAlpha(61)
      : Colors.transparent,
  desktopPreferredSize: const Size(440, 620),
  builder: (_) => PersonProfilePanel(
    account: account,
    gateway: gateway,
    directoryUser: directoryUser,
    conversationPreference: conversationPreference,
  ),
);

/// Read-only peer profile implementing DEA-514 v3 Layout A ("浮起名片");
/// never exposes edit controls and preserves cover rules and switch isolation.
class PersonProfilePanel extends StatefulWidget {
  const PersonProfilePanel({
    super.key,
    required this.account,
    required this.gateway,
    this.directoryUser,
    this.conversationPreference,
  });

  final String account;
  final ProfileGateway gateway;
  final ChatUser? directoryUser;
  final Widget? conversationPreference;

  static const Key plateKey = Key('person-profile-plate');
  static const Key readonlyPillKey = Key('person-profile-readonly-pill');
  static const Key readonlyNoteKey = Key('person-profile-readonly-note');
  static const Key nicknameKey = Key('person-profile-nickname');
  static const Key accountKey = Key('person-profile-account');
  static const Key signatureKey = Key('person-profile-signature');

  @override
  State<PersonProfilePanel> createState() => _PersonProfilePanelState();
}

class _PersonProfilePanelState extends State<PersonProfilePanel> {
  int _profileGeneration = 0;
  int _coverGeneration = 0;
  Profile? _profile;
  Uint8List? _avatar;
  CoverImage? _cover;
  AvatarObservation? _avatarObservation;
  bool _loading = true;
  bool _coverLoading = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load(notifyStart: false));
  }

  @override
  void didUpdateWidget(covariant PersonProfilePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.account != widget.account ||
        oldWidget.gateway != widget.gateway ||
        oldWidget.directoryUser != widget.directoryUser) {
      _avatarObservation?.cancel();
      _profileGeneration += 1;
      _coverGeneration += 1;
      _profile = null;
      _avatar = null;
      _cover = null;
      _loading = true;
      _coverLoading = false;
      _error = null;
      unawaited(_load(notifyStart: false));
    }
  }

  @override
  void dispose() {
    _avatarObservation?.cancel();
    super.dispose();
  }

  Future<void> _load({required bool notifyStart}) async {
    final String targetAccount = widget.account;
    final ProfileGateway gateway = widget.gateway;
    final ChatUser? user = widget.directoryUser;
    final int generation = ++_profileGeneration;
    if (notifyStart && mounted) {
      setState(() {
        _loading = true;
        _coverLoading = false;
        _error = null;
      });
    }
    try {
      final Profile profile = user == null
          ? await gateway.loadProfile(account: targetAccount)
          : await gateway.loadDirectoryProfile(user);
      if (!mounted ||
          generation != _profileGeneration ||
          targetAccount != widget.account ||
          gateway != widget.gateway) {
        return;
      }
      if (profile.account != targetAccount) {
        throw const FormatException('profile account mismatch');
      }
      setState(() {
        _profile = profile;
        _loading = false;
        _coverLoading = true;
        _error = null;
      });
      unawaited(
        _loadCover(targetAccount: targetAccount, gateway: gateway, user: user),
      );
      _avatarObservation?.cancel();
      final observation = gateway.watchAvatar(
        account: targetAccount,
        directoryUser: user,
        changed: (bytes) {
          if (mounted &&
              generation == _profileGeneration &&
              !identical(_avatar, bytes)) {
            setState(() => _avatar = bytes);
          }
        },
      );
      _avatarObservation = observation;
      unawaited(observation.settled.catchError((Object _) {}));
    } catch (error) {
      if (!mounted ||
          generation != _profileGeneration ||
          targetAccount != widget.account ||
          gateway != widget.gateway) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error;
      });
    }
  }

  Future<void> _loadCover({
    required String targetAccount,
    required ProfileGateway gateway,
    required ChatUser? user,
  }) async {
    final int generation = ++_coverGeneration;
    if (mounted &&
        targetAccount == widget.account &&
        gateway == widget.gateway &&
        !_coverLoading) {
      setState(() => _coverLoading = true);
    }
    try {
      final CoverImage cover = user == null
          ? await gateway.loadCover(account: targetAccount)
          : await gateway.loadDirectoryCover(user);
      if (!mounted ||
          generation != _coverGeneration ||
          targetAccount != widget.account ||
          gateway != widget.gateway) {
        return;
      }
      if (cover.account != targetAccount) {
        setState(() => _coverLoading = false);
        return;
      }
      setState(() {
        _cover = cover;
        _coverLoading = false;
      });
    } catch (_) {
      if (!mounted ||
          generation != _coverGeneration ||
          targetAccount != widget.account ||
          gateway != widget.gateway) {
        return;
      }
      // Cover reads are supplementary: a read failure keeps the packaged
      // default sea-wave cover so the peer profile stays usable.
      setState(() => _coverLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ProfilePanelMode mode = resolveProfilePanelMode(context);
    final Profile? profile = _profile;
    if (!_loading &&
        _error == null &&
        profile != null &&
        profile.account == widget.account) {
      final CoverImage? cover =
          (_cover != null && _cover!.account == widget.account) ? _cover : null;
      final bool reducedMotion = MediaQuery.disableAnimationsOf(context);
      final bool isMobile = mode == ProfilePanelMode.mobile;
      final EdgeInsets insets = MediaQuery.paddingOf(context);

      return Material(
        color: AppColors.paper,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double maxCoverCap = math.max(
              168.0,
              constraints.maxHeight * 0.55,
            );
            final double coverHeight = isMobile
                ? (constraints.maxHeight * 0.38).clamp(240.0, 320.0)
                : (constraints.maxHeight * 0.38).clamp(180.0, 230.0);
            final double effectiveCoverHeight = math.min(
              coverHeight,
              maxCoverCap,
            );
            final double avatarSize = isMobile
                ? (constraints.maxWidth < 340 ? 64.0 : 72.0)
                : 68.0;
            final double plateOverlap = math.min(
              isMobile ? 52.0 : 44.0,
              effectiveCoverHeight * 0.25,
            );
            final TextTheme text = Theme.of(context).textTheme;
            final double gutter = constraints.maxWidth < 360
                ? AppSpacing.md
                : AppSpacing.lg;
            final String signature = profile.signature ?? '';
            final bool hasSignature = signature.isNotEmpty;

            final Widget plate = Container(
              key: PersonProfilePanel.plateKey,
              margin: EdgeInsets.symmetric(horizontal: gutter),
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.smPlus,
              ),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(AppRadius.card),
                boxShadow: <BoxShadow>[
                  BoxShadow(
                    color: AppColors.ink.withAlpha(38),
                    blurRadius: 30,
                    offset: Offset(0, 14),
                  ),
                ],
              ),
              child: Row(
                children: <Widget>[
                  ScallopedAvatar(
                    key: ValueKey<String>('person-avatar-${profile.account}'),
                    bytes: _avatar,
                    size: avatarSize,
                    playRing: false,
                    semanticLabel: '${profile.username} 的头像',
                  ),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          profile.username,
                          key: PersonProfilePanel.nicknameKey,
                          style: text.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        SelectableText.rich(
                          TextSpan(
                            text: 'BB号 ',
                            children: <InlineSpan>[
                              TextSpan(
                                text: profile.account,
                                style: const TextStyle(
                                  fontFeatures: <FontFeature>[
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          key: PersonProfilePanel.accountKey,
                          style: text.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );

            return SingleChildScrollView(
              child: Stack(
                children: <Widget>[
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: effectiveCoverHeight,
                    child: ProfileSeaCover(
                      height: effectiveCoverHeight,
                      imageBytes: cover?.bytes,
                      imageMimeType: cover?.mimeType,
                      loading: _coverLoading,
                      fadeDuration: AppMotion.duration(
                        context,
                        AppMotion.local,
                      ),
                      topScrimHeightFactor: 0.64,
                      topScrimMaxAlpha: 0.64,
                      bottomScrimHeightFactor: 0.32,
                      bottomScrimMaxAlpha: 0.30,
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      SizedBox(height: effectiveCoverHeight - plateOverlap),
                      TweenAnimationBuilder<double>(
                        key: ValueKey<String>(profile.account),
                        tween: Tween(begin: reducedMotion ? 1 : 0.88, end: 1),
                        duration: AppMotion.duration(context, AppMotion.state),
                        curve: AppMotion.out,
                        child: plate,
                        builder: (context, value, child) => Opacity(
                          opacity: reducedMotion ? 1 : value,
                          child: child,
                        ),
                      ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          gutter,
                          AppSpacing.lg,
                          gutter,
                          0,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text('签名', style: text.labelMedium),
                            const SizedBox(height: AppSpacing.sm),
                            if (hasSignature)
                              SelectableText(
                                signature,
                                key: PersonProfilePanel.signatureKey,
                                style: text.bodyLarge,
                              )
                            else
                              Text(
                                '还没有签名',
                                key: PersonProfilePanel.signatureKey,
                                style: text.bodyLarge?.copyWith(
                                  color: AppColors.inkMuted,
                                  fontStyle: FontStyle.italic,
                                ),
                              ),
                          ],
                        ),
                      ),
                      ?widget.conversationPreference,
                      Padding(
                        key: PersonProfilePanel.readonlyNoteKey,
                        padding: EdgeInsets.fromLTRB(
                          gutter,
                          AppSpacing.xl,
                          gutter,
                          AppSpacing.xl + insets.bottom,
                        ),
                        child: Row(
                          children: <Widget>[
                            const Icon(
                              Icons.lock_outline_rounded,
                              size: AppSpacing.md,
                              color: AppColors.inkMuted,
                            ),
                            const SizedBox(width: AppSpacing.sm),
                            Expanded(
                              child: Text(
                                '资料由对方维护，仅可查看',
                                style: text.bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  Positioned(
                    top: isMobile ? insets.top + AppSpacing.sm : AppSpacing.sm,
                    left: AppSpacing.xs,
                    right: gutter,
                    child: Row(
                      children: <Widget>[
                        _CoverCloseButton(
                          mode: mode,
                          reducedMotion: reducedMotion,
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Expanded(
                          child: Text(
                            '个人资料',
                            style: text.titleMedium?.copyWith(
                              color: AppColors.onAccent,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Padding(
                          key: PersonProfilePanel.readonlyPillKey,
                          padding: const EdgeInsets.only(left: AppSpacing.xs),
                          child: DecoratedBox(
                            decoration: ShapeDecoration(
                              color: AppColors.ink.withValues(alpha: 0.7),
                              shape: const StadiumBorder(),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: AppSpacing.sm,
                                vertical: AppSpacing.xs,
                              ),
                              child: Text(
                                '仅可查看',
                                style: text.labelMedium?.copyWith(
                                  color: AppColors.onAccent,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      );
    }
    return Material(
      color: AppColors.paper,
      child: Column(
        children: <Widget>[
          AppBar(
            title: const Text('个人资料'),
            leading: _themedCloseButton(
              key: ProfileDetails.closeButtonKey,
              mode: mode,
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),
          Expanded(
            child: _error != null
                ? AppStatusView(
                    message: _error is AuthFailure
                        ? (_error! as AuthFailure).message
                        : '资料加载失败，请重试',
                    action: TextButton(
                      onPressed: () => unawaited(_load(notifyStart: true)),
                      child: const Text('重试'),
                    ),
                  )
                : const AppStatusView(message: '正在加载资料…', loading: true),
          ),
        ],
      ),
    );
  }
}

/// Builds an actual [CloseButton] so route tests matching `byType(CloseButton)`
/// continue to work while mobile shows `←` and desktop shows `✕`.
Widget _themedCloseButton({
  Key? key,
  required ProfilePanelMode mode,
  Color? color,
  required VoidCallback onPressed,
}) => ActionIconTheme(
  data: ActionIconThemeData(
    closeButtonIconBuilder: (BuildContext context) => Icon(
      mode == ProfilePanelMode.desktop
          ? Icons.close_rounded
          : Icons.arrow_back_rounded,
      size: 20,
    ),
  ),
  child: CloseButton(key: key, color: color, onPressed: onPressed),
);

class _CoverCloseButton extends StatefulWidget {
  const _CoverCloseButton({
    required this.mode,
    required this.reducedMotion,
    required this.onPressed,
  });

  final ProfilePanelMode mode;
  final bool reducedMotion;
  final VoidCallback onPressed;

  @override
  State<_CoverCloseButton> createState() => _CoverCloseButtonState();
}

class _CoverCloseButtonState extends State<_CoverCloseButton> {
  bool _pressed = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bool isDesktop = widget.mode == ProfilePanelMode.desktop;
    // C-01 / G-05: Preserve the close control contrast over the DEA-514 cover.
    final Color baseColor = isDesktop
        ? const Color(0x4D101A2A)
        : const Color(0x42101A2A);
    final Color fill = _hovered ? const Color(0x6B101A2A) : baseColor;
    final Duration duration = widget.reducedMotion
        ? Duration.zero
        : AppMotion.micro;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Listener(
        onPointerDown: (_) => setState(() => _pressed = true),
        onPointerUp: (_) => setState(() => _pressed = false),
        onPointerCancel: (_) => setState(() => _pressed = false),
        child: AnimatedScale(
          scale: _pressed && !widget.reducedMotion ? 0.94 : 1.0,
          duration: duration,
          curve: AppMotion.out,
          child: AnimatedContainer(
            duration: duration,
            width: 44,
            height: 44,
            decoration: BoxDecoration(color: fill, shape: BoxShape.circle),
            child: _themedCloseButton(
              key: ProfileDetails.closeButtonKey,
              mode: widget.mode,
              color: AppColors.surface,
              onPressed: widget.onPressed,
            ),
          ),
        ),
      ),
    );
  }
}
