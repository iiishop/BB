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
  static const double compactField = media;
  static const double brand = 14;
  static const double field = brand;
  static const double button = 16;
  static const double bubble = 18;
  static const double card = 20;
  static const double panel = 28;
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
  final TextStyle sectionTitle = role(16, 1.4, weight: FontWeight.w600);
  final TextStyle body = role(14, 1.5);
  final TextStyle label = role(14, 1.35, weight: FontWeight.w600);
  final TextStyle meta = role(12, 1.4, color: AppColors.inkMuted);
  final TextStyle secondary = role(13, 1.45, color: AppColors.inkMuted);
  final Duration stateDuration = reduceMotion
      ? AppMotion.instant
      : AppMotion.frequentState;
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
      titleSmall: role(14, 1.4, weight: FontWeight.w600),
      bodyLarge: role(16, 1.5),
      bodyMedium: body,
      bodySmall: secondary,
      labelLarge: label,
      labelMedium: meta,
      labelSmall: role(11, 1.2, weight: FontWeight.w600),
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
      floatingLabelStyle: secondary.copyWith(
        color: AppColors.accent,
        fontWeight: FontWeight.w600,
      ),
      hintStyle: body.copyWith(color: AppColors.inkMuted),
      errorStyle: meta.copyWith(color: AppColors.danger),
      errorMaxLines: 3,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: AppColors.accent,
        foregroundColor: AppColors.onAccent,
        minimumSize: const Size.fromHeight(56),
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.button),
        ),
        textStyle: label,
        animationDuration: stateDuration,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.accentDeep,
        minimumSize: const Size.fromHeight(52),
        side: const BorderSide(color: AppColors.controlOutline),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.button),
        ),
        textStyle: label,
        animationDuration: stateDuration,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: AppColors.accent,
        minimumSize: const Size(48, 48),
        textStyle: label,
        animationDuration: stateDuration,
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: AppColors.ink,
      contentTextStyle: body.copyWith(color: AppColors.surface),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.brand),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: AppColors.inkMuted,
        minimumSize: const Size(48, 48),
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
class BbClientApp extends StatelessWidget {
  const BbClientApp({
    super.key,
    required this.authGateway,
    this.profile,
    this.heartbeat,
    this.chat,
    this.groups,
    this.shared,
    this.space,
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

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = AppMotion.isReduced(context);
    return MaterialApp(
      title: 'BB',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(reduceMotion: reduceMotion),
      themeAnimationDuration: AppMotion.instant,
      builder: (context, child) =>
          HeroMode(enabled: !reduceMotion, child: child!),
      home: AuthFlow(
        gateway: authGateway,
        profile: profile,
        heartbeat: heartbeat,
        chat: chat,
        groups: groups,
        shared: shared,
        space: space,
      ),
    );
  }
}
