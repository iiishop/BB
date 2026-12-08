import 'services/voice_call_controller.dart';
import 'ui/chat/voice_call_view.dart';

import 'package:flutter/material.dart';

import 'config/app_colors.dart';
import 'config/app_motion.dart';
import 'services/auth_service.dart';
import 'services/chat_service.dart';
import 'services/group_service.dart';
import 'services/heartbeat_controller.dart';
import 'services/profile_service.dart';
import 'ui/auth_flow.dart';
import 'ui/space/space_gateway.dart';

export 'config/app_colors.dart';
export 'config/app_motion.dart';

/// Spacing scale shared by the Flutter client. Keep new screens on these
/// steps so the surface stays visually consistent as modules land.
abstract final class AppSpacing {
  static const double micro = 2;
  static const double xs = 4;
  static const double sm = 8;
  static const double smPlus = 12;
  static const double md = 16;
  static const double lgPlus = 20;
  static const double lg = 24;
  static const double xl = 32;
  static const double xxl = 48;
  static const double xxxl = 64;
}

/// Corner radii shared by the Flutter client.
abstract final class AppRadius {
  static const double micro = 6;
  static const double compact = 8;
  static const double media = 12;
  static const double brand = 14;
  static const double field = brand;
  static const double button = 16;
  static const double bubble = 18;
  static const double card = 20;
  static const double panel = 28;
}

/// Sizes for the text roles also available through the Material TextTheme.
abstract final class AppFontSize {
  static const double badge = 11;
  static const double meta = 12;
  static const double secondary = 13;
  static const double body = 14;
  static const double reading = 16;
  static const double section = 16;
}

/// Shared Material state colors used by controls with custom geometry.
abstract final class AppControlState {
  static WidgetStateProperty<Color?> overlay(Color ink) =>
      WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return Colors.transparent;
        if (states.contains(WidgetState.pressed)) {
          return ink.withValues(alpha: 0.12);
        }
        if (states.contains(WidgetState.focused)) {
          return ink.withValues(alpha: 0.10);
        }
        if (states.contains(WidgetState.hovered)) {
          return ink.withValues(alpha: 0.08);
        }
        return Colors.transparent;
      });
}

/// Material 3 theme for the BB client.
ThemeData buildAppTheme({bool reduceMotion = false}) {
  final ColorScheme scheme =
      ColorScheme.fromSeed(
        seedColor: AppColors.accent,
        brightness: Brightness.light,
      ).copyWith(
        primary: AppColors.accent,
        onPrimary: AppColors.onAccent,
        primaryContainer: AppColors.accentSoft,
        onPrimaryContainer: AppColors.accentDeep,
        secondary: AppColors.accentDeep,
        onSecondary: AppColors.onAccent,
        secondaryContainer: AppColors.accentSoft,
        onSecondaryContainer: AppColors.ink,
        surface: AppColors.paper,
        surfaceContainerLowest: AppColors.surface,
        onSurface: AppColors.ink,
        onSurfaceVariant: AppColors.inkMuted,
        error: AppColors.danger,
        onError: AppColors.onAccent,
        errorContainer: AppColors.dangerSurface,
        onErrorContainer: AppColors.danger,
        outline: AppColors.controlOutline,
        outlineVariant: AppColors.border,
      );
  final ThemeData platformTheme = ThemeData.light();
  final List<String> fontFallback = switch (platformTheme.platform) {
    TargetPlatform.iOS ||
    TargetPlatform.macOS => const <String>['PingFang SC', 'Apple Color Emoji'],
    TargetPlatform.windows => const <String>[
      'Microsoft YaHei',
      'Segoe UI Emoji',
    ],
    _ => const <String>['Noto Sans CJK SC', 'Noto Color Emoji'],
  };
  // Preserve platform tracking for compact labels that inherit this style.
  final TextStyle base = platformTheme.textTheme.bodyMedium!;
  TextStyle role(
    double size,
    double height, {
    FontWeight weight = FontWeight.w400,
    Color color = AppColors.ink,
  }) => base.copyWith(
    fontFamilyFallback: fontFallback,
    fontSize: size,
    height: height,
    fontWeight: weight,
    color: color,
  );
  final TextStyle display = role(32, 1.2, weight: FontWeight.w700);
  final TextStyle pageTitle = role(24, 1.25, weight: FontWeight.w600);
  final TextStyle paneTitle = role(18, 1.35, weight: FontWeight.w600);
  final TextStyle sectionTitle = role(
    AppFontSize.section,
    1.4,
    weight: FontWeight.w600,
  );
  final TextStyle body = role(AppFontSize.body, 1.5);
  final TextStyle label = role(AppFontSize.body, 1.35, weight: FontWeight.w600);
  final TextStyle meta = role(AppFontSize.meta, 1.4, color: AppColors.inkMuted);
  final TextStyle secondary = role(
    AppFontSize.secondary,
    1.45,
    color: AppColors.inkMuted,
  );
  final Duration stateDuration = reduceMotion
      ? AppMotion.instant
      : AppMotion.frequentState;
  const Size buttonSize = Size(48, 48);
  final RoundedRectangleBorder buttonShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(AppRadius.button),
  );
  ButtonStyle buttonStyle(
    Color foreground, {
    Color? background,
    BorderSide? side,
    bool platformPadding = false,
  }) {
    return ButtonStyle(
      foregroundColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.disabled)
            ? AppColors.inkMuted.withValues(alpha: 0.65)
            : foreground,
      ),
      backgroundColor: background == null
          ? null
          : WidgetStateProperty.resolveWith(
              (states) => states.contains(WidgetState.disabled)
                  ? AppColors.accentSoft
                  : background,
            ),
      minimumSize: const WidgetStatePropertyAll(buttonSize),
      padding: platformPadding
          ? null
          : const WidgetStatePropertyAll(
              EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
            ),
      shape: WidgetStatePropertyAll(buttonShape),
      side: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled) && side != null) {
          return const BorderSide(color: AppColors.border);
        }
        if (states.contains(WidgetState.focused)) {
          return BorderSide(
            color: background == null ? AppColors.accent : AppColors.ink,
            width: 2,
          );
        }
        return side ?? BorderSide.none;
      }),
      overlayColor: AppControlState.overlay(foreground),
      splashFactory: NoSplash.splashFactory,
      textStyle: WidgetStatePropertyAll(label),
      animationDuration: stateDuration,
      visualDensity: VisualDensity.standard,
      tapTargetSize: MaterialTapTargetSize.padded,
    );
  }

  final OutlineInputBorder idleBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadius.field),
    borderSide: const BorderSide(color: AppColors.controlOutline),
  );
  final OutlineInputBorder focusedBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadius.field),
    borderSide: const BorderSide(color: AppColors.accent, width: 2),
  );
  final OutlineInputBorder errorBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadius.field),
    borderSide: const BorderSide(color: AppColors.danger),
  );

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: AppColors.paper,
    splashFactory: NoSplash.splashFactory,
    pageTransitionsTheme: reduceMotion
        ? _instantPageTransitions
        : const PageTransitionsTheme(),
    textTheme: TextTheme(
      displayLarge: display,
      displayMedium: display,
      displaySmall: display,
      // Auth currently uses headlineLarge for its welcome heading.
      headlineLarge: display,
      headlineMedium: pageTitle,
      headlineSmall: paneTitle,
      titleLarge: pageTitle,
      titleMedium: sectionTitle,
      titleSmall: role(AppFontSize.body, 1.4, weight: FontWeight.w600),
      bodyLarge: role(AppFontSize.reading, 1.5),
      bodyMedium: body,
      bodySmall: secondary,
      labelLarge: label,
      labelMedium: meta,
      labelSmall: role(AppFontSize.badge, 1.2, weight: FontWeight.w600),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.surface,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.lgPlus,
      ),
      border: idleBorder,
      enabledBorder: idleBorder,
      focusedBorder: focusedBorder,
      disabledBorder: idleBorder.copyWith(
        borderSide: const BorderSide(color: AppColors.border),
      ),
      errorBorder: errorBorder,
      focusedErrorBorder: errorBorder.copyWith(
        borderSide: const BorderSide(color: AppColors.danger, width: 2),
      ),
      labelStyle: label.copyWith(color: AppColors.inkMuted),
      floatingLabelStyle: WidgetStateTextStyle.resolveWith(
        (states) => secondary.copyWith(
          color: states.contains(WidgetState.error)
              ? AppColors.danger
              : states.contains(WidgetState.focused)
              ? AppColors.accent
              : AppColors.inkMuted,
          fontWeight: FontWeight.w600,
        ),
      ),
      hintStyle: body.copyWith(color: AppColors.inkMuted),
      errorStyle: meta.copyWith(color: AppColors.danger),
      errorMaxLines: 3,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: buttonStyle(
        AppColors.onAccent,
        background: AppColors.accent,
      ).copyWith(elevation: const WidgetStatePropertyAll(0)),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: buttonStyle(
        AppColors.accentDeep,
        side: const BorderSide(color: AppColors.controlOutline),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: buttonStyle(AppColors.accentDeep, platformPadding: true),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: AppColors.ink,
      contentTextStyle: body.copyWith(color: AppColors.surface),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.brand),
      ),
    ),
    dialogTheme: const DialogThemeData(
      backgroundColor: AppColors.surface,
      surfaceTintColor: Colors.transparent,
      actionsPadding: EdgeInsetsDirectional.fromSTEB(
        AppSpacing.lg,
        AppSpacing.sm,
        AppSpacing.lg,
        AppSpacing.lg,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(AppRadius.card)),
      ),
    ),
    popupMenuTheme: const PopupMenuThemeData(
      color: AppColors.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(AppRadius.media)),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: buttonStyle(AppColors.inkMuted).copyWith(
        padding: const WidgetStatePropertyAll(EdgeInsets.all(AppSpacing.sm)),
        shape: const WidgetStatePropertyAll(CircleBorder()),
        iconSize: const WidgetStatePropertyAll(24),
      ),
    ),
  );
}

final _instantPageTransitions = PageTransitionsTheme(
  builders: <TargetPlatform, PageTransitionsBuilder>{
    for (final platform in TargetPlatform.values)
      platform: const _InstantPageTransitionsBuilder(),
  },
);

class _InstantPageTransitionsBuilder extends PageTransitionsBuilder {
  const _InstantPageTransitionsBuilder();

  @override
  Duration get transitionDuration => AppMotion.instant;

  @override
  Duration get reverseTransitionDuration => AppMotion.instant;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

/// Root widget for the BB client.
class BbClientApp extends StatefulWidget {
  const BbClientApp({
    super.key,
    required this.authGateway,
    this.profile,
    this.heartbeat,
    this.chat,
    this.groups,
    this.shared,
    this.space,
    this.calls,
    this.callNavigator,
  });

  final AuthGateway authGateway;

  /// STEP-2 Profile gateway. When null the STEP-1 signed-in screen is kept,
  /// which is what the focused auth tests still construct.
  final ProfileGateway? profile;
  final HeartbeatController? heartbeat;

  /// STEP-3 chat service. Null keeps the focused STEP-1/2 test surfaces.
  final ChatService? chat;
  final GroupService? groups;
  final SharedConversationService? shared;

  /// Space capability. Null keeps the pre-Space signed-in surface.
  final SpaceGateway? space;
  final VoiceCallController? calls;
  final GlobalKey<NavigatorState>? callNavigator;

  @override
  State<BbClientApp> createState() => _BbClientAppState();
}

class _BbClientAppState extends State<BbClientApp> {
  final _navigator = GlobalKey<NavigatorState>();

  @override
  Widget build(BuildContext context) {
    final navigator = widget.callNavigator ?? _navigator;
    final calls = widget.calls;
    final bool reduceMotion = AppMotion.isReduced(context);
    return MaterialApp(
      title: 'BB',
      navigatorKey: navigator,
      builder: calls == null
          ? null
          : (context, child) => VoiceCallLayer(
              key: ObjectKey(calls),
              calls: calls,
              navigator: navigator,
              child: child!,
            ),
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(reduceMotion: reduceMotion),
      themeAnimationDuration: AppMotion.instant,
      home: AuthFlow(
        gateway: widget.authGateway,
        profile: widget.profile,
        heartbeat: widget.heartbeat,
        chat: widget.chat,
        groups: widget.groups,
        shared: widget.shared,
        space: widget.space,
      ),
    );
  }
}
