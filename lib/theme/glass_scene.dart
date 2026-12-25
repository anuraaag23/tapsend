import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import 'glass_material.dart';
import 'glass_shape.dart';

/// Loads `shaders/glass.frag` once at startup and pre-warms pipelines so
/// first scroll/touch has zero shader-compile stutter.
class GlassShader {
  GlassShader._();

  static ui.FragmentProgram? _program;
  static Future<bool>? _loading;
  static bool _warmedUp = false;
  static final List<ui.FragmentShader> _shaderPool = <ui.FragmentShader>[];
  static final List<ui.FragmentShader> _activeShaders = <ui.FragmentShader>[];
  static final List<ui.FragmentShader> _retiredShaders = <ui.FragmentShader>[];
  static bool _recycleScheduled = false;

  static bool get isReady => _program != null;
  static ui.FragmentProgram? get programOrNull => _program;

  static ui.FragmentProgram get program {
    final p = _program;
    if (p == null) {
      throw StateError('Call GlassShader.load() before runApp().');
    }
    return p;
  }

  static Future<bool> load() => _loading ??= _doLoad();

  static Future<bool> _doLoad() async {
    try {
      _program ??= await ui.FragmentProgram.fromAsset('shaders/glass.frag');
      if (!_warmedUp) {
        _warmedUp = true;
        unawaited(_warmUpPipelines());
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static ui.FragmentShader? create() => _program?.fragmentShader();

  /// Acquires a pooled [ui.FragmentShader] for the current paint frame and recycles
  /// it cleanly two post-frame ticks later so native shader uniforms never alias
  /// within the same scene or churn native allocations at 120-144Hz.
  static ui.FragmentShader? acquire() {
    final prog = _program;
    if (prog == null) return null;
    final shader =
        _shaderPool.isNotEmpty ? _shaderPool.removeLast() : prog.fragmentShader();
    _activeShaders.add(shader);
    _scheduleRecycle();
    return shader;
  }

  static void _scheduleRecycle() {
    if (_recycleScheduled) return;
    _recycleScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _recycleScheduled = false;
      for (final s in _retiredShaders) {
        if (_shaderPool.length < 48) {
          _shaderPool.add(s);
        } else {
          s.dispose();
        }
      }
      _retiredShaders.clear();
      if (_activeShaders.isNotEmpty) {
        _retiredShaders.addAll(_activeShaders);
        _activeShaders.clear();
        _scheduleRecycle();
      }
    });
  }

  static Future<void> _warmUpPipelines() async {
    final prog = _program;
    if (prog == null) return;
    try {
      const dim = 64;
      const rect = Rect.fromLTWH(0, 0, 64, 64);
      final seedRec = ui.PictureRecorder();
      ui.Canvas(seedRec).drawRect(rect, Paint()..color = const Color(0xFF051F20));
      final seedPic = seedRec.endRecording();
      final seedImg = await seedPic.toImage(dim, dim);
      seedPic.dispose();

      for (final variant in const <(double, double)>[
        (0.0, 0.0),
        (0.60, 0.0),
        (0.60, 2.5),
      ]) {
        final s = prog.fragmentShader();
        var i = 0;
        void f(double v) => s.setFloat(i++, v);
        f(64);
        f(64);
        f(0);
        f(0);
        f(32);
        f(32);
        f(32);
        f(32);
        f(16);
        for (var z = 0; z < 5; z++) {
          f(0);
        }
        f(0);
        f(1);
        f(1);
        f(1.52);
        f(variant.$1);
        f(variant.$2);
        f(0.11);
        f(0);
        f(-2.2);
        f(0);
        f(0);
        f(0);
        f(0);
        f(1);
        f(1);
        f(1);
        f(0);
        f(0);
        f(0);
        f(0);
        f(0);
        f(0);
        s
          ..setImageSampler(0, seedImg)
          ..setImageSampler(1, seedImg);
        final r = ui.PictureRecorder();
        ui.Canvas(r).drawRect(rect, Paint()..shader = s);
        final p = r.endRecording();
        final out = await p.toImage(dim, dim);
        out.dispose();
        p.dispose();
        s.dispose();
      }
      seedImg.dispose();
    } catch (_) {}
  }
}

/// RepaintBoundary supporting sub-region capture via [OffsetLayer.toImageSync].
class GlassSceneBoundary extends SingleChildRenderObjectWidget {
  const GlassSceneBoundary({
    required super.child,
    this.controller,
    this.markDirtyOnPaint = true,
    super.key,
  });

  final GlassCaptureController? controller;
  final bool markDirtyOnPaint;

  @override
  RenderGlassSceneBoundary createRenderObject(BuildContext context) =>
      RenderGlassSceneBoundary(
        controller: controller,
        markDirtyOnPaint: markDirtyOnPaint,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderGlassSceneBoundary renderObject,
  ) {
    renderObject
      ..controller = controller
      ..markDirtyOnPaint = markDirtyOnPaint;
  }
}

class RenderGlassSceneBoundary extends RenderRepaintBoundary {
  RenderGlassSceneBoundary({
    this.controller,
    this.markDirtyOnPaint = true,
  });

  GlassCaptureController? controller;
  bool markDirtyOnPaint;

  ui.Image? toRegionImageSync(Rect bounds, {double pixelRatio = 1.0}) {
    if (!attached || !hasSize || size.isEmpty) return null;
    final clamped = bounds.intersect(Offset.zero & size);
    if (clamped.isEmpty || clamped.width < 1.0 || clamped.height < 1.0) {
      return null;
    }
    final currentLayer = layer;
    if (currentLayer is! OffsetLayer) {
      return toImageSync(pixelRatio: pixelRatio);
    }
    return currentLayer.toImageSync(clamped, pixelRatio: pixelRatio);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (markDirtyOnPaint) {
      controller?.markDirtyOnly();
    }
  }
}

/// Marks [controller] dirty only when its child actually repaints.
class GlassPaintObserver extends SingleChildRenderObjectWidget {
  const GlassPaintObserver({
    required this.controller,
    required super.child,
    super.key,
  });

  final GlassCaptureController controller;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderGlassPaintObserver(controller);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderGlassPaintObserver renderObject,
  ) {
    renderObject.controller = controller;
  }
}

class RenderGlassPaintObserver extends RenderProxyBox {
  RenderGlassPaintObserver(this.controller);

  GlassCaptureController controller;

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    controller.markDirtyOnly();
  }
}

/// High-performance optical scene capture controller ported from `GYM App`
/// (`LabGlassCaptureController`):
/// - `requirePaintDirty`: zero captures when idle
/// - `autoCropToListeners`: captures only the sub-region behind consumers (+margin)
/// - `minCaptureInterval`: throttles rapid scroll captures while guaranteeing settled sharpness
/// - Keeps a 3-slot retired image ring so Vulkan/OpenGLES never reads disposed textures.
class GlassCaptureController extends ChangeNotifier {
  GlassCaptureController(
    this.boundaryKey, {
    this.requirePaintDirty = true,
    this.minCaptureInterval = Duration.zero,
    this.bypassThrottle,
    this.shouldCapture,
    this.captureRegion,
    this.autoCropToListeners = false,
    this.minPixelRatio = 1.0,
  });

  static final Set<GlassCaptureController> _activeControllers =
      <GlassCaptureController>{};
  static bool _globalHookInstalled = false;
  static final Stopwatch _clock = Stopwatch()..start();

  static void _ensureGlobalHook() {
    if (_globalHookInstalled) return;
    _globalHookInstalled = true;
    WidgetsBinding.instance.addPersistentFrameCallback((_) {
      if (_activeControllers.isEmpty) return;
      final snapshot = _activeControllers.toList(growable: false);
      for (final ctrl in snapshot) {
        ctrl._onGlobalFrame();
      }
    });
  }

  final GlobalKey boundaryKey;
  final bool requirePaintDirty;
  final Duration minCaptureInterval;
  final bool Function()? bypassThrottle;
  final bool Function()? shouldCapture;
  final Rect? Function(Size sceneSize)? captureRegion;
  final bool autoCropToListeners;
  final double minPixelRatio;

  ui.Image? _image;
  Size _sceneSize = Size.zero;
  Offset _sceneOrigin = Offset.zero;
  final Map<RenderBox, Rect> _consumerRegions = <RenderBox, Rect>{};
  final List<ui.Image> _retired = <ui.Image>[];
  bool _disposed = false;
  bool _started = false;
  bool _skipNextSelfFrame = false;
  bool _dirty = true;
  double _maxPixelRatio = 2.0;
  double Function() _dpr = () => 1.0;
  int _lastCaptureUs = -1;
  Timer? _settleTimer;

  bool get isDisposed => _disposed;
  ui.Image? get image => _image;
  Size get sceneSize => _sceneSize;
  Offset get sceneOrigin => _sceneOrigin;

  void _reportConsumerRegion(RenderBox box, Offset rawOrigin, Size boxSize) {
    if (_disposed || !autoCropToListeners) return;
    _consumerRegions[box] = Rect.fromLTWH(
      rawOrigin.dx,
      rawOrigin.dy,
      boxSize.width,
      boxSize.height,
    );
  }

  Rect? _resolveCaptureRegion(Size boundarySize) {
    final explicit = captureRegion?.call(boundarySize);
    if (explicit != null) return explicit;
    if (!autoCropToListeners || _consumerRegions.isEmpty) return null;
    _consumerRegions.removeWhere((rb, _) => !rb.attached || !rb.hasSize);
    if (_consumerRegions.isEmpty) return null;
    Rect? union;
    for (final r in _consumerRegions.values) {
      union = union == null ? r : union.expandToInclude(r);
    }
    final inflated = union?.inflate(72.0);
    if (inflated == null) return null;
    return Rect.fromLTRB(
      inflated.left.floorToDouble(),
      inflated.top.floorToDouble(),
      inflated.right.ceilToDouble(),
      inflated.bottom.ceilToDouble(),
    );
  }

  @override
  void addListener(VoidCallback listener) {
    final hadListeners = hasListeners;
    super.addListener(listener);
    if (!hadListeners && _started && !_disposed && _image == null) {
      markNeedsCapture();
    }
  }

  void start(
    double maxPixelRatio,
    double Function() devicePixelRatio, {
    bool force = false,
  }) {
    if (_disposed) return;
    _maxPixelRatio = maxPixelRatio;
    _dpr = devicePixelRatio;
    if (_started) {
      if (force) markNeedsCapture();
      return;
    }
    _started = true;
    _dirty = true;
    _activeControllers.add(this);
    _ensureGlobalHook();
    markNeedsCapture();
  }

  void _onGlobalFrame() {
    if (_disposed || !hasListeners) return;
    if (!GlassShader.isReady) return;
    if (shouldCapture != null && !shouldCapture!()) return;
    final state = SchedulerBinding.instance.lifecycleState;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      return;
    }
    final ctx = boundaryKey.currentContext;
    if (ctx == null || !ctx.mounted || !TickerMode.valuesOf(ctx).enabled) {
      return;
    }
    if (requirePaintDirty) {
      if (!_dirty) return;
      if (!_throttleAllowsCapture()) return;
      _capture(_maxPixelRatio, _dpr());
      return;
    }
    if (_skipNextSelfFrame) {
      _skipNextSelfFrame = false;
      return;
    }
    if (!_throttleAllowsCapture()) return;
    _capture(_maxPixelRatio, _dpr());
  }

  bool _throttleAllowsCapture() {
    final minUs = minCaptureInterval.inMicroseconds;
    if (minUs <= 0 || _lastCaptureUs < 0 || (bypassThrottle?.call() ?? false)) {
      return true;
    }
    final elapsedUs = _clock.elapsedMicroseconds - _lastCaptureUs;
    if (elapsedUs >= minUs) return true;
    final remainingMs = ((minUs - elapsedUs) / 1000).ceil().clamp(1, 50);
    _settleTimer ??= Timer(Duration(milliseconds: remainingMs), () {
      _settleTimer = null;
      if (!_disposed && hasListeners) {
        markNeedsCapture();
      }
    });
    return false;
  }

  void markDirtyOnly() {
    if (_disposed) return;
    _dirty = true;
  }

  void markNeedsCapture() {
    if (_disposed) return;
    _dirty = true;
    _skipNextSelfFrame = false;
    if (shouldCapture != null && !shouldCapture!()) {
      return;
    }
    if (hasListeners && GlassShader.isReady) {
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  void _capture(double maxPixelRatio, double dpr) {
    if (_disposed || !hasListeners || !GlassShader.isReady) return;
    final ro = boundaryKey.currentContext?.findRenderObject();
    if (ro is RenderRepaintBoundary &&
        ro.attached &&
        ro.hasSize &&
        !ro.size.isEmpty) {
      try {
        final ratio = math.min(maxPixelRatio, math.max(minPixelRatio, dpr));
        final fullSize = ro.size;
        final fullArea = fullSize.width * fullSize.height;
        final rawRegion = _resolveCaptureRegion(fullSize);
        final clampedRegion = rawRegion?.intersect(Offset.zero & fullSize);

        ui.Image? fresh;
        var nextOrigin = Offset.zero;
        var nextSize = fullSize;

        if (ro is RenderGlassSceneBoundary &&
            clampedRegion != null &&
            !clampedRegion.isEmpty &&
            clampedRegion.width >= 1.0 &&
            clampedRegion.height >= 1.0 &&
            (clampedRegion.width * clampedRegion.height) < fullArea * 0.85) {
          fresh = ro.toRegionImageSync(clampedRegion, pixelRatio: ratio);
          if (fresh != null) {
            nextOrigin = clampedRegion.topLeft;
            nextSize = clampedRegion.size;
          }
        }
        fresh ??= ro.toImageSync(pixelRatio: ratio);
        _dirty = false;

        _lastCaptureUs = _clock.elapsedMicroseconds;
        _settleTimer?.cancel();
        _settleTimer = null;
        final prev = _image;
        if (prev != null) _retired.add(prev);
        while (_retired.length > 3) {
          _retired.removeAt(0).dispose();
        }
        _image = fresh;
        _sceneOrigin = nextOrigin;
        _sceneSize = nextSize;
        _skipNextSelfFrame = true;
        notifyListeners();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _consumerRegions.clear();
    _settleTimer?.cancel();
    _settleTimer = null;
    _activeControllers.remove(this);
    _image?.dispose();
    _image = null;
    for (final old in _retired) {
      old.dispose();
    }
    _retired.clear();
    super.dispose();
  }
}

class GlassSceneScope extends InheritedWidget {
  const GlassSceneScope({
    required this.controller,
    required super.child,
    super.key,
  });

  final GlassCaptureController controller;

  /// Returns nearest external [GlassCaptureController], skipping self-boundaries.
  static GlassCaptureController? maybeOf(BuildContext context) {
    final excluded = <GlassCaptureController>{};
    GlassCaptureController? found;
    context.visitAncestorElements((element) {
      final w = element.widget;
      if (w is GlassSceneBoundary && w.controller != null) {
        excluded.add(w.controller!);
      } else if (w is GlassSceneScope && !excluded.contains(w.controller)) {
        found = w.controller;
        if (element is InheritedElement) {
          context.dependOnInheritedElement(element);
        }
        return false;
      }
      return true;
    });
    return found;
  }

  static Offset? originOf(
    BuildContext paintContext,
    GlassCaptureController? controller,
  ) {
    if (controller == null) return null;
    final box = paintContext.findRenderObject();
    final sceneRo = controller.boundaryKey.currentContext?.findRenderObject();
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        sceneRo is! RenderBox ||
        !sceneRo.attached ||
        identical(box, sceneRo)) {
      return null;
    }
    RenderObject? cursor = box.parent;
    while (cursor != null) {
      if (identical(cursor, sceneRo)) return null;
      cursor = cursor.parent;
    }
    final raw = box.localToGlobal(Offset.zero, ancestor: sceneRo);
    controller._reportConsumerRegion(box, raw, box.size);
    return raw - controller.sceneOrigin;
  }

  @override
  bool updateShouldNotify(GlassSceneScope oldWidget) =>
      controller != oldWidget.controller;
}

/// Captures scrollable [child] sub-regions automatically for floating [overlay]
/// widgets (e.g., [LiquidGlassDock]) with zero idle loops or full-screen stalls.
class GlassBackdropBoundary extends StatefulWidget {
  const GlassBackdropBoundary({
    required this.child,
    this.overlay,
    this.maxPixelRatio = 1.4,
    this.minCaptureInterval = const Duration(milliseconds: 24),
    this.captureRegion,
    this.shouldCapture,
    this.markDirtyOnPaint = true,
    this.captureTrigger = 0,
    super.key,
  });

  final Widget child;
  final Widget? overlay;
  final double maxPixelRatio;
  final Duration minCaptureInterval;
  final Rect? Function(Size sceneSize)? captureRegion;
  final bool Function()? shouldCapture;
  final bool markDirtyOnPaint;
  final int captureTrigger;

  @override
  State<GlassBackdropBoundary> createState() => _GlassBackdropBoundaryState();
}

class _GlassBackdropBoundaryState extends State<GlassBackdropBoundary> {
  final GlobalKey _boundaryKey = GlobalKey();
  late final GlassCaptureController _controller = GlassCaptureController(
    _boundaryKey,
    requirePaintDirty: true,
    minCaptureInterval: widget.minCaptureInterval,
    captureRegion: widget.captureRegion,
    shouldCapture: widget.shouldCapture,
    autoCropToListeners: widget.overlay != null && widget.captureRegion == null,
  );

  void _ensureStarted() {
    if (!mounted || !GlassShader.isReady) return;
    _controller.start(
      kIsWeb ? math.min(widget.maxPixelRatio, 1.0) : widget.maxPixelRatio,
      () => mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (GlassShader.isReady) {
      _ensureStarted();
    } else {
      GlassShader.load().then((ready) {
        if (ready && mounted) _ensureStarted();
      });
    }
  }

  @override
  void didUpdateWidget(GlassBackdropBoundary oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.captureTrigger != widget.captureTrigger) {
      _controller.markNeedsCapture();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final captured = GlassSceneBoundary(
      key: _boundaryKey,
      controller: _controller,
      markDirtyOnPaint: widget.markDirtyOnPaint,
      child: NotificationListener<ScrollNotification>(
        onNotification: (_) {
          _controller.markNeedsCapture();
          return false;
        },
        child: widget.child,
      ),
    );
    if (widget.overlay != null) {
      return GlassSceneScope(
        controller: _controller,
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            captured,
            widget.overlay!,
          ],
        ),
      );
    }
    return GlassSceneScope(
      controller: _controller,
      child: captured,
    );
  }
}

/// Multi-shape `shaders/glass.frag` painter with optional `uBackTex` compositing
/// and studio ambient fallback for seamless control gutters (zero black/yellow lines).
class GlassShapesPainter extends CustomPainter {
  GlassShapesPainter({
    required this.controller,
    required this.shapes,
    required this.getOrigin,
    this.backdropController,
    this.getBackdropOrigin,
    this.isDark = false,
    this.transparentFallback = false,
    this.allowAmbientFallback = false,
    this.ambientColor,
    this.onAmbientReady,
    this.material = GlassMaterial.clear,
    this.shapeSignature,
    Listenable? repaint,
  }) : super(
          repaint: Listenable.merge([
            if (controller != null && !controller.isDisposed) controller,
            if (backdropController != null && !backdropController.isDisposed)
              backdropController,
            ?repaint,
          ]),
        );

  final GlassCaptureController? controller;
  final GlassCaptureController? backdropController;
  final List<GlassShape> Function() shapes;
  final Offset? Function() getOrigin;
  final Offset? Function()? getBackdropOrigin;
  final bool isDark;
  final bool transparentFallback;
  final bool allowAmbientFallback;
  final Color? ambientColor;
  final VoidCallback? onAmbientReady;
  final GlassMaterial material;
  final Object? shapeSignature;

  @override
  void paint(Canvas canvas, Size size) {
    final shapeList = shapes();
    if (shapeList.isEmpty) return;

    final rawCtrl = controller;
    final ctrl = (rawCtrl != null && !rawCtrl.isDisposed) ? rawCtrl : null;
    ui.Image? img = ctrl?.image;
    Size sceneSize = ctrl?.sceneSize ?? Size.zero;
    Offset? origin = img != null ? getOrigin() : null;
    if ((img == null || sceneSize.isEmpty || origin == null) &&
        allowAmbientFallback &&
        GlassShader.isReady &&
        !size.isEmpty) {
      final ambient = ambientColor != null
          ? GlassAmbientCache.getOrLoadForColor(
              color: ambientColor!,
              onReady: onAmbientReady,
            )
          : GlassAmbientCache.getOrLoad(
              isDark: isDark,
              onReady: onAmbientReady,
            );
      if (ambient != null) {
        img = ambient;
        sceneSize = size;
        origin = Offset.zero;
      }
    }
    final shaderAvailable = GlassShader.isReady &&
        img != null &&
        !sceneSize.isEmpty &&
        origin != null;

    for (final s in shapeList) {
      final shadow = s.shadow;
      if (shadow != null) {
        final paint = Paint()
          ..color = shadow.color
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, shadow.blur / 2);
        final tight = shadow.contact <= 0
            ? null
            : (Paint()
              ..color =
                  shadow.color.withValues(alpha: shadow.color.a * shadow.contact)
              ..maskFilter = MaskFilter.blur(
                BlurStyle.normal,
                math.max(1.0, shadow.blur / 7),
              ));
        for (final r in <Rect>[s.rect, if (s.rect2 != null) s.rect2!]) {
          final radius = identical(r, s.rect) ? s.radius : s.radius2;
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              r.shift(Offset(0, shadow.dy)),
              Radius.circular(radius),
            ),
            paint,
          );
          if (tight != null) {
            canvas.drawRRect(
              RRect.fromRectAndRadius(
                r.shift(Offset(0, shadow.dy * 0.35)),
                Radius.circular(radius),
              ),
              tight,
            );
          }
        }
      }

      if (!shaderAvailable) {
        for (final r in <Rect>[s.rect, if (s.rect2 != null) s.rect2!]) {
          final radius = identical(r, s.rect)
              ? math.min(s.radius, math.min(r.width, r.height) / 2)
              : math.min(s.radius2, math.min(r.width, r.height) / 2);
          final rr = RRect.fromRectAndRadius(r, Radius.circular(radius));
          if (transparentFallback) {
            canvas
              ..drawRRect(
                rr,
                Paint()
                  ..color = const Color(0xFFFFFFFF)
                      .withValues(alpha: isDark ? 0.08 : 0.14),
              )
              ..drawRRect(
                rr.deflate(0.5),
                Paint()
                  ..style = PaintingStyle.stroke
                  ..strokeWidth = 1.0
                  ..color = const Color(0xFFFFFFFF)
                      .withValues(alpha: isDark ? 0.18 : 0.30),
              );
            continue;
          }
          canvas.drawRRect(
            rr,
            Paint()
              ..color = const Color(0xFFFFFFFF)
                  .withValues(alpha: isDark ? 0.12 : 0.30),
          );
        }
        continue;
      }

      final shader = GlassShader.acquire();
      if (shader == null) continue;

      final st = material.apply(s.style);
      final minHalf = s.minHalf;
      if (minHalf <= 0) continue;

      final r1Scene = s.rect.shift(origin);
      final r2Local = s.rect2;
      final r2Scene = r2Local?.shift(origin);
      final touchScene = s.touch == null ? null : s.touch! + origin;

      var i = 0;
      void f(double v) => shader.setFloat(i++, v);

      // Uniform order must match shaders/glass.frag (uSize, uOrigin, uCenter... uBackOrigin)
      f(sceneSize.width);
      f(sceneSize.height);
      f(origin.dx);
      f(origin.dy);
      f(r1Scene.center.dx);
      f(r1Scene.center.dy);
      f(r1Scene.width / 2);
      f(r1Scene.height / 2);
      f(math.min(s.radius, math.min(s.rect.width, s.rect.height) / 2));
      if (r2Scene != null && r2Local != null) {
        f(r2Scene.center.dx);
        f(r2Scene.center.dy);
        f(r2Local.width / 2);
        f(r2Local.height / 2);
        f(math.min(s.radius2, math.min(r2Local.width, r2Local.height) / 2));
      } else {
        for (var z = 0; z < 5; z++) {
          f(0);
        }
      }
      f(s.merge);
      f(math.min(st.rim * minHalf, minHalf * 0.99));
      f(st.thickness * minHalf);
      f(st.ior);
      f(st.dispersion);
      f(st.frost);
      f(st.highlight);
      f(st.bodyShade);
      f(st.lightAngle);
      f(st.magnify);
      f(touchScene?.dx ?? 0);
      f(touchScene?.dy ?? 0);
      f(s.touchStrength);
      f(st.tint.r);
      f(st.tint.g);
      f(st.tint.b);

      final rawBack = backdropController;
      final backCtrl =
          (rawBack != null && !rawBack.isDisposed) ? rawBack : null;
      ui.Image? backImg = backCtrl?.image;
      Size backSize = backCtrl?.sceneSize ?? Size.zero;
      Offset? backOrigin = (backImg != null && !backSize.isEmpty)
          ? getBackdropOrigin?.call()
          : null;
      bool hasBackdrop =
          backImg != null && !backSize.isEmpty && backOrigin != null;
      if (!hasBackdrop && allowAmbientFallback && !size.isEmpty) {
        final ambient = ambientColor != null
            ? GlassAmbientCache.getOrLoadForColor(
                color: ambientColor!,
                onReady: onAmbientReady,
              )
            : GlassAmbientCache.getOrLoad(
                isDark: isDark,
                onReady: onAmbientReady,
              );
        if (ambient != null) {
          backImg = ambient;
          backSize = sceneSize;
          backOrigin = origin;
          hasBackdrop = true;
        }
      }

      f(st.tint.a);
      f(st.softness);

      final rawQuality =
          st.frost <= 0.01 ? ui.FilterQuality.high : ui.FilterQuality.medium;
      final samplerQuality =
          defaultTargetPlatform == TargetPlatform.windows
              ? ui.FilterQuality.medium
              : rawQuality;
      if (hasBackdrop) {
        final effectiveBackImg = backImg!;
        final effectiveBackOrigin = backOrigin!;
        f(backSize.width);
        f(backSize.height);
        f(effectiveBackOrigin.dx - origin.dx);
        f(effectiveBackOrigin.dy - origin.dy);
        shader
          ..setImageSampler(0, img, filterQuality: samplerQuality)
          ..setImageSampler(1, effectiveBackImg, filterQuality: ui.FilterQuality.medium);
      } else {
        f(0);
        f(0);
        f(0);
        f(0);
        shader
          ..setImageSampler(0, img, filterQuality: samplerQuality)
          ..setImageSampler(1, img, filterQuality: samplerQuality);
      }

      canvas.drawRect(
        s.bounds,
        Paint()
          ..filterQuality = FilterQuality.medium
          ..shader = shader,
      );
    }
  }

  @override
  bool shouldRepaint(covariant GlassShapesPainter oldDelegate) {
    if (shapeSignature != null && oldDelegate.shapeSignature != null) {
      return oldDelegate.shapeSignature != shapeSignature ||
          oldDelegate.controller != controller ||
          oldDelegate.backdropController != backdropController ||
          oldDelegate.isDark != isDark ||
          oldDelegate.transparentFallback != transparentFallback ||
          oldDelegate.allowAmbientFallback != allowAmbientFallback ||
          oldDelegate.ambientColor != ambientColor ||
          oldDelegate.material != material;
    }
    return true;
  }
}

/// Shared two-stage local optical capture host for interactive controls
/// (`LiquidGlassSlider`, `LiquidGlassToggle`, `LiquidGlassSegmentedControl`).
/// Zero captures when idle (`requirePaintDirty: true`); seamless `ambientColor`
/// gutter compositing via `uBackTex`.
class ControlGlassScene extends StatefulWidget {
  const ControlGlassScene({
    required this.trackLayer,
    required this.shapes,
    required this.isDark,
    this.foregroundPainter,
    this.surfaceColor,
    super.key,
  });

  final Widget trackLayer;
  final List<GlassShape> Function() shapes;
  final bool isDark;
  final CustomPainter? foregroundPainter;
  final Color? surfaceColor;

  @override
  State<ControlGlassScene> createState() => _ControlGlassSceneState();
}

class _ControlGlassSceneState extends State<ControlGlassScene> {
  final GlobalKey _boundaryKey = GlobalKey();
  late final GlassCaptureController _captureController = GlassCaptureController(
    _boundaryKey,
    requirePaintDirty: true,
    minPixelRatio: 1.0,
  );
  Color? _cachedSurfaceColor;
  bool? _cachedSurfaceDark;

  Animation<double>? _routeAnim;
  AnimationStatusListener? _routeListener;
  Timer? _startStaggerTimer;
  static int _activeStaggerCount = 0;

  void _startCaptureStaggered() {
    if (!mounted || !GlassShader.isReady) return;
    if (_startStaggerTimer?.isActive == true) return;
    final slot = _activeStaggerCount++;
    if (slot == 0) {
      _captureController.start(
        1.0,
        () => mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0,
      );
      _startStaggerTimer = Timer(const Duration(milliseconds: 36), () {
        _startStaggerTimer = null;
        if (_activeStaggerCount > 0) _activeStaggerCount--;
      });
      return;
    }
    _startStaggerTimer = Timer(Duration(milliseconds: (slot * 36).clamp(36, 320)), () {
      _startStaggerTimer = null;
      if (_activeStaggerCount > 0) _activeStaggerCount--;
      if (!mounted || !GlassShader.isReady) return;
      _captureController.start(
        1.0,
        () => mounted ? MediaQuery.devicePixelRatioOf(context) : 1.0,
      );
    });
  }

  void _ensureStarted() {
    if (!mounted || !GlassShader.isReady) return;
    final routeAnim = ModalRoute.of(context)?.animation;
    if (routeAnim != null && !routeAnim.isCompleted) {
      if (!identical(_routeAnim, routeAnim)) {
        _detachRouteListener();
        _routeAnim = routeAnim;
        _routeListener = (status) {
          if (status == AnimationStatus.completed ||
              status == AnimationStatus.dismissed) {
            _detachRouteListener();
            if (mounted &&
                status == AnimationStatus.completed &&
                GlassShader.isReady) {
              _startCaptureStaggered();
            }
          }
        };
        routeAnim.addStatusListener(_routeListener!);
      }
      return;
    }
    _startCaptureStaggered();
  }

  void _detachRouteListener() {
    if (_routeAnim != null && _routeListener != null) {
      _routeAnim!.removeStatusListener(_routeListener!);
    }
    _routeAnim = null;
    _routeListener = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cachedSurfaceColor = null;
    if (GlassShader.isReady) {
      _ensureStarted();
    } else {
      GlassShader.load().then((ready) {
        if (ready && mounted) _ensureStarted();
      });
    }
  }

  @override
  void didUpdateWidget(ControlGlassScene oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isDark != widget.isDark ||
        oldWidget.surfaceColor != widget.surfaceColor) {
      _cachedSurfaceColor = null;
    }
  }

  @override
  void dispose() {
    if (_startStaggerTimer?.isActive == true && _activeStaggerCount > 0) {
      _activeStaggerCount--;
    }
    _startStaggerTimer?.cancel();
    _startStaggerTimer = null;
    _detachRouteListener();
    _captureController.dispose();
    super.dispose();
  }

  Color _resolveSurfaceColor(BuildContext context) {
    if (widget.surfaceColor != null) return widget.surfaceColor!;
    if (_cachedSurfaceColor != null && _cachedSurfaceDark == widget.isDark) {
      return _cachedSurfaceColor!;
    }
    final overlays = <Color>[];
    Color? found;
    var hops = 0;
    context.visitAncestorElements((el) {
      hops++;
      if (hops > 24) return false;
      final w = el.widget;
      Color? candidate;
      if (w is ColoredBox) {
        candidate = w.color;
      } else if (w is DecoratedBox) {
        final dec = w.decoration;
        if (dec is BoxDecoration) {
          candidate = dec.color;
          if (candidate == null &&
              dec.gradient != null &&
              dec.gradient!.colors.isNotEmpty) {
            candidate = Color.lerp(
              dec.gradient!.colors.first,
              dec.gradient!.colors.last,
              0.5,
            );
          }
        }
      } else if (w is Material && w.type != MaterialType.transparency) {
        candidate = w.color;
      }
      if (candidate != null) {
        if (candidate.a > 0.92) {
          found = candidate;
          return false;
        }
        if (candidate.a > 0.01) {
          overlays.add(candidate);
        }
      }
      return true;
    });
    var out = found ??
        (widget.isDark ? const Color(0xFF0B2B26) : const Color(0xFFDAF1DE));
    for (var i = overlays.length - 1; i >= 0; i--) {
      out = Color.alphaBlend(overlays[i], out);
    }
    _cachedSurfaceColor = out;
    _cachedSurfaceDark = widget.isDark;
    return out;
  }

  Object _computeShapeSignature(List<GlassShape> list) {
    var h = list.length;
    for (final s in list) {
      h = Object.hash(
        h,
        s.rect.left,
        s.rect.top,
        s.rect.width,
        s.rect.height,
        s.radius,
        s.rect2?.left,
        s.rect2?.top,
        s.rect2?.width,
        s.rect2?.height,
        s.radius2,
        s.merge,
        s.touch?.dx,
        s.touch?.dy,
        s.touchStrength,
        s.style.ior,
        s.style.thickness,
        s.style.rim,
        s.style.dispersion,
        s.style.frost,
      );
      h = Object.hash(
        h,
        s.style.highlight,
        s.style.bodyShade,
        s.style.lightAngle,
        s.style.magnify,
        s.style.tint.toARGB32(),
        s.style.softness,
        s.shadow?.color.toARGB32(),
        s.shadow?.blur,
        s.shadow?.dy,
        s.shadow?.contact,
      );
    }
    return h;
  }

  @override
  Widget build(BuildContext context) {
    final ambientColor = _resolveSurfaceColor(context);
    final shapeList = widget.shapes();
    final shapeSig = _computeShapeSignature(shapeList);

    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        RepaintBoundary(
          key: _boundaryKey,
          child: GlassPaintObserver(
            controller: _captureController,
            child: widget.trackLayer,
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(
              painter: GlassShapesPainter(
                controller: _captureController,
                shapes: () => shapeList,
                shapeSignature: shapeSig,
                getOrigin: () => Offset.zero,
                isDark: widget.isDark,
                transparentFallback: true,
                allowAmbientFallback: true,
                ambientColor: ambientColor,
                onAmbientReady: () {
                  if (mounted) setState(() {});
                },
                material: GlassMaterialScope.of(context),
              ),
              foregroundPainter: widget.foregroundPainter,
            ),
          ),
        ),
      ],
    );
  }
}

/// Cached ambient studio textures so transparent gutters around swollen control
/// lenses blend cleanly into card/sheet backgrounds.
abstract final class GlassAmbientCache {
  static final Map<int, ui.Image> _images = <int, ui.Image>{};
  static final Map<int, Future<ui.Image>> _pending = <int, Future<ui.Image>>{};

  static ui.Image? getOrLoad({
    required bool isDark,
    VoidCallback? onReady,
  }) {
    final key = isDark ? 1 : 0;
    final hit = _images[key];
    if (hit != null) return hit;
    if (_pending[key] == null) {
      final fut = _build(isDark: isDark);
      _pending[key] = fut;
      fut.then((img) {
        _images[key] = img;
        onReady?.call();
      }, onError: (_) {}).whenComplete(() => _pending.remove(key));
    }
    return null;
  }

  static ui.Image? getOrLoadForColor({
    required Color color,
    VoidCallback? onReady,
  }) {
    final opaque = color.withValues(alpha: 1.0);
    final key = opaque.toARGB32();
    final hit = _images[key];
    if (hit != null) return hit;
    if (_pending[key] == null) {
      final fut = _buildForColor(opaque);
      _pending[key] = fut;
      fut.then((img) {
        _images[key] = img;
        onReady?.call();
      }, onError: (_) {}).whenComplete(() => _pending.remove(key));
    }
    return null;
  }

  static Future<ui.Image> _buildForColor(Color base) async {
    const size = 64.0;
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(base, BlendMode.src);
    final pic = recorder.endRecording();
    final img = await pic.toImage(size.toInt(), size.toInt());
    pic.dispose();
    return img;
  }

  static Future<ui.Image> _build({required bool isDark}) async {
    const size = 64.0;
    final recorder = ui.PictureRecorder();
    const rect = Rect.fromLTWH(0, 0, size, size);
    Canvas(recorder).drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isDark
              ? const <Color>[
                  Color(0xFF141C1E),
                  Color(0xFF050708),
                  Color(0xFF0B1212),
                ]
              : const <Color>[
                  Color(0xFFF6FAF7),
                  Color(0xFFE3ECE6),
                  Color(0xFFFFFFFF),
                ],
        ).createShader(rect),
    );
    final pic = recorder.endRecording();
    final img = await pic.toImage(size.toInt(), size.toInt());
    pic.dispose();
    return img;
  }
}
