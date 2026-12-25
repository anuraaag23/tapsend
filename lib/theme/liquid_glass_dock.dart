import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'glass_scene.dart';
import 'glass_shape.dart';
import 'glass_style.dart';
import 'ios_animated_icons.dart';
import 'liquid_glass_theme.dart';
import 'rubber_elastic.dart';
import 'spring.dart';

class LiquidGlassDockTab {
  const LiquidGlassDockTab({
    required this.label,
    required this.symbol,
    this.badgeCount = 0,
    this.statusColor,
  });

  final String label;
  final IOSSymbolKind symbol;
  final int badgeCount;
  final Color? statusColor;
}

enum _DockDragMode { none, bar, trailing }

@immutable
class _ClearDockPalette {
  const _ClearDockPalette({
    required this.pillFill,
    required this.pillEdge,
    required this.idle,
    required this.act,
    required this.glowA,
    required this.label,
    required this.edge,
    required this.shadow,
    required this.glow,
    required this.near,
    required this.far,
    required this.corner,
    required this.rglow,
    required this.rglowA,
    required this.backdropLight,
    required this.backdropDark,
  });

  factory _ClearDockPalette.resolve({
    required bool isDark,
    required Color accent,
  }) =>
      isDark
          ? const _ClearDockPalette(
              pillFill: Color(0xFF3E3E48),
              pillEdge: Color(0x45FFFFFF),
              idle: Color(0xFFA8B0BE),
              act: Color(0xFFFFFFFF),
              glowA: 0.08,
              label: Color(0xFFFFFFFF),
              edge: Color(0x28FFFFFF),
              shadow: 0.30,
              glow: Color(0xFFFFFFFF),
              near: Color(0xFFFFFFFF),
              far: Color(0xFF7B859A),
              corner: Color(0xFFFFFFFF),
              rglow: Color(0xFFFFFFFF),
              rglowA: 0.12,
              backdropLight: Color(0xFF1A1A1E),
              backdropDark: Color(0xFF08080A),
            )
          : _ClearDockPalette(
              pillFill: const Color(0xFFDDDFE8),
              pillEdge: const Color(0x1E000010),
              idle: const Color(0xFF4C5360),
              act: accent,
              glowA: 0.10,
              label: const Color(0xFF0A0A0C),
              edge: const Color(0x21000010),
              shadow: 0.16,
              glow: accent,
              near: const Color(0xFFFFFFFF),
              far: const Color(0xFF3E4658),
              corner: const Color(0xFFEEF2F8),
              rglow: const Color(0xFFFFFFFF),
              rglowA: 0.18,
              backdropLight: const Color(0xFFF3F3F7),
              backdropDark: const Color(0xFFEAEAEF),
            );

  final Color pillFill;
  final Color pillEdge;
  final Color idle;
  final Color act;
  final Color label;
  final Color edge;
  final Color glow;
  final Color near;
  final Color far;
  final Color corner;
  final Color rglow;
  final Color backdropLight;
  final Color backdropDark;
  final double glowA;
  final double shadow;
  final double rglowA;
}

/// Clear 2-stage iOS 27 Light-Bending Liquid Glass Dock ported directly from
/// `GYM App` (`GlassTabBar`):
/// - `fill: null` crystal-clear refractive dock bar & detached Scan button
///   (`ior: 1.52, thickness: 1.07, rim: 1.00, dispersion: 0.55, frost: 2.5*clarity`)
/// - Shadows painted outside `_dockBoundaryKey` so NO dark arcs enter lens capture
/// - Stage 2 overhanging Dock Bubble Lens with `uBackTex = pageCapture` so transparent
///   gutters seamlessly refract live scrolling content (zero black/yellow lines).
class LiquidGlassDock extends StatefulWidget {
  const LiquidGlassDock({
    super.key,
    required this.tabs,
    required this.selectedIndex,
    required this.onChanged,
    this.glassStrength = 0.68,
    this.minimized = 0.0,
    this.trailingActionIcon,
    this.trailingActionLabel,
    this.onTrailingAction,
    this.isTrailingAnimating = false,
  });

  final List<LiquidGlassDockTab> tabs;
  final int selectedIndex;
  final ValueChanged<int> onChanged;
  final double glassStrength;
  final double minimized;
  final IOSSymbolKind? trailingActionIcon;
  final String? trailingActionLabel;
  final VoidCallback? onTrailingAction;
  final bool isTrailingAnimating;

  @override
  State<LiquidGlassDock> createState() => _LiquidGlassDockState();
}

class _LiquidGlassDockState extends State<LiquidGlassDock>
    with SingleTickerProviderStateMixin {
  static const double _padX = 44.0;
  static const double _padTop = 44.0;
  static const double _padBottom = 42.0;

  static const GlassStyle _liftedLensStyle = GlassStyle(
    ior: 1.50,
    thickness: 0.56,
    rim: 0.24,
    dispersion: 0.65,
    frost: 0.0,
    highlight: 0.14,
    magnify: 0.12,
    softness: 0.88,
    tint: Color.fromRGBO(255, 255, 255, 0.0),
  );

  // Near-zero optical distortion at rest so fading out Stage 2 never pops/flickers
  static const GlassStyle _restLensStyle = GlassStyle(
    ior: 1.01,
    thickness: 0.005,
    rim: 0.01,
    dispersion: 0.0,
    frost: 0.0,
    highlight: 0.0,
    magnify: 0.0,
    softness: 0.96,
    tint: Color.fromRGBO(255, 255, 255, 0.0),
  );

  final GlobalKey _dockBoundaryKey = GlobalKey();
  late final GlassCaptureController _dockCaptureController = GlassCaptureController(
    _dockBoundaryKey,
    requirePaintDirty: true,
    minPixelRatio: 2.0,
    bypassThrottle: () => _mode != _DockDragMode.none || _ticker.isActive,
    shouldCapture: () =>
        _mode == _DockDragMode.bar ||
        _lift.value > 0.005 ||
        _dockCaptureController.image == null,
  );

  late final Ticker _ticker;
  Duration _last = Duration.zero;
  double _maxWidth = 0;

  final Spring _x = Spring();
  final Spring _lift = Spring();
  final Spring _sp = Spring();
  final Spring _sox = Spring();
  final Spring _soy = Spring();
  final Spring _wob = Spring();
  final Spring _mergeSpring = Spring();
  late List<Spring> _tabBounce;
  late List<int> _tapTriggers;

  bool _placed = false;
  int _hoverTab = 0;
  _DockDragMode _mode = _DockDragMode.none;
  int? _activePointer;
  Offset _p = Offset.zero;
  Offset _downPos = Offset.zero;
  double _downX = 0;

  bool get _hasTrailing =>
      widget.trailingActionIcon != null && widget.onTrailingAction != null;

  double get _u {
    final w = _maxWidth <= 0 ? 350.0 : _maxWidth;
    return (w / 350.0).clamp(0.75, 1.08).toDouble();
  }

  double get _ph => (62.0 - 12.0 * widget.minimized.clamp(0.0, 1.0)) * _u;
  double get _gap => 10.0 * _u;
  double get _totalW => math.min(_maxWidth, 460.0);
  double get _dockLeft => (_maxWidth - _totalW) / 2.0;
  double get _dockFull => _hasTrailing ? (_totalW - _gap - _ph) : _totalW;
  double get _sR => _dockLeft + _totalW;
  double get _sL => _sR - _ph;
  double get _barCy => _ph / 2.0;
  double get _cw => _dockFull / math.max(1, widget.tabs.length);
  double _cellX(int i) => _dockLeft + _cw * (i + 0.5);

  int _nearest(double x) {
    final maxIdx = math.max(0, widget.tabs.length - 1);
    return ((x - _cellX(0)) / math.max(1.0, _cw)).round().clamp(0, maxIdx).toInt();
  }

  double _tanh(double x) {
    final e = math.exp(2 * x.clamp(-20.0, 20.0));
    return (e - 1) / (e + 1);
  }

  bool get _isAnimating {
    if (_mode != _DockDragMode.none) return true;
    final target = _cellX(widget.selectedIndex);
    if ((_x.value - target).abs() > 0.30 || _x.velocity.abs() > 0.8) return true;
    if (_lift.value.abs() > 0.003 || _lift.velocity.abs() > 0.015) return true;
    if (_sp.value.abs() > 0.005 || _sp.velocity.abs() > 0.02) return true;
    if (_sox.value.abs() > 0.15 || _sox.velocity.abs() > 0.4) return true;
    if (_soy.value.abs() > 0.15 || _soy.velocity.abs() > 0.4) return true;
    if (_wob.value.abs() > 0.005 || _wob.velocity.abs() > 0.02) return true;
    if (_mergeSpring.value.abs() > 0.005 || _mergeSpring.velocity.abs() > 0.02) return true;
    return _tabBounce.any((s) => s.value.abs() > 0.005 || s.velocity.abs() > 0.02);
  }

  @override
  void initState() {
    super.initState();
    _hoverTab = widget.selectedIndex;
    _tabBounce = List<Spring>.generate(widget.tabs.length, (_) => Spring());
    _tapTriggers = List<int>.filled(widget.tabs.length, 0);
    _ticker = createTicker(_onTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (GlassShader.isReady) {
      _dockCaptureController.start(
        2.25,
        () => mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0,
      );
    } else {
      GlassShader.load().then((ready) {
        if (ready && mounted) {
          _dockCaptureController.start(
            2.25,
            () => mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0,
          );
        }
      });
    }
  }

  @override
  void didUpdateWidget(LiquidGlassDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hadTrailing =
        oldWidget.trailingActionIcon != null && oldWidget.onTrailingAction != null;
    if (hadTrailing != _hasTrailing) {
      if (_mode == _DockDragMode.none && !_ticker.isActive) {
        _x.snap(_cellX(widget.selectedIndex));
      } else {
        _wakeTicker();
      }
    }
    if (widget.tabs.length != _tabBounce.length) {
      _tabBounce = List<Spring>.generate(widget.tabs.length, (_) => Spring());
      _tapTriggers = List<int>.filled(widget.tabs.length, 0);
    }
    if (_mode != _DockDragMode.bar && widget.selectedIndex != oldWidget.selectedIndex) {
      _hoverTab = widget.selectedIndex;
      if (widget.selectedIndex >= 0 && widget.selectedIndex < _tapTriggers.length) {
        _tapTriggers[widget.selectedIndex]++;
        _tabBounce[widget.selectedIndex].velocity = 5.4;
      }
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
    if (_maxWidth <= 0) return;

    if (!_placed) {
      _x.snap(_cellX(widget.selectedIndex));
      _placed = true;
    }

    final grabbed = _mode == _DockDragMode.bar;
    final lo = _cellX(0);
    final hi = _cellX(math.max(0, widget.tabs.length - 1));
    final raw = grabbed ? _p.dx : _cellX(widget.selectedIndex);
    final tx = raw < lo
        ? lo + (raw - lo) * 0.45
        : raw > hi
            ? hi + (raw - hi) * 0.45
            : raw;

    _x.step(dt, tx, stiffness: grabbed ? 380 : 210, damping: grabbed ? 30 : 24);
    // Critically damped release on _lift prevents negative-to-positive rebound flicker after settling
    _lift.step(
      dt,
      grabbed ? 1.0 : 0.0,
      stiffness: grabbed ? 340 : 300,
      damping: grabbed ? 24 : 36,
    );
    if (!grabbed && _lift.value < 0) {
      _lift.snap(0.0);
    }
    _sp.step(dt, _mode == _DockDragMode.trailing ? 1 : 0, stiffness: 360, damping: 18);

    final heldTrailing = _mode == _DockDragMode.trailing;
    final c0 = Offset((_sL + _sR) / 2, _barCy);
    final rawDx = heldTrailing ? (_p.dx - c0.dx) : 0.0;
    final limLeft = 0.44 * _ph;
    final limRight = 0.30 * _ph;
    final limY = 0.28 * _ph;
    final targetOx = !heldTrailing
        ? 0.0
        : (rawDx < 0
            ? limLeft * _tanh(rawDx / (_ph * 0.72))
            : limRight * _tanh(rawDx / (_ph * 0.90)));
    _sox.step(dt, targetOx, stiffness: 280, damping: 18);
    _soy.step(
      dt,
      heldTrailing ? limY * _tanh((_p.dy - c0.dy) / (_ph * 0.9)) : 0,
      stiffness: 260,
      damping: 18,
    );
    final rawPull =
        ((-_sox.value - 1.2 * _u) / math.max(1.0, 0.17 * _ph))
            .clamp(0.0, 1.0)
            .toDouble();
    final pullTowardDock = Curves.easeOut.transform(rawPull);
    _mergeSpring.step(
      dt,
      pullTowardDock,
      stiffness: 260,
      damping: 22,
    );
    if (_mergeSpring.value < 0) _mergeSpring.snap(0.0);
    _wob.step(
      dt,
      (_x.velocity.abs() / (5 * math.max(1.0, _cw))).clamp(0.0, 1.0).toDouble(),
      stiffness: 300,
      damping: 14,
    );

    if (grabbed) {
      final near = _nearest(_p.dx);
      if (near != _hoverTab) {
        _hoverTab = near;
        HapticFeedback.selectionClick();
      }
    }

    for (var i = 0; i < _tabBounce.length; i++) {
      final downTarget = (grabbed && _hoverTab == i) ? -0.8 : 0.0;
      _tabBounce[i].step(dt, downTarget, stiffness: 380, damping: 16);
    }

    if (mounted) setState(() {});

    if (!_isAnimating) {
      _lift.snap(0.0);
      _mergeSpring.snap(0.0);
      _ticker.stop();
    }
  }

  void _onDown(int pointer, Offset p) {
    if (_activePointer != null || GlassInteractionLock.isLockedByOther(this)) return;
    final u = _u;
    final inY = (p.dy - _barCy).abs() <= _ph / 2 + 12 * u;
    final inDock = inY && p.dx >= _dockLeft - 8 * u && p.dx <= _dockLeft + _dockFull + 8 * u;
    final inTrailing = _hasTrailing && inY && p.dx >= _sL - 6 * u && p.dx <= _sR + 6 * u;
    if (!inDock && !inTrailing) return;

    GlassInteractionLock.tryAcquire(this, lockScroll: true);
    _activePointer = pointer;
    _p = p;
    _downPos = p;
    _mode = _DockDragMode.none;
    if (inTrailing) {
      _mode = _DockDragMode.trailing;
    } else if (inDock) {
      _mode = _DockDragMode.bar;
      _downX = p.dx;
      _hoverTab = _nearest(p.dx);
    }
    _wakeTicker();
  }

  void _onUp(int pointer, {required bool cancelled}) {
    if (_activePointer != pointer) return;
    _activePointer = null;
    GlassInteractionLock.release(this);

    if (!cancelled) {
      if (_mode == _DockDragMode.trailing) {
        if ((_p - _downPos).distance < 18.0 * _u) {
          HapticFeedback.lightImpact();
          widget.onTrailingAction?.call();
        }
      } else if (_mode == _DockDragMode.bar) {
        final tap = (_p.dx - _downX).abs() < 10 * _u;
        final chosen = _nearest(tap ? _downX : _p.dx);
        _hoverTab = chosen;
        if (chosen >= 0 && chosen < _tapTriggers.length) {
          _tapTriggers[chosen]++;
          _tabBounce[chosen].velocity = 5.4;
        }
        HapticFeedback.selectionClick();
        if (chosen != widget.selectedIndex) {
          widget.onChanged(chosen);
        }
      }
    }
    _mode = _DockDragMode.none;
    _wakeTicker();
  }

  @override
  void dispose() {
    GlassInteractionLock.release(this);
    _dockCaptureController.dispose();
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final accent = LiquidGlassTheme.accentInk(context);
    final th = _ClearDockPalette.resolve(isDark: isDark, accent: accent);
    final pageCapture = GlassSceneScope.maybeOf(context);
    final tabCount = widget.tabs.length;
    final clarity = ((widget.glassStrength - 0.25) / 0.75).clamp(0.0, 1.0).toDouble();
    final barFrost = (2.5 * (0.45 + clarity * 0.85)).clamp(0.5, 4.5).toDouble();
    final labelFactor = (1.0 - widget.minimized).clamp(0.0, 1.0).toDouble();

    final screenW = MediaQuery.sizeOf(context).width;
    final horizInset = screenW < 360 ? 6.0 : 12.0;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: horizInset),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final nextW = constraints.hasBoundedWidth && constraints.maxWidth.isFinite
                  ? constraints.maxWidth
                  : 360.0;
              if ((nextW - _maxWidth).abs() > 0.5 || !_placed) {
                _maxWidth = nextW;
                if (!_placed || (_mode == _DockDragMode.none && !_ticker.isActive)) {
                  _x.snap(_cellX(widget.selectedIndex));
                  _placed = true;
                }
              }

              final u = _u;
              final ph = _ph;
              final l = _lift.value.clamp(0.0, 1.1).toDouble();
              final lc = l.clamp(0.0, 1.0).toDouble();
              final w = _wob.value.clamp(0.0, 0.8).toDouble();

              final inset = 4.0 * u;
              final rhh = ph / 2 - inset;
              final rhw = math.max(rhh, _cw / 2 - inset);
              final lhw = (rhw + (math.max(rhw + 6 * u, ph * 0.86) - rhw) * l) * (1 + 0.06 * w);
              final lhh = (rhh + (ph * 0.66 - rhh) * l) * (1 - 0.02 * w);
              final pad = inset - (12.0 * u + inset) * lc;
              final lo = _dockLeft + pad + lhw;
              final hi = _dockLeft + _dockFull - pad - lhw;
              final lcx = _x.value.clamp(lo, math.max(lo, hi)).toDouble();
              final lr = lhh;

              final lensRect = Rect.fromCenter(
                center: Offset(lcx, _barCy),
                width: lhw * 2,
                height: lhh * 2,
              );
              final spv = _sp.value.clamp(0.0, 1.0).toDouble();
              final sox = _sox.value;
              final soy = _soy.value;
              final mergeVal = _mergeSpring.value.clamp(0.0, 1.0).toDouble();
              final trailingBase = Rect.fromLTWH(_sL, _barCy - ph / 2, ph, ph);

              final swx = trailingBase.width * 0.03 * spv;
              final swy = trailingBase.height * 0.03 * spv;
              final minLeftEdge = math.max(
                _dockLeft + ph * 0.85,
                (_dockLeft + _dockFull) - 0.34 * ph,
              );
              final lEdge = (trailingBase.left - swx + math.min(sox, 0) + 0.15 * math.max(sox, 0))
                  .clamp(minLeftEdge, trailingBase.right - ph * 0.65)
                  .toDouble();
              final rEdge = math.min(
                _maxWidth + _padX * 0.42,
                trailingBase.right + swx + math.max(sox, 0) + 0.22 * math.min(sox, 0),
              );
              final sqx = 0.11 * soy.abs();
              final sqy = 0.11 * sox.abs();
              final tEdge = (trailingBase.top - swy + math.min(soy, 0) + 0.15 * math.max(soy, 0) + sqy / 2)
                  .clamp(_barCy - ph / 2 - 20.0 * u, _barCy + ph / 2)
                  .toDouble();
              final bEdge = (trailingBase.bottom + swy + math.max(soy, 0) + 0.15 * math.min(soy, 0) - sqy / 2)
                  .clamp(tEdge + ph * 0.68, _barCy + ph / 2 + 20.0 * u)
                  .toDouble();
              final liveW = math.max(ph * 0.72, rEdge - lEdge - sqx);
              final liveH = math.max(ph * 0.68, bEdge - tEdge);
              final trailingLive = Rect.fromLTRB(
                (lEdge + rEdge) / 2 - liveW / 2,
                tEdge,
                (lEdge + rEdge) / 2 + liveW / 2,
                tEdge + liveH,
              );

              // Use real edge gap (with correct negative-leftward displacement sign)
              final liveGap = _hasTrailing
                  ? (trailingLive.left - (_dockLeft + _dockFull))
                  : _gap;
              final rawBridge = _hasTrailing && (_sox.value < -0.6 * u || mergeVal > 0.005)
                  ? ((_gap * 0.94 - liveGap) / math.max(1.0, _gap * 0.95 + 8.0 * u))
                      .clamp(0.0, 1.0)
                      .toDouble()
                  : 0.0;
              final mergeAmount = Curves.easeInOutCubic.transform(
                math.max(mergeVal, rawBridge).clamp(0.0, 1.0).toDouble(),
              );
              final meniscusPull = mergeAmount * 3.8 * u;
              final dockRect = Rect.fromLTWH(
                _dockLeft,
                _barCy - ph / 2,
                _dockFull + meniscusPull,
                ph,
              );
              final trailingR = math.min(trailingLive.width, trailingLive.height) / 2;
              final cARight = math.max(dockRect.left + ph / 2, dockRect.right - ph / 2);
              final cBLeft = math.min(trailingLive.right - trailingR, trailingLive.left + trailingR);
              final centerDist = (Offset(cBLeft, trailingLive.center.dy) -
                      Offset(cARight, dockRect.center.dy))
                  .distance;
              final gapNeed = math.max(0.0, centerDist - ph / 2 - trailingR);
              // Localized optical fillet K avoids giant vertical ballooning above Settings tab
              final mergeK = _hasTrailing && mergeAmount > 0.01
                  ? ((gapNeed * 2.25 + 13.5 * u) * mergeAmount)
                      .clamp(0.0, 22.0 * u)
                      .toDouble()
                  : 0.0;

              const padOffset = Offset(_padX, _padTop);
              final mergedOutline = (_hasTrailing && mergeK > 0.25)
                  ? _buildMergedDockPath(
                      dockRect.shift(padOffset),
                      ph / 2,
                      trailingLive.shift(padOffset),
                      trailingR,
                      mergeK,
                    )
                  : null;

              // Exact GYM App clear light-bending bar preset: fill: null + rim: 1.00 + thickness: 1.07
              final barStyle = GlassStyle(
                ior: 1.52,
                thickness: 1.07,
                rim: 1.00,
                dispersion: 0.55,
                frost: barFrost,
                highlight: 0.11,
                magnify: 0.00,
                tint: const Color.fromRGBO(255, 255, 255, 0.0),
              );
              final lensStyle = GlassStyle.lerp(_restLensStyle, _liftedLensStyle, lc);
              final restPillOpacity = (1.0 - lc * 1.45).clamp(0.0, 1.0).toDouble();
              final lensVisible = lc > 0.005 && lhw > 1 && lhh > 1;
              final lensFadeStrength = ((lc - 0.005) / 0.14).clamp(0.0, 1.0).toDouble();

              GlassShadow barShadow() => GlassShadow(
                    color: Color.fromRGBO(0, 0, 0, th.shadow),
                    blur: 28 * u,
                    dy: 12 * u,
                    contact: 0.25,
                  );

              final barShapes = <GlassShape>[
                if (_hasTrailing && mergeK > 0.25)
                  GlassShape(
                    rect: dockRect.shift(padOffset),
                    radius: ph / 2,
                    rect2: trailingLive.shift(padOffset),
                    radius2: math.min(trailingLive.width, trailingLive.height) / 2,
                    merge: mergeK,
                    style: barStyle,
                    touch: _mode == _DockDragMode.trailing ? (_p + padOffset) : null,
                    touchStrength: 0.24 * spv,
                  )
                else ...[
                  GlassShape(
                    rect: dockRect.shift(padOffset),
                    radius: ph / 2,
                    style: barStyle,
                  ),
                  if (_hasTrailing)
                    GlassShape(
                      rect: trailingLive.shift(padOffset),
                      radius: math.min(trailingLive.width, trailingLive.height) / 2,
                      style: barStyle,
                      touch: _mode == _DockDragMode.trailing ? (_p + padOffset) : null,
                      touchStrength: 0.18 * spv,
                    ),
                ],
              ];

              final lensShape = GlassShape(
                rect: lensRect.shift(padOffset),
                radius: lr,
                style: lensStyle,
                touch: _p + padOffset,
                touchStrength: _mode == _DockDragMode.bar ? 0.25 * lc : 0,
              );

              final shadowSpecs = <(Rect, double, GlassShadow)>[
                if (mergedOutline == null) ...[
                  (dockRect.shift(padOffset), ph / 2, barShadow()),
                  if (_hasTrailing)
                    (
                      trailingLive.shift(padOffset),
                      math.min(trailingLive.width, trailingLive.height) / 2,
                      barShadow(),
                    ),
                ],
                if (lensVisible)
                  (
                    lensRect.shift(padOffset),
                    lr,
                    GlassShadow.lifted(lc, u: u, strength: lensFadeStrength),
                  ),
              ];

              final activeIdx = _mode == _DockDragMode.bar ? _hoverTab : widget.selectedIndex;

              return SizedBox(
                width: _maxWidth,
                height: ph,
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (e) => _onDown(e.pointer, e.localPosition),
                  onPointerMove: (e) {
                    if (e.pointer != _activePointer) return;
                    _p = e.localPosition;
                    if (_mode != _DockDragMode.none) _wakeTicker();
                  },
                  onPointerUp: (e) => _onUp(e.pointer, cancelled: false),
                  onPointerCancel: (e) => _onUp(e.pointer, cancelled: true),
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      // Layer 0: Shadows painted strictly outside captured RepaintBoundary
                      // so dark shadows never refract as black arcs inside the glass lens!
                      Positioned(
                        left: -_padX,
                        right: -_padX,
                        top: -_padTop,
                        bottom: -_padBottom,
                        child: IgnorePointer(
                          child: CustomPaint(
                            painter: _DockShadowsPainter(
                              specs: shadowSpecs,
                              mergedPath: mergedOutline,
                              mergedShadow: mergedOutline != null ? barShadow() : null,
                            ),
                          ),
                        ),
                      ),
                      // Stage 1: Clear light-bending bar shapes refracting Stage 0 (pageCapture)
                      // + hairline edge + translucent rest pill + sharp tab icons/badges.
                      Positioned(
                        left: -_padX,
                        right: -_padX,
                        top: -_padTop,
                        bottom: -_padBottom,
                        child: RepaintBoundary(
                          key: _dockBoundaryKey,
                          child: GlassPaintObserver(
                            controller: _dockCaptureController,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: <Widget>[
                                if (pageCapture != null && !pageCapture.isDisposed)
                                  Positioned.fill(
                                    child: IgnorePointer(
                                      child: Builder(
                                        builder: (barContext) => CustomPaint(
                                          painter: GlassShapesPainter(
                                            controller: pageCapture,
                                            transparentFallback: true,
                                            allowAmbientFallback: false,
                                            shapes: () => barShapes,
                                            isDark: isDark,
                                            getOrigin: () => GlassSceneScope.originOf(
                                              barContext,
                                              pageCapture,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                Positioned.fill(
                                  child: IgnorePointer(
                                    child: Builder(
                                      builder: (paintContext) => CustomPaint(
                                        painter: _DockChromePainter(
                                          hasLiveBackdrop: pageCapture != null &&
                                              !pageCapture.isDisposed &&
                                              GlassShader.isReady,
                                          clarity: clarity,
                                          dockRect: dockRect.shift(padOffset),
                                          trailingRect:
                                              _hasTrailing ? trailingLive.shift(padOffset) : null,
                                          mergedPath: mergedOutline,
                                          mergeAmount: mergeAmount,
                                          restLensRect: lensRect.shift(padOffset),
                                          restLensRadius: lr,
                                          restPillOpacity: restPillOpacity,
                                          isDark: isDark,
                                          u: u,
                                          theme: th,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                for (var i = 0; i < tabCount; i++)
                                  Positioned(
                                    left: dockRect.left + _cw * i + _padX,
                                    top: dockRect.top + _padTop,
                                    width: _cw,
                                    height: ph,
                                    child: _DockTabContent(
                                      tab: widget.tabs[i],
                                      selected: activeIdx == i,
                                      proximity: (() {
                                        final d = (lcx - _cellX(i)).abs();
                                        return (1.0 - d / (0.8 * math.max(1.0, _cw)))
                                            .clamp(0.0, 1.0)
                                            .toDouble();
                                      })(),
                                      lift: lc,
                                      rubberScale:
                                          1.0 + _tabBounce[i].value.clamp(-0.14, 0.18).toDouble() * 0.65,
                                      trigger: _tapTriggers[i],
                                      labelFactor: labelFactor,
                                      palette: th,
                                      isDark: isDark,
                                      u: u,
                                      onSemanticsTap: () => widget.onChanged(i),
                                    ),
                                  ),
                                if (_hasTrailing)
                                  Positioned.fromRect(
                                    rect: trailingLive.shift(padOffset),
                                    child: Semantics(
                                      button: true,
                                      label: widget.trailingActionLabel ?? 'Quick Action',
                                      onTap: widget.onTrailingAction,
                                      child: Center(
                                        child: Transform.scale(
                                          scale: 1.0 + 0.08 * spv + 0.06 * mergeAmount,
                                          child: IOSAnimatedIcon(
                                            kind: widget.trailingActionIcon!,
                                            size: 21.5 * u,
                                            color: th.act,
                                            active: widget.isTrailingAnimating,
                                            isDark: isDark,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      // Stage 2: Always-mounted Lifted Dock Bubble Lens (no mount/unmount pop flicker!)
                      Positioned(
                        left: -_padX,
                        right: -_padX,
                        top: -_padTop,
                        bottom: -_padBottom,
                        child: IgnorePointer(
                          child: RepaintBoundary(
                            child: Builder(
                              builder: (lensContext) => CustomPaint(
                                painter: GlassShapesPainter(
                                  controller: _dockCaptureController,
                                  backdropController: pageCapture,
                                  transparentFallback: true,
                                  shapes: () => lensVisible
                                      ? <GlassShape>[lensShape]
                                      : const <GlassShape>[],
                                  isDark: isDark,
                                  getOrigin: () => GlassSceneScope.originOf(
                                    lensContext,
                                    _dockCaptureController,
                                  ),
                                  getBackdropOrigin: () => GlassSceneScope.originOf(
                                    lensContext,
                                    pageCapture,
                                  ),
                                ),
                                foregroundPainter: _LensRimPainter(
                                  rect: lensRect.shift(padOffset),
                                  radius: lr,
                                  amount: lensVisible ? lc : 0.0,
                                  u: u,
                                  isDark: isDark,
                                  theme: th,
                                  dockRect: dockRect.shift(padOffset),
                                  trailingRect: _hasTrailing
                                      ? trailingLive.shift(padOffset)
                                      : Rect.zero,
                                  sceneSize: Size(
                                    _maxWidth + _padX * 2,
                                    ph + _padTop + _padBottom,
                                  ),
                                  cellX: (i) => _cellX(i) + _padX,
                                  tabCount: tabCount,
                                ),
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
        ),
      ),
    );
  }
}

double _dockSdRoundBox(double px, double py, Rect r, double rad) {
  final hx = r.width * 0.5;
  final hy = r.height * 0.5;
  final cx = r.center.dx;
  final cy = r.center.dy;
  final effR = math.min(rad, math.min(hx, hy));
  final qx = (px - cx).abs() - hx + effR;
  final qy = (py - cy).abs() - hy + effR;
  final mx = math.max(qx, 0.0);
  final my = math.max(qy, 0.0);
  return math.min(math.max(qx, qy), 0.0) + math.sqrt(mx * mx + my * my) - effR;
}

double _dockSmin(double a, double b, double k) {
  if (k <= 0.0) return math.min(a, b);
  final h = math.max(k - (a - b).abs(), 0.0) / k;
  return math.min(a, b) - h * h * k * 0.25;
}

/// Exact SDF-synchronized C1 outline tracing `smin(sdRoundBox(a), sdRoundBox(b), mergeK) == 0`.
/// Always aligns 1:1 with `shaders/glass.frag` (horizontal, overlapped, or diagonal pulls)
/// and returns `null` only while the liquid saddle is not yet connected (`saddle > -0.15`),
/// eliminating abrupt null snaps and double internal outlines.
@visibleForTesting
Path? debugBuildMergedDockPath(
  Rect a,
  double rA,
  Rect b,
  double rB,
  double mergeK,
) =>
    _buildMergedDockPath(a, rA, b, rB, mergeK);

Path? _buildMergedDockPath(
  Rect a,
  double rA,
  Rect b,
  double rB,
  double mergeK,
) {
  if (mergeK <= 0.25 || a.isEmpty || b.isEmpty) return null;
  final radA = math.min(rA, math.min(a.width, a.height) * 0.5);
  final radB = math.min(rB, math.min(b.width, b.height) * 0.5);
  if (radA <= 1.0 || radB <= 1.0) return null;

  if (b.left > a.right + mergeK * 0.6) return null;

  double sceneSd(double px, double py) => _dockSmin(
        _dockSdRoundBox(px, py, a, radA),
        _dockSdRoundBox(px, py, b, radB),
        mergeK,
      );

  final cALeft = math.min(a.right - radA, a.left + radA);
  final cARight = math.max(a.left + radA, a.right - radA);
  final cBLeft = math.min(b.right - radB, b.left + radB);
  final cBRight = math.max(b.left + radB, b.right - radB);
  final cyA = a.center.dy;
  final cyB = b.center.dy;

  if (cBRight <= cALeft + 4.0) return null;

  // Verify the liquid bridge is genuinely fused across the neck in the GLSL SDF
  final spanStart = math.min(cARight, cBLeft);
  final spanEnd = math.max(cARight, cBLeft);
  final minRad = math.min(radA, radB);
  var worstBridgeSd = -999.0;
  for (var i = 0; i <= 8; i++) {
    final t = i / 8.0;
    final x = spanStart + (spanEnd - spanStart) * t;
    final spineBaseY = cyA + (cyB - cyA) * (spanStart == spanEnd ? 0.5 : t);
    var bestY = sceneSd(x, spineBaseY);
    for (final frac in const <double>[-0.32, -0.16, 0.16, 0.32]) {
      final candidate = sceneSd(x, spineBaseY + frac * minRad);
      if (candidate < bestY) bestY = candidate;
    }
    if (bestY > worstBridgeSd) worstBridgeSd = bestY;
  }
  if (worstBridgeSd > -0.15) return null;

  double findInnerY(double x) {
    final t = x <= cARight
        ? 0.0
        : (x >= cBLeft ? 1.0 : (x - cARight) / math.max(1e-3, cBLeft - cARight));
    final base = cyA + (cyB - cyA) * t;
    if (sceneSd(x, base) < -0.05) return base;
    var bestY = base;
    var bestSd = sceneSd(x, base);
    final loSearch = math.min(cyA, cyB) - 0.38 * minRad;
    final hiSearch = math.max(cyA, cyB) + 0.38 * minRad;
    for (var s = 0; s <= 8; s++) {
      final y = loSearch + (hiSearch - loSearch) * (s / 8.0);
      final v = sceneSd(x, y);
      if (v < bestSd) {
        bestSd = v;
        bestY = y;
      }
    }
    return bestY;
  }

  double bisectY(double x, double innerY, double outerY) {
    var lo = innerY;
    var hi = outerY;
    for (var it = 0; it < 9; it++) {
      final mid = (lo + hi) * 0.5;
      if (sceneSd(x, mid) < 0.0) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return (lo + hi) * 0.5;
  }

  Offset bisectRay(Offset origin, double cosA, double sinA, double maxR) {
    var lo = 0.0;
    var hi = maxR;
    for (var it = 0; it < 9; it++) {
      final mid = (lo + hi) * 0.5;
      if (sceneSd(origin.dx + cosA * mid, origin.dy + sinA * mid) < 0.0) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    final r = (lo + hi) * 0.5;
    return Offset(origin.dx + cosA * r, origin.dy + sinA * r);
  }

  final bridgeStartX = (math.min(a.right, b.left) - mergeK - 4.0)
      .clamp(cALeft + 2.0, math.max(cALeft + 2.0, cARight - 4.0))
      .toDouble();
  final topOuterY = math.min(a.top, b.top) - 0.36 * mergeK - 4.0;
  final botOuterY = math.max(a.bottom, b.bottom) + 0.36 * mergeK + 4.0;

  const xSamples = 26;
  const capSamples = 14;
  final topPts = <Offset>[];
  final botPts = <Offset>[];

  for (var i = 0; i <= xSamples; i++) {
    final t = i / xSamples;
    final x = bridgeStartX + (cBRight - bridgeStartX) * t;
    final innerY = findInnerY(x);
    topPts.add(Offset(x, bisectY(x, innerY, topOuterY)));
    botPts.add(Offset(x, bisectY(x, innerY, botOuterY)));
  }

  final rightCapPts = <Offset>[];
  final rightCapOrigin = Offset(cBRight, cyB);
  final maxCapR = radB + 0.36 * mergeK + 6.0;
  for (var i = 1; i < capSamples; i++) {
    final theta = -math.pi / 2 + math.pi * (i / capSamples);
    rightCapPts.add(bisectRay(rightCapOrigin, math.cos(theta), math.sin(theta), maxCapR));
  }

  final contour = <Offset>[
    ...topPts,
    ...rightCapPts,
    ...botPts.reversed,
  ];

  final path = Path()
    ..moveTo(cALeft, a.top)
    ..lineTo(contour.first.dx, contour.first.dy);

  for (var i = 1; i < contour.length - 1; i++) {
    final cur = contour[i];
    final next = contour[i + 1];
    final mid = Offset((cur.dx + next.dx) * 0.5, (cur.dy + next.dy) * 0.5);
    path.quadraticBezierTo(cur.dx, cur.dy, mid.dx, mid.dy);
  }
  path
    ..lineTo(contour.last.dx, contour.last.dy)
    ..lineTo(cALeft, a.bottom)
    ..arcTo(
      Rect.fromCircle(center: Offset(cALeft, cyA), radius: radA),
      math.pi / 2,
      math.pi,
      false,
    )
    ..close();

  return path;
}

class _DockChromePainter extends CustomPainter {
  _DockChromePainter({
    required this.hasLiveBackdrop,
    required this.clarity,
    required this.dockRect,
    required this.trailingRect,
    required this.mergedPath,
    required this.mergeAmount,
    required this.restLensRect,
    required this.restLensRadius,
    required this.restPillOpacity,
    required this.isDark,
    required this.u,
    required this.theme,
  });

  final bool hasLiveBackdrop;
  final double clarity;
  final Rect dockRect;
  final Rect? trailingRect;
  final Path? mergedPath;
  final double mergeAmount;
  final Rect restLensRect;
  final double restLensRadius;
  final double restPillOpacity;
  final bool isDark;
  final double u;
  final _ClearDockPalette theme;

  @override
  void paint(Canvas canvas, Size size) {
    final unifiedPath = mergedPath;
    final bool isUnified = unifiedPath != null && trailingRect != null;
    final double bridgeMix = isUnified ? 1.0 : 0.0;
    final double separateMix = isUnified ? 0.0 : 1.0;

    if (isUnified) {
      final unionBounds = unifiedPath.getBounds();
      if (!hasLiveBackdrop) {
        canvas.drawPath(
          unifiedPath,
          Paint()
            ..color = (isDark
                    ? const Color.fromRGBO(20, 22, 28, 0.42)
                    : const Color.fromRGBO(248, 250, 255, 0.56))
                .withValues(alpha: (isDark ? 0.42 : 0.56) * bridgeMix),
        );
      }
      canvas.drawPath(
        unifiedPath,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: isDark
                ? <Color>[
                    Color.fromRGBO(255, 255, 255, 0.11 * bridgeMix),
                    const Color.fromRGBO(255, 255, 255, 0.0),
                    const Color.fromRGBO(0, 0, 0, 0.0),
                  ]
                : <Color>[
                    Color.fromRGBO(255, 255, 255, 0.28 * bridgeMix),
                    const Color.fromRGBO(255, 255, 255, 0.0),
                    const Color.fromRGBO(0, 0, 0, 0.0),
                  ],
            stops: const <double>[0.0, 0.48, 1.0],
          ).createShader(unionBounds),
      );
      canvas.drawPath(
        unifiedPath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.05
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: isDark
                ? <Color>[
                    const Color(0x62FFFFFF).withValues(alpha: 0.38 * bridgeMix),
                    const Color(0x20FFFFFF).withValues(alpha: 0.12 * bridgeMix),
                    const Color(0x38FFFFFF).withValues(alpha: 0.22 * bridgeMix),
                  ]
                : <Color>[
                    const Color(0xDCFFFFFF).withValues(alpha: 0.86 * bridgeMix),
                    theme.edge.withValues(alpha: theme.edge.a * bridgeMix),
                    const Color(0x9CFFFFFF).withValues(alpha: 0.61 * bridgeMix),
                  ],
            stops: const <double>[0.0, 0.5, 1.0],
          ).createShader(unionBounds),
      );
    }

    if (separateMix > 0.005) {
      final targets = <Rect>[dockRect, ?trailingRect];
      for (final rc in targets) {
        final rr = RRect.fromRectAndRadius(rc, Radius.circular(rc.height / 2));

        // Transparent when live GlassShapesPainter is active; subtle frosted wash only
        // in standalone test bindings without a backdrop capture ancestor.
        if (!hasLiveBackdrop) {
          canvas.drawRRect(
            rr,
            Paint()
              ..color = (isDark
                      ? const Color.fromRGBO(20, 22, 28, 0.42)
                      : const Color.fromRGBO(248, 250, 255, 0.56))
                  .withValues(alpha: (isDark ? 0.42 : 0.56) * separateMix),
          );
        }

        // Top glossy liquid highlight gradient (0% murky fill)
        canvas.drawRRect(
          rr,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: isDark
                  ? <Color>[
                      Color.fromRGBO(255, 255, 255, 0.08 * separateMix),
                      const Color.fromRGBO(255, 255, 255, 0.0),
                      const Color.fromRGBO(0, 0, 0, 0.0),
                    ]
                  : <Color>[
                      Color.fromRGBO(255, 255, 255, 0.24 * separateMix),
                      const Color.fromRGBO(255, 255, 255, 0.0),
                      const Color.fromRGBO(0, 0, 0, 0.0),
                    ],
              stops: const <double>[0.0, 0.45, 1.0],
            ).createShader(rc),
        );

        // Single crisp perimeter highlight hairline
        canvas.drawRRect(
          rr.deflate(0.5),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.9
            ..shader = LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isDark
                  ? <Color>[
                      const Color(0x48FFFFFF).withValues(alpha: 0.28 * separateMix),
                      const Color(0x14FFFFFF).withValues(alpha: 0.08 * separateMix),
                      const Color(0x28FFFFFF).withValues(alpha: 0.16 * separateMix),
                    ]
                  : <Color>[
                      const Color(0xB8FFFFFF).withValues(alpha: 0.72 * separateMix),
                      theme.edge.withValues(alpha: theme.edge.a * separateMix),
                      const Color(0x78FFFFFF).withValues(alpha: 0.47 * separateMix),
                    ],
              stops: const <double>[0.0, 0.5, 1.0],
            ).createShader(rc),
        );
      }
    }

    // Translucent rest selection pill clipped cleanly inside dockRect (never protrudes)
    if (restPillOpacity > 0.01 &&
        restLensRect.width > 4 &&
        restLensRect.height > 4) {
      final dockClip = RRect.fromRectAndRadius(
        dockRect,
        Radius.circular(dockRect.height / 2),
      );
      final pillRr = RRect.fromRectAndRadius(
        restLensRect,
        Radius.circular(restLensRadius),
      );
      final restPillAlpha = (isDark
              ? (hasLiveBackdrop ? ui.lerpDouble(0.72, 0.34, clarity)! : 0.78)
              : (hasLiveBackdrop ? ui.lerpDouble(0.82, 0.44, clarity)! : 0.84)) *
          restPillOpacity;
      canvas.save();
      if (unifiedPath != null) {
        canvas.clipPath(unifiedPath);
      } else {
        canvas.clipRRect(dockClip);
      }
      canvas
        ..drawRRect(
          pillRr,
          Paint()..color = theme.pillFill.withValues(alpha: restPillAlpha),
        )
        ..drawRRect(
          pillRr,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[
                Colors.white.withValues(alpha: (isDark ? 0.16 : 0.44) * restPillOpacity),
                Colors.transparent,
                Colors.black.withValues(alpha: (isDark ? 0.08 : 0.04) * restPillOpacity),
              ],
            ).createShader(restLensRect),
        )
        ..drawRRect(
          pillRr.deflate(0.5 * u),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.85 * u
            ..color = theme.pillEdge.withValues(
              alpha: theme.pillEdge.a * restPillOpacity,
            ),
        )
        ..restore();
    }
  }

  @override
  bool shouldRepaint(covariant _DockChromePainter old) =>
      old.hasLiveBackdrop != hasLiveBackdrop ||
      old.clarity != clarity ||
      old.dockRect != dockRect ||
      old.trailingRect != trailingRect ||
      (old.mergedPath == null) != (mergedPath == null) ||
      mergeAmount > 0.001 ||
      old.mergeAmount != mergeAmount ||
      old.restLensRect != restLensRect ||
      old.restLensRadius != restLensRadius ||
      old.restPillOpacity != restPillOpacity ||
      old.isDark != isDark ||
      old.u != u ||
      old.theme.pillFill != theme.pillFill ||
      old.theme.edge != theme.edge;
}

class _DockTabContent extends StatelessWidget {
  const _DockTabContent({
    required this.tab,
    required this.selected,
    required this.proximity,
    required this.lift,
    required this.rubberScale,
    required this.trigger,
    required this.labelFactor,
    required this.palette,
    required this.isDark,
    required this.u,
    this.onSemanticsTap,
  });

  final LiquidGlassDockTab tab;
  final bool selected;
  final double proximity;
  final double lift;
  final double rubberScale;
  final int trigger;
  final double labelFactor;
  final _ClearDockPalette palette;
  final bool isDark;
  final double u;
  final VoidCallback? onSemanticsTap;

  @override
  Widget build(BuildContext context) {
    final act = lift > 0.05 ? proximity : (selected ? 1.0 : 0.0);
    final iconColor = Color.lerp(palette.idle, palette.act, act)!;

    return Semantics(
      button: true,
      selected: selected,
      label: tab.label,
      onTap: onSemanticsTap,
      child: Transform.scale(
        scale: rubberScale,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
            Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                if (act > 0.05)
                  Container(
                    width: 34 * u,
                    height: 28 * u,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: [
                          palette.glow.withValues(alpha: palette.glowA * act),
                          palette.glow.withValues(alpha: 0),
                        ],
                      ),
                    ),
                  ),
                IOSAnimatedIcon(
                  kind: tab.symbol,
                  size: 20.5 * u,
                  color: iconColor,
                  active: selected,
                  trigger: trigger,
                  isDark: isDark,
                ),
                if (tab.badgeCount > 0)
                  Positioned(
                    right: -11,
                    top: -5,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.2),
                      decoration: BoxDecoration(
                        color: LiquidGlassTheme.systemRed,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: isDark ? Colors.black : Colors.white,
                          width: 1,
                        ),
                      ),
                      child: Text(
                        '${tab.badgeCount > 99 ? '99+' : tab.badgeCount}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9.5,
                          fontWeight: FontWeight.w800,
                          height: 1.1,
                        ),
                      ),
                    ),
                  ),
                if (tab.statusColor != null && tab.badgeCount == 0)
                  Positioned(
                    right: -5,
                    top: -2,
                    child: Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: tab.statusColor,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isDark ? Colors.black : Colors.white,
                          width: 1,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            if (labelFactor > 0.65) ...[
              SizedBox(height: 2.0 * labelFactor),
              Opacity(
                opacity: ((labelFactor - 0.65) / 0.35).clamp(0.0, 1.0),
                child: Text(
                  tab.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5 * u,
                    fontWeight: (selected || act > 0.5) ? FontWeight.w700 : FontWeight.w600,
                    letterSpacing: -0.1,
                    color: Color.lerp(palette.idle, palette.label, act)!,
                  ),
                ),
              ),
            ],
          ],
          ),
        ),
      ),
    );
  }
}

class _DockShadowsPainter extends CustomPainter {
  const _DockShadowsPainter({
    required this.specs,
    this.mergedPath,
    this.mergedShadow,
  });

  final List<(Rect, double, GlassShadow)> specs;
  final Path? mergedPath;
  final GlassShadow? mergedShadow;

  @override
  void paint(Canvas canvas, Size size) {
    final path = mergedPath;
    final shadow = mergedShadow;
    if (path != null && shadow != null) {
      canvas.drawPath(
        path.shift(Offset(0, shadow.dy)),
        Paint()
          ..color = shadow.color
          ..maskFilter = ui.MaskFilter.blur(BlurStyle.normal, shadow.blur / 2),
      );
      if (shadow.contact > 0) {
        canvas.drawPath(
          path.shift(Offset(0, shadow.dy * 0.35)),
          Paint()
            ..color = shadow.color.withValues(alpha: shadow.color.a * shadow.contact)
            ..maskFilter = ui.MaskFilter.blur(
              BlurStyle.normal,
              math.max(1.0, shadow.blur / 7),
            ),
        );
      }
    }
    for (final (rect, radius, shadow) in specs) {
      final paint = Paint()
        ..color = shadow.color
        ..maskFilter = ui.MaskFilter.blur(BlurStyle.normal, shadow.blur / 2);
      final rr = RRect.fromRectAndRadius(
        rect.shift(Offset(0, shadow.dy)),
        Radius.circular(radius),
      );
      canvas.drawRRect(rr, paint);
      if (shadow.contact > 0) {
        final tight = Paint()
          ..color = shadow.color.withValues(alpha: shadow.color.a * shadow.contact)
          ..maskFilter = ui.MaskFilter.blur(
            BlurStyle.normal,
            math.max(1.0, shadow.blur / 7),
          );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            rect.shift(Offset(0, shadow.dy * 0.35)),
            Radius.circular(radius),
          ),
          tight,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DockShadowsPainter old) {
    if (old.mergedShadow != mergedShadow) return true;
    if ((old.mergedPath == null) != (mergedPath == null) || mergedPath != null) {
      return true;
    }
    if (old.specs.length != specs.length) return true;
    for (var i = 0; i < specs.length; i++) {
      if (old.specs[i] != specs[i]) return true;
    }
    return false;
  }
}

/// Subtle (`0.10`-balanced) reactive rim light over the lifted Dock Bubble.
class _LensRimPainter extends CustomPainter {
  _LensRimPainter({
    required this.rect,
    required this.radius,
    required this.amount,
    required this.u,
    required this.isDark,
    required this.theme,
    required this.dockRect,
    required this.trailingRect,
    required this.sceneSize,
    required this.cellX,
    required this.tabCount,
  });

  final Rect rect;
  final double radius;
  final double amount;
  final double u;
  final bool isDark;
  final _ClearDockPalette theme;
  final Rect dockRect;
  final Rect trailingRect;
  final Size sceneSize;
  final double Function(int) cellX;
  final int tabCount;

  bool _inStadium(Offset p, Rect r) {
    if (r.isEmpty) return false;
    final rad = r.height / 2;
    final cx = p.dx.clamp(r.left + rad, math.max(r.left + rad, r.right - rad)).toDouble();
    return (p - Offset(cx, r.center.dy)).distance <= rad;
  }

  Color _sceneAt(Offset p) {
    final denom = sceneSize.width * sceneSize.width + sceneSize.height * sceneSize.height;
    final t = denom <= 0
        ? 0.5
        : ((p.dx * sceneSize.width + p.dy * sceneSize.height) / denom).clamp(0.0, 1.0).toDouble();
    var col = Color.lerp(theme.backdropLight, theme.backdropDark, t)!;
    if (_inStadium(p, dockRect) || _inStadium(p, trailingRect)) {
      col = Color.lerp(col, Colors.white, 0.12)!;
    }
    var best = 0.0;
    for (var i = 0; i < tabCount; i++) {
      final d = (p - Offset(cellX(i), dockRect.center.dy)).distance;
      final wgt = (1 - d / (30 * u)).clamp(0.0, 1.0).toDouble();
      if (wgt > best) best = wgt;
    }
    if (best > 0) col = Color.lerp(col, theme.act, 0.55 * best)!;
    return col;
  }

  (Offset, Offset) _pt(double dist, double sl, double per) {
    final r = radius;
    var d = ((dist % per) + per) % per;
    if (d < sl) return (Offset(rect.left + r + d, rect.top), const Offset(0, -1));
    d -= sl;
    if (d < math.pi * r) {
      final a = -math.pi / 2 + d / r;
      return (
        Offset(rect.right - r + math.cos(a) * r, rect.top + r + math.sin(a) * r),
        Offset(math.cos(a), math.sin(a)),
      );
    }
    d -= math.pi * r;
    if (d < sl) return (Offset(rect.right - r - d, rect.bottom), const Offset(0, 1));
    d -= sl;
    final a = math.pi / 2 + d / r;
    return (
      Offset(rect.left + r + math.cos(a) * r, rect.top + r + math.sin(a) * r),
      Offset(math.cos(a), math.sin(a)),
    );
  }

  Shader _rimShader() {
    const n = 72;
    final sl = math.max(0.0, rect.width - 2 * radius);
    final per = math.max(1.0, 2 * sl + 2 * math.pi * radius);
    const lx = -0.62;
    const ly = -0.78;
    final stops = <(double, Color)>[];
    for (var i = 0; i < n; i++) {
      final (p, nrm) = _pt((i + 0.5) / n * per, sl, per);
      final o = _sceneAt(p + nrm * (7 * u));
      final inn = _sceneAt(p - nrm * (7 * u));
      final dot = nrm.dx * lx + nrm.dy * ly;
      final lit = math.pow(math.max(0.0, dot), 1.5).toDouble() +
          math.pow(math.max(0.0, -dot), 2).toDouble() * 0.55;
      final m = Color.lerp(o, inn, 0.5)!;
      final lum = m.r * 0.3 + m.g * 0.59 + m.b * 0.11;
      final lift = 0.35 + 0.35 * lit;
      double ch(double v, double tc) =>
          (v * 0.55 + tc * 0.3 + lift * 0.35 * (1 - lum * 0.4)).clamp(0.0, 1.0).toDouble();
      final tcl = theme.corner;
      final baseA = isDark ? (0.06 + 0.12 * lit) : (0.14 + 0.22 * lit);
      final col = Color.from(
        alpha: (baseA * amount).clamp(0.0, 1.0).toDouble(),
        red: ch(m.r, tcl.r),
        green: ch(m.g, tcl.g),
        blue: ch(m.b, tcl.b),
      );
      var an = math.atan2(p.dy - rect.center.dy, p.dx - rect.center.dx);
      if (an < 0) an += 2 * math.pi;
      stops.add((an / (2 * math.pi), col));
    }
    stops.sort((a, b) => a.$1.compareTo(b.$1));
    final first = stops.first;
    final last = stops.last;
    final colors = <Color>[last.$2, ...stops.map((s) => s.$2), first.$2];
    final pos = <double>[0, ...stops.map((s) => s.$1), 1];
    for (var i = 1; i < pos.length; i++) {
      if (pos[i] <= pos[i - 1]) pos[i] = math.min(1.0, pos[i - 1] + 1e-6);
    }
    return SweepGradient(colors: colors, stops: pos).createShader(rect);
  }

  @override
  void paint(Canvas canvas, Size canvasSize) {
    final smoothAmount = ((amount - 0.005) / 0.14).clamp(0.0, 1.0).toDouble();
    if (smoothAmount <= 0.005 || rect.isEmpty || radius <= 0.5) return;
    final rr = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final shader = _rimShader();
    canvas
      ..drawRRect(
        rr.deflate(0.6),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[
              theme.near.withValues(alpha: (isDark ? 0.24 : 0.70) * smoothAmount),
              theme.near.withValues(alpha: (isDark ? 0.08 : 0.18) * smoothAmount),
              theme.far.withValues(alpha: (isDark ? 0.20 : 0.34) * smoothAmount),
            ],
          ).createShader(rect),
      )
      ..drawRRect(
        rr.deflate(1.4),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.0
          ..shader = shader
          ..maskFilter = ui.MaskFilter.blur(BlurStyle.normal, 2.0 * u),
      )
      ..drawRRect(
        rr.deflate(1.4),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..shader = shader,
      )
      ..save()
      ..clipRRect(rr)
      ..drawDRRect(
        RRect.fromRectAndRadius(rect.inflate(50), Radius.zero),
        rr,
        Paint()
          ..color = theme.rglow.withValues(alpha: theme.rglowA * 0.35 * smoothAmount)
          ..maskFilter = ui.MaskFilter.blur(BlurStyle.normal, 2.5 * u),
      )
      ..restore();
  }

  @override
  bool shouldRepaint(covariant _LensRimPainter old) =>
      old.isDark != isDark ||
      old.amount != amount ||
      old.u != u ||
      old.radius != radius ||
      old.rect != rect ||
      old.dockRect != dockRect ||
      old.trailingRect != trailingRect ||
      old.sceneSize != sceneSize ||
      old.tabCount != tabCount ||
      old.theme.near != theme.near;
}
