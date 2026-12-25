import 'package:flutter/widgets.dart';

import 'glass_style.dart';

enum GlassMaterialKind { clear, tinted, frosted }

/// Surface finish applied on top of every component's own GlassStyle.
@immutable
class GlassMaterial {
  const GlassMaterial._(this.kind, this.tint, this.amount, this.frost);

  final GlassMaterialKind kind;
  final Color tint;
  final double amount;
  final double frost;

  static const GlassMaterial clear =
      GlassMaterial._(GlassMaterialKind.clear, Color(0x00FFFFFF), 0, 0);

  const GlassMaterial.tinted(Color color, {double amount = 0.35})
      : this._(GlassMaterialKind.tinted, color, amount, 0);

  const GlassMaterial.frosted({double frost = 6, double amount = 0.18})
      : this._(GlassMaterialKind.frosted, const Color(0xFFFFFFFF), amount, frost);

  GlassStyle apply(GlassStyle s) {
    switch (kind) {
      case GlassMaterialKind.clear:
        return s;
      case GlassMaterialKind.tinted:
        return s.copyWith(
          tint: tint.withValues(alpha: amount.clamp(0.0, 1.0).toDouble()),
          bodyShade: s.bodyShade + 0.08,
        );
      case GlassMaterialKind.frosted:
        return s.copyWith(
          frost: s.frost < frost ? frost : s.frost,
          tint: tint.withValues(alpha: amount.clamp(0.0, 1.0).toDouble()),
          dispersion: s.dispersion * 0.5,
        );
    }
  }
}

class GlassMaterialScope extends InheritedWidget {
  const GlassMaterialScope({
    super.key,
    required this.material,
    required super.child,
  });

  final GlassMaterial material;

  static GlassMaterial of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GlassMaterialScope>()?.material ??
      GlassMaterial.clear;

  @override
  bool updateShouldNotify(GlassMaterialScope old) =>
      old.material.kind != material.kind ||
      old.material.tint != material.tint ||
      old.material.amount != material.amount ||
      old.material.frost != material.frost;
}
