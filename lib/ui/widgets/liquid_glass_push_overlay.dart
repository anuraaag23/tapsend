import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../theme/ios_animated_icons.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/rubber_elastic.dart';
import '../../theme/responsive_layout.dart';

enum PushNoticeKind {
  message,
  fileRequest,
  fileReceived,
  info,
}

class InAppPushNotice {
  InAppPushNotice({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
    this.peerId,
    this.subtitle,
    this.transportLabel,
    this.accentColor,
    this.primaryActionLabel,
    this.secondaryActionLabel,
    this.onTap,
    this.onPrimaryAction,
    this.onSecondaryAction,
    this.duration = const Duration(seconds: 5),
  }) : createdAt = DateTime.now();

  final String id;
  final PushNoticeKind kind;
  final String title;
  final String body;
  final String? peerId;
  final String? subtitle;
  final String? transportLabel;
  final Color? accentColor;
  final String? primaryActionLabel;
  final String? secondaryActionLabel;
  final VoidCallback? onTap;
  final VoidCallback? onPrimaryAction;
  final VoidCallback? onSecondaryAction;
  final Duration duration;
  final DateTime createdAt;
}

class LiquidGlassPushController extends ChangeNotifier {
  LiquidGlassPushController._();
  static final LiquidGlassPushController instance = LiquidGlassPushController._();

  static const int _maxQueued = 4;
  final List<InAppPushNotice> _queue = <InAppPushNotice>[];
  InAppPushNotice? _current;
  InAppPushNotice? get current => _current;
  Timer? _autoDismissTimer;

  void _armDismissTimer(InAppPushNotice notice) {
    _autoDismissTimer?.cancel();
    _autoDismissTimer = Timer(notice.duration, () {
      if (_current?.id == notice.id) {
        dismiss(notice.id);
      }
    });
  }

  void show(InAppPushNotice notice) {
    _queue.removeWhere((n) => n.id == notice.id);
    if (_current != null && _current!.id != notice.id) {
      if (_queue.length >= _maxQueued) {
        _queue.removeAt(0);
      }
      _queue.add(_current!);
    }
    _current = notice;
    _armDismissTimer(notice);
    notifyListeners();
  }

  void dismiss([String? noticeId]) {
    if (noticeId != null && _current?.id != noticeId) {
      _queue.removeWhere((n) => n.id == noticeId);
      return;
    }
    _autoDismissTimer?.cancel();
    _autoDismissTimer = null;
    if (_queue.isNotEmpty) {
      final next = _queue.removeAt(0);
      _current = next;
      _armDismissTimer(next);
      notifyListeners();
      return;
    }
    if (_current != null) {
      _current = null;
      notifyListeners();
    }
  }

  void dismissForPeer(String peerId) {
    final normalized = peerId.trim().toLowerCase();
    if (normalized.isEmpty) return;
    _queue.removeWhere(
      (n) => (n.peerId ?? '').trim().toLowerCase() == normalized,
    );
    if ((_current?.peerId ?? '').trim().toLowerCase() == normalized) {
      dismiss(_current!.id);
    }
  }

  void clearAll() {
    _queue.clear();
    _autoDismissTimer?.cancel();
    _autoDismissTimer = null;
    if (_current != null) {
      _current = null;
      notifyListeners();
    }
  }
}

/// Floating iOS 27.3 Liquid Glass Push Notification banner with spacious typography,
/// transport badges (`Wi-Fi` / `Bluetooth`), interactive action pills, and swipe dismissal.
class LiquidGlassPushOverlay extends StatefulWidget {
  const LiquidGlassPushOverlay({super.key});

  @override
  State<LiquidGlassPushOverlay> createState() => _LiquidGlassPushOverlayState();
}

class _LiquidGlassPushOverlayState extends State<LiquidGlassPushOverlay> {
  final ValueNotifier<double> _dragOffsetY = ValueNotifier<double>(0.0);
  bool _isDraggingY = false;
  String? _lastNoticeId;

  @override
  void dispose() {
    _dragOffsetY.dispose();
    super.dispose();
  }

  IOSSymbolKind _symbolForKind(PushNoticeKind kind) {
    switch (kind) {
      case PushNoticeKind.message:
        return IOSSymbolKind.chats;
      case PushNoticeKind.fileRequest:
      case PushNoticeKind.fileReceived:
        return IOSSymbolKind.transfer;
      case PushNoticeKind.info:
        return IOSSymbolKind.radar;
    }
  }

  Color _accentForNotice(InAppPushNotice notice) {
    if (notice.accentColor != null) return notice.accentColor!;
    switch (notice.kind) {
      case PushNoticeKind.message:
        return LiquidGlassTheme.primary;
      case PushNoticeKind.fileRequest:
        return LiquidGlassTheme.systemOrange;
      case PushNoticeKind.fileReceived:
        return LiquidGlassTheme.systemGreen;
      case PushNoticeKind.info:
        return LiquidGlassTheme.systemCyan;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: LiquidGlassPushController.instance,
      builder: (context, _) {
        final notice = LiquidGlassPushController.instance.current;
        if (notice == null) {
          if (_dragOffsetY.value != 0.0) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _dragOffsetY.value = 0.0;
            });
          }
          _isDraggingY = false;
          _lastNoticeId = null;
          return const SizedBox.shrink();
        }
        if (_lastNoticeId != notice.id) {
          _lastNoticeId = notice.id;
          _isDraggingY = false;
          if (_dragOffsetY.value != 0.0) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _dragOffsetY.value = 0.0;
            });
          }
        }

        final dark = LiquidGlassTheme.isDark(context);
        final ink = LiquidGlassTheme.ink(context);
        final inkSub = LiquidGlassTheme.inkSecondary(context);
        final screenWidth = MediaQuery.sizeOf(context).width;
        final safeTop = MediaQuery.paddingOf(context).top;
        final maxBannerWidth = ResponsiveLayout.isWide(context) ? 490.0 : math.max(260.0, screenWidth - 20.0);
        final accent = _accentForNotice(notice);
        final accentInk = dark
            ? accent
            : Color.lerp(accent, LiquidGlassTheme.obsidianPine, 0.34)!;

        return Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: EdgeInsets.only(top: safeTop + 10.0, left: 10.0, right: 10.0),
            child: Material(
              type: MaterialType.transparency,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxBannerWidth),
              child: AnimatedBuilder(
                animation: _dragOffsetY,
                builder: (_, dyChild) => TweenAnimationBuilder<double>(
                  tween: Tween<double>(end: _dragOffsetY.value),
                  duration: _isDraggingY ? Duration.zero : const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  builder: (_, dy, child) => Transform.translate(
                    offset: Offset(0, dy),
                    child: child,
                  ),
                  child: dyChild,
                ),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragStart: (_) => setState(() => _isDraggingY = true),
                  onVerticalDragUpdate: (details) {
                    _dragOffsetY.value = math.min(18.0, _dragOffsetY.value + details.delta.dy);
                  },
                  onVerticalDragCancel: () {
                    _dragOffsetY.value = 0.0;
                    setState(() => _isDraggingY = false);
                  },
                  onVerticalDragEnd: (details) {
                    final offset = _dragOffsetY.value;
                    _isDraggingY = false;
                    if (offset < -28 || (details.primaryVelocity ?? 0) < -300) {
                      _dragOffsetY.value = 0.0;
                      LiquidGlassPushController.instance.dismiss(notice.id);
                    } else {
                      _dragOffsetY.value = 0.0;
                      setState(() {});
                    }
                  },
                  onTap: () {
                    HapticFeedback.selectionClick();
                    final tap = notice.onTap;
                    LiquidGlassPushController.instance.dismiss(notice.id);
                    tap?.call();
                  },
                  child: TweenAnimationBuilder<double>(
                    key: ValueKey(notice.id),
                    tween: Tween(begin: 0.0, end: 1.0),
                    duration: const Duration(milliseconds: 280),
                    curve: Curves.easeOutCubic,
                    builder: (context, anim, child) {
                      final clamped = anim.clamp(0.0, 1.0);
                      return Transform.translate(
                        offset: Offset(0, (1.0 - clamped) * -28),
                        child: clamped >= 0.999
                            ? child
                            : Transform.scale(
                                scale: 0.96 + 0.04 * clamped,
                                alignment: Alignment.topCenter,
                                child: child,
                              ),
                      );
                    },
                    child: LiquidGlassSurface(
                      borderRadius: 26.0,
                      glassStrength: 0.78,
                      liveBlur: false,
                      fillOpacity: dark ? 0.94 : 0.96,
                      interactive: 0.25,
                      accentWetColor: accent,
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: 42,
                                height: 42,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(14),
                                  gradient: LinearGradient(
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                    colors: [
                                      accent.withValues(alpha: dark ? 0.9 : 0.85),
                                      accent.withValues(alpha: dark ? 0.55 : 0.65),
                                    ],
                                  ),
                                ),
                                child: Center(
                                  child: IOSAnimatedIcon(
                                    kind: _symbolForKind(notice.kind),
                                    size: 21,
                                    color: LiquidGlassTheme.mintMist,
                                    active: true,
                                    isDark: true,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            notice.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 14.5,
                                              fontWeight: FontWeight.w800,
                                              color: ink,
                                              letterSpacing: -0.2,
                                            ),
                                          ),
                                        ),
                                        if (notice.transportLabel != null) ...[
                                          const SizedBox(width: 6),
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: accent.withValues(alpha: dark ? 0.24 : 0.14),
                                              borderRadius: BorderRadius.circular(8),
                                              border: Border.all(
                                                color: accent.withValues(alpha: dark ? 0.45 : 0.35),
                                              ),
                                            ),
                                            child: Text(
                                              notice.transportLabel!,
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.w800,
                                                color: accentInk,
                                              ),
                                            ),
                                          ),
                                        ],
                                        const SizedBox(width: 6),
                                        Text(
                                          'now',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: LiquidGlassTheme.inkMuted(context),
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (notice.subtitle != null && notice.subtitle!.isNotEmpty) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        notice.subtitle!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: accentInk,
                                        ),
                                      ),
                                    ],
                                    const SizedBox(height: 4),
                                    Text(
                                      notice.body,
                                      maxLines: 3,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        height: 1.32,
                                        fontWeight: FontWeight.w500,
                                        color: inkSub,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 4),
                              RubberElasticTap(
                                pressedScale: 0.86,
                                stretchLimit: 10.0,
                                stretchIntensity: 0.28,
                                borderRadius: BorderRadius.circular(14),
                                semanticLabel: 'Dismiss notification',
                                onTap: () => LiquidGlassPushController.instance.dismiss(notice.id),
                                child: SizedBox(
                                  width: 36,
                                  height: 36,
                                  child: Center(
                                    child: Icon(
                                      CupertinoIcons.xmark_circle_fill,
                                      size: 18,
                                      color: LiquidGlassTheme.inkMuted(context),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (notice.primaryActionLabel != null || notice.secondaryActionLabel != null) ...[
                            const SizedBox(height: 10),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                if (notice.secondaryActionLabel != null)
                                  Flexible(
                                    child: LiquidGlassTapButton(
                                      onTap: () {
                                        final fn = notice.onSecondaryAction;
                                        LiquidGlassPushController.instance.dismiss(notice.id);
                                        fn?.call();
                                      },
                                      height: 36,
                                      borderRadius: 18,
                                      padding: const EdgeInsets.symmetric(horizontal: 14),
                                      child: Text(
                                        notice.secondaryActionLabel!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                          color: ink,
                                        ),
                                      ),
                                    ),
                                  ),
                                if (notice.secondaryActionLabel != null && notice.primaryActionLabel != null)
                                  const SizedBox(width: 8),
                                if (notice.primaryActionLabel != null)
                                  Flexible(
                                    child: LiquidGlassTapButton(
                                      onTap: () {
                                        final fn = notice.onPrimaryAction;
                                        LiquidGlassPushController.instance.dismiss(notice.id);
                                        fn?.call();
                                      },
                                      height: 36,
                                      borderRadius: 18,
                                      padding: const EdgeInsets.symmetric(horizontal: 16),
                                      tintColor: (dark
                                              ? accent
                                              : Color.lerp(accent, LiquidGlassTheme.obsidianPine, 0.28)!)
                                          .withValues(alpha: dark ? 0.88 : 0.96),
                                      accentWetColor: accent,
                                      child: Text(
                                        notice.primaryActionLabel!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w800,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              ),
            ),
            ),
          );
      },
    );
  }
}
