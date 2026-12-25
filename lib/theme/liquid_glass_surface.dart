import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'glass_scene.dart';
import 'liquid_glass_theme.dart';
import 'rubber_elastic.dart';

/// Shader initializer kept for startup compatibility; also delegates to
/// [GlassShader.load] so `shaders/glass.frag` is ready on frame 1.
class LiquidGlassShaderHost {
  LiquidGlassShaderHost._();

  static bool _loadAttempted = false;

  static Future<void> ensureLoaded() async {
    if (_loadAttempted) return;
    _loadAttempted = true;
    await GlassShader.load();
  }

  static bool get isShaderActive => GlassShader.isReady;
}

/// Real Adaptive iOS 27 Liquid Glass surface:
/// - Fast GPU frosted pass (set [liveBlur] = `false` inside high-FPS `ListView` items
///   to avoid per-row offscreen blur saveLayers while keeping the exact specular glass finish)
/// - Adaptive Dark & Light contrast + `-60°` directional specular rim & wet-edge catch
class LiquidGlassSurface extends StatelessWidget {
  const LiquidGlassSurface({
    super.key,
    required this.child,
    this.borderRadius = 24.0,
    this.glassStrength = 0.64,
    this.interactive = 0.0,
    this.refraction = 9.0,
    this.padding,
    this.margin,
    this.width,
    this.height,
    this.tintColor,
    this.accentWetColor,
    this.fillOpacity,
    this.shadows,
    this.useShader = true,
    this.liveBlur = true,
    this.clipBehavior,
  });

  final Widget child;
  final double borderRadius;
  final double glassStrength;
  final double interactive;
  final double refraction;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double? width;
  final double? height;
  final Color? tintColor;
  final Color? accentWetColor;
  final double? fillOpacity;
  final List<BoxShadow>? shadows;
  final bool useShader;
  final bool liveBlur;
  final Clip? clipBehavior;

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final baseTint = tintColor ?? LiquidGlassTheme.glassTint(context);
    final refractionScale = (refraction / 9.0).clamp(0.45, 1.8);

    final double baseAlpha;
    if (fillOpacity != null) {
      baseAlpha = fillOpacity!.clamp(0.0, 1.0);
    } else if (isDark) {
      final target = liveBlur ? 0.46 : 0.68;
      baseAlpha = ((target * glassStrength) * (1.0 - interactive * 0.55))
          .clamp(0.14, 0.78);
    } else {
      final target = liveBlur ? 0.44 : 0.76;
      baseAlpha = ((target * glassStrength) * (1.0 - interactive * 0.60))
          .clamp(0.16, 0.84);
    }

    final effectiveTint = baseTint.withValues(alpha: baseAlpha);
    final effectiveShadows = shadows ??
        <BoxShadow>[
          BoxShadow(
            color: LiquidGlassTheme.obsidianPine
                .withValues(
                  alpha: isDark
                      ? (0.36 + interactive * 0.12)
                      : (0.12 + interactive * 0.05),
                ),
            blurRadius: 12 + interactive * 4,
            offset: const Offset(0, 4),
          ),
        ];

    final surfaceDecoration = BoxDecoration(
      borderRadius: BorderRadius.circular(borderRadius),
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: <Color>[
          Color.alphaBlend(
            Colors.white.withValues(alpha: isDark ? 0.06 : 0.26),
            effectiveTint,
          ),
          effectiveTint,
          Color.alphaBlend(
            (accentWetColor ?? Colors.white)
                .withValues(alpha: isDark ? 0.03 : 0.08),
            effectiveTint,
          ),
        ],
      ),
    );
    final rimPainter = _SpecularRimPainter(
      radius: borderRadius,
      interactive: (interactive + (refractionScale - 1.0) * 0.12).clamp(0.0, 1.0),
      isDark: isDark,
      wetColor: accentWetColor,
    );
    final effectiveClip = clipBehavior ?? (liveBlur ? Clip.antiAlias : Clip.none);

    if (liveBlur) {
      final rawSigma =
          (glassStrength * (15.0 - interactive * 7.5) * (0.85 + 0.15 * refractionScale))
              .clamp(1.5, 18.0);
      final quantizedSigma = (rawSigma * 2.0).round() / 2.0;
      if (effectiveClip == Clip.none) {
        return Container(
          width: width,
          height: height,
          margin: margin,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(borderRadius),
            boxShadow: effectiveShadows,
          ),
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            fit: (width != null || height != null) ? StackFit.expand : StackFit.loose,
            children: [
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(borderRadius),
                  clipBehavior: Clip.antiAlias,
                  child: BackdropFilter(
                    filter: ui.ImageFilter.blur(
                      sigmaX: quantizedSigma,
                      sigmaY: quantizedSigma,
                      tileMode: TileMode.clamp,
                    ),
                    child: CustomPaint(
                      painter: rimPainter,
                      child: DecoratedBox(decoration: surfaceDecoration),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: padding ?? EdgeInsets.zero,
                child: child,
              ),
            ],
          ),
        );
      }

      final blurred = ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        clipBehavior: effectiveClip,
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(
            sigmaX: quantizedSigma,
            sigmaY: quantizedSigma,
            tileMode: TileMode.clamp,
          ),
          child: CustomPaint(
            painter: rimPainter,
            child: Container(
              padding: padding,
              decoration: surfaceDecoration,
              child: child,
            ),
          ),
        ),
      );
      return Container(
        width: width,
        height: height,
        margin: margin,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(borderRadius),
          boxShadow: effectiveShadows,
        ),
        child: blurred,
      );
    }

    final Widget surfaceContent = CustomPaint(
      painter: rimPainter,
      child: Container(
        padding: padding,
        decoration: surfaceDecoration,
        child: child,
      ),
    );

    return Container(
      width: width,
      height: height,
      margin: margin,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(borderRadius),
        boxShadow: effectiveShadows,
      ),
      child: effectiveClip == Clip.none
          ? surfaceContent
          : ClipRRect(
              borderRadius: BorderRadius.circular(borderRadius),
              clipBehavior: effectiveClip,
              child: surfaceContent,
            ),
    );
  }
}

/// Vertical flex column whose layout matches [Column] while painting
/// fixed (`flex == 0`) bars AFTER `Expanded` (`flex > 0`) bodies so
/// rubber-elastic stretchable header & composer controls float over
/// adjacent scroll surfaces instead of getting hidden underneath.
class LiquidGlassOverlayColumn extends Flex {
  const LiquidGlassOverlayColumn({
    super.key,
    super.mainAxisAlignment = MainAxisAlignment.start,
    super.mainAxisSize = MainAxisSize.max,
    super.crossAxisAlignment = CrossAxisAlignment.center,
    super.textDirection,
    super.verticalDirection = VerticalDirection.down,
    super.textBaseline,
    super.children = const <Widget>[],
  }) : super(direction: Axis.vertical, clipBehavior: Clip.none);

  @override
  RenderFlex createRenderObject(BuildContext context) {
    return _RenderOverlayColumn(
      direction: direction,
      mainAxisAlignment: mainAxisAlignment,
      mainAxisSize: mainAxisSize,
      crossAxisAlignment: crossAxisAlignment,
      textDirection: getEffectiveTextDirection(context),
      verticalDirection: verticalDirection,
      textBaseline: textBaseline,
      clipBehavior: clipBehavior,
    );
  }
}

class _RenderOverlayColumn extends RenderFlex {
  _RenderOverlayColumn({
    required super.direction,
    required super.mainAxisAlignment,
    required super.mainAxisSize,
    required super.crossAxisAlignment,
    super.textDirection,
    required super.verticalDirection,
    super.textBaseline,
    super.clipBehavior,
  });

  @override
  void paint(PaintingContext context, Offset offset) {
    RenderBox? child = firstChild;
    while (child != null) {
      final pd = child.parentData as FlexParentData;
      if ((pd.flex ?? 0) > 0) {
        context.paintChild(child, pd.offset + offset);
      }
      child = pd.nextSibling;
    }
    child = firstChild;
    while (child != null) {
      final pd = child.parentData as FlexParentData;
      if ((pd.flex ?? 0) == 0) {
        context.paintChild(child, pd.offset + offset);
      }
      child = pd.nextSibling;
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    RenderBox? child = lastChild;
    while (child != null) {
      final current = child;
      final pd = current.parentData as FlexParentData;
      if ((pd.flex ?? 0) == 0) {
        if (result.addWithPaintOffset(
          offset: pd.offset,
          position: position,
          hitTest: (res, transformed) => current.hitTest(res, position: transformed),
        )) {
          return true;
        }
      }
      child = pd.previousSibling;
    }
    child = lastChild;
    while (child != null) {
      final current = child;
      final pd = current.parentData as FlexParentData;
      if ((pd.flex ?? 0) > 0) {
        if (result.addWithPaintOffset(
          offset: pd.offset,
          position: position,
          hitTest: (res, transformed) => current.hitTest(res, position: transformed),
        )) {
          return true;
        }
      }
      child = pd.previousSibling;
    }
    return false;
  }
}

class _SpecularRimPainter extends CustomPainter {
  const _SpecularRimPainter({
    required this.radius,
    required this.interactive,
    required this.isDark,
    this.wetColor,
  });

  final double radius;
  final double interactive;
  final bool isDark;
  final Color? wetColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(radius),
    );

    final topAlpha =
        isDark ? (0.36 + interactive * 0.30) : (0.86 + interactive * 0.12);
    final midAlpha = isDark ? 0.12 : 0.26;
    final botColor = wetColor ?? Colors.white;
    final botAlpha = wetColor != null
        ? (0.30 + interactive * 0.38)
        : (isDark ? 0.16 : 0.42);

    final rimShader = LinearGradient(
      begin: const Alignment(-0.75, -1.0),
      end: const Alignment(0.75, 1.0),
      colors: <Color>[
        Colors.white.withValues(alpha: topAlpha.clamp(0.0, 1.0)),
        Colors.white.withValues(alpha: midAlpha),
        botColor.withValues(alpha: botAlpha.clamp(0.0, 1.0)),
      ],
      stops: const <double>[0.0, 0.46, 1.0],
    ).createShader(Offset.zero & size);

    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0 + interactive * 0.4
      ..shader = rimShader;

    canvas.drawRRect(rrect.deflate(0.5), stroke);

    final gleamPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8
      ..color = Colors.white.withValues(alpha: isDark ? 0.12 : 0.56);
    final inset = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        1.5,
        1.0,
        math.max(0, size.width - 3.0),
        math.max(0, size.height - 2.0),
      ),
      Radius.circular(math.max(0, radius - 1.0)),
    );
    canvas.drawRRect(inset, gleamPaint);
  }

  @override
  bool shouldRepaint(_SpecularRimPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.interactive != interactive ||
      oldDelegate.isDark != isDark ||
      oldDelegate.wetColor != wetColor;
}

/// Rubber-elastic Clear Liquid Glass button with real 2D stretchability & spring bounce
/// (`Spring`) and live Snell's Law backdrop refraction inside [GlassSceneScope].
class LiquidGlassTapButton extends StatefulWidget {
  const LiquidGlassTapButton({
    super.key,
    required this.onTap,
    required this.child,
    this.onLongPress,
    this.width,
    this.height = 44.0,
    this.borderRadius = 22.0,
    this.glassStrength = 0.64,
    this.padding,
    this.semanticLabel,
    this.tintColor,
    this.accentWetColor,
    this.stretchLimit = 15.0,
    this.stretchIntensity = 0.30,
  });

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget child;
  final double? width;
  final double height;
  final double borderRadius;
  final double glassStrength;
  final EdgeInsetsGeometry? padding;
  final String? semanticLabel;
  final Color? tintColor;
  final Color? accentWetColor;
  final double stretchLimit;
  final double stretchIntensity;

  @override
  State<LiquidGlassTapButton> createState() => _LiquidGlassTapButtonState();
}

class _LiquidGlassTapButtonState extends State<LiquidGlassTapButton> {
  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null || widget.onLongPress != null;
    final radius = BorderRadius.circular(widget.borderRadius);

    // Use the lightweight GPU-composited LiquidGlassSurface (no per-button
    // LayoutBuilder, MaskFilter.blur shadow passes, or global GlassSceneScope
    // fragment shader subscriptions) so rapid taps, sheets, and 144Hz route
    // transitions stay jitter-free across Android, iOS, and Windows.
    final glassBody = LiquidGlassSurface(
      width: widget.width,
      height: widget.height,
      borderRadius: widget.borderRadius,
      glassStrength: enabled ? widget.glassStrength : widget.glassStrength * 0.55,
      tintColor: enabled
          ? widget.tintColor
          : widget.tintColor?.withValues(alpha: (widget.tintColor!.a * 0.5).clamp(0.0, 1.0)),
      accentWetColor: enabled
          ? widget.accentWetColor
          : widget.accentWetColor?.withValues(alpha: (widget.accentWetColor!.a * 0.5).clamp(0.0, 1.0)),
      padding: widget.padding,
      liveBlur: false,
      child: Center(
        widthFactor: widget.width == null ? 1.0 : null,
        child: enabled
            ? widget.child
            : Opacity(opacity: 0.48, child: widget.child),
      ),
    );

    return RubberElasticTap(
      enabled: enabled,
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      pressedScale: 0.90,
      rubberSquashRatio: 0.45,
      stretchLimit: widget.stretchLimit,
      stretchIntensity: widget.stretchIntensity,
      borderRadius: radius,
      semanticLabel: widget.semanticLabel,
      child: glassBody,
    );
  }
}

/// Prominent iOS 27 Liquid Glass luminous primary pill button (`50px` tall)
/// with 2D rubber-elastic stretchability, spring rebound, & finger sheen.
class LiquidGlassProminentButton extends StatelessWidget {
  const LiquidGlassProminentButton({
    super.key,
    required this.onTap,
    required this.child,
    this.height = 50.0,
    this.borderRadius,
    this.padding,
    this.gradient,
    this.glowColor,
    this.semanticLabel,
    this.stretchLimit = 14.0,
    this.stretchIntensity = 0.24,
  });

  final VoidCallback? onTap;
  final Widget child;
  final double height;
  final double? borderRadius;
  final EdgeInsetsGeometry? padding;
  final Gradient? gradient;
  final Color? glowColor;
  final String? semanticLabel;
  final double stretchLimit;
  final double stretchIntensity;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final radius = widgetRadius;
    final grad = gradient ?? LiquidGlassTheme.primaryGradient();
    final glow = glowColor ?? LiquidGlassTheme.primary;

    final effectiveGrad = enabled || grad is! LinearGradient
        ? grad
        : LinearGradient(
            begin: grad.begin,
            end: grad.end,
            stops: grad.stops,
            tileMode: grad.tileMode,
            transform: grad.transform,
            colors: grad.colors
                .map((c) => c.withValues(alpha: (c.a * 0.5).clamp(0.0, 1.0)))
                .toList(),
          );

    final btnBody = Container(
      height: height,
      padding: padding ??
          const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: effectiveGrad,
        border: Border.all(
          color: Colors.white.withValues(alpha: enabled ? 0.44 : 0.22),
          width: 0.9,
        ),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: glow.withValues(alpha: enabled ? 0.36 : 0.14),
            blurRadius: 18,
            offset: const Offset(0, 7),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: enabled ? 0.14 : 0.06),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Center(
        child: enabled ? child : Opacity(opacity: 0.55, child: child),
      ),
    );

    return RubberElasticTap(
      enabled: enabled,
      onTap: onTap,
      pressedScale: 0.92,
      rubberSquashRatio: 0.42,
      stretchLimit: stretchLimit,
      stretchIntensity: stretchIntensity,
      borderRadius: BorderRadius.circular(radius),
      semanticLabel: semanticLabel,
      child: btnBody,
    );
  }

  double get widgetRadius => borderRadius ?? (height / 2);
}
