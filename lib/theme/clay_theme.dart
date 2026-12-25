import 'package:flutter/material.dart';
import 'liquid_glass_theme.dart';

/// Backward-compatible bridge mapping legacy `ClayTheme` references cleanly
/// onto the iOS 27.3 Adaptive Liquid Glass token system (`LiquidGlassTheme`).
class ClayTheme {
  static const double mobileBreakpoint = 640.0;
  static const double tabletBreakpoint = 1080.0;

  static const Color backgroundLight = LiquidGlassTheme.bgLight;
  static const Color surfaceLight = LiquidGlassTheme.surfaceLight;
  static const Color surfaceBrightLight = LiquidGlassTheme.surfaceLight;
  static const Color textDarkLight = LiquidGlassTheme.inkPrimaryLight;
  static const Color textMutedLight = LiquidGlassTheme.inkMutedLight;
  static const Color receivedBubbleLight = LiquidGlassTheme.surfaceLight;

  static const Color backgroundDark = LiquidGlassTheme.bgDark;
  static const Color surfaceDark = LiquidGlassTheme.surfaceDark;
  static const Color surfaceBrightDark = LiquidGlassTheme.surfaceSubtleDark;
  static const Color textDarkDark = LiquidGlassTheme.inkPrimaryDark;
  static const Color textMutedDark = LiquidGlassTheme.inkMutedDark;
  static const Color receivedBubbleDark = LiquidGlassTheme.surfaceDark;

  static String get activeAccentKey => LiquidGlassTheme.activeAccentKey;
  static set activeAccentKey(String value) {
    LiquidGlassTheme.activeAccentKey = value;
  }

  static Color get primary => LiquidGlassTheme.primary;
  static Color get primaryDark => LiquidGlassTheme.primaryDark;
  static Color get primaryLight => LiquidGlassTheme.primaryLight;

  static Color get sentBubbleDark =>
      Color.lerp(LiquidGlassTheme.primary, LiquidGlassTheme.darkPine, 0.30) ??
      LiquidGlassTheme.primary;
  static Color get sentBubbleLight => LiquidGlassTheme.primary;

  static const Color accentBlue = LiquidGlassTheme.systemBlue;
  static const Color danger = LiquidGlassTheme.systemRed;
  static const Color warning = LiquidGlassTheme.systemOrange;
  static const Color accentViolet = LiquidGlassTheme.systemViolet;

  static const Map<String, ({Color primary, Color dark, Color light, String name})>
      accentPalettes = LiquidGlassTheme.accentPalettes;

  static Color getPrimary([String? key]) => LiquidGlassTheme.getPrimary(key);
  static Color getPrimaryDark([String? key]) => LiquidGlassTheme.getPrimaryDark(key);
  static Color getPrimaryLight([String? key]) => LiquidGlassTheme.getPrimaryLight(key);

  static LinearGradient getPrimaryGradient([String? key]) =>
      LiquidGlassTheme.primaryGradient(key);

  static LinearGradient get primaryGradient => LiquidGlassTheme.primaryGradient();

  static const LinearGradient dangerGradient = LiquidGlassTheme.dangerGradient;

  static const LinearGradient videoGradient = LiquidGlassTheme.videoGradient;

  static const LinearGradient blueGradient = LiquidGlassTheme.bluetoothGradient;

  static const LinearGradient amberGradient = LiquidGlassTheme.amberGradient;

  static const Color background = backgroundLight;
  static const Color surface = surfaceLight;
  static const Color surfaceBright = surfaceBrightLight;
  static const Color textDark = textDarkLight;
  static const Color textMuted = textMutedLight;
  static Color get sentBubble => sentBubbleLight;
  static const Color receivedBubble = receivedBubbleLight;

  static Color textColor(BuildContext context) => LiquidGlassTheme.ink(context);
  static Color mutedTextColor(BuildContext context) =>
      LiquidGlassTheme.inkMuted(context);
  static Color surfaceColor(BuildContext context) =>
      LiquidGlassTheme.isDark(context) ? surfaceDark : surfaceLight;
  static Color backgroundColor(BuildContext context) =>
      LiquidGlassTheme.isDark(context) ? backgroundDark : backgroundLight;

  static const Curve springCurve = Curves.easeOutBack;
  static const Duration fastAnimDuration = Duration(milliseconds: 140);
  static const Duration standardAnimDuration = Duration(milliseconds: 280);

  static List<BoxShadow> glassShadow({
    double depth = 6.0,
    bool isPressed = false,
    bool isDark = false,
  }) {
    if (isPressed) {
      return [
        BoxShadow(
          color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.08),
          offset: const Offset(0, 2),
          blurRadius: 6,
        ),
      ];
    }
    return [
      BoxShadow(
        color: LiquidGlassTheme.obsidianPine
            .withValues(alpha: isDark ? 0.44 : 0.14),
        offset: Offset(0, depth * 0.8),
        blurRadius: depth * 2.6,
      ),
    ];
  }

  static List<BoxShadow> clayShadow({
    double depth = 6.0,
    double spread = 0.0,
    bool isPressed = false,
    bool isDark = false,
  }) =>
      glassShadow(depth: depth, isPressed: isPressed, isDark: isDark);

  static List<BoxShadow> solidButtonShadow({
    double depth = 3.0,
    bool isPressed = false,
    bool isDark = false,
  }) =>
      glassShadow(depth: depth, isPressed: isPressed, isDark: isDark);

  static List<BoxShadow> primaryClayShadow({
    double depth = 4.0,
    bool isPressed = false,
    bool isDark = false,
  }) =>
      glassShadow(depth: depth, isPressed: isPressed, isDark: isDark);

  static List<BoxShadow> dangerClayShadow({
    double depth = 4.0,
    bool isPressed = false,
    bool isDark = false,
  }) =>
      glassShadow(depth: depth, isPressed: isPressed, isDark: isDark);

  static List<BoxShadow> videoClayShadow({
    double depth = 4.0,
    bool isPressed = false,
    bool isDark = false,
  }) =>
      glassShadow(depth: depth, isPressed: isPressed, isDark: isDark);

  static PageTransitionsTheme get pageTransitionsTheme =>
      LiquidGlassTheme.pageTransitionsTheme;

  static ThemeData getLightTheme([String? accentKey]) =>
      LiquidGlassTheme.getLightTheme(accentKey);

  static ThemeData getDarkTheme([String? accentKey]) =>
      LiquidGlassTheme.getDarkTheme(accentKey);

  static ThemeData get themeData => getLightTheme();
}
