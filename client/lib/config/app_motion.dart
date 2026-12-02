import 'package:flutter/material.dart';

/// Shared motion defaults for BB controls and transitions.
abstract final class AppMotion {
  static const instant = Duration.zero;
  static const pressIn = Duration(milliseconds: 70);
  static const pressOut = Duration(milliseconds: 120);
  static const micro = Duration(milliseconds: 120);
  static const state = Duration(milliseconds: 160);
  static const local = Duration(milliseconds: 200);
  static const routeEnter = Duration(milliseconds: 260);
  static const routeExit = Duration(milliseconds: 220);
  static const popoverEnter = Duration(milliseconds: 180);
  static const popoverExit = Duration(milliseconds: 140);
  static const dialogEnter = Duration(milliseconds: 240);
  static const dialogExit = Duration(milliseconds: 200);
  static const sheetEnter = Duration(milliseconds: 280);
  static const sheetExit = Duration(milliseconds: 220);
  static const sharedMedia = Duration(milliseconds: 280);
  static const sharedMediaExit = Duration(milliseconds: 240);
  static const layoutMajor = Duration(milliseconds: 360);
  static const reducedFade = Duration(milliseconds: 80);
  static const navigationIndicator = Duration(milliseconds: 200);
  static const frequentState = Duration(milliseconds: 100);
  static const peerSwap = Duration(milliseconds: 120);
  static const tooltipEnter = Duration(milliseconds: 125);
  static const onScreenMorph = Duration(milliseconds: 200);

  static const standard = Cubic(0.2, 0, 0, 1);
  static const out = Cubic(0.23, 1, 0.32, 1);
  static const navOut = Cubic(0.2, 0.8, 0.2, 1);
  static const inOut = Cubic(0.77, 0, 0.175, 1);
  static const drawer = Cubic(0.32, 0.72, 0, 1);
  static const linear = Curves.linear;
  static const springSettle = SpringDescription(
    mass: 1,
    stiffness: 360,
    damping: 36,
  );

  static const pressScale = 0.97;
  static const localOffset = 6.0;
  static const routeOffset = 20.0;
  static const dialogOffset = 8.0;
  static const dialogScale = 0.98;

  static bool isReduced(BuildContext context) =>
      MediaQuery.disableAnimationsOf(context);

  /// Opt into a short fade only when the transition is opacity-only.
  static Duration duration(
    BuildContext context,
    Duration normal, {
    bool allowReducedFade = false,
  }) {
    if (!isReduced(context)) return normal;
    return allowReducedFade ? reducedFade : instant;
  }
}
