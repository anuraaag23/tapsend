import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../theme/glass_scene.dart';
import '../../theme/glass_shape.dart';
import '../../theme/glass_style.dart';
import '../../theme/spring.dart';

/// Visual variant of an iOS 27 Liquid Glass Toast.
enum LiquidGlassToastKind {
  /// Emerald checkmark badge (`#30D158`).
  success,

  /// System red exclamation badge (`#FF453A`).
  error,

  /// System blue info badge (`#0A84FF`).
  info,
}

@immutable
class LiquidGlassToastData {
  const LiquidGlassToastData({
    required this.title,
    this.subtitle = '',
    this.actionLabel,
    this.onAction,
    this.kind = LiquidGlassToastKind.info,
    this.duration = const Duration(seconds: 4),
    Color? accentColor,
  }) : _accentOverride = accentColor;

  final String title;
  final String subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;
  final LiquidGlassToastKind kind;
  final Duration duration;
  final Color? _accentOverride;

  Color get badgeColor {
    if (_accentOverride != null) return _accentOverride;
    switch (kind) {
      case LiquidGlassToastKind.success:
        return const Color(0xFF30D158);
      case LiquidGlassToastKind.error:
        return const Color(0xFFFF453A);
      case LiquidGlassToastKind.info:
        return const Color(0xFF0A84FF);
    }
  }
}

/// Global controller for stacked iOS 27 Liquid Glass top toast capsules.
class LiquidGlassToastController extends ChangeNotifier {
  LiquidGlassToastController._();
  static final LiquidGlassToastController instance =
      LiquidGlassToastController._();

  final List<LiquidGlassToastData> _pendingQueue = <LiquidGlassToastData>[];
  bool _hasAttachedOverlay = false;
  bool _hasVisibleToasts = false;

  bool get hasActiveToasts => _pendingQueue.isNotEmpty || _hasVisibleToasts;

  void _setHasVisibleToasts(bool active) {
    _hasVisibleToasts = active;
  }

  void _attach() {
    _hasAttachedOverlay = true;
  }

  void _detach() {
    _hasAttachedOverlay = false;
    _hasVisibleToasts = false;
  }

  List<LiquidGlassToastData> _drainPending() {
    if (_pendingQueue.isEmpty) return const <LiquidGlassToastData>[];
    final copy = List<LiquidGlassToastData>.of(_pendingQueue);
    _pendingQueue.clear();
    return copy;
  }

  /// Enqueues an iOS 27 stacked Liquid Glass toast capsule.
  void show(
    String title, {
    String subtitle = '',
    String? actionLabel,
    VoidCallback? onAction,
    LiquidGlassToastKind kind = LiquidGlassToastKind.info,
    Duration duration = const Duration(seconds: 4),
    Color? accentColor,
  }) {
    _pendingQueue.add(
      LiquidGlassToastData(
        title: title,
        subtitle: subtitle,
        actionLabel: actionLabel,
        onAction: onAction,
        kind: kind,
        duration: duration,
        accentColor: accentColor,
      ),
    );
    if (_hasAttachedOverlay) {
      notifyListeners();
    }
  }

  void showSuccess(
    String title, {
    String subtitle = '',
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    show(
      title,
      subtitle: subtitle,
      actionLabel: actionLabel,
      onAction: onAction,
      kind: LiquidGlassToastKind.success,
    );
  }

  void showError(
    String title, {
    String subtitle = '',
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    show(
      title,
      subtitle: subtitle,
      actionLabel: actionLabel,
      onAction: onAction,
      kind: LiquidGlassToastKind.error,
    );
  }

  void showInfo(
    String title, {
    String subtitle = '',
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    show(
      title,
      subtitle: subtitle,
      actionLabel: actionLabel,
      onAction: onAction,
      kind: LiquidGlassToastKind.info,
    );
  }

  void clear() {
    _pendingQueue.clear();
    notifyListeners();
  }
}

class _ToastItem {
  _ToastItem(this.v, this.shownAt);
  final LiquidGlassToastData v;
  final Spring pos = Spring();
  final Spring d = Spring();
  double dT = 0;
  bool alive = true;
  double shownAt;
}

class _TRect {
  const _TRect(this.rect, this.k, this.w0, this.d);
  final Rect rect;
  final double k, w0, d;
}

class _ToastEntry {
  const _ToastEntry(this.v, this.r, this.actionRect, this.closeRect, this.lifts);
  final LiquidGlassToastData v;
  final _TRect r;
  final Rect? actionRect;
  final Rect closeRect;
  final List<double> lifts;
}

/// Top-dropping iOS 27 stacked frosted glass toast overlay modeled after
/// `liquid_glass.zip` (`toast_screen.dart`), rendering real GLSL refraction over
/// the live page when wrapped inside a [GlassBackdropBoundary].
class LiquidGlassToastOverlay extends StatefulWidget {
  const LiquidGlassToastOverlay({super.key});

  @override
  State<LiquidGlassToastOverlay> createState() =>
      _LiquidGlassToastOverlayState();
}

class _LiquidGlassToastOverlayState extends State<LiquidGlassToastOverlay>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _last = Duration.zero;
  double _now = 0;
  Size _area = Size.zero;
  double _safeTop = 0;

  static const int _maxStack = 6;
  final List<_ToastItem> _list = <_ToastItem>[];
  _ToastItem? _front;

  // Index 0 = action pill (optional), Index 1 = close × button
  final List<Spring> _lift = <Spring>[Spring(), Spring()];
  final List<Spring> _ox = <Spring>[Spring(), Spring()];
  final List<Spring> _oy = <Spring>[Spring(), Spring()];

  int _held = -1;
  int? _activePointer;
  Offset _p = Offset.zero;
  Offset _downPos = Offset.zero;
  double _dragUpOffset = 0.0;
  GlassCaptureController? _pageCapture;
  Timer? _dismissTimer;
  double? _scheduledDismissTarget;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pageCapture = GlassSceneScope.maybeOf(context);
  }

  static const GlassStyle _lightStyle = GlassStyle(
    ior: 1.52,
    thickness: 0.58,
    rim: 0.92,
    dispersion: 0.72,
    frost: 6.5,
    highlight: 0.22,
    magnify: 0.09,
    softness: 0.48,
    tint: Color.fromRGBO(248, 251, 249, 0.78),
  );

  static const GlassStyle _darkStyle = GlassStyle(
    ior: 1.52,
    thickness: 0.58,
    rim: 0.92,
    dispersion: 0.72,
    frost: 6.5,
    highlight: 0.24,
    magnify: 0.09,
    softness: 0.48,
    tint: Color.fromRGBO(14, 19, 20, 0.78),
  );

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    LiquidGlassToastController.instance._attach();
    LiquidGlassToastController.instance.addListener(_onControllerChanged);
    _ingestPending();
  }

  @override
  void dispose() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    LiquidGlassToastController.instance.removeListener(_onControllerChanged);
    LiquidGlassToastController.instance._detach();
    _ticker.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _ingestPending();
  }

  void _ingestPending() {
    final items = LiquidGlassToastController.instance._drainPending();
    if (items.isEmpty) {
      if (_list.isEmpty) return;
    } else {
      HapticFeedback.lightImpact();
      for (final data in items) {
        _list.insert(0, _ToastItem(data, _now));
      }
      final alive = _list.where((t) => t.alive).toList();
      for (var i = _maxStack; i < alive.length; i++) {
        alive[i].alive = false;
        alive[i].pos.snap(0);
      }
      // Make newest front toast immediately ready for hits/inspection while
      // keeping stacked items smooth during motion.
      _front = alive.isEmpty ? null : alive.first;
      LiquidGlassToastController.instance._setHasVisibleToasts(_list.isNotEmpty);
      _wakeTicker();
      _pageCapture?.markNeedsCapture();
      setState(() {});
    }
  }

  void _cancelDismissTimer() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    _scheduledDismissTarget = null;
  }

  void _armDismissTimer(double remainingSec) {
    final target = _now + math.max(0.05, remainingSec);
    if (_dismissTimer != null &&
        _scheduledDismissTarget != null &&
        (_scheduledDismissTarget! - target).abs() < 0.05) {
      return;
    }
    _cancelDismissTimer();
    _scheduledDismissTarget = target;
    final delayMs = (math.max(0.02, remainingSec) * 1000).ceil();
    _dismissTimer = Timer(Duration(milliseconds: delayMs), () {
      _dismissTimer = null;
      _scheduledDismissTarget = null;
      if (!mounted) return;
      final front = _front;
      if (front != null && front.alive && _held < 0 && _dragUpOffset == 0.0) {
        front.alive = false;
        _wakeTicker();
      }
    });
  }

  void _wakeTicker() {
    if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    }
  }

  double get _u =>
      _area.width > 0 ? math.min(_area.width, 420.0) / 390.0 : 1.0;

  _TRect _rectOf(_ToastItem t) {
    final u = _u;
    final w0 = math.min(_area.width - 24 * u, 354 * u);
    final h0 = 64 * u;
    final top = math.max(_safeTop + 10 * u, _area.height * 0.065);
    final p = t.pos.value;
    final k = 0.92 + 0.08 * p.clamp(0.0, 1.0);
    final d = t.d.value.clamp(0.0, 3.0).toDouble();
    final isFront = identical(t, _front);
    final swipeShift = isFront ? _dragUpOffset.clamp(-72.0 * u, 16.0 * u) : 0.0;
    final cyEntry = -h0 + (top + h0 / 2 + h0) * p + swipeShift;
    final bottom = cyEntry + h0 * k / 2 + 11 * u * d;
    final kw = k * (1 - 0.06 * d);
    final h = h0 * k * (1 - 0.05 * d);
    return _TRect(
      Rect.fromCenter(
        center: Offset(_area.width / 2, bottom - h / 2),
        width: math.max(120.0, w0 * kw),
        height: math.max(24.0, h),
      ),
      kw,
      w0,
      d,
    );
  }

  Rect _closeRectOf(_TRect r) {
    final u = _u;
    final lx = r.w0 / 2 - 30 * u;
    return Rect.fromCenter(
      center: Offset(r.rect.center.dx + lx * r.k, r.rect.center.dy),
      width: 34 * u * r.k,
      height: 34 * u * r.k,
    );
  }

  Rect? _actionRectOf(_TRect r, String? actionLabel) {
    if (actionLabel == null || actionLabel.trim().isEmpty) return null;
    final u = _u;
    final tp = TextPainter(
      text: TextSpan(
        text: actionLabel,
        style: TextStyle(
          fontSize: 13.5 * u,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.2,
        ),
      ),
      textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final lw = math.max(58.0, math.min(132.0, tp.width + 24.0)) * u;
    final lx = r.w0 / 2 - 54 * u - lw / 2;
    return Rect.fromCenter(
      center: Offset(r.rect.center.dx + lx * r.k, r.rect.center.dy),
      width: lw * r.k,
      height: 34 * u * r.k,
    );
  }

  Rect _buttonRect(int i) {
    final f = _front;
    if (f == null || _area.isEmpty) {
      return const Rect.fromLTWH(-999, -999, 0, 0);
    }
    final r = _rectOf(f);
    if (i == 0) {
      return _actionRectOf(r, f.v.actionLabel) ??
          const Rect.fromLTWH(-999, -999, 0, 0);
    }
    return _closeRectOf(r);
  }

  int _hitButton(Offset p) {
    final f = _front;
    if (f == null || f.pos.value <= 0.55 || f.d.value >= 0.25) return -1;
    final hitMargin = 7.0 * _u;
    if (f.v.actionLabel != null &&
        _buttonRect(0).inflate(hitMargin).contains(p)) {
      return 0;
    }
    if (_buttonRect(1).inflate(hitMargin).contains(p)) {
      return 1;
    }
    return -1;
  }

  void _onTick(Duration now) {
    final rawDt =
        _last == Duration.zero ? 1.0 / 60.0 : (now - _last).inMicroseconds / 1e6;
    final dt = rawDt.clamp(0.0, 0.05).toDouble();
    _last = now;
    _now += dt;
    if (_area.isEmpty) return;

    var alive = _list.where((t) => t.alive).toList();
    if (alive.isNotEmpty && !identical(alive.first, _front)) {
      alive.first.shownAt = _now;
    }
    if (alive.isNotEmpty && _held < 0 && _dragUpOffset == 0.0) {
      final timeoutSec = alive.first.v.duration.inMilliseconds / 1000.0;
      if (_now - alive.first.shownAt > timeoutSec) {
        alive.first.alive = false;
        alive = alive.sublist(1);
        if (alive.isNotEmpty) alive.first.shownAt = _now;
      }
    }
    _front = alive.isEmpty ? null : alive.first;

    var moving = false;
    for (final t in _list) {
      final rank = alive.indexOf(t);
      if (rank >= 0) t.dT = math.min(rank, 2).toDouble();
      t.pos.step(dt, t.alive ? 1 : 0, stiffness: 220, damping: 18);
      t.d.step(dt, t.dT, stiffness: 240, damping: 20);
      final targetPos = t.alive ? 1.0 : 0.0;
      if ((t.pos.value - targetPos).abs() > 0.004 ||
          t.pos.velocity.abs() > 0.01 ||
          (t.d.value - t.dT).abs() > 0.004 ||
          t.d.velocity.abs() > 0.01) {
        moving = true;
      }
    }
    final removedAny = _list.any((t) => !t.alive && t.pos.value <= 0.02);
    if (removedAny) {
      _list.removeWhere((t) => !t.alive && t.pos.value <= 0.02);
    }
    LiquidGlassToastController.instance._setHasVisibleToasts(_list.isNotEmpty);

    for (var i = 0; i < 2; i++) {
      final held = _held == i;
      final r = _buttonRect(i);
      final lim = 0.14 * math.max(1.0, r.height);
      final tx = held
          ? ((_p.dx - r.center.dx) * 0.16).clamp(-lim, lim).toDouble()
          : 0.0;
      final ty = held
          ? ((_p.dy - r.center.dy) * 0.16).clamp(-lim, lim).toDouble()
          : 0.0;
      _lift[i].step(dt, held ? 1 : 0, stiffness: 380, damping: 15);
      _ox[i].step(dt, tx, stiffness: 300, damping: 20);
      _oy[i].step(dt, ty, stiffness: 300, damping: 20);
      if ((_lift[i].value - (held ? 1.0 : 0.0)).abs() > 0.004 ||
          _lift[i].velocity.abs() > 0.01 ||
          (_ox[i].value - tx).abs() > 0.08 ||
          _ox[i].velocity.abs() > 0.3 ||
          (_oy[i].value - ty).abs() > 0.08 ||
          _oy[i].velocity.abs() > 0.3) {
        moving = true;
      }
    }

    if (mounted) setState(() {});

    if (!moving && _held < 0 && _dragUpOffset == 0.0) {
      _ticker.stop();
      final front = _front;
      if (front != null && front.alive) {
        final timeoutSec = front.v.duration.inMilliseconds / 1000.0;
        _armDismissTimer(timeoutSec - (_now - front.shownAt));
      } else {
        _cancelDismissTimer();
      }
    } else if (_held >= 0 || _dragUpOffset != 0.0) {
      _cancelDismissTimer();
    }
    if (_list.isEmpty && !moving) {
      _dragUpOffset = 0.0;
      _cancelDismissTimer();
      _ticker.stop();
    }
  }

  void _onPointerDown(PointerDownEvent e) {
    if (_activePointer != null || _front == null) return;
    _activePointer = e.pointer;
    _p = e.position;
    _downPos = e.position;
    _held = _hitButton(e.position);
    if (_held >= 0) {
      _front?.shownAt = _now;
    }
    _wakeTicker();
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (e.pointer != _activePointer) return;
    _p = e.position;
    if (_held < 0) {
      final dy = e.position.dy - _downPos.dy;
      if (dy < -4.0) {
        setState(() {
          _dragUpOffset = dy * 0.65;
        });
      }
    }
  }

  void _onPointerUp(PointerUpEvent e) {
    if (e.pointer != _activePointer) return;
    _activePointer = null;
    final front = _front;
    if (front != null) {
      if (_held >= 0 && _hitButton(e.position) == _held) {
        HapticFeedback.selectionClick();
        front.alive = false;
        if (_held == 0) {
          front.v.onAction?.call();
        }
      } else if (_dragUpOffset < -18.0 * _u) {
        HapticFeedback.lightImpact();
        front.alive = false;
      }
    }
    _held = -1;
    _dragUpOffset = 0.0;
    _wakeTicker();
  }

  void _onPointerCancel(PointerCancelEvent e) {
    if (e.pointer != _activePointer) return;
    _activePointer = null;
    _held = -1;
    _dragUpOffset = 0.0;
    _wakeTicker();
  }

  @override
  Widget build(BuildContext context) {
    if (_list.isEmpty) {
      return const SizedBox.shrink();
    }

    final mq = MediaQuery.of(context);
    _area = mq.size;
    _safeTop = mq.padding.top;
    if (_area.isEmpty) {
      return const SizedBox.shrink();
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final style = isDark ? _darkStyle : _lightStyle;
    final u = _u;
    final pageCapture = GlassSceneScope.maybeOf(context);
    _pageCapture = pageCapture;
    if (pageCapture != null && pageCapture.image == null) {
      pageCapture.markNeedsCapture();
    }

    final cur = <Rect>[];
    final lifts = <double>[];
    for (var i = 0; i < 2; i++) {
      final l = _lift[i].value.clamp(0.0, 1.2).toDouble();
      final r = _buttonRect(i);
      final k = 1 + 0.10 * l;
      cur.add(
        Rect.fromCenter(
          center: r.center + Offset(_ox[i].value, _oy[i].value),
          width: r.width * k,
          height: r.height * k,
        ),
      );
      lifts.add(l);
    }

    GlassShape buttonShape(Rect r, double l, int i, bool reacts) => GlassShape(
          rect: r,
          radius: math.min(r.width, r.height) / 2,
          style: style.copyWith(
            thickness: style.thickness * (1 + 1.2 * l),
            dispersion: style.dispersion * (1 + l),
            softness: 0.6,
            tint: isDark
                ? Color.fromRGBO(255, 255, 255, 0.14 * (1 - 0.5 * l))
                : Color.fromRGBO(255, 255, 255, 0.36 * (1 - 0.8 * l)),
          ),
          shadow: GlassShadow(
            color: Color.fromRGBO(0, 0, 0, 0.10 + 0.08 * l),
            blur: (8 + 10 * l) * u,
            dy: (2 + 4 * l) * u,
          ),
          touch: reacts && _held == i ? _p : null,
          touchStrength: reacts && _held == i ? 0.25 * l.clamp(0.0, 1.0) : 0,
        );

    final ordered = List<_ToastItem>.of(_list)
      ..sort((a, b) => b.d.value.compareTo(a.d.value));
    final shapes = <GlassShape>[];
    final entries = <_ToastEntry>[];
    Rect? frontHitRect;

    for (final t in ordered) {
      final r = _rectOf(t);
      final isFront = identical(t, _front);
      if (isFront) {
        frontHitRect = r.rect.inflate(10 * u);
      }

      final hasAction = t.v.actionLabel != null && t.v.actionLabel!.trim().isNotEmpty;
      final Rect? actionR = isFront && hasAction
          ? cur[0]
          : _actionRectOf(r, t.v.actionLabel);
      final Rect closeR = isFront ? cur[1] : _closeRectOf(r);

      shapes.add(
        GlassShape(
          rect: r.rect,
          radius: r.rect.height / 2,
          style: style,
          shadow: GlassShadow(
            color: Color.fromRGBO(
              0,
              0,
              0,
              (isDark ? 0.34 : 0.18) * (1 - 0.25 * r.d.clamp(0.0, 2.0)),
            ),
            blur: 26 * u,
            dy: 8 * u,
          ),
        ),
      );

      if (r.d < 0.45) {
        if (actionR != null) {
          shapes.add(
            buttonShape(actionR, isFront ? lifts[0] : 0.0, 0, isFront),
          );
        }
        shapes.add(
          buttonShape(closeR, isFront ? lifts[1] : 0.0, 1, isFront),
        );
      }
      entries.add(
        _ToastEntry(
          t.v,
          r,
          actionR,
          closeR,
          isFront ? lifts : const <double>[0.0, 0.0],
        ),
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        IgnorePointer(
          child: Builder(
            builder: (paintCtx) => CustomPaint(
              size: Size.infinite,
              painter: GlassShapesPainter(
                controller: pageCapture,
                shapes: () => shapes,
                shapeSignature: Object.hashAll([
                  isDark,
                  u,
                  for (final s in shapes)
                    Object.hash(
                      s.rect,
                      s.radius,
                      s.touch,
                      s.touchStrength,
                      s.style.tint,
                    ),
                ]),
                getOrigin: () =>
                    GlassSceneScope.originOf(paintCtx, pageCapture) ??
                    Offset.zero,
                isDark: isDark,
                allowAmbientFallback: pageCapture == null,
                transparentFallback: true,
                onAmbientReady: () {
                  if (mounted) setState(() {});
                },
              ),
              foregroundPainter: _ToastOverlayPainter(
                entries: entries,
                u: u,
                isDark: isDark,
                textDir: Directionality.maybeOf(context) ?? TextDirection.ltr,
              ),
            ),
          ),
        ),
        if (frontHitRect != null)
          Positioned.fromRect(
            rect: frontHitRect.intersect(Offset.zero & _area),
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: _onPointerDown,
              onPointerMove: _onPointerMove,
              onPointerUp: _onPointerUp,
              onPointerCancel: _onPointerCancel,
              child: Stack(
                fit: StackFit.expand,
                clipBehavior: Clip.none,
                children: [
                  Semantics(
                    container: true,
                    liveRegion: true,
                    label: _front?.v.title ?? 'Notification',
                    value: _front?.v.subtitle,
                    child: const SizedBox.expand(),
                  ),
                  if (_front != null && _front!.pos.value > 0.55) ...[
                    if (_front!.v.actionLabel != null &&
                        _front!.v.actionLabel!.trim().isNotEmpty)
                      Positioned.fromRect(
                        rect: _buttonRect(0).shift(-frontHitRect.intersect(Offset.zero & _area).topLeft),
                        child: Semantics(
                          button: true,
                          label: _front!.v.actionLabel!,
                          child: const ColoredBox(color: Colors.transparent),
                        ),
                      ),
                    Positioned.fromRect(
                      rect: _buttonRect(1).shift(-frontHitRect.intersect(Offset.zero & _area).topLeft),
                      child: Semantics(
                        button: true,
                        label: 'Close toast',
                        child: const ColoredBox(color: Colors.transparent),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _ToastOverlayPainter extends CustomPainter {
  _ToastOverlayPainter({
    required this.entries,
    required this.u,
    required this.isDark,
    this.textDir = TextDirection.ltr,
  });

  final List<_ToastEntry> entries;
  final double u;
  final bool isDark;
  final TextDirection textDir;

  void _paintText(
    Canvas c,
    String s,
    double size,
    FontWeight w,
    Color col,
    Offset at, {
    bool center = false,
    double? maxWidth,
  }) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(
          fontSize: size,
          fontWeight: w,
          color: col,
          letterSpacing: -0.2,
          decoration: TextDecoration.none,
        ),
      ),
      textDirection: textDir,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: maxWidth ?? double.infinity);
    final base = tp.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    final y = at.dy + 0.71 * size / 2 - base;
    tp.paint(c, Offset(center ? at.dx - tp.width / 2 : at.dx, y));
  }

  void _paintToast(Canvas canvas, _ToastEntry e) {
    final variant = e.v;
    final toast = e.r.rect;
    final k = e.r.k;
    final w0 = e.r.w0;

    final titleColor =
        isDark ? const Color(0xFFF5F5F7) : const Color(0xFF1C1C1F);
    final subColor =
        isDark ? const Color(0xFFAEC0D8) : const Color(0xFF55555B);
    final actionColor =
        isDark ? const Color(0xFFFFFFFF) : const Color(0xFF2C2C30);
    final closeColor =
        isDark ? const Color(0xFFD2D8E4) : const Color(0xFF45454A);

    canvas.save();
    canvas.translate(toast.center.dx, toast.center.dy);
    canvas.scale(k);

    final ic = Offset(-w0 / 2 + 30 * u, 0);
    canvas.drawCircle(ic, 15 * u, Paint()..color = variant.badgeColor);
    final glyph = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4 * u
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final dot = Paint()..color = Colors.white;
    switch (variant.kind) {
      case LiquidGlassToastKind.success:
        canvas.drawPath(
          Path()
            ..moveTo(ic.dx - 5 * u, ic.dy)
            ..lineTo(ic.dx - 1.5 * u, ic.dy + 4 * u)
            ..lineTo(ic.dx + 5 * u, ic.dy - 4 * u),
          glyph,
        );
      case LiquidGlassToastKind.error:
        canvas.drawLine(ic + Offset(0, -5 * u), ic + Offset(0, 1.5 * u), glyph);
        canvas.drawCircle(ic + Offset(0, 5 * u), 1.4 * u, dot);
      case LiquidGlassToastKind.info:
        canvas.drawCircle(ic + Offset(0, -5 * u), 1.4 * u, dot);
        canvas.drawLine(ic + Offset(0, -1 * u), ic + Offset(0, 6 * u), glyph);
    }

    final rightReserve = e.actionRect != null
        ? (w0 - (e.actionRect!.width / k + 62 * u))
        : (w0 - 62 * u);
    final textMaxW = math.max(96.0, rightReserve - 58 * u);
    final hasSub = variant.subtitle.trim().isNotEmpty;

    if (hasSub) {
      final ct = 0.71 * 14.5 * u;
      final cs = 0.71 * 12.5 * u;
      final gap = 6.5 * u;
      final block = ct + gap + cs;
      _paintText(
        canvas,
        variant.title,
        14.5 * u,
        FontWeight.w600,
        titleColor,
        Offset(-w0 / 2 + 56 * u, -block / 2 + ct / 2),
        maxWidth: textMaxW,
      );
      _paintText(
        canvas,
        variant.subtitle,
        12.5 * u,
        FontWeight.w400,
        subColor,
        Offset(-w0 / 2 + 56 * u, -block / 2 + ct + gap + cs / 2),
        maxWidth: textMaxW,
      );
    } else {
      _paintText(
        canvas,
        variant.title,
        14.5 * u,
        FontWeight.w600,
        titleColor,
        Offset(-w0 / 2 + 56 * u, 0),
        maxWidth: textMaxW,
      );
    }
    canvas.restore();

    if (e.actionRect != null && variant.actionLabel != null) {
      final a = e.actionRect!;
      final col = Color.lerp(
        actionColor,
        isDark ? Colors.white : Colors.black,
        e.lifts[0].clamp(0.0, 1.0).toDouble(),
      )!;
      _paintText(
        canvas,
        variant.actionLabel!,
        13.5 * u * k * (1 + 0.1 * e.lifts[0]),
        FontWeight.w600,
        col,
        a.center,
        center: true,
        maxWidth: a.width * 0.86,
      );
    }

    final x = e.closeRect;
    final d = 4.6 * u * k * (1 + 0.1 * e.lifts[1]);
    final xp = Paint()
      ..color = closeColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.1 * u
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(x.center + Offset(-d, -d), x.center + Offset(d, d), xp);
    canvas.drawLine(x.center + Offset(-d, d), x.center + Offset(d, -d), xp);
  }

  @override
  void paint(Canvas canvas, Size size) {
    for (final e in entries) {
      final a = (1 - e.r.d * 2.2).clamp(0.0, 1.0).toDouble();
      if (a < 0.02) continue;
      if (a < 0.999) {
        canvas.saveLayer(
          e.r.rect.inflate(48),
          Paint()..color = Color.fromRGBO(0, 0, 0, a),
        );
        _paintToast(canvas, e);
        canvas.restore();
      } else {
        _paintToast(canvas, e);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _ToastOverlayPainter old) {
    if (old.entries.length != entries.length ||
        old.isDark != isDark ||
        old.u != u ||
        old.textDir != textDir) {
      return true;
    }
    for (var i = 0; i < entries.length; i++) {
      final a = old.entries[i];
      final b = entries[i];
      if (!identical(a.v, b.v) ||
          a.r.rect != b.r.rect ||
          a.r.k != b.r.k ||
          a.r.d != b.r.d ||
          a.actionRect != b.actionRect ||
          a.closeRect != b.closeRect ||
          a.lifts[0] != b.lifts[0] ||
          a.lifts[1] != b.lifts[1]) {
        return true;
      }
    }
    return false;
  }
}
