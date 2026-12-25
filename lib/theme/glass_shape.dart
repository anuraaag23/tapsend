import 'dart:math' as math;
import 'dart:ui';

import 'glass_style.dart';

/// Soft shadow drawn under a glass shape.
class GlassShadow {
  const GlassShadow({
    required this.color,
    required this.blur,
    this.dy = 0,
    this.contact = 0,
  });

  factory GlassShadow.lifted(double lift, {double u = 1, double strength = 1}) {
    final l = lift.clamp(0.0, 1.15).toDouble();
    return GlassShadow(
      color: Color.fromRGBO(0, 0, 0, (0.03 + 0.27 * l) * strength),
      blur: (8 + 30 * l) * u,
      dy: (3 + 17 * l) * u,
      contact: 0.55,
    );
  }

  final Color color;
  final double blur;
  final double dy;
  final double contact;
}

/// One piece of glass, in the coordinate space of the [GlassScene] it sits in.
class GlassShape {
  const GlassShape({
    required this.rect,
    required this.radius,
    this.style = const GlassStyle(),
    this.shadow,
    this.rect2,
    this.radius2 = 0,
    this.merge = 0,
    this.touch,
    this.touchStrength = 0,
  });

  factory GlassShape.circle({
    required Offset center,
    required double radius,
    GlassStyle style = const GlassStyle(),
    GlassShadow? shadow,
  }) {
    return GlassShape(
      rect: Rect.fromCircle(center: center, radius: radius),
      radius: radius,
      style: style,
      shadow: shadow,
    );
  }

  factory GlassShape.capsule({
    required Offset center,
    required double halfWidth,
    required double halfHeight,
    GlassStyle style = const GlassStyle(),
    GlassShadow? shadow,
  }) {
    return GlassShape(
      rect: Rect.fromCenter(
        center: center,
        width: halfWidth * 2,
        height: halfHeight * 2,
      ),
      radius: math.min(halfWidth, halfHeight),
      style: style,
      shadow: shadow,
    );
  }

  final Rect rect;
  final double radius;
  final GlassStyle style;
  final GlassShadow? shadow;
  final Rect? rect2;
  final double radius2;
  final double merge;
  final Offset? touch;
  final double touchStrength;

  double get minHalf {
    var m = math.min(rect.width, rect.height) / 2;
    final r2 = rect2;
    if (r2 != null) m = math.min(m, math.min(r2.width, r2.height) / 2);
    return m;
  }

  Rect get bounds {
    final r2 = rect2;
    final all = r2 == null ? rect : rect.expandToInclude(r2);
    return all.inflate(4 + merge);
  }
}
