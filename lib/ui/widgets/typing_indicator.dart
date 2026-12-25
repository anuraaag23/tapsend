import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';

/// Optical iOS 27.3 Liquid Glass animated typing indicator pill.
class TypingIndicatorBubble extends StatefulWidget {
  final String peerName;
  const TypingIndicatorBubble({super.key, required this.peerName});

  @override
  State<TypingIndicatorBubble> createState() => _TypingIndicatorBubbleState();
}

class _TypingIndicatorBubbleState extends State<TypingIndicatorBubble>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disable = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (disable) {
      if (_controller.isAnimating) _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = LiquidGlassTheme.accentInk(context);
    final muted = LiquidGlassTheme.inkMuted(context);

    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 5.0),
        child: LiquidGlassSurface(
          borderRadius: 18.0,
          glassStrength: 0.62,
          liveBlur: false,
          padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 10.0),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, _) {
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: List.generate(3, (index) {
                        final phase = (_controller.value * 2 * math.pi) - (index * 0.85);
                        final dy = math.sin(phase) * 3.0;
                        final scale = 0.85 + 0.25 * math.max(0.0, math.sin(phase));
                        return Transform.translate(
                          offset: Offset(0, dy < 0 ? dy : 0),
                          child: Transform.scale(
                            scale: scale,
                            child: Container(
                              margin: EdgeInsets.only(right: index < 2 ? 4.5 : 0),
                              width: 7.0,
                              height: 7.0,
                              decoration: BoxDecoration(
                                color: accent.withValues(alpha: 0.90),
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                        );
                      }),
                    );
                  },
                ),
              ),
              const SizedBox(width: 8.0),
              Flexible(
                child: Text(
                  '${widget.peerName} is typing...',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.0,
                    fontWeight: FontWeight.w600,
                    color: muted,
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

/// Compact inline typing pill shown inside the ChatScreen header bar.
class HeaderTypingIndicator extends StatefulWidget {
  const HeaderTypingIndicator({super.key});

  @override
  State<HeaderTypingIndicator> createState() => _HeaderTypingIndicatorState();
}

class _HeaderTypingIndicatorState extends State<HeaderTypingIndicator>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disable = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (disable) {
      if (_controller.isAnimating) {
        _controller.stop();
        _controller.value = 1.0;
      }
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = LiquidGlassTheme.accentInk(context);
    return FadeTransition(
      opacity: Tween<double>(begin: 0.45, end: 1.0).animate(_controller),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.edit_rounded, size: 11.5, color: color),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              'typing...',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
