import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// Optical and lighting settings for one piece of glass.
///
/// [thickness] and [rim] are multiples of the shape's half-size (its smaller
/// half-dimension), so a style keeps its look when the glass is resized.
@immutable
class GlassStyle {
  const GlassStyle({
    this.ior = 1.5,
    this.thickness = 1.0,
    this.rim = 0.34,
    this.dispersion = 1.5,
    this.frost = 1.2,
    this.highlight = 0.45,
    this.bodyShade = 0.0,
    this.magnify = 0.0,
    this.tint = const Color.fromRGBO(255, 255, 255, 0.12),
    this.lightAngle = -2.2,
    this.softness = 0.0,
  });

  final double ior;
  final double thickness;
  final double rim;
  final double dispersion;
  final double frost;
  final double highlight;
  final double bodyShade;
  final double magnify;
  final Color tint;
  final double lightAngle;
  final double softness;

  static const GlassStyle lens = GlassStyle(
    ior: 1.5,
    thickness: 1.0,
    rim: 0.34,
    dispersion: 1.5,
    frost: 1.2,
    highlight: 0.45,
    tint: Color.fromRGBO(255, 255, 255, 0.12),
  );

  static const GlassStyle nav = GlassStyle(
    ior: 1.5,
    thickness: 0.55,
    rim: 0.4,
    dispersion: 2.2,
    frost: 0.0,
    highlight: 0.4,
    magnify: 0.0,
    tint: Color.fromRGBO(255, 255, 255, 0.0),
  );

  static GlassStyle navRestOf(GlassStyle lifted) {
    return lifted.copyWith(
      thickness: lifted.thickness * 0.17,
      dispersion: lifted.dispersion * 0.1,
      frost: 0.3,
      highlight: lifted.highlight * 0.8,
      magnify: 0,
      tint: const Color.fromRGBO(107, 107, 117, 0.15),
    );
  }

  static const GlassStyle bar = GlassStyle(
    ior: 1.5,
    thickness: 0.26,
    rim: 0.32,
    dispersion: 0.5,
    frost: 0.0,
    highlight: 0.55,
    tint: Color.fromRGBO(255, 255, 255, 0.0),
  );

  static GlassStyle lerp(GlassStyle a, GlassStyle b, double t) {
    final k = t.clamp(0.0, 1.0).toDouble();
    double m(double x, double y) => x + (y - x) * k;
    return GlassStyle(
      ior: m(a.ior, b.ior),
      thickness: m(a.thickness, b.thickness),
      rim: m(a.rim, b.rim),
      dispersion: m(a.dispersion, b.dispersion),
      frost: m(a.frost, b.frost),
      highlight: m(a.highlight, b.highlight),
      bodyShade: m(a.bodyShade, b.bodyShade),
      magnify: m(a.magnify, b.magnify),
      tint: Color.lerp(a.tint, b.tint, k)!,
      lightAngle: m(a.lightAngle, b.lightAngle),
      softness: m(a.softness, b.softness),
    );
  }

  static const GlassStyle red = GlassStyle(
    ior: 1.5,
    thickness: 0.3,
    rim: 0.45,
    dispersion: 0.5,
    frost: 0.0,
    highlight: 0.15,
    bodyShade: 0.2,
    tint: Color.fromRGBO(217, 20, 25, 0.0),
  );

  GlassStyle copyWith({
    double? ior,
    double? thickness,
    double? rim,
    double? dispersion,
    double? frost,
    double? highlight,
    double? bodyShade,
    double? magnify,
    Color? tint,
    double? lightAngle,
    double? softness,
  }) {
    return GlassStyle(
      ior: ior ?? this.ior,
      thickness: thickness ?? this.thickness,
      rim: rim ?? this.rim,
      dispersion: dispersion ?? this.dispersion,
      frost: frost ?? this.frost,
      highlight: highlight ?? this.highlight,
      bodyShade: bodyShade ?? this.bodyShade,
      magnify: magnify ?? this.magnify,
      tint: tint ?? this.tint,
      lightAngle: lightAngle ?? this.lightAngle,
      softness: softness ?? this.softness,
    );
  }
}
