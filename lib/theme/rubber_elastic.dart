import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'spring.dart';

/// Shared single-touch lock preventing scroll containers or multiple glass controls
/// from firing or scrolling simultaneously while one control/button is grabbed or stretching.
abstract final class GlassInteractionLock {
  static Object? _owner;
  static final Set<Object> _scrollLocks = <Object>{};
  static final ValueNotifier<bool> scrollLockedNotifier = ValueNotifier<bool>(false);

  static bool get isScrollLocked => _scrollLocks.isNotEmpty;
  static Object? get activeOwner => _owner;

  static bool isLockedByOther(Object token) =>
      _owner != null && !identical(_owner, token);

  static bool tryAcquire(Object token, {bool lockScroll = false}) {
    if (_owner != null && !identical(_owner, token)) {
      return false;
    }
    _owner = token;
    if (lockScroll) {
      _scrollLocks.add(token);
      if (!scrollLockedNotifier.value) {
        scrollLockedNotifier.value = true;
      }
    }
    return true;
  }

  static void lockScrollFor(Object token) {
    _owner ??= token;
    if (!identical(_owner, token)) return;
    if (_scrollLocks.add(token) && !scrollLockedNotifier.value) {
      scrollLockedNotifier.value = true;
    }
  }

  static void release(Object token) {
    if (identical(_owner, token)) {
      _owner = null;
    }
    if (_scrollLocks.remove(token) && _scrollLocks.isEmpty) {
      if (scrollLockedNotifier.value) {
        scrollLockedNotifier.value = false;
      }
    }
  }
}

/// Platform-native scroll physics that yield immediately whenever a slider, toggle,
/// segmented control, or stretchable button owns the active single-touch interaction.
class GlassLockableScrollPhysics extends ScrollPhysics {
  const GlassLockableScrollPhysics({super.parent});

  static ScrollPhysics platform({bool bouncingOnIos = true}) {
    final base = bouncingOnIos
        ? const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics())
        : const ClampingScrollPhysics(parent: AlwaysScrollableScrollPhysics());
    return GlassLockableScrollPhysics(parent: base);
  }

  @override
  GlassLockableScrollPhysics applyTo(ScrollPhysics? ancestor) {
    return GlassLockableScrollPhysics(parent: buildParent(ancestor));
  }

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) {
    if (GlassInteractionLock.isScrollLocked) return false;
    return super.shouldAcceptUserOffset(position);
  }

  @override
  double applyPhysicsToUserOffset(ScrollMetrics position, double offset) {
    if (GlassInteractionLock.isScrollLocked) return 0.0;
    return super.applyPhysicsToUserOffset(position, offset);
  }
}

/// Gesture-arena-aware single-pointer recognizer for sliders, toggles, segmented
/// controls, and rubber-stretchable buttons.
///
/// Guarantees:
/// - Single-touch scroll cooperation inside [ListView]/[CustomScrollView]: vertical
///   scroll swipes cleanly reject the control with zero accidental tap/toggle/value jump.
/// - Holding or dragging along a control locks parent scroll via [GlassInteractionLock]
///   so finger wobble never scrolls the page mid-stretch or mid-slide.
/// - Free 2D controls outside any [Scrollable] accept immediately on pointer-down for
///   instant 0ms response and 360-degree stretchability.
class LiquidControlGestureRecognizer extends OneSequenceGestureRecognizer {
  LiquidControlGestureRecognizer({
    required this.lockOwner,
    this.insideScrollable = false,
    this.scrollAxis = Axis.vertical,
    this.isHorizontalControl = false,
    this.holdDelay = const Duration(milliseconds: 95),
    this.longPressDuration = const Duration(milliseconds: 460),
    this.onControlDown,
    this.onControlMove,
    this.onControlUp,
    this.onControlCancel,
    this.onControlHoldEngaged,
    this.onControlLongPress,
  });

  final Object lockOwner;
  bool insideScrollable;
  Axis scrollAxis;
  bool isHorizontalControl;
  Duration holdDelay;
  Duration longPressDuration;

  void Function(PointerDownEvent event)? onControlDown;
  void Function(PointerMoveEvent event, bool isEngaged)? onControlMove;
  void Function(PointerUpEvent event, bool wasEngaged, double maxDistance)? onControlUp;
  VoidCallback? onControlCancel;
  VoidCallback? onControlHoldEngaged;
  VoidCallback? onControlLongPress;

  int? _pointer;
  bool _isTracking = false;
  Offset _downGlobal = Offset.zero;
  double _maxDistance = 0.0;
  bool _engaged = false;
  bool _resolved = false;
  bool _longPressTriggered = false;
  Timer? _holdTimer;
  Timer? _longPressTimer;

  void _cancelTimers() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _longPressTimer?.cancel();
    _longPressTimer = null;
  }

  void _stopTracking(int pointer) {
    if (_isTracking) {
      _isTracking = false;
      stopTrackingPointer(pointer);
    }
  }

  void _engageAccept() {
    if (_resolved) return;
    _resolved = true;
    _engaged = true;
    _holdTimer?.cancel();
    _holdTimer = null;
    GlassInteractionLock.tryAcquire(lockOwner, lockScroll: true);
    resolve(GestureDisposition.accepted);
    onControlHoldEngaged?.call();
  }

  void _rejectScrollYield() {
    if (_resolved) return;
    _resolved = true;
    _engaged = false;
    _cancelTimers();
    GlassInteractionLock.release(lockOwner);
    final p = _pointer;
    _pointer = null;
    resolve(GestureDisposition.rejected);
    if (p != null) {
      _stopTracking(p);
    }
    onControlCancel?.call();
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_pointer != null || GlassInteractionLock.isLockedByOther(lockOwner)) {
      return;
    }
    if (!GlassInteractionLock.tryAcquire(lockOwner, lockScroll: !insideScrollable)) {
      return;
    }

    _pointer = event.pointer;
    _isTracking = true;
    _downGlobal = event.position;
    _maxDistance = 0.0;
    _engaged = false;
    _resolved = false;
    _longPressTriggered = false;

    super.addAllowedPointer(event);

    onControlDown?.call(event);

    if (!insideScrollable) {
      _engaged = true;
      GlassInteractionLock.lockScrollFor(lockOwner);
      // Only claim the arena eagerly if we do not need to yield to a longPress disambiguator,
      // or accept right away because this recognizer handles long-press itself.
      _resolved = true;
      resolve(GestureDisposition.accepted);
    } else if (holdDelay > Duration.zero) {
      _holdTimer = Timer(holdDelay, () {
        if (_pointer != null && !_resolved) {
          _engageAccept();
        }
      });
    }

    if (onControlLongPress != null) {
      _longPressTimer = Timer(longPressDuration, () {
        if (_pointer != null && _maxDistance <= 12.0 && !_longPressTriggered) {
          _longPressTriggered = true;
          _engageAccept();
          HapticFeedback.mediumImpact();
          onControlLongPress?.call();
        }
      });
    }
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;

    if (event is PointerMoveEvent) {
      final delta = event.position - _downGlobal;
      final dist = delta.distance;
      if (dist > _maxDistance) _maxDistance = dist;

      if (dist > 11.0) {
        _longPressTimer?.cancel();
        _longPressTimer = null;
      }

      if (!_resolved && insideScrollable) {
        final alongScroll = scrollAxis == Axis.vertical ? delta.dy.abs() : delta.dx.abs();
        final crossScroll = scrollAxis == Axis.vertical ? delta.dx.abs() : delta.dy.abs();

        if (isHorizontalControl) {
          if (crossScroll > 5.5 && crossScroll >= alongScroll * 0.78) {
            _engageAccept();
          } else if (alongScroll > 7.5 && alongScroll > crossScroll * 1.15) {
            _rejectScrollYield();
            return;
          }
        } else {
          if (alongScroll > 7.5 && alongScroll > crossScroll * 1.15) {
            _rejectScrollYield();
            return;
          } else if (crossScroll > 8.5) {
            _engageAccept();
          }
        }
      }

      onControlMove?.call(event, _engaged);
    } else if (event is PointerUpEvent) {
      _cancelTimers();
      final wasLongPressed = _longPressTriggered;
      final dist = (event.position - _downGlobal).distance;
      if (dist > _maxDistance) _maxDistance = dist;

      final shouldAcceptTap = !_resolved && _maxDistance < 18.0;
      if (shouldAcceptTap) {
        _resolved = true;
        _engaged = true;
        resolve(GestureDisposition.accepted);
      } else if (!_resolved) {
        _resolved = true;
        resolve(GestureDisposition.rejected);
      }

      final wasEngaged = _engaged;
      _pointer = null;
      _engaged = false;
      _stopTracking(event.pointer);
      GlassInteractionLock.release(lockOwner);

      if (wasEngaged && !wasLongPressed) {
        onControlUp?.call(event, true, _maxDistance);
      } else {
        onControlCancel?.call();
      }
    } else if (event is PointerCancelEvent) {
      _cancelTimers();
      _pointer = null;
      _engaged = false;
      _resolved = true;
      _stopTracking(event.pointer);
      GlassInteractionLock.release(lockOwner);
      onControlCancel?.call();
    }
  }

  @override
  void acceptGesture(int pointer) {
    if (pointer == _pointer) {
      _resolved = true;
      _engaged = true;
      GlassInteractionLock.lockScrollFor(lockOwner);
    }
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer == _pointer) {
      _cancelTimers();
      _pointer = null;
      _engaged = false;
      _resolved = true;
      GlassInteractionLock.release(lockOwner);
      _stopTracking(pointer);
      onControlCancel?.call();
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _isTracking = false;
    _cancelTimers();
    if (_pointer == pointer) {
      _pointer = null;
      _engaged = false;
      _resolved = true;
      GlassInteractionLock.release(lockOwner);
      onControlCancel?.call();
    }
  }

  @override
  String get debugDescription => 'LiquidControlGestureRecognizer';

  @override
  void dispose() {
    _cancelTimers();
    GlassInteractionLock.release(lockOwner);
    super.dispose();
  }
}

/// Physical spring presets for rubber-elastic UI buttons and pills.
abstract final class RubberSprings {
  static SpringDescription fromResponse({
    double response = 0.28,
    double dampingRatio = 0.65,
  }) {
    const mass = 1.0;
    final stiffness = math.pow(2 * math.pi / response, 2) * mass;
    return SpringDescription.withDampingRatio(
      mass: mass,
      stiffness: stiffness.toDouble(),
      ratio: dampingRatio,
    );
  }

  /// Snappy press compression (0ms lag on pointer down).
  static final SpringDescription pressDown = fromResponse(
    response: 0.20,
    dampingRatio: 0.85,
  );

  /// Bouncy silicone/rubber overshoot rebound on finger release.
  static final SpringDescription rubberRelease = fromResponse(
    response: 0.34,
    dampingRatio: 0.56,
  );

  static final SpringDescription sheenFade = fromResponse(
    response: 0.32,
    dampingRatio: 1.0,
  );
}

/// Wraps any button/pill with interruptible 2D spring rubber elasticity:
/// - Squashes smoothly under pointer press (`scaleX`, `scaleY`) with subtle finger sheen
/// - Stretches organically toward the pointer when dragged (`stretchLimit`, `stretchIntensity`)
///   along the drag angle with volume preservation
/// - Cooperates cleanly with parent [Scrollable] so vertical scrolling never snags
/// - Rebounds elastically back to rest on finger release.
class RubberElasticTap extends StatefulWidget {
  const RubberElasticTap({
    required this.child,
    this.onTap,
    this.onLongPress,
    this.enabled = true,
    this.pressedScale = 0.91,
    this.rubberSquashRatio = 0.38,
    this.stretchLimit = 14.0,
    this.stretchIntensity = 0.26,
    this.stretchCancelDistance = 24.0,
    this.allowStretch = true,
    this.borderRadius,
    this.showSheen = true,
    this.semanticLabel,
    super.key,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool enabled;
  final double pressedScale;

  /// Adds organic rubber X/Y deformation as button compresses & rebounds.
  final double rubberSquashRatio;

  /// Maximum rubber translation pull (px) under finger drag via `tanh`.
  final double stretchLimit;

  /// Directional elongation factor along the drag axis (`0.26` = 26% stretch).
  final double stretchIntensity;

  /// If user stretches beyond this distance (px) and releases, `onTap` is skipped
  /// so playing with button stretch doesn't trigger unintended navigation/calls.
  final double stretchCancelDistance;

  final bool allowStretch;
  final BorderRadius? borderRadius;
  final bool showSheen;
  final String? semanticLabel;

  @override
  State<RubberElasticTap> createState() => _RubberElasticTapState();
}

class _RubberElasticTapState extends State<RubberElasticTap>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _last = Duration.zero;

  final Spring _scale = Spring(1.0);
  final Spring _glow = Spring(0.0);
  final Spring _dx = Spring(0.0);
  final Spring _dy = Spring(0.0);

  bool _pressed = false;
  bool _engaged = false;
  RenderBox? _cachedBox;
  final ValueNotifier<int> _tickNotifier = ValueNotifier<int>(0);
  Offset _downLocal = Offset.zero;
  Offset _pointerLocal = Offset.zero;
  Offset _targetDrag = Offset.zero;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void dispose() {
    GlassInteractionLock.release(this);
    _ticker.dispose();
    _tickNotifier.dispose();
    super.dispose();
  }

  void _wakeTicker() {
    if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    }
  }

  bool get _isSettled =>
      !_pressed &&
      (_scale.value - 1.0).abs() < 0.002 &&
      _scale.velocity.abs() < 0.01 &&
      _glow.value.abs() < 0.005 &&
      _glow.velocity.abs() < 0.02 &&
      _dx.value.abs() < 0.08 &&
      _dx.velocity.abs() < 0.3 &&
      _dy.value.abs() < 0.08 &&
      _dy.velocity.abs() < 0.3;

  void _onTick(Duration now) {
    final dt =
        _last == Duration.zero ? 1.0 / 120.0 : (now - _last).inMicroseconds / 1e6;
    _last = now;

    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _scale.snap(_pressed ? widget.pressedScale : 1.0);
      _glow.snap(_pressed ? 1.0 : 0.0);
      _dx.snap(0.0);
      _dy.snap(0.0);
      _ticker.stop();
      if (mounted) _tickNotifier.value++;
      return;
    }

    _scale.step(
      dt,
      _pressed ? widget.pressedScale : 1.0,
      stiffness: _pressed ? 440 : 340,
      damping: _pressed ? 26 : 10.5,
    );
    _glow.step(
      dt,
      _pressed ? 1.0 : 0.0,
      stiffness: _pressed ? 420 : 260,
      damping: _pressed ? 30 : 22,
    );

    final stretchStiffness = _pressed ? 420.0 : 380.0;
    final stretchDamping = _pressed ? 22.0 : 10.5;
    _dx.step(
      dt,
      (_pressed && _engaged && widget.allowStretch) ? _targetDrag.dx : 0.0,
      stiffness: stretchStiffness,
      damping: stretchDamping,
    );
    _dy.step(
      dt,
      (_pressed && _engaged && widget.allowStretch) ? _targetDrag.dy : 0.0,
      stiffness: stretchStiffness,
      damping: stretchDamping,
    );

    if (mounted) _tickNotifier.value++;

    if (_isSettled) {
      _scale.snap(1.0);
      _glow.snap(0.0);
      _dx.snap(0.0);
      _dy.snap(0.0);
      _ticker.stop();
    }
  }

  double _tanh(double x) {
    final e = math.exp(2.0 * x.clamp(-12.0, 12.0));
    return (e - 1.0) / (e + 1.0);
  }

  Offset _softStretchOffset(Offset rawDelta) {
    if (!widget.allowStretch || widget.stretchLimit <= 0.1) return Offset.zero;
    final dist = rawDelta.distance;
    if (dist < 0.5) return Offset.zero;
    final clamped = widget.stretchLimit * _tanh(dist / (widget.stretchLimit * 1.45));
    return (rawDelta / dist) * clamped;
  }

  void _handleControlDown(PointerDownEvent e) {
    if (!widget.enabled || (widget.onTap == null && widget.onLongPress == null)) {
      return;
    }
    _pressed = true;
    final ro = context.findRenderObject();
    _cachedBox = ro is RenderBox && ro.attached ? ro : null;
    _downLocal = e.localPosition;
    _pointerLocal = e.localPosition;
    _targetDrag = Offset.zero;
    _wakeTicker();
  }

  void _handleControlMove(PointerMoveEvent e, bool isEngaged) {
    if (!_pressed) return;
    _engaged = isEngaged;
    final box = _cachedBox;
    final local = box != null && box.attached
        ? box.globalToLocal(e.position)
        : e.localPosition;
    _pointerLocal = local;
    if (isEngaged && widget.allowStretch) {
      _targetDrag = _softStretchOffset(local - _downLocal);
    }
    _wakeTicker();
  }

  void _handleControlUp(PointerUpEvent e, bool wasEngaged, double maxDistance) {
    final active = widget.enabled && widget.onTap != null;
    _pressed = false;
    _engaged = false;
    _targetDrag = Offset.zero;
    _wakeTicker();

    if (active && wasEngaged && maxDistance <= widget.stretchCancelDistance) {
      HapticFeedback.lightImpact();
      widget.onTap!();
    }
  }

  void _handleControlCancel() {
    if (!_pressed && !_engaged && _targetDrag == Offset.zero) return;
    _pressed = false;
    _engaged = false;
    _targetDrag = Offset.zero;
    _wakeTicker();
  }

  @override
  Widget build(BuildContext context) {
    final active =
        widget.enabled && (widget.onTap != null || widget.onLongPress != null);
    final radius = widget.borderRadius ?? BorderRadius.circular(24);
    final scrollable = Scrollable.maybeOf(context);
    final insideScrollable = scrollable != null;
    final scrollAxis = scrollable != null
        ? axisDirectionToAxis(scrollable.axisDirection)
        : Axis.vertical;

    final body = AnimatedBuilder(
      animation: _tickNotifier,
      child: widget.child,
      builder: (context, child) {
        final sxVal = _dx.value;
        final syVal = _dy.value;
        final dragMag = math.sqrt(sxVal * sxVal + syVal * syVal);
        final lim = math.max(1.0, widget.stretchLimit);
        final stretchFrac = (dragMag / lim).clamp(0.0, 1.35);

        final s = _scale.value.clamp(0.76, 1.22);
        final delta = 1.0 - s;
        final sxBase = (s - delta * widget.rubberSquashRatio * 0.24).clamp(0.76, 1.24);
        final syBase = (s + delta * widget.rubberSquashRatio * 0.16).clamp(0.76, 1.24);

        final Matrix4 matrix = Matrix4.identity();
        matrix.translateByDouble(sxVal * 0.52, syVal * 0.52, 0.0, 1.0);
        if (stretchFrac > 0.004 && dragMag > 0.05) {
          final theta = math.atan2(syVal, sxVal);
          final along = 1.0 + stretchFrac * widget.stretchIntensity;
          final perp = 1.0 - stretchFrac * widget.stretchIntensity * 0.42;
          matrix
            ..rotateZ(theta)
            ..scaleByDouble(along, perp, 1.0, 1.0)
            ..rotateZ(-theta);
        }
        matrix.scaleByDouble(sxBase, syBase, 1.0, 1.0);

        final glowVal = _glow.value.clamp(0.0, 1.0);
        return Transform(
          alignment: Alignment.center,
          transform: matrix,
          child: (!widget.showSheen || glowVal <= 0.01)
              ? child
              : Stack(
                  fit: StackFit.passthrough,
                  children: [
                    child!,
                    Positioned.fill(
                      child: IgnorePointer(
                        child: ClipRRect(
                          borderRadius: radius,
                          child: CustomPaint(
                            painter: _RubberSheenPainter(
                              position: _pointerLocal,
                              glow: glowVal,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
        );
      },
    );

    Widget interactive = RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: <Type, GestureRecognizerFactory>{
        LiquidControlGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<LiquidControlGestureRecognizer>(
          () => LiquidControlGestureRecognizer(
            lockOwner: this,
            insideScrollable: insideScrollable,
            scrollAxis: scrollAxis,
            isHorizontalControl: false,
            holdDelay: Duration(milliseconds: insideScrollable ? 110 : 0),
          ),
          (LiquidControlGestureRecognizer instance) {
            instance
              ..insideScrollable = insideScrollable
              ..scrollAxis = scrollAxis
              ..isHorizontalControl = false
              ..holdDelay = Duration(milliseconds: insideScrollable ? 110 : 0)
              ..onControlDown = _handleControlDown
              ..onControlMove = _handleControlMove
              ..onControlUp = _handleControlUp
              ..onControlCancel = _handleControlCancel
              ..onControlHoldEngaged = () {
                _engaged = true;
              }
              ..onControlLongPress = (active && widget.onLongPress != null)
                  ? () {
                      _pressed = false;
                      _engaged = false;
                      _targetDrag = Offset.zero;
                      _wakeTicker();
                      widget.onLongPress?.call();
                    }
                  : null;
          },
        ),
      },
      child: body,
    );

    if (widget.semanticLabel != null) {
      interactive = Semantics(
        button: true,
        enabled: active,
        label: widget.semanticLabel,
        onTap: (widget.enabled && widget.onTap != null) ? widget.onTap : null,
        onLongPress: (widget.enabled && widget.onLongPress != null)
            ? widget.onLongPress
            : null,
        excludeSemantics: false,
        child: interactive,
      );
    }
    return interactive;
  }
}

class _RubberSheenPainter extends CustomPainter {
  const _RubberSheenPainter({required this.position, required this.glow});

  final Offset? position;
  final double glow;

  @override
  void paint(Canvas canvas, Size size) {
    final p = position;
    if (p == null || glow <= 0.01) return;
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xFFFFFFFF).withValues(alpha: 0.28 * glow),
            const Color(0xFFFFFFFF).withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: p, radius: 85)),
    );
  }

  @override
  bool shouldRepaint(_RubberSheenPainter old) =>
      old.position != position || old.glow != glow;
}
