import 'package:flutter/material.dart';

import 'config/app_colors.dart';
import 'services/auth_service.dart';
import 'services/chat_service.dart';
import 'services/group_service.dart';
import 'services/heartbeat_controller.dart';
import 'services/profile_service.dart';
import 'ui/auth_flow.dart';
import 'ui/space/space_gateway.dart';

export 'config/app_colors.dart';

/// Spacing scale shared by the Flutter client. Keep new screens on these
/// steps so the surface stays visually consistent as modules land.
abstract final class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 16;
  static const double lg = 24;
  static const double xl = 32;
  static const double xxl = 48;
}

/// Corner radii shared by the Flutter client.
abstract final class AppRadius {
  static const double brand = 14;
  static const double field = 14;
  static const double button = 16;
  static const double card = 20;
  static const double panel = 28;
}

/// Material 3 theme for the BB client.
ThemeData buildAppTheme() {
  final ColorScheme scheme =
      ColorScheme.fromSeed(
        seedColor: AppColors.accent,
        brightness: Brightness.light,
      ).copyWith(
        primary: AppColors.accent,
        onPrimary: AppColors.surface,
        secondary: AppColors.accentDeep,
        surface: AppColors.paper,
        onSurface: AppColors.ink,
        error: AppColors.danger,
        outline: AppColors.border,
        outlineVariant: AppColors.border,
      );
  final TextTheme base = ThemeData.light().textTheme;
  // Button labels inherit the text theme family explicitly. Leaving the family
  // unset makes the label fall back to the platform default, which diverges
  // from every other surface (and renders tofu in widget-test evidence).
  final TextStyle buttonLabel = (base.labelLarge ?? const TextStyle()).copyWith(
    fontSize: 16,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.1,
  );
  final TextStyle outlinedButtonLabel = (base.labelLarge ?? const TextStyle())
      .copyWith(fontSize: 15.5, fontWeight: FontWeight.w600);
  final TextStyle textButtonLabel = (base.labelLarge ?? const TextStyle())
      .copyWith(fontSize: 14.5, fontWeight: FontWeight.w600);
  final OutlineInputBorder idleBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadius.field),
    borderSide: const BorderSide(color: AppColors.border),
  );
  final OutlineInputBorder focusedBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadius.field),
    borderSide: const BorderSide(color: AppColors.accent, width: 1.6),
  );
  final OutlineInputBorder errorBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadius.field),
    borderSide: const BorderSide(color: AppColors.danger, width: 1.4),
  );

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: AppColors.paper,
    splashFactory: InkSparkle.splashFactory,
    textTheme: base.copyWith(
      headlineLarge: base.headlineLarge?.copyWith(
        color: AppColors.ink,
        fontSize: 38,
        height: 1.1,
        fontWeight: FontWeight.w700,
        letterSpacing: -1,
      ),
      headlineMedium: base.headlineMedium?.copyWith(
        color: AppColors.ink,
        fontSize: 28,
        height: 1.2,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.5,
      ),
      titleLarge: base.titleLarge?.copyWith(
        color: AppColors.ink,
        fontSize: 22,
        height: 1.25,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.2,
      ),
      titleMedium: base.titleMedium?.copyWith(
        color: AppColors.ink,
        fontSize: 16.5,
        height: 1.35,
        fontWeight: FontWeight.w600,
      ),
      bodyLarge: base.bodyLarge?.copyWith(
        color: AppColors.inkMuted,
        fontSize: 15.5,
        height: 1.55,
      ),
      bodyMedium: base.bodyMedium?.copyWith(
        color: AppColors.ink,
        fontSize: 14.5,
        height: 1.5,
      ),
      bodySmall: base.bodySmall?.copyWith(
        color: AppColors.inkMuted,
        fontSize: 12.5,
        height: 1.5,
      ),
      labelLarge: base.labelLarge?.copyWith(
        color: AppColors.ink,
        fontSize: 14.5,
        height: 1.2,
        fontWeight: FontWeight.w600,
      ),
      labelSmall: base.labelSmall?.copyWith(
        color: AppColors.inkMuted,
        fontSize: 11,
        height: 1.2,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.4,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.surface,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.md + AppSpacing.xs,
      ),
      border: idleBorder,
      enabledBorder: idleBorder,
      focusedBorder: focusedBorder,
      errorBorder: errorBorder,
      focusedErrorBorder: errorBorder,
      labelStyle: const TextStyle(
        color: AppColors.inkMuted,
        fontSize: 14.5,
        fontWeight: FontWeight.w500,
      ),
      floatingLabelStyle: const TextStyle(
        color: AppColors.accent,
        fontSize: 13.5,
        fontWeight: FontWeight.w600,
      ),
      hintStyle: const TextStyle(color: AppColors.inkMuted, fontSize: 14.5),
      errorStyle: const TextStyle(
        color: AppColors.danger,
        fontSize: 12.5,
        height: 1.4,
      ),
      errorMaxLines: 3,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: AppColors.accent,
        foregroundColor: AppColors.surface,
        minimumSize: const Size.fromHeight(56),
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.button),
        ),
        textStyle: buttonLabel,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.accentDeep,
        minimumSize: const Size.fromHeight(52),
        side: const BorderSide(color: AppColors.border),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.button),
        ),
        textStyle: outlinedButtonLabel,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: AppColors.accent,
        minimumSize: const Size(48, 48),
        textStyle: textButtonLabel,
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: AppColors.ink,
      contentTextStyle: const TextStyle(color: AppColors.surface, fontSize: 14),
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
    return MaterialApp(
      title: 'BB',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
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
