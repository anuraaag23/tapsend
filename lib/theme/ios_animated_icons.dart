import 'dart:math' as math;
import 'package:flutter/cupertino.dart';

enum IOSSymbolKind {
  chats,
  radar,
  bluetooth,
  settings,
  phone,
  video,
  send,
  transfer,
  plusToClose,
  themeMode,
  lockShield,
}

/// Real iOS 27.3 SF-Symbol-inspired animated vector & layer icons:
/// - Variable-color signal wave propagation (`radar`, `bluetooth`)
/// - Mechanical spring detent rotation (`settings`, `plusToClose`, `themeMode`)
/// - Bounce & lift impulse (`chats`, `phone`, `video`, `send`, `transfer`, `lockShield`)
class IOSAnimatedIcon extends StatefulWidget {
  const IOSAnimatedIcon({
    super.key,
    required this.kind,
    this.size = 22.0,
    required this.color,
    this.active = false,
    this.animatePulse = true,
    this.trigger = 0,
    this.isDark = false,
  });

  final IOSSymbolKind kind;
  final double size;
  final Color color;
  final bool active;
  final bool animatePulse;
  final int trigger;
  final bool isDark;

  @override
  State<IOSAnimatedIcon> createState() => _IOSAnimatedIconState();
}

class _IOSAnimatedIconState extends State<IOSAnimatedIcon>
    with TickerProviderStateMixin {
  late final AnimationController _pulseCtrl;
  late final AnimationController _impulseCtrl;

  @override
  void initState() {
    super.initState();
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1900),
    );
    _impulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
    );
    _syncContinuous();
  }

  bool _reduceMotion = false;

  void _syncContinuous() {
    if (_reduceMotion) {
      if (_pulseCtrl.isAnimating) _pulseCtrl.stop();
      return;
    }
    final shouldRepeat = widget.active &&
        widget.animatePulse &&
        (widget.kind == IOSSymbolKind.radar ||
            widget.kind == IOSSymbolKind.bluetooth ||
            widget.kind == IOSSymbolKind.transfer);
    if (shouldRepeat) {
      if (!_pulseCtrl.isAnimating) _pulseCtrl.repeat();
    } else {
      if (_pulseCtrl.isAnimating) _pulseCtrl.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disable = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (disable != _reduceMotion) {
      _reduceMotion = disable;
      _syncContinuous();
    }
  }

  @override
  void didUpdateWidget(IOSAnimatedIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active ||
        oldWidget.animatePulse != widget.animatePulse ||
        oldWidget.kind != widget.kind ||
        (widget.kind == IOSSymbolKind.themeMode &&
            oldWidget.isDark != widget.isDark)) {
      _syncContinuous();
      if ((widget.active && !oldWidget.active) ||
          (widget.kind == IOSSymbolKind.themeMode &&
              oldWidget.isDark != widget.isDark)) {
        _impulseCtrl.forward(from: 0.0);
      }
    }
    if (widget.trigger != oldWidget.trigger) {
      _impulseCtrl.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _pulseCtrl.dispose();
    _impulseCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([_pulseCtrl, _impulseCtrl]),
      builder: (context, _) {
        final t = _impulseCtrl.value;
        final bounce = 1.0 + math.sin(t * math.pi) * 0.18;

        switch (widget.kind) {
          case IOSSymbolKind.radar:
            return RepaintBoundary(
              child: SizedBox(
                width: widget.size,
                height: widget.size,
                child: CustomPaint(
                  painter: _RadarSymbolPainter(
                    progress: widget.active
                        ? (widget.animatePulse ? _pulseCtrl.value : 0.50)
                        : 0.72,
                    color: widget.color,
                    active: widget.active,
                  ),
                ),
              ),
            );

          case IOSSymbolKind.bluetooth:
            return RepaintBoundary(
              child: SizedBox(
                width: widget.size,
                height: widget.size,
                child: CustomPaint(
                  painter: _BluetoothMeshPainter(
                    progress: widget.active
                        ? (widget.animatePulse ? _pulseCtrl.value : 0.50)
                        : 0.0,
                    color: widget.color,
                    active: widget.active,
                  ),
                ),
              ),
            );

          case IOSSymbolKind.settings:
            final turns = (widget.active ? 0.125 : 0.0) +
                Curves.easeOutBack.transform(t) * 0.25;
            return Transform.scale(
              scale: bounce,
              child: Transform.rotate(
                angle: turns * math.pi * 2.0,
                child: Icon(
                  widget.active
                      ? CupertinoIcons.gear_solid
                      : CupertinoIcons.gear_alt_fill,
                  size: widget.size,
                  color: widget.color,
                ),
              ),
            );

          case IOSSymbolKind.chats:
            return Transform.scale(
              scale: bounce,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Icon(
                    widget.active
                        ? CupertinoIcons.chat_bubble_2_fill
                        : CupertinoIcons.chat_bubble_2,
                    size: widget.size,
                    color: widget.color,
                  ),
                ],
              ),
            );

          case IOSSymbolKind.phone:
            final wobble = math.sin(t * math.pi * 4.0) * 0.14 * (1.0 - t);
            return Transform.rotate(
              angle: wobble,
              child: Transform.scale(
                scale: bounce,
                child: Icon(
                  CupertinoIcons.phone_fill,
                  size: widget.size,
                  color: widget.color,
                ),
              ),
            );

          case IOSSymbolKind.video:
            return Transform.scale(
              scale: bounce,
              child: Icon(
                widget.active
                    ? CupertinoIcons.videocam_fill
                    : CupertinoIcons.videocam,
                size: widget.size,
                color: widget.color,
              ),
            );

          case IOSSymbolKind.send:
            final lift = -math.sin(t * math.pi) * 2.5;
            return Transform.translate(
              offset: Offset(0.0, lift),
              child: Transform.scale(
                scale: bounce,
                child: Icon(
                  CupertinoIcons.arrow_up,
                  size: widget.size,
                  color: widget.color,
                ),
              ),
            );

          case IOSSymbolKind.transfer:
            final shift = widget.active
                ? math.sin(_pulseCtrl.value * math.pi * 2.0) * 1.8
                : 0.0;
            return Transform.translate(
              offset: Offset(0, -shift),
              child: Icon(
                CupertinoIcons.arrow_up_arrow_down_circle_fill,
                size: widget.size,
                color: widget.color,
              ),
            );

          case IOSSymbolKind.plusToClose:
            return TweenAnimationBuilder<double>(
              tween: Tween<double>(end: widget.active ? 1.0 : 0.0),
              duration: _reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 220),
              curve: Curves.easeOutBack,
              builder: (context, rotT, child) {
                return Transform.rotate(
                  angle: rotT * math.pi * 0.25 +
                      (_reduceMotion ? 0.0 : math.sin(t * math.pi) * 0.12),
                  child: Transform.scale(
                    scale: _reduceMotion ? 1.0 : bounce,
                    child: child,
                  ),
                );
              },
              child: Icon(
                CupertinoIcons.plus,
                size: widget.size,
                color: widget.color,
              ),
            );

          case IOSSymbolKind.themeMode:
            // Settle strictly upright (0.0 rad) at rest and after every touch/toggle
            final swing = (t <= 0.0 || t >= 1.0)
                ? 0.0
                : math.sin(t * math.pi * 2.0) * (1.0 - t) * 0.28;
            return Transform.rotate(
              angle: swing,
              child: Transform.scale(
                scale: bounce,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  child: Icon(
                    widget.isDark
                        ? CupertinoIcons.moon_stars_fill
                        : CupertinoIcons.sun_max_fill,
                    key: ValueKey<bool>(widget.isDark),
                    size: widget.size,
                    color: widget.color,
                  ),
                ),
              ),
            );

          case IOSSymbolKind.lockShield:
            return Transform.scale(
              scale: bounce,
              child: Icon(
                widget.active
                    ? CupertinoIcons.lock_shield_fill
                    : CupertinoIcons.lock_shield,
                size: widget.size,
                color: widget.color,
              ),
            );
        }
      },
    );
  }
}

class _RadarSymbolPainter extends CustomPainter {
  const _RadarSymbolPainter({
    required this.progress,
    required this.color,
    required this.active,
  });

  final double progress;
  final Color color;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height * 0.72);
    final baseR = size.width * 0.11;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    canvas.drawCircle(c, baseR, paint);

    final wavePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = (size.width * 0.115).clamp(1.8, 2.8);

    for (var i = 0; i < 3; i++) {
      final phase = ((progress - i * 0.24) % 1.0 + 1.0) % 1.0;
      final strength = active
          ? (0.32 + 0.68 * math.sin(phase * math.pi).clamp(0.0, 1.0))
          : (0.72 + 0.14 * (2 - i));
      wavePaint.color = color.withValues(alpha: strength.clamp(0.25, 1.0));
      final radius = size.width * (0.24 + i * 0.155);
      final rect = Rect.fromCircle(center: c, radius: radius);
      canvas.drawArc(rect, -math.pi * 0.76, math.pi * 0.52, false, wavePaint);
    }
  }

  @override
  bool shouldRepaint(_RadarSymbolPainter old) =>
      old.progress != progress || old.color != color || old.active != active;
}

class _BluetoothMeshPainter extends CustomPainter {
  const _BluetoothMeshPainter({
    required this.progress,
    required this.color,
    required this.active,
  });

  final double progress;
  final Color color;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cx = active ? w * 0.42 : w * 0.50;
    final cy = h * 0.5;

    final rune = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.095).clamp(1.5, 2.4)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final top = Offset(cx, h * 0.14);
    final bot = Offset(cx, h * 0.86);
    final r1 = Offset(cx + w * 0.22, h * 0.32);
    final r2 = Offset(cx + w * 0.22, h * 0.68);
    final l1 = Offset(cx - w * 0.18, h * 0.35);
    final l2 = Offset(cx - w * 0.18, h * 0.65);

    final path = Path()
      ..moveTo(l1.dx, l1.dy)
      ..lineTo(r2.dx, r2.dy)
      ..lineTo(bot.dx, bot.dy)
      ..lineTo(top.dx, top.dy)
      ..lineTo(r1.dx, r1.dy)
      ..lineTo(l2.dx, l2.dy);

    canvas.drawPath(path, rune);

    if (active) {
      final pulse = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = (w * 0.08).clamp(1.2, 2.0);
      for (var i = 0; i < 2; i++) {
        final wave = math.sin(((progress + i * 0.35) % 1.0) * math.pi).clamp(0.0, 1.0);
        pulse.color = color.withValues(alpha: 0.25 + 0.70 * wave);
        final rect = Rect.fromCircle(
          center: Offset(cx + w * 0.06, cy),
          radius: w * (0.28 + i * 0.13),
        );
        canvas.drawArc(rect, -0.58, 1.16, false, pulse);
      }
    }
  }

  @override
  bool shouldRepaint(_BluetoothMeshPainter old) =>
      old.progress != progress || old.color != color || old.active != active;
}
