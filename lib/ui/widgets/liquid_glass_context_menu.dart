import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../models/peer_device.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/rubber_elastic.dart';
import '../../theme/spring.dart';

/// Computes global screen [Rect] for any mounted [BuildContext] anchor widget.
Rect? anchorRectOf(BuildContext? context) {
  if (context == null || !context.mounted) return null;
  final ro = context.findRenderObject();
  if (ro is! RenderBox || !ro.attached || !ro.hasSize) return null;
  final topLeft = ro.localToGlobal(Offset.zero);
  return topLeft & ro.size;
}

class LiquidGlassContextAction {
  const LiquidGlassContextAction({
    required this.label,
    required this.icon,
    required this.onTap,
    this.isDestructive = false,
    this.subtitle,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool isDestructive;
  final String? subtitle;
}

/// Closed-form damped spring step response (`f(0)=0, f(1)=1`) with subtle organic overshoot.
double _evalLiquidSpring(
  double t, {
  double zeta = 0.70,
  double omega = 15.0,
}) {
  final c = t.clamp(0.0, 1.0).toDouble();
  if (c <= 0.0) return 0.0;
  if (c >= 1.0) return 1.0;

  double raw(double u) {
    final env = math.exp(-zeta * omega * u);
    final wd = omega * math.sqrt(math.max(0.001, 1.0 - zeta * zeta));
    final phase = math.cos(wd * u) + (zeta / math.sqrt(1.0 - zeta * zeta)) * math.sin(wd * u);
    return 1.0 - env * phase;
  }

  final endVal = raw(1.0);
  return endVal.abs() < 1e-4 ? c : raw(c) / endVal;
}

/// Shows an Apple iOS 27 Liquid Glass context popup window anchored to [anchorRect]
/// with blurred scrim, optional floating preview pill, asymmetric liquid spring bloom,
/// staggered action reveal, momentum close retract, whole-window 2D rubber stretchability,
/// and swipe-down dismiss.
Future<T?> showLiquidGlassContextMenu<T>({
  required BuildContext context,
  Rect? anchorRect,
  String? title,
  String? subtitle,
  WidgetBuilder? previewBuilder,
  required List<LiquidGlassContextAction> actions,
  Color? accentColor,
  String cancelLabel = 'Cancel',
  bool showCancel = true,
  double maxWidth = 316.0,
  double? topClearance,
  IconData? morphFromIcon,
  Color? morphIconColor,
}) {
  HapticFeedback.mediumImpact();
  return Navigator.of(context, rootNavigator: true).push<T>(
    PageRouteBuilder<T>(
      opaque: false,
      barrierDismissible: false,
      transitionDuration: const Duration(milliseconds: 320),
      reverseTransitionDuration: const Duration(milliseconds: 240),
      pageBuilder: (routeCtx, animation, _) => _LiquidGlassContextOverlay<T>(
        animation: animation,
        anchorRect: anchorRect,
        title: title,
        subtitle: subtitle,
        previewBuilder: previewBuilder,
        actions: actions,
        accentColor: accentColor,
        cancelLabel: cancelLabel,
        showCancel: showCancel,
        maxWidth: maxWidth,
        topClearance: topClearance,
        morphFromIcon: morphFromIcon,
        morphIconColor: morphIconColor,
      ),
      transitionsBuilder: (_, _, _, child) => child,
    ),
  );
}

/// Shows a Liquid Glass bottom sheet modal with spring glide-up entrance,
/// subtle Z-depth scale, blurred scrim, and silky retract on dismiss.
Future<T?> showLiquidGlassModalSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = true,
}) {
  return showGeneralDialog<T>(
    context: context,
    useRootNavigator: false,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black.withValues(alpha: 0.36),
    transitionDuration: const Duration(milliseconds: 290),
    pageBuilder: (dialogCtx, _, _) => Align(
      alignment: Alignment.bottomCenter,
      child: Material(
        type: MaterialType.transparency,
        child: RepaintBoundary(child: builder(dialogCtx)),
      ),
    ),
    transitionBuilder: (_, anim, _, child) {
      final t = anim.value.clamp(0.0, 1.0).toDouble();
      final isRev = anim.status == AnimationStatus.reverse;
      final motionT = isRev
          ? Curves.easeInCubic.transform(t)
          : _evalLiquidSpring(t, zeta: 0.78, omega: 15.0);
      final dyFactor = 1.0 - motionT;
      // Pure 1:1 GPU slide (no full-sheet scale resample or FadeTransition saveLayer!)
      return FractionalTranslation(
        translation: Offset(0.0, 0.24 * dyFactor),
        child: child,
      );
    },
  );
}

/// Shared floating glass preview card header for device/peer option popups.
WidgetBuilder buildLiquidGlassDevicePreview({
  required IconData icon,
  required String name,
  required String subtitle,
  required Color badgeColor,
  String? badgeLabel,
}) {
  return (BuildContext ctx) {
    final pDark = LiquidGlassTheme.isDark(ctx);
    final pInk = LiquidGlassTheme.ink(ctx);
    final pMuted = LiquidGlassTheme.inkMuted(ctx);
    final labelInk = pDark
        ? badgeColor
        : Color.lerp(badgeColor, LiquidGlassTheme.obsidianPine, 0.38)!;
    return Row(
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: badgeColor.withValues(alpha: pDark ? 0.28 : 0.16),
            shape: BoxShape.circle,
            border: Border.all(
              color: LiquidGlassTheme.mintMist.withValues(alpha: pDark ? 0.18 : 0.65),
            ),
          ),
          child: Center(
            child: Icon(icon, size: 20, color: labelInk),
          ),
        ),
        const SizedBox(width: 11),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: pInk,
                      ),
                    ),
                  ),
                  if (badgeLabel != null && badgeLabel.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: badgeColor.withValues(alpha: pDark ? 0.24 : 0.14),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: badgeColor.withValues(
                            alpha: pDark ? 0.45 : 0.30,
                          ),
                        ),
                      ),
                      child: Text(
                        badgeLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: labelInk,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: pMuted),
              ),
            ],
          ),
        ),
      ],
    );
  };
}

/// Shows the iOS 27.3 Liquid Glass popup window for a local device that does
/// not currently have Tap Send open.
Future<void> showLiquidGlassNonAppDeviceMenu({
  required BuildContext context,
  Rect? anchorRect,
  required IconData icon,
  required String deviceName,
  required String ip,
  String? mac,
  required VoidCallback onRename,
  required VoidCallback onProbeAgain,
  ValueChanged<String>? onIpCopied,
}) {
  final infoSub = ip.isNotEmpty
      ? 'IP: $ip${mac != null && mac.isNotEmpty ? ' · MAC: $mac' : ''}'
      : 'Wi-Fi device on local network';
  return showLiquidGlassContextMenu<void>(
    context: context,
    anchorRect: anchorRect,
    accentColor: LiquidGlassTheme.systemOrange,
    previewBuilder: buildLiquidGlassDevicePreview(
      icon: icon,
      name: deviceName,
      subtitle: infoSub,
      badgeColor: LiquidGlassTheme.systemOrange,
      badgeLabel: 'On Wi-Fi',
    ),
    title: deviceName,
    subtitle:
        'Tap Send is not running on this device. Open Tap Send on both devices on the same Wi-Fi or Bluetooth range for direct transfers & calls.',
    actions: [
      LiquidGlassContextAction(
        label: 'Rename Device',
        subtitle: 'Change nickname or device icon',
        icon: CupertinoIcons.pencil,
        onTap: onRename,
      ),
      if (ip.isNotEmpty)
        LiquidGlassContextAction(
          label: 'Copy IP Address',
          subtitle: ip,
          icon: CupertinoIcons.doc_on_doc,
          onTap: () {
            Clipboard.setData(ClipboardData(text: ip));
            onIpCopied?.call(ip);
          },
        ),
      LiquidGlassContextAction(
        label: 'Probe Device Again',
        subtitle: 'Refresh status on local network',
        icon: CupertinoIcons.arrow_clockwise,
        onTap: onProbeAgain,
      ),
    ],
    cancelLabel: 'Close',
  );
}

class DeviceRenameResult {
  const DeviceRenameResult({
    required this.name,
    this.iconKey,
  });

  final String name;
  final String? iconKey;
}

/// Opens a Liquid Glass device-rename & icon-picker dialog with spring entrance & focus management.
Future<DeviceRenameResult?> showLiquidGlassDeviceCustomizeDialog(
  BuildContext context, {
  required String initialName,
  String? initialIconKey,
  IconData? autoIcon,
  String title = 'Rename Device',
  String placeholder = 'Enter device nickname',
}) {
  return showGeneralDialog<DeviceRenameResult>(
    context: context,
    barrierDismissible: true,
    barrierLabel: title,
    barrierColor: Colors.black.withValues(alpha: 0.44),
    transitionDuration: const Duration(milliseconds: 260),
    pageBuilder: (dialogCtx, _, _) => RepaintBoundary(
      child: _LiquidGlassRenameDialog(
        title: title,
        initialName: initialName,
        initialIconKey: initialIconKey,
        autoIcon: autoIcon,
        placeholder: placeholder,
        showIconPicker: true,
      ),
    ),
    transitionBuilder: (_, anim, _, child) {
      final raw = anim.value.clamp(0.0, 1.0).toDouble();
      final isRev = anim.status == AnimationStatus.reverse;
      final spring = isRev
          ? Curves.easeInCubic.transform(raw)
          : _evalLiquidSpring(raw, zeta: 0.72, omega: 15.6);
      final scale = 0.88 + 0.12 * spring;
      final dy = (1.0 - spring) * 14.0;
      return Transform.translate(
        offset: Offset(0.0, dy),
        child: Transform.scale(
          scale: scale,
          child: child,
        ),
      );
    },
  );
}

/// Opens a Liquid Glass device-rename dialog with spring entrance & focus management.
Future<String?> showLiquidGlassRenameDialog(
  BuildContext context, {
  required String initialName,
  String title = 'Rename Device',
  String placeholder = 'Enter device nickname',
}) async {
  final res = await showGeneralDialog<DeviceRenameResult>(
    context: context,
    barrierDismissible: true,
    barrierLabel: title,
    barrierColor: Colors.black.withValues(alpha: 0.44),
    transitionDuration: const Duration(milliseconds: 260),
    pageBuilder: (dialogCtx, _, _) => RepaintBoundary(
      child: _LiquidGlassRenameDialog(
        title: title,
        initialName: initialName,
        placeholder: placeholder,
        showIconPicker: false,
      ),
    ),
    transitionBuilder: (_, anim, _, child) {
      final raw = anim.value.clamp(0.0, 1.0).toDouble();
      final isRev = anim.status == AnimationStatus.reverse;
      final spring = isRev
          ? Curves.easeInCubic.transform(raw)
          : _evalLiquidSpring(raw, zeta: 0.72, omega: 15.6);
      final scale = 0.88 + 0.12 * spring;
      final dy = (1.0 - spring) * 14.0;
      return Transform.translate(
        offset: Offset(0.0, dy),
        child: Transform.scale(
          scale: scale,
          child: child,
        ),
      );
    },
  );
  return res?.name;
}

class _LiquidGlassRenameDialog extends StatefulWidget {
  const _LiquidGlassRenameDialog({
    required this.title,
    required this.initialName,
    this.initialIconKey,
    this.autoIcon,
    required this.placeholder,
    this.showIconPicker = true,
  });

  final String title;
  final String initialName;
  final String? initialIconKey;
  final IconData? autoIcon;
  final String placeholder;
  final bool showIconPicker;

  @override
  State<_LiquidGlassRenameDialog> createState() =>
      _LiquidGlassRenameDialogState();
}

class _LiquidGlassRenameDialogState extends State<_LiquidGlassRenameDialog> {
  late final TextEditingController _controller;
  String? _selectedIconKey;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
    _selectedIconKey = PeerDevice.normalizeIconKey(widget.initialIconKey);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty) {
      Navigator.pop(context);
      return;
    }
    Navigator.pop(
      context,
      DeviceRenameResult(name: trimmed, iconKey: _selectedIconKey),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accent = LiquidGlassTheme.accentInk(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final previewIcon = PeerDevice.iconForKey(_selectedIconKey) ??
        widget.autoIcon ??
        Icons.devices_other_rounded;

    return Padding(
      padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + bottomInset),
      child: Center(
        child: Material(
          color: Colors.transparent,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: LiquidGlassSurface(
              borderRadius: 26,
              glassStrength: 0.86,
              liveBlur: false,
              fillOpacity: isDark ? 0.92 : 0.96,
              accentWetColor: accent,
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 18),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: LiquidGlassTheme.primary.withValues(
                              alpha: isDark ? 0.28 : 0.16,
                            ),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: LiquidGlassTheme.mintMist.withValues(
                                alpha: isDark ? 0.22 : 0.65,
                              ),
                            ),
                          ),
                          child: Icon(previewIcon, size: 20, color: accent),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                widget.title,
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w800,
                                  color: ink,
                                  letterSpacing: -0.3,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Saved locally on this device.',
                                style: TextStyle(fontSize: 12, color: inkMuted),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    CupertinoTextField(
                      controller: _controller,
                      autofocus: true,
                      placeholder: widget.placeholder,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _submit(),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      style: TextStyle(fontSize: 15, color: ink),
                      placeholderStyle: TextStyle(fontSize: 15, color: inkMuted),
                      decoration: BoxDecoration(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.08)
                            : Colors.black.withValues(alpha: 0.05),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.16)
                              : Colors.black.withValues(alpha: 0.10),
                        ),
                      ),
                    ),
                    if (widget.showIconPicker) ...[
                      const SizedBox(height: 14),
                      Text(
                        'Device Icon',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: inkMuted,
                          letterSpacing: 0.2,
                        ),
                      ),
                      const SizedBox(height: 8),
                      GridView.count(
                        crossAxisCount: 4,
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        childAspectRatio: 1.08,
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        children: [
                          for (final opt in PeerDevice.iconOptions)
                            Builder(
                              builder: (_) {
                                final isAuto = opt.key == 'auto';
                                final selected = isAuto
                                    ? _selectedIconKey == null
                                    : _selectedIconKey == opt.key;
                                return GestureDetector(
                                  onTap: () {
                                    HapticFeedback.selectionClick();
                                    setState(() {
                                      _selectedIconKey = isAuto ? null : opt.key;
                                    });
                                  },
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 160),
                                    curve: Curves.easeOutCubic,
                                    decoration: BoxDecoration(
                                      color: selected
                                          ? LiquidGlassTheme.primary.withValues(
                                              alpha: isDark ? 0.34 : 0.18,
                                            )
                                          : (isDark
                                              ? Colors.white.withValues(alpha: 0.06)
                                              : Colors.black.withValues(alpha: 0.04)),
                                      borderRadius: BorderRadius.circular(14),
                                      border: Border.all(
                                        color: selected
                                            ? accent.withValues(alpha: 0.85)
                                            : (isDark
                                                ? Colors.white.withValues(alpha: 0.10)
                                                : Colors.black.withValues(alpha: 0.08)),
                                        width: selected ? 1.5 : 1.0,
                                      ),
                                    ),
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        Icon(
                                          isAuto
                                              ? (widget.autoIcon ?? opt.icon)
                                              : opt.icon,
                                          size: 20,
                                          color: selected ? accent : inkMuted,
                                        ),
                                        const SizedBox(height: 3),
                                        Text(
                                          opt.label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: selected
                                                ? FontWeight.w800
                                                : FontWeight.w600,
                                            color: selected ? ink : inkMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: LiquidGlassTapButton(
                            onTap: () => Navigator.pop(context),
                            height: 44,
                            borderRadius: 22,
                            stretchLimit: 0.0,
                            stretchIntensity: 0.0,
                            semanticLabel: 'Cancel',
                            child: Text(
                              'Cancel',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                                color: ink,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: LiquidGlassProminentButton(
                            onTap: _submit,
                            height: 44,
                            borderRadius: 22,
                            stretchLimit: 0.0,
                            stretchIntensity: 0.0,
                            semanticLabel: 'Save',
                            child: const Text(
                              'Save',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LiquidGlassContextOverlay<T> extends StatefulWidget {
  const _LiquidGlassContextOverlay({
    required this.animation,
    required this.anchorRect,
    required this.title,
    required this.subtitle,
    required this.previewBuilder,
    required this.actions,
    required this.accentColor,
    required this.cancelLabel,
    required this.showCancel,
    required this.maxWidth,
    this.topClearance,
    this.morphFromIcon,
    this.morphIconColor,
  });

  final Animation<double> animation;
  final Rect? anchorRect;
  final String? title;
  final String? subtitle;
  final WidgetBuilder? previewBuilder;
  final List<LiquidGlassContextAction> actions;
  final Color? accentColor;
  final String cancelLabel;
  final bool showCancel;
  final double maxWidth;
  final double? topClearance;
  final IconData? morphFromIcon;
  final Color? morphIconColor;

  @override
  State<_LiquidGlassContextOverlay<T>> createState() =>
      _LiquidGlassContextOverlayState<T>();
}

class _LiquidGlassContextOverlayState<T>
    extends State<_LiquidGlassContextOverlay<T>>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _last = Duration.zero;

  final Spring _dragX = Spring(0.0);
  final Spring _dragY = Spring(0.0);
  final Spring _stretchScale = Spring(1.0);
  final Spring _sheenGlow = Spring(0.0);

  int? _pointer;
  bool _dragging = false;
  bool _dismissingFromDrag = false;
  double _dismissStartY = 0.0;
  Offset _downPos = Offset.zero;
  Offset _rawDelta = Offset.zero;
  Offset _pointerLocal = Offset.zero;
  final ScrollController _scrollCtrl = ScrollController();
  final ValueNotifier<int> _dragTick = ValueNotifier<int>(0);
  final GlobalKey _morphContentKey = GlobalKey();
  final ValueNotifier<Size?> _measuredCardSize = ValueNotifier<Size?>(null);

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    if (widget.morphFromIcon != null && widget.anchorRect != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final ro = _morphContentKey.currentContext?.findRenderObject();
        if (ro is RenderBox && ro.hasSize && ro.size.height > 10) {
          final prev = _measuredCardSize.value;
          if (prev == null || (prev.height - ro.size.height).abs() > 1.0) {
            _measuredCardSize.value = ro.size;
          }
        }
      });
    }
  }

  @override
  void dispose() {
    GlassInteractionLock.release(this);
    _measuredCardSize.dispose();
    _dragTick.dispose();
    _scrollCtrl.dispose();
    _ticker.dispose();
    super.dispose();
  }

  void _wakeTicker() {
    if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    }
  }

  double _tanh(double x) {
    final e = math.exp(2.0 * x.clamp(-10.0, 10.0));
    return (e - 1.0) / (e + 1.0);
  }

  void _onTick(Duration now) {
    final dt =
        _last == Duration.zero ? 1.0 / 120.0 : (now - _last).inMicroseconds / 1e6;
    _last = now;

    const limX = 22.0;
    const limY = 30.0;
    final targetX =
        _dragging ? limX * _tanh(_rawDelta.dx / (limX * 1.6)) : 0.0;
    final targetY = _dragging
        ? (_rawDelta.dy > 0
            ? math.min(115.0, _rawDelta.dy * 0.65)
            : limY * _tanh(_rawDelta.dy / (limY * 1.5)))
        : 0.0;

    _dragX.step(dt, targetX, stiffness: _dragging ? 420 : 300, damping: _dragging ? 24 : 15);
    _dragY.step(dt, targetY, stiffness: _dragging ? 420 : 300, damping: _dragging ? 24 : 15);
    _stretchScale.step(
      dt,
      _dragging ? 1.02 : 1.0,
      stiffness: 380,
      damping: _dragging ? 22 : 16,
    );
    _sheenGlow.step(dt, _dragging ? 1.0 : 0.0, stiffness: 320, damping: 24);

    if (mounted) _dragTick.value++;

    final settled = !_dragging &&
        !_dismissingFromDrag &&
        _dragX.value.abs() < 0.08 &&
        _dragX.velocity.abs() < 0.3 &&
        _dragY.value.abs() < 0.08 &&
        _dragY.velocity.abs() < 0.3 &&
        (_stretchScale.value - 1.0).abs() < 0.002 &&
        _stretchScale.velocity.abs() < 0.01 &&
        _sheenGlow.value.abs() < 0.005;
    if (settled) {
      _dragX.snap(0.0);
      _dragY.snap(0.0);
      _stretchScale.snap(1.0);
      _sheenGlow.snap(0.0);
      _ticker.stop();
    }
  }

  bool _actionDispatched = false;
  bool _isClosing = false;

  void _closeMenu([T? result]) {
    if (_isClosing) return;
    _isClosing = true;
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop<T>(result);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accent = widget.accentColor ?? LiquidGlassTheme.primary;
    final media = MediaQuery.of(context);
    final screen = media.size;
    final padding = media.padding;

    final safeLeft = padding.left + 12.0;
    final safeRight = padding.right + 12.0;
    final safeTop = padding.top + (widget.topClearance ?? 10.0);
    final safeBot = math.max(padding.bottom, media.viewInsets.bottom) + 12.0;
    final availW = math.max(220.0, screen.width - safeLeft - safeRight);
    final popupW = math.min(widget.maxWidth, availW);
    final maxPopupH = math.max(200.0, screen.height - safeTop - safeBot);

    final dividerColor = isDark
        ? Colors.white.withValues(alpha: 0.11)
        : Colors.black.withValues(alpha: 0.08);

    final cardDimAlpha = isDark ? 0.68 : 0.38;
    final hasDestructive = widget.actions.any((a) => a.isDestructive);

    // Build Cancel pill once without GlassShapesPainter shader/MaskFilter overhead.
    Widget buildCancelPill() => RubberElasticTap(
          onTap: () => _closeMenu(),
          pressedScale: 0.94,
          rubberSquashRatio: 0.35,
          stretchLimit: 0.0,
          stretchIntensity: 0.0,
          borderRadius: BorderRadius.circular(22),
          semanticLabel: widget.cancelLabel,
          child: LiquidGlassSurface(
            height: 48,
            borderRadius: 22,
            glassStrength: 0.78,
            liveBlur: false,
            fillOpacity: isDark ? 0.97 : 0.98,
            child: Center(
              child: Text(
                widget.cancelLabel,
                style: TextStyle(
                  fontSize: 15.0,
                  fontWeight: FontWeight.w700,
                  color: ink,
                ),
              ),
            ),
          ),
        );

    final Widget nonMorphCard = RepaintBoundary(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.previewBuilder != null) ...[
            LiquidGlassSurface(
              borderRadius: 24,
              glassStrength: 0.78,
              liveBlur: false,
              fillOpacity: isDark ? 0.96 : 0.97,
              interactive: 0.25,
              accentWetColor: accent,
              padding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 12,
              ),
              child: widget.previewBuilder!(context),
            ),
            const SizedBox(height: 10),
          ],
          Flexible(
            fit: FlexFit.loose,
            child: LiquidGlassSurface(
              borderRadius: 24.0,
              glassStrength: 0.86,
              liveBlur: false,
              fillOpacity: isDark ? 0.96 : 0.97,
              interactive: 0.30,
              accentWetColor:
                  hasDestructive ? LiquidGlassTheme.systemRed : accent,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(24.0),
                child: SingleChildScrollView(
                  controller: _scrollCtrl,
                  clipBehavior: Clip.hardEdge,
                  physics: const ClampingScrollPhysics(),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (widget.title != null || widget.subtitle != null) ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (widget.title != null)
                                Text(
                                  widget.title!,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w800,
                                    color: ink,
                                    letterSpacing: -0.2,
                                  ),
                                ),
                              if (widget.subtitle != null) ...[
                                const SizedBox(height: 3),
                                Text(
                                  widget.subtitle!,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.0,
                                    color: inkMuted,
                                    height: 1.32,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        Container(height: 0.6, color: dividerColor),
                      ],
                      for (var i = 0; i < widget.actions.length; i++) ...[
                        if (i > 0) Container(height: 0.6, color: dividerColor),
                        _buildActionRow(
                          context,
                          action: widget.actions[i],
                          isDark: isDark,
                          ink: ink,
                          inkMuted: inkMuted,
                          cardRadius: 24.0,
                          isFirst: i == 0 &&
                              widget.title == null &&
                              widget.subtitle == null,
                          isLast: i == widget.actions.length - 1,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (widget.showCancel) ...[
            const SizedBox(height: 10),
            buildCancelPill(),
          ],
        ],
      ),
    );

    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          _closeMenu();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Material(
        type: MaterialType.transparency,
        child: Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: [
            // Pure GPU-composited tinted scrim (zero full-screen BackdropFilter / Opacity saveLayer!).
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _closeMenu(),
                child: AnimatedBuilder(
                  animation: Listenable.merge([widget.animation, _dragTick]),
                  builder: (context, _) {
                    final raw = widget.animation.value.clamp(0.0, 1.0).toDouble();
                    final isRev =
                        widget.animation.status == AnimationStatus.reverse;
                    final animScrim = isRev
                        ? Curves.easeInQuad.transform(raw)
                        : Curves.easeOutCubic
                            .transform((raw / 0.62).clamp(0.0, 1.0));
                    final activeDy =
                        _dismissingFromDrag ? _dismissStartY : _dragY.value;
                    final dragRelief =
                        (1.0 - (activeDy / 180.0).clamp(0.0, 0.52)).toDouble();
                    final alpha =
                        (cardDimAlpha * animScrim * dragRelief).clamp(0.0, 1.0);
                    return ColoredBox(
                      color: LiquidGlassTheme.obsidianBlack
                          .withValues(alpha: alpha),
                    );
                  },
                ),
              ),
            ),
            if (widget.morphFromIcon != null && widget.anchorRect != null)
              _buildButtonMorphOverlay(
                context: context,
                isDark: isDark,
                ink: ink,
                inkMuted: inkMuted,
                accent: accent,
                dividerColor: dividerColor,
                screen: screen,
                safeLeft: safeLeft,
                safeTop: safeTop,
                safeRight: safeRight,
                safeBot: safeBot,
                popupW: popupW,
                maxPopupH: maxPopupH,
                cancelPill: buildCancelPill(),
              )
            else
              CustomSingleChildLayout(
                delegate: _AnchoredPopupLayoutDelegate(
                  maxWidth: popupW,
                  maxHeight: maxPopupH,
                  safeLeft: safeLeft,
                  safeTop: safeTop,
                  safeRight: safeRight,
                  safeBot: safeBot,
                  anchor: widget.anchorRect,
                ),
                child: AnimatedBuilder(
                  animation: Listenable.merge([widget.animation, _dragTick]),
                  child: nonMorphCard,
                  builder: (context, childWidget) {
                    final rawT =
                        widget.animation.value.clamp(0.0, 1.0).toDouble();
                    final isReverse =
                        widget.animation.status == AnimationStatus.reverse;

                    final double springX;
                    final double springY;
                    final Offset effectiveDragOffset;

                    if (isReverse) {
                      final closeP = (1.0 - rawT).clamp(0.0, 1.0).toDouble();
                      // Playful bouncy close: outward bubble pop (0..0.20), then elastic fold-back into anchor
                      final double retract;
                      if (closeP < 0.20) {
                        final bump = math.sin((closeP / 0.20) * math.pi);
                        retract = -0.060 * bump;
                      } else {
                        final u = ((closeP - 0.20) / 0.80).clamp(0.0, 1.0);
                        retract = Curves.easeInOutCubic.transform(u);
                      }
                      springX = (1.0 - retract * 0.96).clamp(0.0, 1.08);
                      springY = (1.0 - retract * 0.98).clamp(0.0, 1.08);
                      effectiveDragOffset = _dismissingFromDrag
                          ? Offset(
                              _dragX.value * (1.0 - closeP),
                              _dismissStartY + 34.0 * math.max(0.0, retract),
                            )
                          : Offset(_dragX.value, _dragY.value);
                    } else {
                      springX = _evalLiquidSpring(
                        (rawT * 1.06).clamp(0.0, 1.0),
                        zeta: 0.62,
                        omega: 16.5,
                      );
                      springY = _evalLiquidSpring(
                        rawT,
                        zeta: 0.58,
                        omega: 14.5,
                      );
                      effectiveDragOffset = Offset(_dragX.value, _dragY.value);
                    }

                    // Keep popup sharp & solid on GPU (no full-card Opacity saveLayer!).
                    final hidden = isReverse && rawT <= 0.04;
                    return Listener(
                      behavior: HitTestBehavior.translucent,
                      onPointerDown: (e) {
                        if (_pointer != null) return;
                        _pointer = e.pointer;
                        _downPos = e.position;
                        _pointerLocal = e.localPosition;
                        _rawDelta = Offset.zero;
                        _dragging = false;
                      },
                      onPointerMove: (e) {
                        if (e.pointer != _pointer) return;
                        _pointerLocal = e.localPosition;
                        final d = e.position - _downPos;
                        final atTop = !_scrollCtrl.hasClients ||
                            _scrollCtrl.offset <= 0.5;
                        final atBottom = !_scrollCtrl.hasClients ||
                            _scrollCtrl.offset >=
                                _scrollCtrl.position.maxScrollExtent - 0.5;
                        final canRubberDrag =
                            (d.dy >= 0 && atTop) || (d.dy < 0 && atBottom);
                        if (!_dragging && d.distance > 7.0 && canRubberDrag) {
                          _dragging = true;
                          GlassInteractionLock.tryAcquire(this,
                              lockScroll: true);
                        }
                        if (_dragging) {
                          _rawDelta = d;
                          _wakeTicker();
                        }
                      },
                      onPointerUp: (e) {
                        if (e.pointer != _pointer) return;
                        _pointer = null;
                        GlassInteractionLock.release(this);
                        final pullDown = _rawDelta.dy;
                        _dragging = false;
                        _rawDelta = Offset.zero;
                        if (pullDown > 88.0) {
                          _dismissingFromDrag = true;
                          _dismissStartY = _dragY.value;
                          _ticker.stop();
                          HapticFeedback.lightImpact();
                          _closeMenu();
                          return;
                        }
                        _wakeTicker();
                      },
                      onPointerCancel: (e) {
                        if (e.pointer != _pointer) return;
                        _pointer = null;
                        GlassInteractionLock.release(this);
                        _dragging = false;
                        _rawDelta = Offset.zero;
                        _wakeTicker();
                      },
                      child: Visibility(
                        visible: !hidden,
                        maintainState: true,
                        maintainSize: true,
                        maintainAnimation: true,
                        child: _AnchoredRubberTransform(
                          config: _PopupTransformConfig(
                            screenSize: screen,
                            safeLeft: safeLeft,
                            safeTop: safeTop,
                            safeRight: safeRight,
                            safeBot: safeBot,
                            anchorRect: widget.anchorRect,
                            rawT: rawT,
                            springX: springX,
                            springY: springY,
                            dragOffset: effectiveDragOffset,
                            stretchScale: _stretchScale.value,
                          ),
                          child: _sheenGlow.value > 0.01
                              ? Stack(
                                  children: [
                                    childWidget!,
                                    Positioned.fill(
                                      child: IgnorePointer(
                                        child: CustomPaint(
                                          painter: _PopupSheenPainter(
                                            position: _pointerLocal,
                                            glow: _sheenGlow.value,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                )
                              : childWidget!,
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// True shared-element Liquid Glass morph: interpolates the actual screen [Rect]
  /// and corner radius directly from the tapped circular button (e.g. 3-dot menu)
  /// into the rounded floating option menu, cross-fading the button glyph into
  /// un-squished menu rows, then bouncing outward briefly before folding back into
  /// the exact button circle on close.
  Widget _buildButtonMorphOverlay({
    required BuildContext context,
    required bool isDark,
    required Color ink,
    required Color inkMuted,
    required Color accent,
    required Color dividerColor,
    required Size screen,
    required double safeLeft,
    required double safeTop,
    required double safeRight,
    required double safeBot,
    required double popupW,
    required double maxPopupH,
    required Widget cancelPill,
  }) {
    final anchor = widget.anchorRect!;
    final cancelReserve = widget.showCancel ? 58.0 : 0.0;
    final maxCardH = math.max(96.0, maxPopupH - cancelReserve);
    final estHeaderH = (widget.title != null ? 24.0 : 0.0) +
        (widget.subtitle != null ? 36.0 : 0.0) +
        ((widget.title != null || widget.subtitle != null) ? 26.0 : 0.0);
    final estRowsH = widget.actions.fold<double>(
      0.0,
      (sum, a) => sum + (a.subtitle != null ? 64.0 : 50.0),
    );
    final fallbackCardH = (estHeaderH + estRowsH).clamp(72.0, maxCardH);
    final hasDestructive = widget.actions.any((a) => a.isDestructive);

    final cachedGlassCard = RepaintBoundary(
      child: LiquidGlassSurface(
        borderRadius: 24.0,
        glassStrength: 0.88,
        liveBlur: false,
        fillOpacity: isDark ? 0.96 : 0.97,
        interactive: 0.30,
        accentWetColor: hasDestructive ? LiquidGlassTheme.systemRed : accent,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(24.0),
          child: SingleChildScrollView(
            controller: _scrollCtrl,
            clipBehavior: Clip.hardEdge,
            physics: const ClampingScrollPhysics(),
            child: Column(
              key: _morphContentKey,
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.title != null || widget.subtitle != null) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.title != null)
                          Text(
                            widget.title!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w800,
                              color: ink,
                              letterSpacing: -0.2,
                            ),
                          ),
                        if (widget.subtitle != null) ...[
                          const SizedBox(height: 3),
                          Text(
                            widget.subtitle!,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.0,
                              color: inkMuted,
                              height: 1.32,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  Container(height: 0.6, color: dividerColor),
                ],
                for (var i = 0; i < widget.actions.length; i++) ...[
                  if (i > 0) Container(height: 0.6, color: dividerColor),
                  _buildActionRow(
                    context,
                    action: widget.actions[i],
                    isDark: isDark,
                    ink: ink,
                    inkMuted: inkMuted,
                    cardRadius: 24.0,
                    isFirst:
                        i == 0 && widget.title == null && widget.subtitle == null,
                    isLast: i == widget.actions.length - 1,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    final cachedCancel = RepaintBoundary(child: cancelPill);
    final cachedMorphGlyph = RepaintBoundary(
      child: Icon(
        widget.morphFromIcon,
        size: 19,
        color: widget.morphIconColor ?? ink,
      ),
    );

    // Pre-compute target geometry once per size measurement so animation frames
    // perform pure GPU Matrix4 transforms with ZERO relayout or shadow re-blur.
    return ValueListenableBuilder<Size?>(
      valueListenable: _measuredCardSize,
      builder: (context, measuredSize, _) {
        final targetCardSize = Size(
          popupW,
          (measuredSize?.height ?? fallbackCardH).clamp(56.0, maxCardH),
        );
        final placement = _computePopupPlacement(
          screen: screen,
          childSize: Size(popupW, targetCardSize.height + cancelReserve),
          safeLeft: safeLeft,
          safeTop: safeTop,
          safeRight: safeRight,
          safeBot: safeBot,
          anchor: anchor,
        );
        final targetCardRect = Rect.fromLTWH(
          placement.position.dx,
          placement.position.dy,
          targetCardSize.width,
          targetCardSize.height,
        );
        final targetCancelRect = widget.showCancel
            ? Rect.fromLTWH(
                targetCardRect.left,
                targetCardRect.bottom + 10.0,
                targetCardRect.width,
                48.0,
              )
            : Rect.zero;
        final baseSX = (anchor.width / math.max(1.0, targetCardRect.width))
            .clamp(0.12, 0.85);
        final baseSY = (anchor.height / math.max(1.0, targetCardRect.height))
            .clamp(0.08, 0.85);
        final anchorToTarget = anchor.center - targetCardRect.center;
        final cx = targetCardRect.width * 0.5;
        final cy = targetCardRect.height * 0.5;

        return Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: [
            Positioned.fromRect(
              rect: targetCardRect,
              child: AnimatedBuilder(
                animation: Listenable.merge([widget.animation, _dragTick]),
                child: cachedGlassCard,
                builder: (context, cardChild) {
                  final rawT =
                      widget.animation.value.clamp(0.0, 1.0).toDouble();
                  final isReverse =
                      widget.animation.status == AnimationStatus.reverse;
                  final isSettled = rawT >= 0.999 && !isReverse;

                  final double morphX;
                  final double morphY;
                  if (isReverse) {
                    final closeP = (1.0 - rawT).clamp(0.0, 1.0).toDouble();
                    final double retract;
                    if (closeP < 0.20) {
                      final bump = math.sin((closeP / 0.20) * math.pi);
                      retract = -0.060 * bump;
                    } else {
                      final u = ((closeP - 0.20) / 0.80).clamp(0.0, 1.0);
                      retract = Curves.easeInOutCubic.transform(u);
                    }
                    morphX = (1.0 - retract).clamp(0.0, 1.07);
                    morphY = (1.0 - retract).clamp(0.0, 1.07);
                  } else if (isSettled) {
                    morphX = 1.0;
                    morphY = 1.0;
                  } else {
                    morphX = _evalLiquidSpring(
                      (rawT * 1.08).clamp(0.0, 1.0),
                      zeta: 0.58,
                      omega: 16.0,
                    ).clamp(0.0, 1.08);
                    morphY = _evalLiquidSpring(
                      rawT,
                      zeta: 0.55,
                      omega: 14.0,
                    ).clamp(0.0, 1.08);
                  }

                  final sx = (baseSX + (1.0 - baseSX) * morphX).clamp(0.06, 1.08);
                  final sy = (baseSY + (1.0 - baseSY) * morphY).clamp(0.06, 1.08);
                  final tx = anchorToTarget.dx * (1.0 - morphX);
                  final ty = anchorToTarget.dy * (1.0 - morphY);

                  final dragOff = _dismissingFromDrag
                      ? Offset(
                          _dragX.value * morphX,
                          _dismissStartY + 26.0 * (1.0 - morphY),
                        )
                      : Offset(_dragX.value, _dragY.value);
                  final clampedDy = isSettled ? dragOff.dy : dragOff.dy * morphY;
                  final clampedDx = isSettled ? dragOff.dx : dragOff.dx * morphX;
                  final effStretch = isSettled ? _stretchScale.value : 1.0;

                  final m = Matrix4.identity();
                  if (!isSettled ||
                      clampedDx.abs() > 0.01 ||
                      clampedDy.abs() > 0.01 ||
                      (effStretch - 1.0).abs() > 0.002) {
                    m
                      ..translateByDouble(
                        tx + clampedDx + cx,
                        ty + clampedDy + cy,
                        0.0,
                        1.0,
                      )
                      ..scaleByDouble(
                        sx * effStretch,
                        sy * effStretch,
                        1.0,
                        1.0,
                      )
                      ..translateByDouble(-cx, -cy, 0.0, 1.0);
                  }

                  final hidden = isReverse && rawT <= 0.04;
                  return Visibility(
                    visible: !hidden,
                    maintainState: true,
                    maintainSize: true,
                    maintainAnimation: true,
                    child: Transform(
                      transform: m,
                      alignment: Alignment.topLeft,
                      child: Listener(
                        behavior: HitTestBehavior.translucent,
                        onPointerDown: (e) {
                          if (!isSettled || _pointer != null) return;
                          _pointer = e.pointer;
                          _downPos = e.position;
                          _pointerLocal = e.localPosition;
                          _rawDelta = Offset.zero;
                          _dragging = false;
                        },
                        onPointerMove: (e) {
                          if (e.pointer != _pointer) return;
                          _pointerLocal = e.localPosition;
                          final d = e.position - _downPos;
                          final atTop = !_scrollCtrl.hasClients ||
                              _scrollCtrl.offset <= 0.5;
                          final atBottom = !_scrollCtrl.hasClients ||
                              _scrollCtrl.offset >=
                                  _scrollCtrl.position.maxScrollExtent - 0.5;
                          final canRubberDrag =
                              (d.dy >= 0 && atTop) || (d.dy < 0 && atBottom);
                          if (!_dragging && d.distance > 7.0 && canRubberDrag) {
                            _dragging = true;
                            GlassInteractionLock.tryAcquire(
                              this,
                              lockScroll: true,
                            );
                          }
                          if (_dragging) {
                            _rawDelta = d;
                            _wakeTicker();
                          }
                        },
                        onPointerUp: (e) {
                          if (e.pointer != _pointer) return;
                          _pointer = null;
                          GlassInteractionLock.release(this);
                          final pullDown = _rawDelta.dy;
                          _dragging = false;
                          _rawDelta = Offset.zero;
                          if (pullDown > 88.0) {
                            _dismissingFromDrag = true;
                            _dismissStartY = _dragY.value;
                            _ticker.stop();
                            HapticFeedback.lightImpact();
                            _closeMenu();
                            return;
                          }
                          _wakeTicker();
                        },
                        onPointerCancel: (e) {
                          if (e.pointer != _pointer) return;
                          _pointer = null;
                          GlassInteractionLock.release(this);
                          _dragging = false;
                          _rawDelta = Offset.zero;
                          _wakeTicker();
                        },
                        child: _sheenGlow.value > 0.01
                            ? Stack(
                                children: [
                                  cardChild!,
                                  Positioned.fill(
                                    child: IgnorePointer(
                                      child: CustomPaint(
                                        painter: _PopupSheenPainter(
                                          position: _pointerLocal,
                                          glow: _sheenGlow.value,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              )
                            : cardChild!,
                      ),
                    ),
                  );
                },
              ),
            ),
            // Tiny source glyph melts out right at anchor on open & back in on close
            Positioned.fromRect(
              rect: anchor,
              child: IgnorePointer(
                child: AnimatedBuilder(
                  animation: widget.animation,
                  child: cachedMorphGlyph,
                  builder: (_, glyphChild) {
                    final rawT =
                        widget.animation.value.clamp(0.0, 1.0).toDouble();
                    final isReverse =
                        widget.animation.status == AnimationStatus.reverse;
                    final iconOp = isReverse
                        ? ((1.0 - rawT - 0.62) / 0.30).clamp(0.0, 1.0)
                        : (1.0 - (rawT / 0.26).clamp(0.0, 1.0)).clamp(0.0, 1.0);
                    if (iconOp <= 0.01) return const SizedBox.shrink();
                    final iconScale = isReverse
                        ? 1.24 - 0.24 * iconOp
                        : 1.0 + 0.32 * (1.0 - iconOp);
                    return Center(
                      child: Transform.scale(
                        scale: iconScale,
                        child: iconOp >= 0.99
                            ? glyphChild
                            : Opacity(
                                opacity: iconOp,
                                child: glyphChild,
                              ),
                      ),
                    );
                  },
                ),
              ),
            ),
            if (widget.showCancel)
              Positioned.fromRect(
                rect: targetCancelRect,
                child: AnimatedBuilder(
                  animation: Listenable.merge([widget.animation, _dragTick]),
                  child: cachedCancel,
                  builder: (_, cancelChild) {
                    final rawT =
                        widget.animation.value.clamp(0.0, 1.0).toDouble();
                    final isReverse =
                        widget.animation.status == AnimationStatus.reverse;
                    final isSettled = rawT >= 0.999 && !isReverse;
                    final double cancelT;
                    if (isReverse) {
                      final closeP = (1.0 - rawT).clamp(0.0, 1.0).toDouble();
                      cancelT = (1.0 - (closeP / 0.42).clamp(0.0, 1.0))
                          .clamp(0.0, 1.0);
                    } else if (isSettled) {
                      cancelT = 1.0;
                    } else {
                      cancelT = _evalLiquidSpring(
                        ((rawT - 0.22) / 0.78).clamp(0.0, 1.0),
                        zeta: 0.64,
                        omega: 15.0,
                      ).clamp(0.0, 1.06);
                    }
                    if (cancelT <= 0.04) return const SizedBox.shrink();
                    final dragOff = _dismissingFromDrag
                        ? Offset(_dragX.value, _dismissStartY)
                        : Offset(_dragX.value, _dragY.value);
                    return Transform.translate(
                      offset: Offset(
                        dragOff.dx,
                        dragOff.dy + (1.0 - cancelT) * -14.0,
                      ),
                      child: Transform.scale(
                        scale: (0.86 + 0.14 * cancelT).clamp(0.75, 1.05),
                        child: cancelChild,
                      ),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildActionRow(
    BuildContext context, {
    required LiquidGlassContextAction action,
    required bool isDark,
    required Color ink,
    required Color inkMuted,
    required double cardRadius,
    required bool isFirst,
    required bool isLast,
  }) {
    final color = action.isDestructive ? LiquidGlassTheme.systemRed : ink;
    final rowRadius = BorderRadius.vertical(
      top: Radius.circular(isFirst ? cardRadius : 0),
      bottom: Radius.circular(isLast ? cardRadius : 0),
    );

    return RubberElasticTap(
      allowStretch: false,
      pressedScale: 0.985,
      rubberSquashRatio: 0.0,
      stretchLimit: 0.0,
      stretchIntensity: 0.0,
      borderRadius: rowRadius,
      semanticLabel: action.label,
      onTap: () {
        if (_actionDispatched) return;
        _actionDispatched = true;
        HapticFeedback.lightImpact();
        _closeMenu();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          action.onTap();
        });
      },
      child: Container(
        decoration: BoxDecoration(
          color: action.isDestructive
              ? LiquidGlassTheme.systemRed.withValues(alpha: isDark ? 0.12 : 0.07)
              : Colors.transparent,
          borderRadius: rowRadius,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    action.label,
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight:
                          action.isDestructive ? FontWeight.w700 : FontWeight.w600,
                      color: color,
                      letterSpacing: -0.2,
                    ),
                  ),
                  if (action.subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      action.subtitle!,
                      style: TextStyle(fontSize: 11.5, color: inkMuted),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            SizedBox(
              width: 24,
              child: Center(
                child: Icon(action.icon, color: color, size: 19),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PopupSheenPainter extends CustomPainter {
  const _PopupSheenPainter({required this.position, required this.glow});

  final Offset position;
  final double glow;

  @override
  void paint(Canvas canvas, Size size) {
    if (glow <= 0.01) return;
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = RadialGradient(
          colors: <Color>[
            LiquidGlassTheme.mintMist.withValues(alpha: 0.22 * glow),
            LiquidGlassTheme.mintMist.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: position, radius: 110)),
    );
  }

  @override
  bool shouldRepaint(_PopupSheenPainter old) =>
      old.position != position || old.glow != glow;
}

class _PopupPlacement {
  const _PopupPlacement({
    required this.position,
    required this.openedBelowAnchor,
  });

  final Offset position;
  final bool openedBelowAnchor;
}

_PopupPlacement _computePopupPlacement({
  required Size screen,
  required Size childSize,
  required double safeLeft,
  required double safeTop,
  required double safeRight,
  required double safeBot,
  required Rect? anchor,
}) {
  final minX = safeLeft;
  final maxX = math.max(minX, screen.width - safeRight - childSize.width);
  final minY = safeTop;
  final maxY = math.max(minY, screen.height - safeBot - childSize.height);

  if (anchor == null) {
    return _PopupPlacement(
      position: Offset((minX + maxX) / 2, (minY + maxY) / 2),
      openedBelowAnchor: true,
    );
  }

  final double rawX;
  if (anchor.width < childSize.width * 0.72) {
    if (anchor.center.dx >= screen.width * 0.56) {
      rawX = anchor.right - childSize.width;
    } else if (anchor.center.dx <= screen.width * 0.44) {
      rawX = anchor.left;
    } else {
      rawX = anchor.center.dx - childSize.width / 2;
    }
  } else {
    rawX = anchor.center.dx - childSize.width / 2;
  }
  final x = rawX.clamp(minX, maxX).toDouble();

  const gap = 8.0;
  final belowY = anchor.bottom + gap;
  final aboveY = anchor.top - gap - childSize.height;
  final availBelow = (screen.height - safeBot) - belowY;
  final availAbove = (anchor.top - gap) - safeTop;

  final bool openBelow;
  if (availBelow >= childSize.height) {
    openBelow = true;
  } else if (availAbove >= childSize.height) {
    openBelow = false;
  } else {
    openBelow = availBelow >= availAbove;
  }

  final rawY = openBelow ? belowY : aboveY;
  final y = rawY.clamp(minY, maxY).toDouble();
  return _PopupPlacement(position: Offset(x, y), openedBelowAnchor: openBelow);
}

class _AnchoredPopupLayoutDelegate extends SingleChildLayoutDelegate {
  const _AnchoredPopupLayoutDelegate({
    required this.maxWidth,
    required this.maxHeight,
    required this.safeLeft,
    required this.safeTop,
    required this.safeRight,
    required this.safeBot,
    required this.anchor,
  });

  final double maxWidth;
  final double maxHeight;
  final double safeLeft;
  final double safeTop;
  final double safeRight;
  final double safeBot;
  final Rect? anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight);

  @override
  Offset getPositionForChild(Size size, Size childSize) =>
      _computePopupPlacement(
        screen: size,
        childSize: childSize,
        safeLeft: safeLeft,
        safeTop: safeTop,
        safeRight: safeRight,
        safeBot: safeBot,
        anchor: anchor,
      ).position;

  @override
  bool shouldRelayout(_AnchoredPopupLayoutDelegate old) =>
      old.maxWidth != maxWidth ||
      old.maxHeight != maxHeight ||
      old.safeLeft != safeLeft ||
      old.safeTop != safeTop ||
      old.safeRight != safeRight ||
      old.safeBot != safeBot ||
      old.anchor != anchor;
}

@immutable
class _PopupTransformConfig {
  const _PopupTransformConfig({
    required this.screenSize,
    required this.safeLeft,
    required this.safeTop,
    required this.safeRight,
    required this.safeBot,
    required this.anchorRect,
    required this.rawT,
    required this.springX,
    required this.springY,
    required this.dragOffset,
    required this.stretchScale,
  });

  final Size screenSize;
  final double safeLeft;
  final double safeTop;
  final double safeRight;
  final double safeBot;
  final Rect? anchorRect;
  final double rawT;
  final double springX;
  final double springY;
  final Offset dragOffset;
  final double stretchScale;

  @override
  bool operator ==(Object other) =>
      other is _PopupTransformConfig &&
      other.screenSize == screenSize &&
      other.safeLeft == safeLeft &&
      other.safeTop == safeTop &&
      other.safeRight == safeRight &&
      other.safeBot == safeBot &&
      other.anchorRect == anchorRect &&
      other.rawT == rawT &&
      other.springX == springX &&
      other.springY == springY &&
      other.dragOffset == dragOffset &&
      other.stretchScale == stretchScale;

  @override
  int get hashCode => Object.hash(
        screenSize,
        safeLeft,
        safeTop,
        safeRight,
        safeBot,
        anchorRect,
        rawT,
        springX,
        springY,
        dragOffset,
        stretchScale,
      );
}

class _AnchoredRubberTransform extends SingleChildRenderObjectWidget {
  const _AnchoredRubberTransform({
    required this.config,
    required super.child,
  });

  final _PopupTransformConfig config;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderAnchoredRubberTransform(config);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderAnchoredRubberTransform ro,
  ) {
    ro.config = config;
  }
}

class _RenderAnchoredRubberTransform extends RenderProxyBox {
  _RenderAnchoredRubberTransform(this._config);

  _PopupTransformConfig _config;

  set config(_PopupTransformConfig v) {
    if (_config == v) return;
    _config = v;
    markNeedsPaint();
  }

  Matrix4 _effectiveTransform() {
    final sz = size;
    if (sz.isEmpty) return Matrix4.identity();
    final cfg = _config;

    final placement = _computePopupPlacement(
      screen: cfg.screenSize,
      childSize: sz,
      safeLeft: cfg.safeLeft,
      safeTop: cfg.safeTop,
      safeRight: cfg.safeRight,
      safeBot: cfg.safeBot,
      anchor: cfg.anchorRect,
    );
    final restTopLeft = placement.position;
    final restBottom = restTopLeft.dy + sz.height;
    final restRight = restTopLeft.dx + sz.width;

    // 1. Exact button-to-menu Liquid Spring morph directly from clicked anchor rect
    final anchor = cfg.anchorRect;
    final double baseSX;
    final double baseSY;
    if (anchor != null) {
      baseSX = (anchor.width / math.max(1.0, sz.width)).clamp(0.12, 0.85);
      baseSY = (anchor.height / math.max(1.0, sz.height)).clamp(0.08, 0.85);
    } else {
      baseSX = 0.72;
      baseSY = 0.64;
    }
    final openScaleX = (baseSX + (1.0 - baseSX) * cfg.springX).clamp(0.08, 1.065);
    final openScaleY = (baseSY + (1.0 - baseSY) * cfg.springY).clamp(0.06, 1.065);
    final double px;
    final double py;
    double nudgeY = 0.0;
    if (anchor != null) {
      px = (anchor.center.dx - restTopLeft.dx)
          .clamp(16.0, math.max(16.0, sz.width - 16.0));
      py = (anchor.center.dy - restTopLeft.dy)
          .clamp(12.0, math.max(12.0, sz.height - 12.0));
      final restEdgeY = placement.openedBelowAnchor ? restTopLeft.dy : restBottom;
      final anchorEdgeY = placement.openedBelowAnchor ? anchor.bottom : anchor.top;
      final progress = cfg.springY.clamp(0.0, 1.0);
      nudgeY = ((anchorEdgeY - restEdgeY) * (1.0 - progress)).clamp(-44.0, 44.0);
    } else {
      px = sz.width / 2;
      py = sz.height / 2;
      nudgeY = ((1.0 - cfg.springY.clamp(0.0, 1.0)) * 18.0);
    }

    // 2. Headroom-clamped elastic drag so stretched popup is NEVER cut at top/bottom
    final dx = cfg.dragOffset.dx;
    final dy = cfg.dragOffset.dy;
    final stretchDist = math.sqrt(dx * dx + dy * dy);
    final stretchNorm = (stretchDist / 34.0).clamp(0.0, 1.0);

    final topLimit = cfg.safeTop - 4.0;
    final botLimit = cfg.screenSize.height - cfg.safeBot + 4.0;
    final availTotalH = math.max(1.0, botLimit - topLimit);
    final topGap = math.max(0.0, restTopLeft.dy - topLimit);
    final botGap = math.max(0.0, botLimit - restBottom);
    final maxVerticalScale = (availTotalH / math.max(1.0, sz.height)).clamp(1.0, 1.095);
    final rawStretchY = cfg.stretchScale * (1.0 + stretchNorm * 0.085);
    final clampedStretchY = math.min(rawStretchY, maxVerticalScale);
    final expandY = math.max(0.0, sz.height * (clampedStretchY - 1.0) * 0.5);

    final maxAllowedDy = math.max(expandY - topGap, botGap - expandY);
    final expandPush = math.max(0.0, expandY - topGap) - math.max(0.0, expandY - botGap);
    final overflowDown = dy > maxAllowedDy ? (dy - maxAllowedDy) : 0.0;
    final clampedDy = (dy + expandPush).clamp(expandY - topGap, maxAllowedDy).toDouble();
    final overflowSquashY = overflowDown > 0.0
        ? (1.0 - (overflowDown / 320.0).clamp(0.0, 0.065))
        : 1.0;

    final roomLeft = math.max(0.0, restTopLeft.dx - (cfg.safeLeft - 4.0));
    final roomRight = math.max(0.0, (cfg.screenSize.width - cfg.safeRight + 4.0) - restRight);
    final clampedDx = dx.clamp(-roomLeft, roomRight).toDouble();

    final cx = sz.width / 2;
    final cy = sz.height / 2;

    final m = Matrix4.identity();
    if (cfg.rawT < 0.999) {
      m
        ..translateByDouble(px, py + nudgeY, 0.0, 1.0)
        ..scaleByDouble(openScaleX, openScaleY, 1.0, 1.0)
        ..translateByDouble(-px, -py, 0.0, 1.0);
    }

    if (clampedDx.abs() > 0.01 ||
        clampedDy.abs() > 0.01 ||
        stretchNorm > 0.004 ||
        (cfg.stretchScale - 1.0).abs() > 0.002 ||
        overflowSquashY < 0.999) {
      m.translateByDouble(clampedDx, clampedDy, 0.0, 1.0);
      m.translateByDouble(cx, cy, 0.0, 1.0);
      if (stretchNorm > 0.004 && stretchDist > 0.05) {
        final theta = math.atan2(dy, dx);
        final along = math.min(
          1.0 + stretchNorm * 0.085,
          maxVerticalScale / math.max(0.95, cfg.stretchScale),
        );
        final perp = 1.0 - stretchNorm * 0.036;
        m
          ..rotateZ(theta)
          ..scaleByDouble(along, perp, 1.0, 1.0)
          ..rotateZ(-theta);
      }
      m.scaleByDouble(cfg.stretchScale, cfg.stretchScale * overflowSquashY, 1.0, 1.0);
      m.translateByDouble(-cx, -cy, 0.0, 1.0);
    }
    return m;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final m = _effectiveTransform();
    if (MatrixUtils.isIdentity(m)) {
      layer = null;
      super.paint(context, offset);
      return;
    }
    layer = context.pushTransform(
      needsCompositing,
      offset,
      m,
      super.paint,
      oldLayer: layer as TransformLayer?,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return result.addWithPaintTransform(
      transform: _effectiveTransform(),
      position: position,
      hitTest: (result, pos) => super.hitTestChildren(result, position: pos),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    transform.multiply(_effectiveTransform());
  }
}
