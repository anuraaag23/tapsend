import 'dart:io';
import 'dart:math' as math;
import 'package:camera/camera.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../services/call_service.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/responsive_layout.dart';
import '../../theme/rubber_elastic.dart';

/// Draggable, adaptive floating in-app mini-player overlay for minimized calls.
/// Keeps proportional normalized placement across rotations without leaving screen bounds.
class FloatingCallOverlay extends StatefulWidget {
  final CallService callService;
  final VoidCallback onTap;

  const FloatingCallOverlay({
    super.key,
    required this.callService,
    required this.onTap,
  });

  @override
  State<FloatingCallOverlay> createState() => _FloatingCallOverlayState();
}

class _FloatingCallOverlayState extends State<FloatingCallOverlay> {
  final ValueNotifier<Offset> _normPos = ValueNotifier<Offset>(const Offset(1.0, 0.08));
  bool _isDragging = false;

  @override
  void dispose() {
    _normPos.dispose();
    super.dispose();
  }

  String _formatDuration(int totalSeconds) {
    final m = (totalSeconds ~/ 60).toString().padLeft(2, '0');
    final s = (totalSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.callService,
      builder: (context, _) {
        final state = widget.callService.state;
        final isMinimized = widget.callService.isMinimized;

        if (!isMinimized || state == CallState.idle || state == CallState.ended) {
          return const SizedBox.shrink();
        }

        final screenSize = MediaQuery.sizeOf(context);
        final safePadding = MediaQuery.paddingOf(context);
        final keyboardBottom = MediaQuery.viewInsetsOf(context).bottom;
        final isLandscape = ResponsiveLayout.isLandscape(context);
        final formFactor = ResponsiveLayout.formFactorOf(context);
        final isVideo = widget.callService.isVideo;

        final double overlayWidth;
        final double overlayHeight;
        if (isVideo) {
          final frame = widget.callService.remoteVideoFrame.value;
          double aspect = frame?.uprightAspectRatio ??
              (isLandscape ? (16.0 / 9.0) : (9.0 / 16.0));
          aspect = aspect.clamp(0.5, 2.0);
          final baseW = switch (formFactor) {
            AppFormFactor.compactPhone => isLandscape ? 168.0 : 124.0,
            AppFormFactor.phone => isLandscape ? 196.0 : 140.0,
            AppFormFactor.tablet => isLandscape ? 250.0 : 190.0,
            AppFormFactor.desktop => 270.0,
          };
          overlayWidth = baseW;
          final maxH = math.max(48.0, screenSize.height * 0.34);
          final minH = math.min(108.0, maxH);
          overlayHeight = (baseW / aspect).clamp(minH, maxH);
        } else {
          overlayWidth = switch (formFactor) {
            AppFormFactor.compactPhone => 210.0,
            AppFormFactor.phone => 228.0,
            AppFormFactor.tablet => 264.0,
            AppFormFactor.desktop => 280.0,
          };
          overlayHeight = 62.0;
        }

        const margin = 12.0;
        final double minX = safePadding.left + margin;
        final double maxX = math.max(minX, screenSize.width - overlayWidth - safePadding.right - margin);
        final double minY = safePadding.top + 8.0;
        final double maxY = math.max(
          minY,
          screenSize.height - overlayHeight - safePadding.bottom - keyboardBottom - 16.0,
        );
        final spanX = math.max(0.0, maxX - minX);
        final spanY = math.max(0.0, maxY - minY);

        Offset computePos(Offset norm) => Offset(
              minX + norm.dx.clamp(0.0, 1.0) * spanX,
              minY + norm.dy.clamp(0.0, 1.0) * spanY,
            );

        final cardBody = RepaintBoundary(
          child: LiquidGlassSurface(
            width: overlayWidth,
            height: overlayHeight,
            borderRadius: isVideo ? 20.0 : 31.0,
            glassStrength: 0.72,
            liveBlur: false,
            fillOpacity: 0.86,
            interactive: _isDragging ? 0.8 : 0.15,
            tintColor: LiquidGlassTheme.obsidianBlack,
            accentWetColor: LiquidGlassTheme.systemGreen,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(isVideo ? 19.0 : 30.0),
              child: isVideo
                  ? _buildVideoMiniPlayer(context, overlayWidth, overlayHeight)
                  : _buildVoiceMiniPlayer(context),
            ),
          ),
        );

        return Align(
          alignment: Alignment.topLeft,
          child: AnimatedBuilder(
            animation: _normPos,
            child: Material(
              type: MaterialType.transparency,
              child: cardBody,
            ),
            builder: (context, child) {
              final currentPos = computePos(_normPos.value);
              return Transform.translate(
                offset: currentPos,
                child: RepaintBoundary(
                  child: GestureDetector(
                    onPanStart: (_) => setState(() => _isDragging = true),
                    onPanUpdate: (details) {
                      final cur = computePos(_normPos.value);
                      final nextX = (cur.dx + details.delta.dx).clamp(minX, maxX);
                      final nextY = (cur.dy + details.delta.dy).clamp(minY, maxY);
                      _normPos.value = Offset(
                        spanX > 0 ? ((nextX - minX) / spanX).clamp(0.0, 1.0) : 0.5,
                        spanY > 0 ? ((nextY - minY) / spanY).clamp(0.0, 1.0) : 0.5,
                      );
                    },
                    onPanEnd: (_) => setState(() => _isDragging = false),
                    onPanCancel: () => setState(() => _isDragging = false),
                    onTap: () {
                      if (!_isDragging) {
                        HapticFeedback.selectionClick();
                        widget.onTap();
                      }
                    },
                    child: AnimatedScale(
                      scale: _isDragging ? 1.04 : 1.0,
                      duration: const Duration(milliseconds: 140),
                      curve: Curves.easeOutCubic,
                      child: child,
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildVideoMiniPlayer(BuildContext context, double width, double height) {
    final peer = widget.callService.activePeer;
    final peerName = peer?.name ?? widget.callService.incomingCallerName ?? 'Tap Send Peer';
    final durationStr = _formatDuration(widget.callService.callDurationSeconds);
    final isLandscape = ResponsiveLayout.isLandscape(context);

    return Stack(
      fit: StackFit.expand,
      children: [
        ValueListenableBuilder<RemoteVideoFrame?>(
          valueListenable: widget.callService.remoteVideoFrame,
          builder: (context, frame, _) {
            if (frame != null && frame.bytes.isNotEmpty) {
              Widget video = Image.memory(
                frame.bytes,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
              );
              if (frame.quarterTurns != 0) {
                video = RotatedBox(quarterTurns: frame.quarterTurns % 4, child: video);
              }
              return SizedBox.expand(
                child: FittedBox(fit: BoxFit.cover, clipBehavior: Clip.hardEdge, child: video),
              );
            }

            final cam = widget.callService.cameraController;
            if (cam != null &&
                widget.callService.isCameraInitialized &&
                cam.value.isInitialized &&
                widget.callService.isVideoEnabled) {
              final raw = cam.value.aspectRatio > 0.1 ? cam.value.aspectRatio : (16.0 / 9.0);
              final isMobile = Platform.isAndroid || Platform.isIOS;
              final aspect = (!isMobile || isLandscape) ? raw : (1.0 / raw);
              return SizedBox.expand(
                child: FittedBox(
                  fit: BoxFit.cover,
                  child: SizedBox(
                    width: 1000.0 * aspect,
                    height: 1000.0,
                    child: CameraPreview(cam),
                  ),
                ),
              );
            }

            return Container(
              color: LiquidGlassTheme.elevatedObsidian,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 42,
                      height: 42,
                      alignment: Alignment.center,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: LiquidGlassTheme.graphiteSurface,
                      ),
                      child: Text(
                        peerName.isNotEmpty ? peerName[0].toUpperCase() : '?',
                        style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      widget.callService.state == CallState.connected ? 'Camera Off' : 'Calling...',
                      style: TextStyle(color: Colors.white.withValues(alpha: 0.65), fontSize: 11),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [LiquidGlassTheme.obsidianPine.withValues(alpha: 0.78), Colors.transparent],
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: const BoxDecoration(color: LiquidGlassTheme.systemGreen, shape: BoxShape.circle),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    peerName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: LiquidGlassTheme.mintMist, fontSize: 11, fontWeight: FontWeight.bold),
                  ),
                ),
                Text(
                  durationStr,
                  style: TextStyle(
                    color: LiquidGlassTheme.mintMist.withValues(alpha: 0.75),
                    fontSize: 10,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        ),
        Positioned(
          bottom: 6,
          left: 6,
          right: 6,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              RubberElasticTap(
                pressedScale: 0.88,
                stretchLimit: 10.0,
                stretchIntensity: 0.28,
                borderRadius: BorderRadius.circular(18),
                semanticLabel: 'Mute toggle',
                onTap: () {
                  HapticFeedback.selectionClick();
                  widget.callService.toggleMute();
                },
                child: Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: widget.callService.isMuted
                        ? LiquidGlassTheme.systemRed
                        : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.72),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.28),
                    ),
                  ),
                  child: Icon(
                    widget.callService.isMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                    color: Colors.white,
                    size: 14,
                  ),
                ),
              ),
              Container(
                width: 24,
                height: 24,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.60),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  CupertinoIcons.arrow_up_left_arrow_down_right,
                  color: Colors.white.withValues(alpha: 0.80),
                  size: 12,
                ),
              ),
              RubberElasticTap(
                pressedScale: 0.88,
                stretchLimit: 10.0,
                stretchIntensity: 0.28,
                borderRadius: BorderRadius.circular(18),
                semanticLabel: 'End call',
                onTap: () {
                  HapticFeedback.heavyImpact();
                  widget.callService.endCall();
                },
                child: Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: const BoxDecoration(
                    color: LiquidGlassTheme.systemRed,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.call_end_rounded,
                    color: Colors.white,
                    size: 14,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildVoiceMiniPlayer(BuildContext context) {
    final peer = widget.callService.activePeer;
    final peerName = peer?.name ?? widget.callService.incomingCallerName ?? 'Tap Send Peer';
    final durationStr = _formatDuration(widget.callService.callDurationSeconds);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Row(
        children: [
          Stack(
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: LiquidGlassTheme.graphiteSurface,
                  border: Border.all(color: LiquidGlassTheme.systemGreen, width: 1.5),
                ),
                child: Text(
                  peerName.isNotEmpty ? peerName[0].toUpperCase() : '?',
                  style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
              Positioned(
                bottom: 0,
                right: 0,
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: LiquidGlassTheme.systemGreen,
                    shape: BoxShape.circle,
                    border: Border.all(color: LiquidGlassTheme.elevatedObsidian, width: 1.5),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  peerName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 2),
                Text(
                  widget.callService.state == CallState.connected ? durationStr : 'Calling...',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.72),
                    fontSize: 11,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          RubberElasticTap(
            pressedScale: 0.88,
            stretchLimit: 10.0,
            stretchIntensity: 0.28,
            borderRadius: BorderRadius.circular(18),
            semanticLabel: 'Mute toggle',
            onTap: () {
              HapticFeedback.selectionClick();
              widget.callService.toggleMute();
            },
            child: Container(
              width: 32,
              height: 32,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: widget.callService.isMuted
                    ? LiquidGlassTheme.systemRed
                    : Colors.white.withValues(alpha: 0.14),
                shape: BoxShape.circle,
              ),
              child: Icon(
                widget.callService.isMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                color: Colors.white,
                size: 15,
              ),
            ),
          ),
          const SizedBox(width: 8),
          RubberElasticTap(
            pressedScale: 0.88,
            stretchLimit: 10.0,
            stretchIntensity: 0.28,
            borderRadius: BorderRadius.circular(18),
            semanticLabel: 'End call',
            onTap: () {
              HapticFeedback.heavyImpact();
              widget.callService.endCall();
            },
            child: Container(
              width: 32,
              height: 32,
              alignment: Alignment.center,
              decoration: const BoxDecoration(
                color: LiquidGlassTheme.systemRed,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.call_end_rounded,
                color: Colors.white,
                size: 15,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
