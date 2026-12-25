import 'package:flutter/material.dart';
import 'clay_theme.dart';
import 'liquid_glass_surface.dart';
import 'liquid_glass_theme.dart';

/// Bridges legacy container/card/button widgets onto genuine iOS 27.3 Adaptive
/// Light-Bending Liquid Glass components (`LiquidGlassSurface` / `LiquidGlassTapButton`).
class ClayContainer extends StatelessWidget {
  final Widget child;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final Color? color;
  final Gradient? gradient;
  final double borderRadius;
  final double depth;
  final Border? border;
  final bool isPressed;

  const ClayContainer({
    super.key,
    required this.child,
    this.width,
    this.height,
    this.padding,
    this.margin,
    this.color,
    this.gradient,
    this.borderRadius = 24.0,
    this.depth = 6.0,
    this.border,
    this.isPressed = false,
  });

  @override
  Widget build(BuildContext context) {
    if (gradient != null) {
      return Container(
        width: width,
        height: height,
        margin: margin,
        padding: padding ?? const EdgeInsets.all(16.0),
        decoration: BoxDecoration(
          gradient: gradient,
          borderRadius: BorderRadius.circular(borderRadius),
          border: border ??
              Border.all(
                color: Colors.white.withValues(alpha: 0.32),
                width: 1.0,
              ),
          boxShadow: ClayTheme.glassShadow(
            depth: depth,
            isPressed: isPressed,
            isDark: LiquidGlassTheme.isDark(context),
          ),
        ),
        child: child,
      );
    }

    final glassCard = LiquidGlassSurface(
      width: width,
      height: height,
      margin: margin,
      padding: padding ?? const EdgeInsets.all(16.0),
      borderRadius: borderRadius,
      glassStrength: (0.62 + (depth / 30.0)).clamp(0.45, 0.90),
      interactive: isPressed ? 0.85 : 0.0,
      liveBlur: false,
      tintColor: color ?? LiquidGlassTheme.glassTint(context),
      accentWetColor: LiquidGlassTheme.primary,
      shadows: ClayTheme.glassShadow(
        depth: depth,
        isPressed: isPressed,
        isDark: LiquidGlassTheme.isDark(context),
      ),
      child: child,
    );

    if (border != null) {
      return DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(borderRadius),
          border: border,
        ),
        child: glassCard,
      );
    }
    return glassCard;
  }
}

class ClayGlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double borderRadius;
  final double blur;
  final Color? color;

  const ClayGlassCard({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.borderRadius = 24.0,
    this.blur = 16.0,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    return LiquidGlassSurface(
      margin: margin,
      padding: padding ?? const EdgeInsets.all(16.0),
      borderRadius: borderRadius,
      glassStrength: (blur / 24.0).clamp(0.45, 0.85),
      liveBlur: false,
      tintColor: color ?? LiquidGlassTheme.glassTint(context),
      accentWetColor: LiquidGlassTheme.primary,
      child: child,
    );
  }
}

class ClayButton extends StatelessWidget {
  final Widget child;
  final VoidCallback? onPressed;
  final Color? color;
  final Gradient? gradient;
  final double borderRadius;
  final EdgeInsetsGeometry padding;
  final double depth;
  final bool isPrimary;
  final bool isDanger;
  final bool isAccent;

  const ClayButton({
    super.key,
    required this.child,
    required this.onPressed,
    this.color,
    this.gradient,
    this.borderRadius = 22.0,
    this.padding = const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
    this.depth = 5.0,
    this.isPrimary = false,
    this.isDanger = false,
    this.isAccent = false,
  });

  @override
  Widget build(BuildContext context) {
    if (isPrimary || isDanger || isAccent || gradient != null) {
      final grad = gradient ??
          (isDanger
              ? ClayTheme.dangerGradient
              : (isAccent
                  ? ClayTheme.videoGradient
                  : LiquidGlassTheme.primaryGradient()));
      final glow = isDanger
          ? LiquidGlassTheme.systemRed
          : (isAccent
              ? LiquidGlassTheme.systemViolet
              : LiquidGlassTheme.primary);
      return LiquidGlassProminentButton(
        onTap: onPressed,
        borderRadius: borderRadius,
        padding: padding,
        height: 48.0,
        gradient: grad,
        glowColor: glow,
        child: child,
      );
    }

    return LiquidGlassTapButton(
      onTap: onPressed,
      borderRadius: borderRadius,
      height: 46.0,
      padding: padding,
      tintColor: color,
      accentWetColor: LiquidGlassTheme.primary,
      child: child,
    );
  }
}

class ClayIconButton extends StatelessWidget {
  final IconData? icon;
  final Widget? child;
  final VoidCallback? onPressed;
  final double size;
  final Color? iconColor;
  final Color? backgroundColor;
  final Gradient? gradient;
  final double depth;
  final String? tooltip;
  final bool isPrimary;
  final bool isDanger;
  final bool isAccent;

  const ClayIconButton({
    super.key,
    this.icon,
    this.child,
    required this.onPressed,
    this.size = 44.0,
    this.iconColor,
    this.backgroundColor,
    this.gradient,
    this.depth = 4.0,
    this.tooltip,
    this.isPrimary = false,
    this.isDanger = false,
    this.isAccent = false,
  });

  @override
  Widget build(BuildContext context) {
    final hitSize = size < 44.0 ? 44.0 : size;
    final hasSolidFill = isPrimary || isDanger || isAccent || gradient != null;
    final defaultIconColor = hasSolidFill
        ? Colors.white
        : LiquidGlassTheme.ink(context);

    final innerContent = child ??
        (icon != null
            ? Icon(
                icon,
                size: hitSize * 0.45,
                color: iconColor ?? defaultIconColor,
              )
            : const SizedBox.shrink());

    if (hasSolidFill) {
      final grad = gradient ??
          (isDanger
              ? ClayTheme.dangerGradient
              : (isAccent
                  ? ClayTheme.videoGradient
                  : LiquidGlassTheme.primaryGradient()));
      final btn = LiquidGlassProminentButton(
        onTap: onPressed,
        height: hitSize,
        borderRadius: hitSize / 2,
        padding: EdgeInsets.zero,
        gradient: grad,
        child: SizedBox(
          width: hitSize - 2.0,
          height: hitSize - 2.0,
          child: Center(child: innerContent),
        ),
      );
      return tooltip != null ? Tooltip(message: tooltip!, child: btn) : btn;
    }

    return LiquidGlassTapButton(
      onTap: onPressed,
      width: hitSize,
      height: hitSize,
      borderRadius: hitSize / 2,
      tintColor: backgroundColor,
      accentWetColor: iconColor ?? LiquidGlassTheme.primary,
      semanticLabel: tooltip,
      child: innerContent,
    );
  }
}

class ClayBadge extends StatelessWidget {
  final String text;
  final IconData? icon;
  final Color? color;
  final Color? textColor;
  final Gradient? gradient;

  const ClayBadge({
    super.key,
    required this.text,
    this.icon,
    this.color,
    this.textColor,
    this.gradient,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final effectiveColor = color ?? LiquidGlassTheme.primary;
    final hasGrad = gradient != null;
    final fg = hasGrad
        ? Colors.white
        : (textColor ?? LiquidGlassTheme.semanticInk(context, effectiveColor));

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5.5),
      decoration: BoxDecoration(
        color: hasGrad
            ? null
            : effectiveColor.withValues(alpha: isDark ? 0.20 : 0.14),
        gradient: gradient,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: hasGrad
              ? Colors.white.withValues(alpha: 0.38)
              : effectiveColor.withValues(alpha: isDark ? 0.36 : 0.28),
          width: 0.9,
        ),
        boxShadow: hasGrad
            ? [
                BoxShadow(
                  color: effectiveColor.withValues(alpha: 0.28),
                  blurRadius: 10,
                  offset: const Offset(0, 3),
                ),
              ]
            : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12.5, color: fg),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: fg,
                letterSpacing: 0.15,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class ClayTextField extends StatelessWidget {
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? hintText;
  final Widget? prefixIcon;
  final Widget? suffixIcon;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onSubmitted;
  final int maxLines;
  final bool obscureText;
  final bool autofocus;
  final TextInputAction? textInputAction;
  final TextInputType? keyboardType;

  const ClayTextField({
    super.key,
    this.controller,
    this.focusNode,
    this.hintText,
    this.prefixIcon,
    this.suffixIcon,
    this.onChanged,
    this.onSubmitted,
    this.maxLines = 1,
    this.obscureText = false,
    this.autofocus = false,
    this.textInputAction,
    this.keyboardType,
  });

  @override
  Widget build(BuildContext context) {
    final textColor = LiquidGlassTheme.ink(context);
    final muted = LiquidGlassTheme.inkMuted(context);

    return LiquidGlassSurface(
      borderRadius: 24.0,
      glassStrength: 0.58,
      liveBlur: false,
      refraction: 7.5,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      accentWetColor: LiquidGlassTheme.primary,
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        autofocus: autofocus,
        textInputAction: textInputAction,
        keyboardType: keyboardType,
        onChanged: onChanged,
        onSubmitted: onSubmitted != null ? (_) => onSubmitted!() : null,
        maxLines: maxLines,
        obscureText: obscureText,
        cursorColor: LiquidGlassTheme.primary,
        style: TextStyle(
          color: textColor,
          fontSize: 15.5,
          fontWeight: FontWeight.w500,
        ),
        decoration: InputDecoration(
          hintText: hintText,
          hintStyle: TextStyle(color: muted, fontSize: 15),
          prefixIcon: prefixIcon,
          suffixIcon: suffixIcon,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          border: InputBorder.none,
        ),
      ),
    );
  }
}
