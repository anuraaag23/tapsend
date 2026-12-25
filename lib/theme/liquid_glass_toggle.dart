import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'glass_scene.dart';
import 'glass_shape.dart';
import 'glass_style.dart';
import 'liquid_glass_theme.dart';
import 'rubber_elastic.dart';
import 'spring.dart';

/// iOS 27 Clear Liquid Glass Toggle Switch ported directly from `GYM App` (`GymSwitch`)
/// & `liquid_glass.zip` (`SwitchScreen`), hosted in [ControlGlassScene] for zero flicker,
/// crisp specular arcs, and zero black gutter halos.
class LiquidGlassToggle extends StatefulWidget {
  const LiquidGlassToggle({
    super.key,
    required this.value,
    required this.onChanged,
    this.activeColor,
    this.semanticLabel,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final Color? activeColor;
  final String? semanticLabel;

  @override
  State<LiquidGlassToggle> createState() => _LiquidGlassToggleState();
}

class _LiquidGlassToggleState extends State<LiquidGlassToggle>
    with SingleTickerProviderStateMixin {
  static const double _padX = 28.0;
  static const double _padY = 20.0;

  static const double _tw = 68.0;
  static const double _th = _tw / 2.35; // ~28.94
  static const double _kh = _th * 0.82; // ~23.73
  static const double _kw = _kh * 1.5; // ~35.59
  static const double _inset = (_th - _kh) / 2;
  static const double _xo = _inset + _kw / 2;
  static const double _xn = _tw - _inset - _kw / 2;
  static const double _cy = _th / 2;
  static const double _cx = _tw / 2;

  static const GlassStyle _liftedStyle = GlassStyle(
    ior: 1.40,
    thickness: 1.30,
    rim: 0.40,
    dispersion: 0.40,
    frost: 0.0,
    highlight: 0.00,
    magnify: -0.28,
    softness: 1.0,
  );

  late final Ticker _ticker;
  Duration _last = Duration.zero;

  final Spring _x = Spring();
  final Spring _lift = Spring();
  final Spring _wob = Spring();

  bool _on = false;
  bool _grabbed = false;
  bool _moved = false;
  bool _isRtl = false;
  double _downX = 0;
  Offset _p = Offset.zero;

  double get _onTargetX => _isRtl ? _xo : _xn;
  double get _offTargetX => _isRtl ? _xn : _xo;
  double get _targetX => _on ? _onTargetX : _offTargetX;

  void _onControlDown(PointerDownEvent e) {
    final local = _toTrackLocal(e.position, e.localPosition);
    _grabbed = true;
    _moved = false;
    _downX = local.dx;
    _p = local;
    _wakeTicker();
  }

  void _onControlMove(PointerMoveEvent e) {
    _p = _toTrackLocal(e.position, e.localPosition);
    if (_grabbed) {
      if ((_p.dx - _downX).abs() > 5) _moved = true;
      _wakeTicker();
    }
  }

  void _onControlUp(PointerUpEvent e, bool wasEngaged, double maxDistance) {
    if (!_grabbed) return;
    _p = _toTrackLocal(e.position, e.localPosition);
    final mid = (_xo + _xn) / 2;
    final next = _moved ? (_isRtl ? _x.value < mid : _x.value > mid) : !_on;
    _grabbed = false;
    _moved = false;
    if (wasEngaged && next != _on) {
      _on = next;
      HapticFeedback.lightImpact();
      widget.onChanged(_on);
    }
    _wakeTicker();
  }

  void _onControlCancel() {
    if (!_grabbed && !_moved) return;
    _grabbed = false;
    _moved = false;
    _wakeTicker();
  }

  Offset _toTrackLocal(Offset globalPos, Offset fallbackLocal) {
    final ro = context.findRenderObject();
    if (ro is RenderBox && ro.attached) {
      return ro.globalToLocal(globalPos);
    }
    return fallbackLocal;
  }

  @override
  void dispose() {
    GlassInteractionLock.release(this);
    _ticker.dispose();
    super.dispose();
  }

  bool get _isAnimating {
    if (_grabbed) return true;
    final tx = _targetX;
    if ((_x.value - tx).abs() > 0.25 || _x.velocity.abs() > 0.8) return true;
    if (_lift.value.abs() > 0.005 || _lift.velocity.abs() > 0.02) return true;
    if (_wob.value.abs() > 0.005 || _wob.velocity.abs() > 0.02) return true;
    return false;
  }

  @override
  void initState() {
    super.initState();
    _on = widget.value;
    _x.snap(_targetX);
    _ticker = createTicker(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextRtl = Directionality.maybeOf(context) == TextDirection.rtl;
    if (nextRtl != _isRtl) {
      _isRtl = nextRtl;
      if (!_grabbed && !_ticker.isActive) {
        _x.snap(_targetX);
      }
    }
  }

  @override
  void didUpdateWidget(LiquidGlassToggle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != _on && !_grabbed) {
      _on = widget.value;
      _wakeTicker();
    }
  }

  void _wakeTicker() {
    if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    }
  }

  void _onTick(Duration now) {
    final dt = _last == Duration.zero ? 1.0 / 120.0 : (now - _last).inMicroseconds / 1e6;
    _last = now;

    if (_grabbed && (_p.dx - _downX).abs() > 5) _moved = true;
    var tx = _targetX;
    if (_grabbed && _moved) {
      tx = _p.dx.clamp(_xo, _xn).toDouble();
    }
    _x.step(dt, tx, stiffness: _grabbed ? 430 : 260, damping: _grabbed ? 30 : 16);
    _x.value = _x.value.clamp(_xo, _xn).toDouble();
    _x.velocity = _x.velocity.clamp(-_tw * 4, _tw * 4).toDouble();
    _lift.step(
      dt,
      _grabbed ? 1.0 : 0.0,
      stiffness: 320,
      damping: _grabbed ? 18 : 34,
    );
    if (!_grabbed && _lift.value < 0) {
      _lift.snap(0.0);
    }
    final sp = (_x.velocity.abs() / (_tw * 1.4)).clamp(0.0, 1.0).toDouble();
    _wob.step(dt, sp, stiffness: 300, damping: 12);

    if (mounted) setState(() {});

    if (!_isAnimating) {
      _x.snap(_targetX);
      _lift.snap(0.0);
      _wob.snap(0.0);
      _ticker.stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final onColor = widget.activeColor ?? const Color(0xFF34C759);
    final offColor = isDark ? const Color(0xFF474C59) : const Color(0xFFB2B6C1);
    final scrollable = Scrollable.maybeOf(context);
    final insideScrollable = scrollable != null;
    final scrollAxis = scrollable != null
        ? axisDirectionToAxis(scrollable.axisDirection)
        : Axis.vertical;

    final l = _lift.value.clamp(0.0, 1.15).toDouble();
    final lc = l.clamp(0.0, 1.0).toDouble();
    final w = _wob.value.clamp(-0.3, 0.7).toDouble();
    final hw = (_kw / 2 + _tw * 0.16 * l) * (1 + 0.10 * w);
    final hh = (_kh / 2 + _th * 0.22 * l) * (1 - 0.05 * w);
    final clampedX = _x.value.clamp(_xo, _xn).toDouble();
    final lensX = clampedX + (_cx - clampedX) * 0.26 * lc;
    final lensRect = Rect.fromCenter(
      center: Offset(_padX + lensX, _padY + _cy),
      width: hw * 2,
      height: hh * 2,
    );
    final gr = ((_isRtl ? (_xn - clampedX) : (clampedX - _xo)) / (_xn - _xo))
        .clamp(0.0, 1.0)
        .toDouble();

    final restStyle = _liftedStyle.copyWith(
      thickness: _liftedStyle.thickness * 0.04,
      dispersion: 0.03,
      magnify: 0.0,
      frost: 0.0,
      highlight: 0.0,
    );
    final st = GlassStyle.lerp(restStyle, _liftedStyle, lc).copyWith(
      tint: Color.fromRGBO(255, 255, 255, 0.02 * lc),
    );

    return Semantics(
      toggled: _on,
      label: widget.semanticLabel ?? 'Toggle switch',
      onTap: () {
        _on = !_on;
        HapticFeedback.lightImpact();
        widget.onChanged(_on);
        _wakeTicker();
      },
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: <Type, GestureRecognizerFactory>{
          LiquidControlGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<LiquidControlGestureRecognizer>(
            () => LiquidControlGestureRecognizer(
              lockOwner: this,
              insideScrollable: insideScrollable,
              scrollAxis: scrollAxis,
              isHorizontalControl: true,
              holdDelay: Duration(milliseconds: insideScrollable ? 90 : 0),
              longPressDuration: const Duration(hours: 1),
            ),
            (LiquidControlGestureRecognizer instance) {
              instance
                ..insideScrollable = insideScrollable
                ..scrollAxis = scrollAxis
                ..isHorizontalControl = true
                ..holdDelay = Duration(milliseconds: insideScrollable ? 90 : 0)
                ..onControlDown = _onControlDown
                ..onControlMove = (e, _) {
                  _onControlMove(e);
                }
                ..onControlUp = _onControlUp
                ..onControlCancel = _onControlCancel;
            },
          ),
        },
        child: SizedBox(
          width: _tw + 4,
          height: _th + 10,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              Positioned(
                left: 2 - _padX,
                right: 2 - _padX,
                top: 5 - _padY,
                bottom: 5 - _padY,
                child: ControlGlassScene(
                  isDark: isDark,
                  shapes: () => [
                    if (lc > 0.01)
                      GlassShape(
                        rect: lensRect,
                        radius: hh * 0.96,
                        style: st,
                        shadow: GlassShadow.lifted(l),
                      ),
                  ],
                  foregroundPainter: _SwitchRimPainter(
                    rect: lensRect,
                    radius: hh * 0.96,
                    amount: lc,
                    on: gr,
                    activeColor: onColor,
                  ),
                  trackLayer: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: _padX,
                      vertical: _padY,
                    ),
                    child: SizedBox(
                      width: _tw,
                      height: _th,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: <Widget>[
                          Positioned(
                            left: 0,
                            top: 0,
                            width: _tw,
                            height: _th,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: Color.lerp(offColor, onColor, gr)!,
                                borderRadius: BorderRadius.circular(_th / 2),
                              ),
                            ),
                          ),
                          if (1.0 - lc > 0.01)
                            Positioned(
                              left: clampedX - _kw / 2,
                              top: _cy - _kh / 2,
                              width: _kw,
                              height: _kh,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: const Color(0xFFF4F4F6).withValues(alpha: 1 - lc),
                                  borderRadius: BorderRadius.circular(_kh / 2),
                                  boxShadow: <BoxShadow>[
                                    BoxShadow(
                                      color: Color.fromRGBO(0, 0, 0, 0.28 * (1 - lc)),
                                      blurRadius: _kh * 0.25,
                                      offset: Offset(0, _kh * 0.08),
                                    ),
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
            ],
          ),
        ),
      ),
    );
  }
}

class _SwitchRimPainter extends CustomPainter {
  _SwitchRimPainter({
    required this.rect,
    required this.radius,
    required this.amount,
    required this.on,
    required this.activeColor,
  });

  final Rect rect;
  final double radius;
  final double amount;
  final double on;
  final Color activeColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (amount < 0.02 || rect.isEmpty) return;
    final rr = RRect.fromRectAndRadius(rect, Radius.circular(radius));

    Color mix(int r0, int g0, int b0, int r1, int g1, int b1, double a) => Color.fromRGBO(
          (r0 + (r1 - r0) * on).round(),
          (g0 + (g1 - g0) * on).round(),
          (b0 + (b1 - b0) * on).round(),
          a.clamp(0.0, 1.0).toDouble(),
        );

    final activeMid = Color.lerp(const Color(0xFF78E18C), activeColor, 0.4)!;
    final activeDark = Color.lerp(const Color(0xFF3CC85A), activeColor, 0.5)!;

    canvas.drawRRect(
      rr.deflate(1),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            Color.fromRGBO(255, 255, 255, 0.55 * amount),
            Color.lerp(
              const Color.fromRGBO(170, 176, 190, 0.35),
              activeMid.withValues(alpha: 0.35),
              on,
            )!
                .withValues(alpha: 0.35 * amount),
            Color.lerp(
              const Color.fromRGBO(150, 156, 172, 0.35),
              activeDark.withValues(alpha: 0.35),
              on,
            )!
                .withValues(alpha: 0.35 * amount),
            mix(235, 238, 245, 200, 250, 210, 0.55 * amount),
          ],
          stops: const <double>[0, 0.35, 0.7, 1],
        ).createShader(rect),
    );

    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.6;
    final r = radius;
    canvas.drawArc(
      Rect.fromCircle(center: Offset(rect.left + r, rect.top + r), radius: math.max(2.0, r - 5)),
      math.pi * 1.02,
      math.pi * 0.43,
      false,
      arc..color = Color.fromRGBO(255, 255, 255, (0.35 + 0.5 * on) * amount),
    );
    canvas.drawArc(
      Rect.fromCircle(center: Offset(rect.right - r, rect.bottom - r), radius: math.max(2.0, r - 5)),
      math.pi * 0.05,
      math.pi * 0.37,
      false,
      arc..color = mix(255, 255, 255, 190, 255, 205, 0.55 * amount),
    );
  }

  @override
  bool shouldRepaint(covariant _SwitchRimPainter old) =>
      old.rect != rect ||
      old.radius != radius ||
      old.amount != amount ||
      old.on != on ||
      old.activeColor != activeColor;
}
