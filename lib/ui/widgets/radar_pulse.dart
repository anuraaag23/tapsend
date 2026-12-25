import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import '../../models/peer_device.dart';
import '../../services/notification_service.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/rubber_elastic.dart';
import 'liquid_glass_context_menu.dart';

class RadarPulseAnimation extends StatefulWidget {
  final double size;
  final Widget? centerChild;
  final double centerRadius;
  final bool showDefaultLogo;
  final List<PeerDevice> devices;
  final ValueChanged<PeerDevice>? onDeviceTap;
  final void Function(PeerDevice device, Rect? anchorRect)? onDeviceTapWithRect;
  final bool showSweepBeam;

  const RadarPulseAnimation({
    super.key,
    this.size = 200.0,
    this.centerChild,
    this.centerRadius = 22.0,
    this.showDefaultLogo = true,
    this.devices = const [],
    this.onDeviceTap,
    this.onDeviceTapWithRect,
    this.showSweepBeam = false,
  });

  @override
  State<RadarPulseAnimation> createState() => _RadarPulseAnimationState();
}

class _RadarPulseAnimationState extends State<RadarPulseAnimation>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Timer? _desktopTimer;
  final Stopwatch _desktopClock = Stopwatch();
  final ValueNotifier<double> _progress = ValueNotifier<double>(0.0);
  Duration _lastTick = Duration.zero;
  bool _precacheDone = false;
  bool _reduceMotion = false;
  bool _tickerEnabled = true;
  bool get _isWindows => !kIsWeb && Platform.isWindows;
  bool get _isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
  static const Duration _desktopFrameInterval = Duration(milliseconds: 33);

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    if (_isDesktop) {
      NotificationService().desktopFocusedListenable.addListener(_syncTickerState);
    }
  }

  void _stopDesktopTimer() {
    _desktopTimer?.cancel();
    _desktopTimer = null;
    _desktopClock
      ..stop()
      ..reset();
    _lastTick = Duration.zero;
  }

  void _syncTickerState() {
    if (!mounted) return;
    final desktopFocused =
        !_isDesktop || NotificationService().desktopFocusedListenable.value;
    if (_reduceMotion) {
      if (_ticker.isActive) _ticker.stop();
      _stopDesktopTimer();
      _progress.value = 0.28;
    } else if (!_tickerEnabled || !desktopFocused) {
      if (_ticker.isActive) {
        _ticker.stop();
        _lastTick = Duration.zero;
      }
      _stopDesktopTimer();
    } else if (_isWindows) {
      // Use a 30 FPS Timer on Windows instead of an early-returning Ticker so
      // Flutter does not keep waking 144Hz VSync and redrawing idle frames.
      if (_ticker.isActive) _ticker.stop();
      if (_desktopTimer == null) {
        _lastTick = Duration.zero;
        _desktopClock
          ..reset()
          ..start();
        _desktopTimer = Timer.periodic(_desktopFrameInterval, (_) {
          if (!mounted) {
            _stopDesktopTimer();
            return;
          }
          _advanceProgress(_desktopClock.elapsed);
        });
      }
    } else if (!_ticker.isActive) {
      _lastTick = Duration.zero;
      _ticker.start();
    }
  }

  void _advanceProgress(Duration elapsed) {
    final dt = _lastTick == Duration.zero
        ? (1.0 / 30.0)
        : ((elapsed - _lastTick).inMicroseconds / 1e6).clamp(0.0, 0.08);
    _lastTick = elapsed;
    _progress.value = (_progress.value + dt / 2.4) % 1.0;
  }

  void _onTick(Duration elapsed) {
    _advanceProgress(elapsed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_precacheDone) {
      _precacheDone = true;
      precacheImage(const AssetImage('assets/images/app_logo.png'), context);
    }
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    _syncTickerState();
  }

  @override
  void dispose() {
    if (_isDesktop) {
      NotificationService()
          .desktopFocusedListenable
          .removeListener(_syncTickerState);
    }
    _stopDesktopTimer();
    _ticker.dispose();
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    // Strict Forest-Emerald palette locked onto uploaded swatches
    const radarGreen = LiquidGlassTheme.emeraldSpruce;
    const radarMint = LiquidGlassTheme.sageLeaf;

    const maxPlotNodes = 12;
    final visibleDevices = widget.devices.length > maxPlotNodes
        ? widget.devices.take(maxPlotNodes).toList()
        : widget.devices;
    final overflowCount = widget.devices.length - visibleDevices.length;
    final nodePositions = _computeRadarNodePositions(visibleDevices);

    return RepaintBoundary(
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            RepaintBoundary(
              child: AnimatedBuilder(
                animation: _progress,
                builder: (context, _) {
                  return CustomPaint(
                    size: Size(widget.size, widget.size),
                    isComplex: true,
                    willChange: true,
                    painter: _RadarWavesPainter(
                      progress: _progress.value,
                      primaryColor: radarGreen,
                      secondaryColor: radarMint,
                      isDark: isDark,
                      showSweepBeam: widget.showSweepBeam || widget.devices.isNotEmpty,
                    ),
                  );
                },
              ),
            ),
            if (widget.centerChild != null || widget.showDefaultLogo)
              RepaintBoundary(
                child: Container(
              width: widget.centerRadius * 2,
              height: widget.centerRadius * 2,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: widget.centerChild == null
                    ? const RadialGradient(
                        center: Alignment(-0.25, -0.30),
                        radius: 0.95,
                        colors: [
                          LiquidGlassTheme.emeraldSpruce,
                          LiquidGlassTheme.darkPine,
                          LiquidGlassTheme.midnightForest,
                        ],
                      )
                    : LiquidGlassTheme.primaryGradient(),
                border: Border.all(
                  color: LiquidGlassTheme.mintMist.withValues(alpha: isDark ? 0.35 : 0.75),
                  width: 1.6,
                ),
                boxShadow: [
                  BoxShadow(
                    color: radarGreen.withValues(alpha: 0.40),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Center(
                child: widget.centerChild ??
                    ClipOval(
                      child: Padding(
                        padding: const EdgeInsets.all(5.5),
                        child: Image.asset(
                          'assets/images/app_logo.png',
                          fit: BoxFit.contain,
                          filterQuality: FilterQuality.medium,
                          gaplessPlayback: true,
                        ),
                      ),
                    ),
              ),
            ),
          ),
          for (int i = 0; i < visibleDevices.length; i++)
            Positioned(
              left: nodePositions[i].dx - 39.0,
              top: nodePositions[i].dy - 18.0,
              width: 78.0,
              child: Builder(
                builder: (nodeCtx) => _RadarPopupNode(
                  key: ValueKey('radar_node_${visibleDevices[i].id}'),
                  device: visibleDevices[i],
                  index: i,
                  isDark: isDark,
                  onTap: (widget.onDeviceTapWithRect != null || widget.onDeviceTap != null)
                      ? () {
                          HapticFeedback.selectionClick();
                          final dev = visibleDevices[i];
                          if (widget.onDeviceTapWithRect != null) {
                            widget.onDeviceTapWithRect!(dev, anchorRectOf(nodeCtx));
                          } else {
                            widget.onDeviceTap!(dev);
                          }
                        }
                      : null,
                ),
              ),
            ),
          if (overflowCount > 0)
            Positioned(
              right: 4,
              bottom: 2,
              child: Builder(
                builder: (moreCtx) => GestureDetector(
                  onTap: (widget.onDeviceTapWithRect != null || widget.onDeviceTap != null)
                      ? () {
                          final dev = widget.devices[maxPlotNodes];
                          if (widget.onDeviceTapWithRect != null) {
                            widget.onDeviceTapWithRect!(dev, anchorRectOf(moreCtx));
                          } else {
                            widget.onDeviceTap!(dev);
                          }
                        }
                      : null,
                  child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: (isDark ? LiquidGlassTheme.midnightForest : LiquidGlassTheme.mintMist)
                        .withValues(alpha: 0.90),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: radarGreen.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    '+$overflowCount more',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      color: isDark ? LiquidGlassTheme.mintMist : LiquidGlassTheme.obsidianPine,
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
  }

  List<Offset> _computeRadarNodePositions(List<PeerDevice> devices) {
    if (devices.isEmpty) return const [];
    final half = widget.size / 2;
    final center = Offset(half, half);
    final outerR = (half - 40.0).clamp(widget.centerRadius + 38.0, half);
    final minInnerR = widget.centerRadius + 38.0;
    final useTwoRings = devices.length > 4 && (outerR - minInnerR) >= 40.0;
    final innerR = useTwoRings
        ? minInnerR.clamp(0.0, math.max(minInnerR, outerR - 40.0))
        : outerR;

    final innerCap = useTwoRings
        ? math.min(4, (devices.length / 2.6).ceil())
        : 0;
    final outerCount = devices.length - innerCap;

    final positions = <Offset>[];
    for (int i = 0; i < devices.length; i++) {
      final isInner = useTwoRings && i < innerCap;
      final ringIdx = isInner ? i : i - innerCap;
      final ringTotal = isInner ? innerCap : outerCount;
      final ringRadius = isInner ? innerR : outerR;
      final ringOffset = isInner ? -math.pi * 0.35 : -math.pi * 0.35 + (math.pi / math.max(1, ringTotal));
      final angle = ringOffset + (2 * math.pi * ringIdx / math.max(1, ringTotal));
      final rawX = center.dx + ringRadius * math.cos(angle);
      final rawY = center.dy + ringRadius * math.sin(angle);
      positions.add(
        Offset(
          rawX.clamp(40.0, widget.size - 40.0),
          rawY.clamp(32.0, widget.size - 32.0),
        ),
      );
    }
    return positions;
  }
}

class _RadarPopupNode extends StatefulWidget {
  const _RadarPopupNode({
    super.key,
    required this.device,
    required this.index,
    required this.isDark,
    this.onTap,
  });

  final PeerDevice device;
  final int index;
  final bool isDark;
  final VoidCallback? onTap;

  @override
  State<_RadarPopupNode> createState() => _RadarPopupNodeState();
}

class _RadarPopupNodeState extends State<_RadarPopupNode>
    with SingleTickerProviderStateMixin {
  late final AnimationController _popCtrl;
  Timer? _staggerTimer;
  bool _hasStarted = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _popCtrl = AnimationController.unbounded(
      vsync: this,
      value: 0.0,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_hasStarted || _disposed) return;
    if (!TickerMode.valuesOf(context).enabled) return;
    _hasStarted = true;
    final staggerMs = (widget.index * 55).clamp(0, 320);
    void fire() {
      if (!mounted || _disposed) return;
      _popCtrl.animateWith(
        SpringSimulation(
          const SpringDescription(mass: 1.0, stiffness: 360.0, damping: 16.5),
          _popCtrl.value,
          1.0,
          1.8,
        ),
      );
    }

    if (staggerMs == 0) {
      fire();
    } else {
      _staggerTimer = Timer(Duration(milliseconds: staggerMs), fire);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _staggerTimer?.cancel();
    _popCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final device = widget.device;
    final hasApp = device.hasApp;
    final nodeColor = hasApp
        ? (device.isWifiOnline
            ? LiquidGlassTheme.systemGreen
            : (device.isBleOnline
                ? LiquidGlassTheme.systemCyan
                : LiquidGlassTheme.systemOrange))
        : (widget.isDark
            ? LiquidGlassTheme.graphiteSurface
            : const Color(0xFFE7EFEA));

    final pillBg = widget.isDark
        ? LiquidGlassTheme.elevatedObsidian.withValues(alpha: 0.94)
        : const Color(0xFFFFFFFF).withValues(alpha: 0.96);
    final pillText = widget.isDark
        ? LiquidGlassTheme.inkPrimaryDark
        : LiquidGlassTheme.inkPrimaryLight;

    return AnimatedBuilder(
      animation: _popCtrl,
      builder: (context, child) {
        final s = _popCtrl.value.clamp(0.0, 1.32);
        return IgnorePointer(
          ignoring: s <= 0.05,
          child: Transform.scale(
            scale: s,
            child: child,
          ),
        );
      },
      child: RubberElasticTap(
        pressedScale: 0.86,
        rubberSquashRatio: 0.45,
        borderRadius: BorderRadius.circular(18),
        semanticLabel: device.name,
        onTap: widget.onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                Container(
                  width: 36,
                  height: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: nodeColor,
                    border: Border.all(
                      color: hasApp
                          ? const Color(0xFFFFFFFF).withValues(alpha: widget.isDark ? 0.80 : 0.95)
                          : (widget.isDark
                              ? LiquidGlassTheme.sageLeaf.withValues(alpha: 0.55)
                              : LiquidGlassTheme.emeraldSpruce.withValues(alpha: 0.45)),
                      width: 1.6,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: hasApp
                            ? nodeColor.withValues(alpha: 0.45)
                            : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.25),
                        blurRadius: hasApp ? 12 : 7,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Icon(
                    device.platformIcon,
                    size: 17,
                    color: hasApp
                        ? const Color(0xFFFFFFFF)
                        : (widget.isDark ? LiquidGlassTheme.sageLeaf : LiquidGlassTheme.emeraldSpruce),
                  ),
                ),
                Positioned(
                  right: -1,
                  bottom: -1,
                  child: Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: hasApp ? nodeColor : LiquidGlassTheme.systemBlue,
                      border: Border.all(
                        color: widget.isDark
                            ? LiquidGlassTheme.obsidianBlack
                            : const Color(0xFFFFFFFF),
                        width: 1.5,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 3),
            Container(
              constraints: const BoxConstraints(maxWidth: 74),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: pillBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: nodeColor.withValues(alpha: hasApp ? 0.50 : 0.30),
                  width: 0.8,
                ),
              ),
              child: Text(
                device.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                  height: 1.1,
                  color: pillText,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RadarWavesPainter extends CustomPainter {
  final double progress;
  final Color primaryColor;
  final Color secondaryColor;
  final bool isDark;
  final bool showSweepBeam;

  // Cached per-parameter Shader & Paint instances so 120/144Hz ticks allocate zero GPU shaders.
  static double _cachedRadius = -1;
  static Color? _cachedPrimary;
  static Color? _cachedSecondary;
  static bool? _cachedIsDark;
  static Shader? _cachedSweepShader;
  static final Paint _sweepPaint = Paint();
  static final Paint _leadPaint = Paint()..strokeWidth = 1.6;
  static final Paint _strokePaint = Paint()..style = PaintingStyle.stroke;
  static final Paint _fillPaint = Paint()..style = PaintingStyle.fill;

  _RadarWavesPainter({
    required this.progress,
    required this.primaryColor,
    required this.secondaryColor,
    required this.isDark,
    this.showSweepBeam = false,
  });

  Shader _resolveSweepShader(double radius) {
    if (_cachedSweepShader == null ||
        _cachedRadius != radius ||
        _cachedPrimary != primaryColor ||
        _cachedSecondary != secondaryColor ||
        _cachedIsDark != isDark) {
      _cachedRadius = radius;
      _cachedPrimary = primaryColor;
      _cachedSecondary = secondaryColor;
      _cachedIsDark = isDark;
      _cachedSweepShader = SweepGradient(
        startAngle: 0.0,
        endAngle: math.pi * 0.38,
        colors: [
          primaryColor.withValues(alpha: 0.0),
          secondaryColor.withValues(alpha: isDark ? 0.14 : 0.10),
          primaryColor.withValues(alpha: isDark ? 0.30 : 0.20),
        ],
      ).createShader(Rect.fromCircle(center: Offset.zero, radius: radius));
    }
    return _cachedSweepShader!;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxRadius = size.width / 2;

    if (showSweepBeam) {
      final beamRadius = maxRadius * 0.94;
      final sweepAngle = progress * 2 * math.pi;
      _sweepPaint.shader = _resolveSweepShader(beamRadius);
      canvas.save();
      canvas.translate(center.dx, center.dy);
      canvas.rotate(sweepAngle);
      canvas.drawCircle(Offset.zero, beamRadius, _sweepPaint);
      const leadAngle = math.pi * 0.38;
      _leadPaint.color = primaryColor.withValues(alpha: isDark ? 0.50 : 0.38);
      canvas.drawLine(
        Offset.zero,
        Offset(beamRadius * math.cos(leadAngle), beamRadius * math.sin(leadAngle)),
        _leadPaint,
      );
      canvas.restore();
    }

    const waveCount = 3;
    for (int i = 0; i < waveCount; i++) {
      final waveProgress = (progress + (i / waveCount)) % 1.0;
      final radius = maxRadius * 0.25 + (maxRadius * 0.72 * waveProgress);
      final opacity = (1.0 - waveProgress).clamp(0.0, 1.0);
      final color = i % 2 == 0 ? primaryColor : secondaryColor;

      _strokePaint
        ..color = color.withValues(alpha: opacity * 0.30)
        ..strokeWidth = 2.0 * (1.0 - waveProgress * 0.45);
      canvas.drawCircle(center, radius, _strokePaint);

      _fillPaint.color = color.withValues(alpha: opacity * 0.07);
      canvas.drawCircle(center, radius, _fillPaint);
    }
  }

  @override
  bool shouldRepaint(_RadarWavesPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.primaryColor != primaryColor ||
      oldDelegate.secondaryColor != secondaryColor ||
      oldDelegate.isDark != isDark ||
      oldDelegate.showSweepBeam != showSweepBeam;
}
