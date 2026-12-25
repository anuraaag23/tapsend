import 'dart:math' as math;
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/responsive_layout.dart';
import 'liquid_glass_context_menu.dart';

/// Opens an iOS 27-style floating Liquid Glass bottom sheet with:
/// - Top rounded grabber bar supporting smooth GPU drag-down-to-close (zero `setState` on drag)
/// - Crisp circular close (`×`) button in the top-right corner (non-stretching)
/// - Scrollable content region adapting cleanly across phones, tablets, and desktop
Future<void> showLiquidGlassInfoSheet({
  required BuildContext context,
  required IconData icon,
  required Color accentColor,
  required String title,
  String? subtitle,
  required WidgetBuilder bodyBuilder,
}) {
  HapticFeedback.selectionClick();
  return showLiquidGlassModalSheet<void>(
    context: context,
    builder: (sheetCtx) => _LiquidGlassInfoSheet(
      icon: icon,
      accentColor: accentColor,
      title: title,
      subtitle: subtitle,
      bodyBuilder: bodyBuilder,
    ),
  );
}

class _LiquidGlassInfoSheet extends StatefulWidget {
  const _LiquidGlassInfoSheet({
    required this.icon,
    required this.accentColor,
    required this.title,
    this.subtitle,
    required this.bodyBuilder,
  });

  final IconData icon;
  final Color accentColor;
  final String title;
  final String? subtitle;
  final WidgetBuilder bodyBuilder;

  @override
  State<_LiquidGlassInfoSheet> createState() => _LiquidGlassInfoSheetState();
}

class _LiquidGlassInfoSheetState extends State<_LiquidGlassInfoSheet>
    with SingleTickerProviderStateMixin {
  final ValueNotifier<double> _dragOffsetY = ValueNotifier<double>(0.0);
  late final AnimationController _snapCtrl;
  double _snapFrom = 0.0;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _snapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(() {
        final t = Curves.easeOutCubic.transform(_snapCtrl.value);
        _dragOffsetY.value = _snapFrom * (1.0 - t);
      });
  }

  @override
  void dispose() {
    _snapCtrl.dispose();
    _dragOffsetY.dispose();
    super.dispose();
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    HapticFeedback.lightImpact();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  void _onDragStart(DragStartDetails _) {
    _snapCtrl.stop();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final next = _dragOffsetY.value + details.delta.dy;
    _dragOffsetY.value = math.max(-18.0, next);
  }

  void _onDragEnd(DragEndDetails details) {
    final dy = _dragOffsetY.value;
    final vy = details.primaryVelocity ?? 0.0;
    if (dy > 90.0 || vy > 420.0) {
      _close();
      return;
    }
    _snapFrom = _dragOffsetY.value;
    _snapCtrl.forward(from: 0.0);
  }

  void _onDragCancel() {
    _snapFrom = _dragOffsetY.value;
    _snapCtrl.forward(from: 0.0);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final size = MediaQuery.sizeOf(context);
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    final maxW = ResponsiveLayout.isWide(context) ? 580.0 : double.infinity;
    final maxH = (size.height * 0.84).clamp(320.0, 760.0);
    final accentInk = LiquidGlassTheme.semanticInk(context, widget.accentColor);

    final sheetContent = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxW, maxHeight: maxH),
      child: Padding(
        padding: EdgeInsets.fromLTRB(10, 0, 10, math.max(10.0, safeBottom + 6.0)),
        child: LiquidGlassSurface(
          borderRadius: 32.0,
          glassStrength: 0.86,
          liveBlur: false,
          fillOpacity: isDark ? 0.88 : 0.94,
          accentWetColor: widget.accentColor,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(32.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Draggable top grabber + header region
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  excludeFromSemantics: true,
                  onVerticalDragStart: _onDragStart,
                  onVerticalDragUpdate: _onDragUpdate,
                  onVerticalDragEnd: _onDragEnd,
                  onVerticalDragCancel: _onDragCancel,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(18, 10, 14, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Small grabber bar at top for drag-down dismiss
                        Container(
                          width: 42,
                          height: 5,
                          decoration: BoxDecoration(
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.28)
                                : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Container(
                              width: 38,
                              height: 38,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: widget.accentColor.withValues(alpha: isDark ? 0.22 : 0.13),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Icon(widget.icon, size: 20, color: accentInk),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    widget.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 17.5,
                                      fontWeight: FontWeight.w800,
                                      color: ink,
                                      letterSpacing: -0.25,
                                    ),
                                  ),
                                  if (widget.subtitle != null && widget.subtitle!.isNotEmpty) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      widget.subtitle!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.0,
                                        color: inkMuted,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Semantics(
                              container: true,
                              button: true,
                              enabled: true,
                              label: 'Close',
                              onTap: _close,
                              excludeSemantics: true,
                              child: LiquidGlassTapButton(
                                onTap: _close,
                                width: 34,
                                height: 34,
                                borderRadius: 17,
                                stretchLimit: 0.0,
                                stretchIntensity: 0.0,
                                child: Icon(CupertinoIcons.xmark, size: 15, color: ink),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                Divider(
                  height: 0.8,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.10)
                      : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.07),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    physics: const ClampingScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(18, 14, 18, 22),
                    child: widget.bodyBuilder(context),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    return Align(
      alignment: Alignment.bottomCenter,
      child: AnimatedBuilder(
        animation: _dragOffsetY,
        child: RepaintBoundary(child: sheetContent),
        builder: (_, child) => Transform.translate(
          offset: Offset(0, _dragOffsetY.value),
          child: child,
        ),
      ),
    );
  }
}
