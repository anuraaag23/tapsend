import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Adaptive Liquid Glass Design System combining:
/// - **Premium Obsidian Black** dark-mode surfaces (`#050708` / `#0E1314` / `#161E20`)
/// - **Crisp Botanical Alabaster** light-mode surfaces (`#F3F7F4` / `#FFFFFF`)
/// - **Forest-Emerald brand anchors** (`#051F20`, `#0B2B26`, `#163832`, `#235347`, `#8EB69B`, `#DAF1DE`)
/// - **Harmonized jewel-tone semantic accents** for distinct button & status hierarchy
class LiquidGlassTheme {
  LiquidGlassTheme._();

  // Original brand palette swatch anchors (preserved intact, e.g. logo framing).
  static const Color obsidianPine = Color(0xFF051F20);
  static const Color midnightForest = Color(0xFF0B2B26);
  static const Color darkPine = Color(0xFF163832);
  static const Color emeraldSpruce = Color(0xFF235347);
  static const Color sageLeaf = Color(0xFF8EB69B);
  static const Color mintMist = Color(0xFFDAF1DE);

  // Premium Obsidian Black dark-mode surfaces (OLED-grade neutral black w/ subtle cool-pine whisper).
  static const Color obsidianBlack = Color(0xFF050708);
  static const Color elevatedObsidian = Color(0xFF0E1314);
  static const Color graphiteSurface = Color(0xFF161E20);

  // Light Mode anchors (airy botanical alabaster + crisp white elevated cards).
  static const Color bgLight = Color(0xFFF3F7F4);
  static const Color surfaceLight = Color(0xFFFFFFFF);
  static const Color surfaceSubtleLight = Color(0x1F235347);
  static const Color inkPrimaryLight = Color(0xFF081110);
  static const Color inkSecondaryLight = Color(0xFF243A34);
  static const Color inkMutedLight = Color(0xFF4D6B61);

  // Dark Mode anchors (true obsidian black + crisp readable inks).
  static const Color bgDark = obsidianBlack;
  static const Color surfaceDark = elevatedObsidian;
  static const Color surfaceSubtleDark = graphiteSurface;
  static const Color inkPrimaryDark = Color(0xFFEEF6F0);
  static const Color inkSecondaryDark = Color(0xFFB3CCC0);
  static const Color inkMutedDark = Color(0xFF7D9A8B);

  static String activeAccentKey = 'emerald';

  // Harmonized jewel-tone semantic accents (distinct button/status hierarchy, never garish neon).
  static const Color systemBlue = Color(0xFF3E8FB8);   // Primary info / file transfer / slate sapphire
  static const Color systemGreen = Color(0xFF2FB87E);  // Online / voice call / accept / completed jade
  static const Color systemRed = Color(0xFFD95858);    // End call / decline / delete / error crimson
  static const Color systemOrange = Color(0xFFD4953A); // Standby / 30m resume / gallery / amber gold
  static const Color systemViolet = Color(0xFF7C73CC); // Video call / media smoked indigo
  static const Color systemCyan = Color(0xFF38A3B8);   // Bluetooth Mesh / hybrid ocean teal

  // Semantic gradient pairs for prominent action buttons.
  static const LinearGradient acceptGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF32C285), Color(0xFF1E7E57)],
  );
  static const LinearGradient dangerGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFFE06464), Color(0xFFA83737)],
  );
  static const LinearGradient videoGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF8A80D9), Color(0xFF554B9E)],
  );
  static const LinearGradient amberGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFFE0A44B), Color(0xFF9F6A1D)],
  );
  static const LinearGradient bluetoothGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF45B3C9), Color(0xFF216D82)],
  );

  /// High-contrast semantic foreground/badge helper for destructive / error surfaces.
  static Color alertSurface(BuildContext context) =>
      isDark(context) ? const Color(0xFFEC7474) : const Color(0xFFB33636);
  static Color alertOnSurface(BuildContext context) => const Color(0xFFFFFFFF);

  /// High-contrast adaptive ink for any semantic accent color.
  static Color semanticInk(BuildContext context, Color base) =>
      isDark(context)
          ? Color.lerp(base, const Color(0xFFFFFFFF), 0.24)!
          : Color.lerp(base, obsidianBlack, 0.28)!;

  static const Map<String, ({Color primary, Color dark, Color light, String name})>
      accentPalettes = {
    'emerald': (
      primary: Color(0xFF2D7A5E),
      dark: darkPine,
      light: Color(0xFF62B592),
      name: 'Emerald',
    ),
    'sapphire': (
      primary: Color(0xFF3B82A6),
      dark: Color(0xFF1E4962),
      light: Color(0xFF6CB3D8),
      name: 'Sapphire',
    ),
    'amber': (
      primary: Color(0xFFC2842E),
      dark: Color(0xFF7D5115),
      light: Color(0xFFE5B366),
      name: 'Amber',
    ),
    'obsidian': (
      primary: Color(0xFF4F6661),
      dark: Color(0xFF1E2827),
      light: sageLeaf,
      name: 'Obsidian',
    ),
    // Legacy saved-setting aliases preserved for backward compatibility.
    'blue': (
      primary: Color(0xFF3B82A6),
      dark: Color(0xFF1E4962),
      light: Color(0xFF6CB3D8),
      name: 'Sapphire',
    ),
    'sage': (
      primary: Color(0xFF2D7A5E),
      dark: darkPine,
      light: sageLeaf,
      name: 'Emerald',
    ),
    'pine': (
      primary: emeraldSpruce,
      dark: obsidianPine,
      light: sageLeaf,
      name: 'Emerald',
    ),
    'purple': (
      primary: Color(0xFF7C73CC),
      dark: Color(0xFF484187),
      light: Color(0xFFA9A2E8),
      name: 'Indigo',
    ),
    'rose': (
      primary: Color(0xFFC95A6B),
      dark: Color(0xFF7A2D3A),
      light: Color(0xFFE58C9A),
      name: 'Rose',
    ),
    'slate': (
      primary: Color(0xFF4F6661),
      dark: Color(0xFF1E2827),
      light: sageLeaf,
      name: 'Obsidian',
    ),
  };

  static Color get primary => getPrimary(activeAccentKey);
  static Color get primaryDark => getPrimaryDark(activeAccentKey);
  static Color get primaryLight => getPrimaryLight(activeAccentKey);

  static Color getPrimary([String? key]) =>
      accentPalettes[key ?? activeAccentKey]?.primary ?? emeraldSpruce;

  static Color getPrimaryDark([String? key]) =>
      accentPalettes[key ?? activeAccentKey]?.dark ?? darkPine;

  static Color getPrimaryLight([String? key]) =>
      accentPalettes[key ?? activeAccentKey]?.light ?? sageLeaf;

  static bool isDark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color ink(BuildContext context) =>
      isDark(context) ? inkPrimaryDark : inkPrimaryLight;

  static Color inkSecondary(BuildContext context) =>
      isDark(context) ? inkSecondaryDark : inkSecondaryLight;

  static Color inkMuted(BuildContext context) =>
      isDark(context) ? inkMutedDark : inkMutedLight;

  /// Adaptive primary text on tinted/accent surfaces guaranteeing readable contrast.
  static Color accentInk(BuildContext context, [String? key]) {
    final p = accentPalettes[key ?? activeAccentKey] ??
        accentPalettes['emerald']!;
    return isDark(context)
        ? Color.lerp(p.light, mintMist, 0.35)!
        : Color.lerp(p.primary, obsidianBlack, 0.25)!;
  }

  static Color glassTint(BuildContext context) =>
      isDark(context) ? elevatedObsidian : surfaceLight;

  static LinearGradient primaryGradient([String? key]) {
    final p = accentPalettes[key ?? activeAccentKey] ??
        accentPalettes['emerald']!;
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [p.primary, p.dark],
    );
  }

  static PageTransitionsTheme get pageTransitionsTheme =>
      const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: LiquidGlassPageTransitionsBuilder(),
          TargetPlatform.iOS: LiquidGlassPageTransitionsBuilder(),
          TargetPlatform.windows: LiquidGlassPageTransitionsBuilder(),
          TargetPlatform.macOS: LiquidGlassPageTransitionsBuilder(),
          TargetPlatform.linux: LiquidGlassPageTransitionsBuilder(),
        },
      );

  static ThemeData getLightTheme([String? accentKey]) {
    final prim = getPrimary(accentKey);
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      scaffoldBackgroundColor: bgLight,
      cardColor: surfaceLight,
      primaryColor: prim,
      colorScheme: ColorScheme.light(
        primary: prim,
        secondary: sageLeaf,
        surface: surfaceLight,
        error: systemRed,
        onPrimary: Colors.white,
        onSecondary: obsidianBlack,
        onSurface: inkPrimaryLight,
        onSurfaceVariant: inkMutedLight,
        onError: Colors.white,
      ),
      textTheme: ThemeData.light().textTheme.apply(
            bodyColor: inkPrimaryLight,
            displayColor: inkPrimaryLight,
          ),
      pageTransitionsTheme: pageTransitionsTheme,
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        foregroundColor: inkPrimaryLight,
        iconTheme: IconThemeData(color: inkPrimaryLight),
      ),
    );
  }

  static ThemeData getDarkTheme([String? accentKey]) {
    final prim = getPrimary(accentKey);
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      scaffoldBackgroundColor: bgDark,
      cardColor: surfaceDark,
      primaryColor: prim,
      colorScheme: ColorScheme.dark(
        primary: getPrimaryLight(accentKey),
        secondary: prim,
        surface: elevatedObsidian,
        error: systemRed,
        onPrimary: obsidianBlack,
        onSecondary: inkPrimaryDark,
        onSurface: inkPrimaryDark,
        onSurfaceVariant: inkMutedDark,
        onError: Colors.white,
      ),
      textTheme: ThemeData.dark().textTheme.apply(
            bodyColor: inkPrimaryDark,
            displayColor: inkPrimaryDark,
          ),
      pageTransitionsTheme: pageTransitionsTheme,
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        foregroundColor: inkPrimaryDark,
        iconTheme: IconThemeData(color: inkPrimaryDark),
      ),
    );
  }
}

/// Atmospheric Ambient Light Canvas behind Liquid Glass layers so light refraction
/// and optical specular rims catch depth, hue, and luminance cleanly in both Light & Dark mode.
class LiquidGlassBackdropCanvas extends StatelessWidget {
  const LiquidGlassBackdropCanvas({
    super.key,
    required this.child,
    this.accentColor,
  });

  final Widget child;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final dark = LiquidGlassTheme.isDark(context);
    final accent = accentColor ?? LiquidGlassTheme.primary;
    final secondaryAccent =
        dark ? LiquidGlassTheme.systemBlue : LiquidGlassTheme.sageLeaf;

    return ColoredBox(
      color: dark ? LiquidGlassTheme.obsidianBlack : LiquidGlassTheme.bgLight,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: dark
                          ? const [
                              Color(0xFF040607),
                              Color(0xFF070B0C),
                              Color(0xFF0C1414),
                            ]
                          : const [
                              Color(0xFFF6FAF7),
                              Color(0xFFEDF4EF),
                              Color(0xFFDCE9E0),
                            ],
                      stops: const [0.0, 0.58, 1.0],
                    ),
                  ),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: RadialGradient(
                            center: const Alignment(0.84, -0.78),
                            radius: 1.02,
                            colors: [
                              accent.withValues(alpha: dark ? 0.20 : 0.14),
                              accent.withValues(alpha: 0.0),
                            ],
                          ),
                        ),
                      ),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: RadialGradient(
                            center: const Alignment(-0.85, 0.72),
                            radius: 1.12,
                            colors: [
                              secondaryAccent.withValues(alpha: dark ? 0.13 : 0.16),
                              secondaryAccent.withValues(alpha: 0.0),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          child,
        ],
      ),
    );
  }
}

/// iOS 27 Adaptive Liquid Glass page transitions builder with silky depth-glide,
/// dynamic floating pane radius, and subtle background recession while keeping
/// interactive swipe-back gestures 1:1 linear.
class LiquidGlassPageTransitionsBuilder extends PageTransitionsBuilder {
  const LiquidGlassPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return _buildLiquidGlassPageTransition(
      context: context,
      route: route,
      animation: animation,
      secondaryAnimation: secondaryAnimation,
      fullscreenDialog: route.fullscreenDialog,
      child: child,
    );
  }
}

/// Drop-in Liquid Glass route replacing stock [CupertinoPageRoute] with fluid
/// optical depth open/close transitions and preserved iOS left-edge swipe back.
class LiquidGlassPageRoute<T> extends CupertinoPageRoute<T> {
  LiquidGlassPageRoute({
    required super.builder,
    super.title,
    super.settings,
    super.requestFocus,
    super.maintainState = true,
    super.fullscreenDialog = false,
    super.allowSnapshotting = true,
    super.barrierDismissible = false,
  });

  @override
  Duration get transitionDuration => fullscreenDialog
      ? const Duration(milliseconds: 280)
      : const Duration(milliseconds: 300);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 250);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return _buildLiquidGlassPageTransition(
      context: context,
      route: this,
      animation: animation,
      secondaryAnimation: secondaryAnimation,
      fullscreenDialog: fullscreenDialog,
      child: child,
    );
  }
}

double _evalRouteCurve(
  Animation<double> anim,
  Curve forward,
  Curve reverse,
) {
  final t = anim.value.clamp(0.0, 1.0).toDouble();
  return anim.status == AnimationStatus.reverse
      ? reverse.transform(t)
      : forward.transform(t);
}

Widget _buildLiquidGlassPageTransition({
  required BuildContext context,
  required PageRoute<dynamic> route,
  required Animation<double> animation,
  required Animation<double> secondaryAnimation,
  required bool fullscreenDialog,
  required Widget child,
}) {
  final linearTransition = route.popGestureInProgress;
  if (linearTransition) {
    return CupertinoPageTransition(
      primaryRouteAnimation: animation,
      secondaryRouteAnimation: secondaryAnimation,
      linearTransition: true,
      child: child,
    );
  }

  final bool isDark = Theme.of(context).brightness == Brightness.dark;
  final bool isRtl = Directionality.of(context) == TextDirection.rtl;

  const fluidCurve = Cubic(0.28, 0.90, 0.22, 1.0);
  // Cache each route's full subtree as a single GPU texture so push/pop slides
  // never re-rasterize BoxShadows or gradients at fractional scale values.
  final repaintedChild = RepaintBoundary(child: child);

  return AnimatedBuilder(
    animation: Listenable.merge(<Listenable>[animation, secondaryAnimation]),
    child: repaintedChild,
    builder: (context, innerChild) {
      final rawPrimary = animation.value;
      final rawSecondary = secondaryAnimation.value;
      final isOccluded = rawSecondary > 0.001;

      if (rawPrimary >= 0.999 && !isOccluded) {
        return innerChild ?? const SizedBox.shrink();
      }

      // Pause background route tickers (e.g. HomeScreen RadarPulseAnimation) while
      // covered/sliding so foreground page transitions keep full raster headroom.
      Widget current = TickerMode(
        enabled: !isOccluded,
        child: innerChild ?? const SizedBox.shrink(),
      );

      // Secondary route: crisp GPU translation + cheap flat scrim (zero scaling resample / saveLayer!)
      if (isOccluded) {
        final s = _evalRouteCurve(
          secondaryAnimation,
          fluidCurve,
          Curves.easeOutCubic,
        ).clamp(0.0, 1.0).toDouble();
        final secDx = (isRtl ? 0.16 : -0.16) * s;
        final scrimAlpha = (isDark ? 0.28 : 0.12) * s;

        current = Stack(
          fit: StackFit.expand,
          children: <Widget>[
            FractionalTranslation(
              translation: Offset(secDx, 0.0),
              transformHitTests: false,
              child: current,
            ),
            if (scrimAlpha > 0.002)
              IgnorePointer(
                child: ColoredBox(
                  color: LiquidGlassTheme.obsidianBlack.withValues(alpha: scrimAlpha),
                ),
              ),
          ],
        );
      }

      // Primary route: pure 1:1 GPU translation (zero full-screen scale resample or Opacity saveLayer!)
      if (rawPrimary < 0.999) {
        final p = _evalRouteCurve(
          animation,
          fluidCurve,
          Curves.easeOutCubic,
        ).clamp(0.0, 1.0).toDouble();

        final Offset slideOffset;
        if (fullscreenDialog) {
          slideOffset = Offset(0.0, 1.0 - p);
        } else {
          final sign = isRtl ? -1.0 : 1.0;
          slideOffset = Offset(sign * (1.0 - p), 0.0);
        }

        current = FractionalTranslation(
          translation: slideOffset,
          child: current,
        );
      }

      return current;
    },
  );
}
