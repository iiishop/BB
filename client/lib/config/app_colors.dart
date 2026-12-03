import 'package:flutter/material.dart';

/// Named colors used across the client. Warm paper, ink text
/// and a single teal accent.
abstract final class AppColors {
  static const Color paper = Color(0xFFF7F5F1);
  static const Color navShelf = Color(0xFFFBF8F2);
  static const Color navShelfBorder = Color(0xFFE7E1D7);
  static const Color surface = Color(0xFFFFFFFF);
  static const Color ink = Color(0xFF161D1E);
  static const Color inkMuted = Color(0xFF5C6A6B);
  static const Color inkMutedOnTint = Color(0xFF526061);
  static const Color border = Color(0xFFE2DED7);
  static const Color controlOutline = Color(0xFF737C77);
  static const Color accent = Color(0xFF0E6F68);
  static const Color accentDeep = Color(0xFF0A4F4A);
  static const Color accentNight = Color(0xFF073B37);
  static const Color accentSoft = Color(0xFFE6F0EE);
  static const Color onAccent = surface;

  /// Chat transcript surface and bubbles (DEA-493 visual reference): warm
  /// milk paper, a beige peer bubble, a very pale sage-teal own bubble and a
  /// warmer grey for the centred group time.
  static const Color chatPaper = Color(0xFFFCF8F0);
  static const Color bubblePeer = Color(0xFFEFE2CA);
  static const Color bubbleMine = Color(0xFFDFE5D8);
  static const Color chatTime = Color(0xFF706B60);
  static const Color success = Color(0xFF1F7A4D);
  static const Color successSurface = Color(0xFFE9F4ED);
  static const Color successBorder = Color(0xFFB9DCC7);
  static const Color danger = Color(0xFFB3261E);
  static const Color dangerSurface = Color(0xFFFBEDEB);
  static const Color dangerBorder = Color(0xFFEFC9C4);
  static const Color warning = Color(0xFF8A5B00);
  static const Color warningSurface = Color(0xFFFCF4E4);
  static const Color warningBorder = Color(0xFFEAD6A8);
  static const Color info = Color(0xFF365C79);
  static const Color infoSurface = Color(0xFFE8EFF3);

  // C-01 / G-05: Dark chrome keeps controls legible over arbitrary media.
  static const Color mediaBackdrop = Color(0xFF0B0F10);
  static const Color mediaControlScrim = Color(0x99000000);
}
