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

/// iOS 27 Clear Liquid Glass Slider ported directly from `GYM App` (`GymSlider`)
/// & `liquid_glass.zip` (`SliderScreen`), using [ControlGlassScene] for seamless
/// ambient gutters, zero flicker, and zero dark/yellow border artifacts.
class LiquidGlassSlider extends StatefulWidget {
  const LiquidGlassSlider({
    super.key,
    required this.value,
    required this.onChanged,
    this.activeColor,
  });

  final double value;
  final ValueChanged<double> onChanged;
  final Color? activeColor;

  @override
  State<LiquidGlassSlider> createState() => _LiquidGlassSliderState();
}

class _LiquidGlassSliderState extends State<LiquidGlassSlider>
    with SingleTickerProviderStateMixin {
  static const double _padX = 36.0;
  static const double _padY = 22.0;
  static const double _touchHeight = 46.0;
  static const double _trackH = 8.5;
  static const double _thumbW = 42.0;
  static const double _thumbH = 26.0;

  static const GlassStyle _liftedStyle = GlassStyle(
    ior: 1.5,
    thickness: 1.2,
    rim: 0.6,
    dispersion: 0.72,
    frost: 0,
    highlight: 0.65,
    magnify: 0.2,
    softness: 1.0,
  );

  late final Ticker _ticker;
  Duration _last = Duration.zero;
  double _width = 0.0;
  bool _placed = false;

  final Spring _x = Spring();
  final Spring _lift = Spring();
  final Spring _wob = Spring();
  final Spring _tg = Spring();

  double _v = 0.5;
  bool _grabbed = false;
  bool _isRtl = false;
  Offset _p = Offset.zero;

  double get _lo => 14.0;
  double get _hi => math.max(_lo + 1.0, _width - 14.0);
  double get _left => _lo - _trackH / 2;
  double get _right => _hi + _trackH / 2;

  double _xForVal(double v) => _isRtl ? (_hi - (_hi - _lo) * v) : (_lo + (_hi - _lo) * v);
  double _valForDx(double dx) =>
      ((_isRtl ? (_hi - dx) : (dx - _lo)) / math.max(1.0, _hi - _lo))
          .clamp(0.0, 1.0)
          .toDouble();

  bool get _isAnimating {
    if (_grabbed) return true;
    final tx = _xForVal(_v);
    if ((_x.value - tx).abs() > 0.25 || _x.velocity.abs() > 0.8) return true;
    if (_lift.value.abs() > 0.005 || _lift.velocity.abs() > 0.02) return true;
    if (_wob.value.abs() > 0.005 || _wob.velocity.abs() > 0.02) return true;
    if (_tg.value.abs() > 0.005 || _tg.velocity.abs() > 0.02) return true;
    return false;
  }

  @override
  void initState() {
    super.initState();
    _v = widget.value.clamp(0.0, 1.0).toDouble();
    _ticker = createTicker(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextRtl = Directionality.maybeOf(context) == TextDirection.rtl;
    if (nextRtl != _isRtl) {
      _isRtl = nextRtl;
      if (_placed && !_grabbed && !_ticker.isActive) {
        _x.snap(_xForVal(_v));
      }
    }
  }

  @override
  void didUpdateWidget(LiquidGlassSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_grabbed && (widget.value - _v).abs() > 0.001) {
      _v = widget.value.clamp(0.0, 1.0).toDouble();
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
    if (_width <= 0) return;

    if (!_placed) {
      _x.snap(_xForVal(_v));
      _placed = true;
    }

    final tx = _xForVal(_v);
    _x.step(dt, tx, stiffness: _grabbed ? 430 : 240, damping: _grabbed ? 31 : 26);
    _x.velocity = _x.velocity.clamp(-_width * 4, _width * 4).toDouble();
    _lift.step(
      dt,
      _grabbed ? 1.0 : 0.0,
      stiffness: 320,
      damping: _grabbed ? 18 : 34,
    );
    if (!_grabbed && _lift.value < 0) {
      _lift.snap(0.0);
    }
    final sp = (_x.velocity.abs() / math.max(1.0, _width * 1.6)).clamp(0.0, 1.0).toDouble();
    _wob.step(dt, sp, stiffness: 300, damping: 12);
    _tg.step(dt, _grabbed ? 1.0 : 0.0, stiffness: 240, damping: 24);

    if (mounted) setState(() {});

    if (!_isAnimating) {
      _x.snap(tx);
      _lift.snap(0.0);
      _wob.snap(0.0);
      _tg.snap(0.0);
      _ticker.stop();
    }
  }

  void _emitFromDx(double dx) {
    if (_width <= 0) return;
    final next = _valForDx(dx);
    if ((next - _v).abs() > 0.0005) {
      _v = next;
      widget.onChanged(_v);
    }
  }

  Offset _toSliderLocal(Offset globalPos, Offset fallbackLocal) {
    final ro = context.findRenderObject();
    if (ro is RenderBox && ro.attached) {
      return ro.globalToLocal(globalPos);
    }
    return fallbackLocal;
  }

  void _onSliderDown(PointerDownEvent e) {
    _grabbed = true;
    _p = _toSliderLocal(e.position, e.localPosition);
    _wakeTicker();
  }

  void _onSliderEngaged() {
    if (!_grabbed) return;
    HapticFeedback.selectionClick();
    _emitFromDx(_p.dx);
    _wakeTicker();
  }

  void _onSliderMove(PointerMoveEvent e, bool isEngaged) {
    _p = _toSliderLocal(e.position, e.localPosition);
    if (_grabbed && isEngaged) {
      _emitFromDx(_p.dx);
      _wakeTicker();
    }
  }

  void _onSliderUp(PointerUpEvent e, bool wasEngaged, double maxDistance) {
    _p = _toSliderLocal(e.position, e.localPosition);
    if (wasEngaged) {
      HapticFeedback.selectionClick();
      _emitFromDx(_p.dx);
    }
    _grabbed = false;
    _wakeTicker();
  }

  void _onSliderCancel() {
    if (!_grabbed) return;
    _grabbed = false;
    _wakeTicker();
  }

  @override
  void dispose() {
    GlassInteractionLock.release(this);
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final accent = widget.activeColor ?? LiquidGlassTheme.accentInk(context);
    final trackBg = isDark ? const Color(0xFF3A3A44) : const Color(0xFFC8C8CE);
    final scrollable = Scrollable.maybeOf(context);
    final insideScrollable = scrollable != null;
    final scrollAxis = scrollable != null
        ? axisDirectionToAxis(scrollable.axisDirection)
        : Axis.vertical;

    return SizedBox(
      height: _touchHeight,
      width: double.infinity,
      child: LayoutBuilder(
        builder: (context, c) {
          final totalW = math.max(96.0, c.maxWidth);
          if ((totalW - _width).abs() > 0.5 || !_placed) {
            _width = totalW;
            if (!_placed) {
              _x.snap(_xForVal(_v));
              _placed = true;
            } else if (!_grabbed && !_ticker.isActive) {
              _x.snap(_xForVal(_v));
            }
          }

          const cy = _touchHeight / 2;
          final l = _lift.value.clamp(0.0, 1.15).toDouble();
          final lc = l.clamp(0.0, 1.0).toDouble();
          final w = _wob.value.clamp(-0.35, 0.8).toDouble();
          final sc = 1.0 + 0.48 * l;
          final hw = _thumbW / 2 * sc * (1.0 + 0.2 * w);
          final hh = _thumbH / 2 * sc * (1.0 - 0.07 * w);
          final rad = hh;

          final xNow = _x.value.clamp(_lo - 4.0, _hi + 4.0).toDouble();
          final lensCenter = Offset(_padX + xNow, _padY + cy);
          final lensRect = Rect.fromCenter(center: lensCenter, width: hw * 2, height: hh * 2);

          final restStyle = _liftedStyle.copyWith(
            thickness: _liftedStyle.thickness * 0.08,
            dispersion: _liftedStyle.dispersion * 0.1,
            magnify: 0.0,
            frost: 0.0,
            highlight: _liftedStyle.highlight * 0.7,
          );
          final st = GlassStyle.lerp(restStyle, _liftedStyle, lc).copyWith(
            bodyShade: (isDark ? 0.015 : 0.05) * lc,
            tint: Color.fromRGBO(255, 255, 255, 0.04 * lc),
          );

          final fillStart = _isRtl ? math.max(_left, xNow - _trackH / 2) : _left;
          final fillW = (_isRtl
                  ? (_right - xNow + _trackH / 2)
                  : (xNow - _left + _trackH / 2))
              .clamp(_trackH, math.max(_trackH, _right - _left))
              .toDouble();

          return Semantics(
            slider: true,
            value: '${(_v * 100).round()}%',
            increasedValue: '${((_v + 0.05).clamp(0.0, 1.0) * 100).round()}%',
            decreasedValue: '${((_v - 0.05).clamp(0.0, 1.0) * 100).round()}%',
            onIncrease: () {
              final next = (_v + 0.05).clamp(0.0, 1.0).toDouble();
              _v = next;
              widget.onChanged(next);
              _wakeTicker();
            },
            onDecrease: () {
              final next = (_v - 0.05).clamp(0.0, 1.0).toDouble();
              _v = next;
              widget.onChanged(next);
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
                    ..onControlDown = _onSliderDown
                    ..onControlHoldEngaged = _onSliderEngaged
                    ..onControlMove = _onSliderMove
                    ..onControlUp = _onSliderUp
                    ..onControlCancel = _onSliderCancel;
                },
              ),
            },
            child: Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                Positioned(
                  left: -_padX,
                  right: -_padX,
                  top: -_padY,
                  bottom: -_padY,
                  child: ControlGlassScene(
                    isDark: isDark,
                    shapes: () => [
                      if (lc > 0.01)
                        GlassShape(
                          rect: lensRect,
                          radius: rad,
                          style: st,
                          touch: Offset(_p.dx + _padX, _p.dy + _padY),
                          touchStrength: 0.25 * _tg.value.clamp(0.0, 1.0).toDouble(),
                          shadow: GlassShadow.lifted(l),
                        ),
                    ],
                    foregroundPainter: _SliderLensOverlayPainter(
                      rect: lensRect,
                      radius: rad,
                      amount: lc,
                      accentColor: accent,
                      isDark: isDark,
                    ),
                    trackLayer: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: _padX,
                        vertical: _padY,
                      ),
                      child: SizedBox(
                        width: totalW,
                        height: _touchHeight,
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: <Widget>[
                            Positioned(
                              left: _left,
                              width: math.max(_trackH, _right - _left),
                              top: cy - _trackH / 2,
                              height: _trackH,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: trackBg,
                                  borderRadius: BorderRadius.circular(_trackH / 2),
                                ),
                              ),
                            ),
                            Positioned(
                              left: fillStart,
                              width: fillW,
                              top: cy - _trackH / 2,
                              height: _trackH,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: accent,
                                  borderRadius: BorderRadius.circular(_trackH / 2),
                                ),
                              ),
                            ),
                            // Rest ceramic thumb (fades out continuously as lens lifts)
                            if (1.0 - lc > 0.01)
                              Positioned(
                                left: xNow - _thumbW / 2,
                                width: _thumbW,
                                top: cy - _thumbH / 2,
                                height: _thumbH,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF3F5F8).withValues(alpha: 1.0 - lc),
                                    borderRadius: BorderRadius.circular(_thumbH * 0.5),
                                    boxShadow: <BoxShadow>[
                                      BoxShadow(
                                        color: Color.fromRGBO(0, 0, 0, 0.24 * (1.0 - lc)),
                                        blurRadius: 6,
                                        offset: const Offset(0, 2),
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
          );
        },
      ),
    );
  }
}

class _SliderLensOverlayPainter extends CustomPainter {
  const _SliderLensOverlayPainter({
    required this.rect,
    required this.radius,
    required this.amount,
    required this.accentColor,
    required this.isDark,
  });

  final Rect rect;
  final double radius;
  final double amount;
  final Color accentColor;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    if (amount < 0.02 || rect.isEmpty) return;
    final rr = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final upperAccent = Color.lerp(accentColor, Colors.white, 0.72)!;
    final sideAccent = Color.lerp(accentColor, Colors.white, 0.56)!;
    final botAccent = Color.lerp(accentColor, Colors.white, 0.80)!;
    final rimFade = isDark ? 0.78 : 0.95;

    canvas
      ..drawRRect(
        rr.deflate(0.45),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.9
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              Colors.white.withValues(alpha: 0.92 * rimFade * amount),
              upperAccent.withValues(alpha: 0.42 * rimFade * amount),
              sideAccent.withValues(alpha: 0.36 * rimFade * amount),
              botAccent.withValues(alpha: 0.72 * rimFade * amount),
            ],
            stops: const <double>[0, 0.28, 0.72, 1],
          ).createShader(rect),
      )
      ..save()
      ..clipRRect(rr)
      ..drawRRect(
        rr.deflate(1.6),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..color = upperAccent.withValues(alpha: (isDark ? 0.07 : 0.12) * amount),
      )
      ..restore();
  }

  @override
  bool shouldRepaint(covariant _SliderLensOverlayPainter old) =>
      old.rect != rect ||
      old.radius != radius ||
      old.amount != amount ||
      old.accentColor != accentColor ||
      old.isDark != isDark;
}

class LiquidGlassSegmentedOption {
  const LiquidGlassSegmentedOption({
    required this.value,
    required this.label,
    this.icon,
  });

  final String value;
  final String label;
  final IconData? icon;
}

/// iOS 27 Liquid Glass Segmented Control matching `GYM App` (`GlassSegmented`):
/// - Rest pill has zero captured shadow (`BoxShadow` drawn post-refraction by Stage 2)
/// - Balanced chromatic prism (`dispersion: 0.60`, `softness: 0.98`) so zero black/yellow
///   lines ever appear around the rim during press or drag.
class LiquidGlassSegmentedControl extends StatefulWidget {
  const LiquidGlassSegmentedControl({
    super.key,
    required this.options,
    required this.selectedValue,
    required this.onChanged,
    this.accentColor,
  });

  final List<LiquidGlassSegmentedOption> options;
  final String selectedValue;
  final ValueChanged<String> onChanged;
  final Color? accentColor;

  @override
  State<LiquidGlassSegmentedControl> createState() =>
      _LiquidGlassSegmentedControlState();
}

class _LiquidGlassSegmentedControlState extends State<LiquidGlassSegmentedControl>
    with SingleTickerProviderStateMixin {
  static const double _padX = 16.0;
  static const double _padY = 14.0;
  static const double _height = 46.0;
  static const double _trackPad = 4.0;

  // Tuned prism style from GYM App (GlassSegmented) to eliminate black/yellow edge lines
  static const GlassStyle _liftedStyle = GlassStyle(
    ior: 1.50,
    thickness: 0.50,
    rim: 0.30,
    dispersion: 0.62,
    frost: 0.0,
    highlight: 0.44,
    magnify: 0.18,
    softness: 0.98,
  );

  late final Ticker _ticker;
  Duration _last = Duration.zero;
  double _holdElapsed = 0;
  double _width = 0.0;

  final Spring _x = Spring();
  final Spring _lift = Spring();
  final Spring _oy = Spring();
  final Spring _tg = Spring();

  bool _placed = false;
  bool _down = false;
  bool _grabbed = false;
  bool _isRtl = false;
  double _downX = 0;
  Offset _p = Offset.zero;

  int get _count => math.max(1, widget.options.length);
  int get _selIdx {
    final idx = widget.options.indexWhere((o) => o.value == widget.selectedValue);
    return idx >= 0 ? idx : 0;
  }

  double get _cw => math.max(24.0, (_width - _trackPad * 2) / _count);
  double _cx(int i) {
    final visIdx = _isRtl ? (_count - 1 - i) : i;
    return _trackPad + _cw * (visIdx + 0.5);
  }

  bool get _isAnimating {
    if (_down || _grabbed) return true;
    final tx = _cx(_selIdx);
    if ((_x.value - tx).abs() > 0.25 || _x.velocity.abs() > 0.8) return true;
    if (_lift.value.abs() > 0.005 || _lift.velocity.abs() > 0.02) return true;
    if (_oy.value.abs() > 0.15 || _oy.velocity.abs() > 0.4) return true;
    if (_tg.value.abs() > 0.005 || _tg.velocity.abs() > 0.02) return true;
    return false;
  }

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextRtl = Directionality.maybeOf(context) == TextDirection.rtl;
    if (nextRtl != _isRtl) {
      _isRtl = nextRtl;
      if (_placed && !_down && !_grabbed && !_ticker.isActive) {
        _x.snap(_cx(_selIdx));
      }
    }
  }

  @override
  void didUpdateWidget(LiquidGlassSegmentedControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedValue != widget.selectedValue && _placed) {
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
    if (_width <= 0) return;

    if (!_placed) {
      _x.snap(_cx(_selIdx));
      _placed = true;
    }

    if (_down && !_grabbed) {
      _holdElapsed += dt;
      if ((_p.dx - _downX).abs() > 6 || _holdElapsed > 0.15) {
        _grabbed = true;
      }
    }

    final lo = _cx(0);
    final hi = _cx(_count - 1);
    final raw = _grabbed ? _p.dx : _cx(_selIdx);
    final tx = raw < lo
        ? lo + (raw - lo) * 0.35
        : raw > hi
            ? hi + (raw - hi) * 0.35
            : raw;

    final span = math.max(1.0, hi - lo);
    final travel = _count <= 1
        ? 0.0
        : math.max((tx - _x.value).abs() / (0.5 * span), _x.velocity.abs() / (3.0 * span));
    final hhRest = (_height - _trackPad * 2) / 2;
    final targetOy = _grabbed
        ? ((_p.dy - _height / 2) * 0.22).clamp(-hhRest * 0.3, hhRest * 0.3).toDouble()
        : 0.0;

    _x.step(dt, tx, stiffness: _grabbed ? 420 : 170, damping: _grabbed ? 32 : 19);
    _lift.step(
      dt,
      _grabbed ? 1.0 : travel.clamp(0.0, 1.0).toDouble() * 0.9,
      stiffness: 320,
      damping: _grabbed ? 18 : 32,
    );
    if (!_grabbed && !_down && _lift.value < 0) {
      _lift.snap(0.0);
    }
    _oy.step(dt, targetOy, stiffness: 300, damping: 20);
    _tg.step(dt, _grabbed ? 1.0 : 0.0, stiffness: 240, damping: 24);

    if (mounted) setState(() {});

    if (!_isAnimating) {
      _x.snap(_cx(_selIdx));
      _lift.snap(0.0);
      _oy.snap(0.0);
      _tg.snap(0.0);
      _ticker.stop();
    }
  }

  Offset _toSegmentedLocal(Offset globalPos, Offset fallbackLocal) {
    final ro = context.findRenderObject();
    if (ro is RenderBox && ro.attached) {
      return ro.globalToLocal(globalPos);
    }
    return fallbackLocal;
  }

  void _pressed(PointerDownEvent e) {
    final local = _toSegmentedLocal(e.position, e.localPosition);
    _down = true;
    _grabbed = false;
    _holdElapsed = 0;
    _downX = local.dx;
    _p = local;
    _wakeTicker();
  }

  void _released(PointerUpEvent e, bool wasEngaged) {
    if (!_down) return;
    _p = _toSegmentedLocal(e.position, e.localPosition);
    final predictX = _grabbed ? _x.value + _x.velocity * 0.12 : _p.dx;
    final visIdx = ((predictX - _trackPad) / _cw).floor().clamp(0, _count - 1);
    final idx = _isRtl ? (_count - 1 - visIdx) : visIdx;
    _down = false;
    _grabbed = false;
    _holdElapsed = 0;
    if (wasEngaged &&
        idx < widget.options.length &&
        widget.options[idx].value != widget.selectedValue) {
      HapticFeedback.selectionClick();
      widget.onChanged(widget.options[idx].value);
    }
    _wakeTicker();
  }

  void _cancelled() {
    if (!_down && !_grabbed) return;
    _down = false;
    _grabbed = false;
    _wakeTicker();
  }

  @override
  void dispose() {
    GlassInteractionLock.release(this);
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final accent = widget.accentColor ?? LiquidGlassTheme.primary;
    final trackColor = isDark ? const Color(0xFF282830) : const Color(0xFFD0D5DF);
    final scrollable = Scrollable.maybeOf(context);
    final insideScrollable = scrollable != null;
    final scrollAxis = scrollable != null
        ? axisDirectionToAxis(scrollable.axisDirection)
        : Axis.vertical;

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.hasBoundedWidth && constraints.maxWidth.isFinite
            ? math.max(96.0, constraints.maxWidth)
            : 320.0;
        if ((w - _width).abs() > 0.5 || !_placed) {
          _width = w;
          if (!_placed) {
            _x.snap(_cx(_selIdx));
            _placed = true;
          } else if (!_down && !_grabbed && !_ticker.isActive) {
            _x.snap(_cx(_selIdx));
          }
        }

        final cw = _cw;
        final restPh = _height - _trackPad * 2;
        final hhRest = restPh / 2;
        final hwRest = cw / 2;

        final lift = _lift.value.clamp(0.0, 1.0).toDouble();
        final speed = (_x.velocity.abs() / math.max(1.0, 3.0 * cw)).clamp(0.0, 1.0);
        final sx = 1.0 + speed * 0.1;
        final stx = _grabbed ? ((_p.dx - _x.value).abs() * 0.35).clamp(0.0, hwRest * 0.2) : 0.0;
        final hh = hhRest * (1.0 + 0.3 * lift) * (1.0 - (sx - 1.0) * 0.4) + _oy.value.abs() * 0.5;
        final hw = hwRest * (1.0 + 0.12 * lift) * sx + stx;
        final ph = hh * 2;
        final pw = hw * 2;

        final lo = _cx(0);
        final hi = _cx(_count - 1);
        final cxClamped =
            _count == 1 ? lo : _x.value.clamp(lo - cw * 0.12, hi + cw * 0.12).toDouble();
        final thumbCenter = Offset(_padX + cxClamped, _padY + _height / 2 + _oy.value);
        final lensRect = Rect.fromCenter(center: thumbCenter, width: pw, height: ph);
        final idleX = _count == 1
            ? lo
            : _x.value
                .clamp(_trackPad + cw / 2, math.max(_trackPad + cw / 2, _width - _trackPad - cw / 2))
                .toDouble();

        final restStyle = _liftedStyle.copyWith(
          thickness: _liftedStyle.thickness * 0.1,
          dispersion: _liftedStyle.dispersion * 0.1,
          magnify: 0.0,
          frost: 0.0,
          highlight: _liftedStyle.highlight * 0.8,
        );
        final st = GlassStyle.lerp(restStyle, _liftedStyle, lift).copyWith(
          bodyShade: 0.0,
          tint: const Color.fromRGBO(255, 255, 255, 0.0),
        );

        // NO BoxShadow inside trackLayer (prevents bending dark arcs in Stage 2!)
        final restPillColor = isDark
            ? const Color(0xFF424656).withValues(alpha: 0.92 * (1.0 - lift))
            : const Color(0xFFF6F8FC).withValues(alpha: 0.96 * (1.0 - lift));

        return SizedBox(
          width: w,
          height: _height,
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
                    ..onControlDown = _pressed
                    ..onControlHoldEngaged = () {
                      if (_down) {
                        _grabbed = true;
                        _wakeTicker();
                      }
                    }
                    ..onControlMove = (e, isEngaged) {
                      _p = _toSegmentedLocal(e.position, e.localPosition);
                      if (isEngaged && _down) {
                        _grabbed = true;
                      }
                      if (_down) _wakeTicker();
                    }
                    ..onControlUp = (e, wasEngaged, _) {
                      _released(e, wasEngaged);
                    }
                    ..onControlCancel = _cancelled;
                },
              ),
            },
            child: Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                Positioned(
                  left: -_padX,
                  right: -_padX,
                  top: -_padY,
                  bottom: -_padY,
                  child: ControlGlassScene(
                    isDark: isDark,
                    shapes: () => [
                      if (lift > 0.01)
                        GlassShape(
                          rect: lensRect,
                          radius: hh,
                          style: st,
                          touch: Offset(_p.dx + _padX, _p.dy + _padY),
                          touchStrength: 0.3 * _tg.value.clamp(0.0, 1.0).toDouble(),
                          shadow: GlassShadow(
                            color: Color.fromRGBO(0, 0, 0, isDark ? 0.24 : 0.08 + 0.16 * lift),
                            blur: 8.0 + 20.0 * lift,
                            dy: 3.0 + 12.0 * lift,
                          ),
                        ),
                    ],
                    foregroundPainter: _SegmentedLensOverlayPainter(
                      rect: lensRect,
                      radius: hh,
                      lift: lift,
                      isDark: isDark,
                    ),
                    trackLayer: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: _padX,
                        vertical: _padY,
                      ),
                      child: SizedBox(
                        width: w,
                        height: _height,
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: <Widget>[
                            Positioned.fill(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: trackColor,
                                  borderRadius: BorderRadius.circular(_height / 2),
                                ),
                              ),
                            ),
                            if (1.0 - lift > 0.01)
                              Positioned(
                                left: idleX - cw / 2,
                                top: _trackPad,
                                width: cw,
                                height: restPh,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: restPillColor,
                                    borderRadius: BorderRadius.circular(restPh / 2),
                                  ),
                                ),
                              ),
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: _trackPad),
                              child: Row(
                                children: [
                                  for (var i = 0; i < _count; i++)
                                    Expanded(
                                      child: Semantics(
                                        button: true,
                                        selected: i == _selIdx,
                                        label: widget.options[i].label,
                                        onTap: () {
                                          if (widget.options[i].value != widget.selectedValue) {
                                            HapticFeedback.selectionClick();
                                            widget.onChanged(widget.options[i].value);
                                          }
                                        },
                                        child: Center(
                                        child: Builder(
                                          builder: (context) {
                                            final prox = (1.0 -
                                                    (_x.value - _cx(i)).abs() /
                                                        math.max(1.0, cw * 0.75))
                                                .clamp(0.0, 1.0)
                                                .toDouble();
                                            final textCol = isDark
                                                ? Color.lerp(
                                                    const Color(0xFF9AA3B5),
                                                    Colors.white,
                                                    prox,
                                                  )!
                                                : Color.lerp(
                                                    const Color(0xFF666B75),
                                                    Colors.black,
                                                    prox,
                                                  )!;
                                            final iconCol = Color.lerp(
                                              const Color(0xFF8B93A4),
                                              accent,
                                              prox,
                                            )!;
                                            return Row(
                                              mainAxisSize: MainAxisSize.min,
                                              mainAxisAlignment: MainAxisAlignment.center,
                                              children: [
                                                if (widget.options[i].icon != null) ...[
                                                  Icon(
                                                    widget.options[i].icon,
                                                    size: 15,
                                                    color: iconCol,
                                                  ),
                                                  const SizedBox(width: 5),
                                                ],
                                                Flexible(
                                                  child: Text(
                                                    widget.options[i].label,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 13.0,
                                                      fontWeight: prox > 0.5
                                                          ? FontWeight.w700
                                                          : FontWeight.w600,
                                                      color: textCol,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            );
                                          },
                                        ),
                                      ),
                                      ),
                                    ),
                                ],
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
        );
      },
    );
  }
}

class _SegmentedLensOverlayPainter extends CustomPainter {
  const _SegmentedLensOverlayPainter({
    required this.rect,
    required this.radius,
    required this.lift,
    required this.isDark,
  });

  final Rect rect;
  final double radius;
  final double lift;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    if (lift < 0.03 || rect.isEmpty) return;
    final rr = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    canvas.drawRRect(
      rr.deflate(0.6),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            Colors.white.withValues(alpha: (isDark ? 0.65 : 0.88) * lift),
            Colors.white.withValues(alpha: 0.14 * lift),
            Color.fromRGBO(195, 222, 255, (isDark ? 0.42 : 0.68) * lift),
          ],
          stops: const <double>[0.0, 0.48, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(covariant _SegmentedLensOverlayPainter old) =>
      old.rect != rect ||
      old.radius != radius ||
      old.lift != lift ||
      old.isDark != isDark;
}
