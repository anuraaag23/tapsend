import 'dart:io';
import 'dart:math' as math;
import 'package:camera/camera.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../models/peer_device.dart';
import '../../services/call_service.dart';
import '../../services/native_audio_service.dart';
import '../../theme/ios_animated_icons.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/responsive_layout.dart';
import '../../theme/rubber_elastic.dart';
import '../widgets/liquid_glass_context_menu.dart';
import '../widgets/liquid_glass_toast_overlay.dart';

/// Clamps any floating video preview position strictly inside the safe screen bounds
/// so it can be parked anywhere on screen without ever escaping viewport edges.
Offset clampPipPosition({
  required Offset desired,
  required Size screenSize,
  required EdgeInsets safePadding,
  required Size pipSize,
  double edgeMargin = 12.0,
}) {
  final minX = safePadding.left + edgeMargin;
  final maxX = math.max(
    minX,
    screenSize.width - pipSize.width - safePadding.right - edgeMargin,
  );
  final minY = safePadding.top + edgeMargin;
  final maxY = math.max(
    minY,
    screenSize.height - pipSize.height - safePadding.bottom - edgeMargin,
  );
  return Offset(
    desired.dx.clamp(minX, maxX),
    desired.dy.clamp(minY, maxY),
  );
}

class CallScreen extends StatefulWidget {
  final CallService callService;
  final PeerDevice? peer;

  const CallScreen({
    super.key,
    required this.callService,
    this.peer,
  });

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> with SingleTickerProviderStateMixin {
  late AnimationController _pulseController;
  bool _hasPermission = false;

  // Free-draggable normalized PiP coordinates [0..1] inside safe screen bounds.
  // Preserves wherever the user drops the preview across rotations/resizes without corner-snapping.
  final ValueNotifier<Offset> _pipNormPos = ValueNotifier<Offset>(const Offset(1.0, 0.16));
  bool _isDraggingPip = false;
  bool _isPipExpanded = false;
  bool _isSwapped = false;
  BoxFit _remoteVideoFit = BoxFit.contain;
  bool _isInPip = false;

  // Immersive UI: Controls Visibility & Motion State
  bool _showControls = true;
  bool _popScheduled = false;
  double _flipTurns = 0.0;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 2),
    )..repeat(reverse: true);

    NativeAudioService.onPipModeChanged = (inPip) {
      if (mounted) {
        setState(() {
          _isInPip = inPip;
          if (inPip) {
            _showControls = false;
          }
        });
      }
    };

    if (widget.callService.isVideo) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _initCameraAndPermissions();
        }
      });
    } else if (Platform.isAndroid || Platform.isIOS) {
      [
        Permission.microphone,
        if (Platform.isAndroid) Permission.bluetoothConnect,
      ].request().then((statuses) {
        if (statuses[Permission.microphone]?.isGranted == true) {
          widget.callService.restartAudioIfConnected();
        } else if (mounted) {
          LiquidGlassToastController.instance.showError(
            'Microphone Permission Needed',
            subtitle: 'Allow Microphone access so the other person can hear you.',
          );
        }
        widget.callService.refreshAudioOutputs();
      }).catchError((_) {});
    }
  }

  Future<void> _initCameraAndPermissions() async {
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        final statuses = await [
          Permission.camera,
          Permission.microphone,
          if (Platform.isAndroid) Permission.bluetoothConnect,
        ].request();
        if (statuses[Permission.microphone]?.isGranted == true) {
          widget.callService.restartAudioIfConnected();
        } else if (mounted) {
          LiquidGlassToastController.instance.showError(
            'Microphone Permission Needed',
            subtitle: 'Allow Microphone access so the other person can hear you.',
          );
        }
        if (statuses[Permission.camera]?.isGranted != true) {
          if (mounted) setState(() => _hasPermission = false);
          return;
        }
      }
      _hasPermission = true;

      if (!mounted) return;
      final isLandscape = ResponsiveLayout.isLandscape(context);
      await widget.callService.initCamera(isLandscape: isLandscape);
      if (mounted) setState(() {});
    } catch (e) {
      debugPrint('CallScreen camera initialization error: $e');
    }
  }

  Future<void> _flipCamera() async {
    HapticFeedback.selectionClick();
    setState(() => _flipTurns += 0.5);
    final isLandscape = ResponsiveLayout.isLandscape(context);
    final switched = await widget.callService.flipCamera(isLandscape: isLandscape);
    if (!switched && mounted) {
      LiquidGlassToastController.instance.showInfo(
        'Single Camera',
        subtitle: 'Only 1 camera is available on this device.',
      );
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    NativeAudioService.onPipModeChanged = null;
    _pipNormPos.dispose();
    _pulseController.dispose();
    super.dispose();
  }

  Size _getPipDimensions(BuildContext context) {
    final screenSize = MediaQuery.sizeOf(context);
    final isLandscape = ResponsiveLayout.isLandscape(context);
    final formFactor = ResponsiveLayout.formFactorOf(context);
    final scaleBoost = _isPipExpanded ? 1.28 : 1.0;

    double pipAspectRatio;
    if (_isSwapped) {
      final frame = widget.callService.remoteVideoFrame.value;
      if (frame?.uprightAspectRatio != null) {
        pipAspectRatio = frame!.uprightAspectRatio!;
      } else if (frame != null) {
        pipAspectRatio = (frame.quarterTurns % 2 == 1) ? (9.0 / 16.0) : (16.0 / 9.0);
      } else {
        pipAspectRatio = isLandscape ? (16.0 / 9.0) : (9.0 / 16.0);
      }
    } else {
      final ctrl = widget.callService.cameraController;
      if (Platform.isWindows && widget.callService.isWindowsNativeCameraActive) {
        pipAspectRatio = widget.callService.localPreviewAspectRatio;
      } else if (ctrl != null && ctrl.value.isInitialized && ctrl.value.aspectRatio > 0.1) {
        final raw = ctrl.value.aspectRatio;
        final isMobile = Platform.isAndroid || Platform.isIOS;
        pipAspectRatio = (!isMobile || isLandscape) ? raw : (1.0 / raw);
      } else {
        pipAspectRatio = isLandscape ? (16.0 / 9.0) : (9.0 / 16.0);
      }
    }

    pipAspectRatio = pipAspectRatio.clamp(0.45, 2.2);
    final isWidePreview = pipAspectRatio >= 1.0;

    final double baseShortSide = switch (formFactor) {
      AppFormFactor.compactPhone => 104.0,
      AppFormFactor.phone => 118.0,
      AppFormFactor.tablet => 156.0,
      AppFormFactor.desktop => 186.0,
    } * scaleBoost;

    double pipWidth = isWidePreview ? baseShortSide * pipAspectRatio : baseShortSide;
    double pipHeight = pipWidth / pipAspectRatio;

    // Never allow PiP to exceed comfortable viewport bounds on any screen shape
    final maxW = screenSize.width * (isLandscape ? 0.34 : 0.44);
    final maxH = screenSize.height * (isLandscape ? 0.46 : 0.34);
    if (pipWidth > maxW) {
      pipWidth = maxW;
      pipHeight = pipWidth / pipAspectRatio;
    }
    if (pipHeight > maxH) {
      pipHeight = maxH;
      pipWidth = pipHeight * pipAspectRatio;
    }

    return Size(
      pipWidth.clamp(78.0, maxW.clamp(78.0, 420.0)),
      pipHeight.clamp(78.0, maxH.clamp(78.0, 420.0)),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_isInPip) {
      return Scaffold(
        backgroundColor: LiquidGlassTheme.obsidianPine,
        body: Center(
          child: _isSwapped
              ? _buildLocalCameraPreview(fit: BoxFit.cover)
              : ValueListenableBuilder<RemoteVideoFrame?>(
                  valueListenable: widget.callService.remoteVideoFrame,
                  builder: (context, frame, _) {
                    if (frame != null && frame.bytes.isNotEmpty) {
                      return _buildRemoteVideoWidget(frame, fit: BoxFit.cover);
                    }
                    return _buildLocalCameraPreview(fit: BoxFit.cover);
                  },
                ),
        ),
      );
    }

    final screenSize = MediaQuery.sizeOf(context);
    final safePadding = MediaQuery.paddingOf(context);
    final isLandscape = ResponsiveLayout.isLandscape(context);
    final isWide = ResponsiveLayout.isWide(context);
    final pipSize = _getPipDimensions(context);

    const edgeMargin = 12.0;
    final double minX = safePadding.left + edgeMargin;
    final double maxX = math.max(minX, screenSize.width - pipSize.width - safePadding.right - edgeMargin);
    final double minY = safePadding.top + edgeMargin;
    final double maxY = math.max(minY, screenSize.height - pipSize.height - safePadding.bottom - edgeMargin);
    final spanX = math.max(0.0, maxX - minX);
    final spanY = math.max(0.0, maxY - minY);

    Offset computePipPos(Offset norm) => Offset(
          minX + norm.dx.clamp(0.0, 1.0) * spanX,
          minY + norm.dy.clamp(0.0, 1.0) * spanY,
        );

    return AnimatedBuilder(
      animation: widget.callService,
      builder: (context, _) {
        final state = widget.callService.state;
        final peer = widget.peer ?? widget.callService.activePeer;
        final isVideo = widget.callService.isVideo;
        final isConnected = state == CallState.connected;
        final isIncoming = state == CallState.incoming;
        final peerName = peer?.name ?? widget.callService.incomingCallerName ?? 'Tap Send Peer';

        // Pause idle avatar pulse animation while live connected video fills the stage
        final shouldPulse = !(isConnected && isVideo && widget.callService.isVideoEnabled);
        if (shouldPulse && !_pulseController.isAnimating) {
          _pulseController.repeat(reverse: true);
        } else if (!shouldPulse && _pulseController.isAnimating) {
          _pulseController.stop();
        }

        if (state == CallState.ended && !_popScheduled) {
          _popScheduled = true;
          final myRoute = ModalRoute.of(context);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            final nav = Navigator.of(context);
            if (myRoute != null && myRoute.isActive) {
              nav.removeRoute(myRoute);
            } else if (nav.canPop()) {
              nav.pop();
            }
          });
        } else if (state != CallState.ended) {
          _popScheduled = false;
        }

        final dockMaxWidth = isWide ? 480.0 : double.infinity;

        return PopScope(
          canPop: true,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop &&
                widget.callService.state != CallState.idle &&
                widget.callService.state != CallState.ended) {
              widget.callService.minimizeCall();
            }
          },
          child: Theme(
            data: LiquidGlassTheme.getDarkTheme(LiquidGlassTheme.activeAccentKey),
            child: Scaffold(
              backgroundColor: LiquidGlassTheme.obsidianBlack,
              body: GestureDetector(
                onTap: () {
                  if (isConnected) {
                    setState(() => _showControls = !_showControls);
                  }
                },
                behavior: HitTestBehavior.opaque,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // 1. Live Video Stage or Ambient Light Canvas
                    RepaintBoundary(
                      child: _buildFullScreenFeed(isVideo, isConnected, peerName, peer, state),
                    ),

                    // 2. Smooth cinema edge vignettes
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: 155,
                      child: IgnorePointer(
                        child: AnimatedOpacity(
                          opacity: (_showControls || isIncoming) ? 1.0 : 0.0,
                          duration: const Duration(milliseconds: 240),
                          curve: const Cubic(0.22, 1.0, 0.36, 1.0),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.black.withValues(alpha: 0.62),
                                  Colors.transparent,
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: 0,
                      left: 0,
                      right: 0,
                      height: 195,
                      child: IgnorePointer(
                        child: AnimatedOpacity(
                          opacity: (_showControls || isIncoming) ? 1.0 : 0.0,
                          duration: const Duration(milliseconds: 240),
                          curve: const Cubic(0.22, 1.0, 0.36, 1.0),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.bottomCenter,
                                end: Alignment.topCenter,
                                colors: [
                                  Colors.black.withValues(alpha: 0.72),
                                  Colors.transparent,
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),

                    // 3. FLOATING TOP LIQUID GLASS HEADER CAPSULE (animated slide + fade)
                    Positioned(
                      top: safePadding.top + 10,
                      left: 14,
                      right: 14,
                      child: IgnorePointer(
                        ignoring: !(_showControls || isIncoming),
                        child: AnimatedSlide(
                          offset: (_showControls || isIncoming)
                              ? Offset.zero
                              : const Offset(0, -0.35),
                          duration: const Duration(milliseconds: 280),
                          curve: const Cubic(0.22, 1.0, 0.36, 1.0),
                          child: AnimatedOpacity(
                            opacity: (_showControls || isIncoming) ? 1.0 : 0.0,
                            duration: const Duration(milliseconds: 220),
                            curve: Curves.easeOutCubic,
                            child: Center(
                              child: ConstrainedBox(
                                constraints: BoxConstraints(maxWidth: isWide ? 660.0 : double.infinity),
                                child: RepaintBoundary(
                                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildTopHeaderPill(peerName, peer, isVideo, isConnected, state),
                      if (isVideo && isConnected)
                        ValueListenableBuilder<String>(
                          valueListenable: widget.callService.liveQualityLabel,
                          builder: (context, label, _) {
                            if (label.isEmpty) return const SizedBox.shrink();
                            return Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                                decoration: BoxDecoration(
                                  color: LiquidGlassTheme.obsidianPine.withValues(alpha: 0.72),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: LiquidGlassTheme.sageLeaf.withValues(alpha: 0.42),
                                  ),
                                ),
                                child: Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: LiquidGlassTheme.sageLeaf,
                                    fontFeatures: [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),

                    // 4. FLOATING BOTTOM LIQUID GLASS CONTROLS DOCK (animated slide + fade)
                    Positioned(
                      bottom: safePadding.bottom + (isLandscape ? 12 : 18),
                      left: 16,
                      right: 16,
                      child: IgnorePointer(
                        ignoring: !(_showControls || isIncoming),
                        child: AnimatedSlide(
                          offset: (_showControls || isIncoming)
                              ? Offset.zero
                              : const Offset(0, 0.38),
                          duration: const Duration(milliseconds: 280),
                          curve: const Cubic(0.22, 1.0, 0.36, 1.0),
                          child: AnimatedOpacity(
                            opacity: (_showControls || isIncoming) ? 1.0 : 0.0,
                            duration: const Duration(milliseconds: 220),
                            curve: Curves.easeOutCubic,
                            child: Center(
                              child: ConstrainedBox(
                                constraints: BoxConstraints(maxWidth: dockMaxWidth),
                                child: RepaintBoundary(
                                  child: isIncoming
                                      ? _buildIncomingControls(isVideo)
                                      : _buildActiveControls(isVideo, isConnected),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),

                    // 5. FREE-DRAGGABLE ADAPTIVE SELF/PEER PREVIEW (stays anywhere on screen)
                    if (isVideo && isConnected)
                      Positioned.fill(
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: AnimatedBuilder(
                            animation: _pipNormPos,
                            child: _buildSelfVideoPip(pipSize),
                            builder: (context, pipChild) {
                              final pipPos = computePipPos(_pipNormPos.value);
                              return Transform.translate(
                                offset: pipPos,
                                child: RepaintBoundary(
                                  child: GestureDetector(
                                    onPanStart: (_) => setState(() => _isDraggingPip = true),
                                    onPanUpdate: (details) {
                                      final cur = computePipPos(_pipNormPos.value);
                                      final next = clampPipPosition(
                                        desired: Offset(
                                          cur.dx + details.delta.dx,
                                          cur.dy + details.delta.dy,
                                        ),
                                        screenSize: screenSize,
                                        safePadding: safePadding,
                                        pipSize: pipSize,
                                        edgeMargin: edgeMargin,
                                      );
                                      _pipNormPos.value = Offset(
                                        spanX > 0 ? ((next.dx - minX) / spanX).clamp(0.0, 1.0) : 0.5,
                                        spanY > 0 ? ((next.dy - minY) / spanY).clamp(0.0, 1.0) : 0.5,
                                      );
                                    },
                                    onPanEnd: (_) => setState(() => _isDraggingPip = false),
                                    onPanCancel: () => setState(() => _isDraggingPip = false),
                                    onTap: () {
                                      HapticFeedback.selectionClick();
                                      setState(() => _isSwapped = !_isSwapped);
                                    },
                                    child: AnimatedScale(
                                      scale: _isDraggingPip ? 1.04 : 1.0,
                                      duration: const Duration(milliseconds: 140),
                                      curve: Curves.easeOutCubic,
                                      child: pipChild,
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildRemoteVideoWidget(RemoteVideoFrame frame, {BoxFit fit = BoxFit.cover}) {
    Widget video = Image.memory(
      frame.bytes,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
    );

    if (frame.quarterTurns != 0) {
      video = RotatedBox(
        quarterTurns: frame.quarterTurns % 4,
        child: video,
      );
    }

    return SizedBox.expand(
      child: FittedBox(
        fit: fit,
        clipBehavior: Clip.hardEdge,
        child: video,
      ),
    );
  }

  Widget _buildLocalCameraPreview({BoxFit fit = BoxFit.cover}) {
    final isWinNative =
        Platform.isWindows && widget.callService.isWindowsNativeCameraActive;
    final controller = widget.callService.cameraController;
    final cameraUnavailable = isWinNative
        ? (!widget.callService.isCameraInitialized ||
            !widget.callService.isVideoEnabled)
        : (!widget.callService.isCameraInitialized ||
            controller == null ||
            !controller.value.isInitialized ||
            !widget.callService.isVideoEnabled);
    if (cameraUnavailable) {
      return ColoredBox(
        color: LiquidGlassTheme.elevatedObsidian,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.videocam_off_rounded, color: LiquidGlassTheme.systemOrange, size: 26),
              const SizedBox(height: 6),
              Text(
                'Camera Off',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.72),
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (isWinNative) {
      return ValueListenableBuilder<Uint8List?>(
        valueListenable: widget.callService.localPreviewFrame,
        builder: (context, bytes, _) {
          if (bytes == null || bytes.isEmpty) {
            return const ColoredBox(color: LiquidGlassTheme.elevatedObsidian);
          }
          return ClipRect(
            child: Transform.flip(
              flipX: true,
              child: Image.memory(
                bytes,
                fit: fit,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
              ),
            ),
          );
        },
      );
    }

    final safeController = controller!;
    final isLandscape = ResponsiveLayout.isLandscape(context);
    final rawAspect = safeController.value.aspectRatio > 0.1 ? safeController.value.aspectRatio : (16.0 / 9.0);
    final isMobile = Platform.isAndroid || Platform.isIOS;
    final displayAspect = (!isMobile || isLandscape) ? rawAspect : (1.0 / rawAspect);

    return ClipRect(
      child: SizedBox.expand(
        child: FittedBox(
          fit: fit,
          child: SizedBox(
            width: 1000.0 * displayAspect,
            height: 1000.0,
            child: CameraPreview(safeController),
          ),
        ),
      ),
    );
  }

  Widget _buildFullScreenFeed(
    bool isVideo,
    bool isConnected,
    String peerName,
    PeerDevice? peer,
    CallState state,
  ) {
    if (isVideo && isConnected) {
      final Widget content = AnimatedSwitcher(
        duration: const Duration(milliseconds: 260),
        switchInCurve: const Cubic(0.22, 1.0, 0.36, 1.0),
        switchOutCurve: Curves.easeInCubic,
        transitionBuilder: (child, anim) => FadeTransition(
          opacity: anim,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.97, end: 1.0).animate(anim),
            child: child,
          ),
        ),
        child: KeyedSubtree(
          key: ValueKey<String>(_isSwapped ? 'stage_local' : 'stage_remote'),
          child: _isSwapped
              ? _buildLocalCameraPreview(fit: _remoteVideoFit)
              : ValueListenableBuilder<RemoteVideoFrame?>(
                  valueListenable: widget.callService.remoteVideoFrame,
                  builder: (context, frame, _) {
                    if (frame != null && frame.bytes.isNotEmpty) {
                      return _buildRemoteVideoWidget(frame, fit: _remoteVideoFit);
                    }
                    return _buildAmbientCallingView(
                      peerName,
                      peer,
                      isConnected,
                      state,
                      isVideo: true,
                      isCameraOff: true,
                    );
                  },
                ),
        ),
      );

      return GestureDetector(
        onDoubleTap: () {
          setState(() {
            _remoteVideoFit = _remoteVideoFit == BoxFit.contain ? BoxFit.cover : BoxFit.contain;
          });
          HapticFeedback.selectionClick();
        },
        child: content,
      );
    }

    return _buildAmbientCallingView(peerName, peer, isConnected, state, isVideo: isVideo);
  }

  Widget _buildAmbientCallingView(
    String peerName,
    PeerDevice? peer,
    bool isConnected,
    CallState state, {
    bool isVideo = false,
    bool isCameraOff = false,
  }) {
    final accent = isCameraOff
        ? LiquidGlassTheme.systemOrange
        : (isConnected ? LiquidGlassTheme.systemGreen : LiquidGlassTheme.primary);

    return LiquidGlassBackdropCanvas(
      accentColor: accent,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _pulseController,
                  child: LiquidGlassSurface(
                    width: 108,
                    height: 108,
                    borderRadius: 54,
                    glassStrength: 0.72,
                    liveBlur: false,
                    tintColor: accent.withValues(alpha: 0.25),
                    accentWetColor: accent,
                    child: Center(
                      child: ClipOval(
                        child: Image.asset(
                          'assets/images/app_logo.png',
                          width: 54,
                          height: 54,
                          fit: BoxFit.cover,
                          errorBuilder: (context, error, stackTrace) => Icon(
                            isCameraOff
                                ? Icons.videocam_off_rounded
                                : (peer?.platformIcon ??
                                    (isVideo ? CupertinoIcons.videocam_fill : CupertinoIcons.phone_fill)),
                            size: 42,
                            color: LiquidGlassTheme.mintMist,
                          ),
                        ),
                      ),
                    ),
                  ),
                  builder: (context, child) {
                    final v = _pulseController.value;
                    final scale = 1.0 + (v * 0.06);
                    final ring1 = 1.08 + v * 0.34;
                    final ring2 = 1.02 + ((v + 0.5) % 1.0) * 0.44;
                    return SizedBox(
                      width: 168,
                      height: 168,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Transform.scale(
                            scale: ring2,
                            child: Container(
                              width: 108,
                              height: 108,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: accent.withValues(alpha: 0.26 * (1.0 - ((v + 0.5) % 1.0))),
                                  width: 1.6,
                                ),
                              ),
                            ),
                          ),
                          Transform.scale(
                            scale: ring1,
                            child: Container(
                              width: 108,
                              height: 108,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: accent.withValues(alpha: 0.14 * (1.0 - v)),
                                border: Border.all(
                                  color: accent.withValues(alpha: 0.34 * (1.0 - v)),
                                  width: 1.6,
                                ),
                              ),
                            ),
                          ),
                          Transform.scale(scale: scale, child: child),
                        ],
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 22),
              Text(
                peerName,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w800,
                  color: LiquidGlassTheme.mintMist,
                  letterSpacing: -0.5,
                ),
              ),
              const SizedBox(height: 10),
              LiquidGlassSurface(
                borderRadius: 18,
                glassStrength: 0.60,
                liveBlur: false,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                accentWetColor: accent,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      isCameraOff ? 'Peer camera is turned off' : _getStatusText(state),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: isCameraOff ? LiquidGlassTheme.sageLeaf : LiquidGlassTheme.mintMist,
                      ),
                    ),
                  ],
                ),
              ),
              if (isVideo && isConnected && !_hasPermission) ...[
                const SizedBox(height: 18),
                LiquidGlassTapButton(
                  onTap: _initCameraAndPermissions,
                  height: 44,
                  borderRadius: 22,
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  tintColor: LiquidGlassTheme.emeraldSpruce.withValues(alpha: 0.45),
                  accentWetColor: LiquidGlassTheme.sageLeaf,
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(CupertinoIcons.camera_fill, color: LiquidGlassTheme.mintMist, size: 16),
                      SizedBox(width: 8),
                      Text(
                        'Grant Camera Permission',
                        style: TextStyle(
                          color: LiquidGlassTheme.mintMist,
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTopHeaderPill(
    String peerName,
    PeerDevice? peer,
    bool isVideo,
    bool isConnected,
    CallState state,
  ) {
    final compact = MediaQuery.sizeOf(context).width < 380;
    return LiquidGlassSurface(
      borderRadius: 28,
      glassStrength: 0.68,
      liveBlur: false,
      padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 14, vertical: 8),
      accentWetColor: isConnected ? LiquidGlassTheme.sageLeaf : LiquidGlassTheme.emeraldSpruce,
      child: Row(
        children: [
          LiquidGlassTapButton(
            onTap: () {
              if (Navigator.of(context).canPop()) {
                widget.callService.minimizeCall();
                Navigator.of(context).pop();
              } else {
                widget.callService.minimizeCall();
                Navigator.of(context, rootNavigator: true).maybePop();
              }
            },
            width: 40,
            height: 40,
            borderRadius: 20,
            semanticLabel: 'Minimize call',
            child: Transform.translate(
              offset: const Offset(0, 1),
              child: const Icon(CupertinoIcons.chevron_down, color: LiquidGlassTheme.mintMist, size: 18),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        peerName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 14 : 15,
                          fontWeight: FontWeight.w800,
                          color: LiquidGlassTheme.mintMist,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: isConnected ? LiquidGlassTheme.systemGreen : LiquidGlassTheme.systemBlue,
                        shape: BoxShape.circle,
                      ),
                    ),
                    if (widget.callService.isRemoteMuted) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: LiquidGlassTheme.mintMist.withValues(alpha: 0.22),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.mic_slash_fill, size: 10, color: LiquidGlassTheme.mintMist),
                            SizedBox(width: 3),
                            Text(
                              'Muted',
                              style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: LiquidGlassTheme.mintMist),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
                Text(
                  isConnected
                      ? widget.callService.formattedDuration
                      : (isVideo ? 'Tap Send Video Call' : 'Tap Send Voice Call'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white.withValues(alpha: 0.78),
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          if (!compact)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: LiquidGlassTheme.emeraldSpruce.withValues(alpha: 0.40),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: LiquidGlassTheme.sageLeaf.withValues(alpha: 0.55)),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IOSAnimatedIcon(
                    kind: IOSSymbolKind.lockShield,
                    size: 12,
                    color: LiquidGlassTheme.sageLeaf,
                    active: true,
                    isDark: true,
                  ),
                  SizedBox(width: 4),
                  Text(
                    'P2P LAN',
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: LiquidGlassTheme.mintMist),
                  ),
                ],
              ),
            ),
          if (widget.callService.selectedAudioOutput == 'bluetooth' &&
              widget.callService.activeBluetoothDeviceName != null) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: LiquidGlassTheme.darkPine.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: LiquidGlassTheme.sageLeaf.withValues(alpha: 0.55)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const IOSAnimatedIcon(
                    kind: IOSSymbolKind.bluetooth,
                    size: 13,
                    color: LiquidGlassTheme.sageLeaf,
                    active: true,
                    isDark: true,
                  ),
                  const SizedBox(width: 4),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: compact ? 58 : 90),
                    child: Text(
                      widget.callService.activeBluetoothDeviceName!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: LiquidGlassTheme.mintMist),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSelfVideoPip(Size pipSize) {
    final isWidePip = pipSize.width >= 150;
    final expandBtnSize = isWidePip ? 38.0 : 34.0;
    final flipBtnSize = isWidePip ? 42.0 : 38.0;

    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.88, end: 1.0),
      duration: const Duration(milliseconds: 280),
      curve: const Cubic(0.22, 1.0, 0.36, 1.0),
      builder: (context, enterScale, child) => Transform.scale(
        scale: enterScale,
        child: child,
      ),
      child: AnimatedContainer(
        duration: _isDraggingPip ? Duration.zero : const Duration(milliseconds: 260),
        curve: const Cubic(0.22, 1.0, 0.36, 1.0),
        width: pipSize.width,
        height: pipSize.height,
        child: LiquidGlassSurface(
          width: pipSize.width,
          height: pipSize.height,
          borderRadius: 20,
          glassStrength: 0.55,
          liveBlur: false,
          interactive: _isDraggingPip ? 0.85 : 0.15,
          accentWetColor: _isDraggingPip ? LiquidGlassTheme.sageLeaf : LiquidGlassTheme.emeraldSpruce,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(19),
            child: Stack(
              fit: StackFit.expand,
              children: [
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  child: KeyedSubtree(
                    key: ValueKey<String>(_isSwapped ? 'pip_remote' : 'pip_local'),
                    child: _isSwapped
                        ? ValueListenableBuilder<RemoteVideoFrame?>(
                            valueListenable: widget.callService.remoteVideoFrame,
                            builder: (context, frame, _) {
                              if (frame != null && frame.bytes.isNotEmpty) {
                                return _buildRemoteVideoWidget(frame, fit: BoxFit.cover);
                              }
                              return const ColoredBox(
                                color: LiquidGlassTheme.elevatedObsidian,
                                child: Center(
                                  child: Icon(Icons.videocam_off_rounded, color: LiquidGlassTheme.systemOrange, size: 26),
                                ),
                              );
                            },
                          )
                        : _buildLocalCameraPreview(fit: BoxFit.cover),
                  ),
                ),

                // Resize PiP toggle button top-left inside PiP
                Positioned(
                  top: 6,
                  left: 6,
                  child: RubberElasticTap(
                    pressedScale: 0.86,
                    stretchLimit: 10.0,
                    stretchIntensity: 0.28,
                    borderRadius: BorderRadius.circular(expandBtnSize / 2),
                    semanticLabel: _isPipExpanded ? 'Shrink preview' : 'Expand preview',
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _isPipExpanded = !_isPipExpanded);
                    },
                    child: Container(
                      width: expandBtnSize,
                      height: expandBtnSize,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: LiquidGlassTheme.obsidianPine.withValues(alpha: 0.72),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: LiquidGlassTheme.mintMist.withValues(alpha: 0.36),
                          width: 1.1,
                        ),
                      ),
                      child: Icon(
                        _isPipExpanded
                            ? CupertinoIcons.arrow_down_right_arrow_up_left
                            : CupertinoIcons.arrow_up_left_arrow_down_right,
                        color: LiquidGlassTheme.mintMist,
                        size: isWidePip ? 16 : 14,
                      ),
                    ),
                  ),
                ),

                // Large easy-tap Flip camera button top-right inside PiP with spring spin
                Positioned(
                  top: 6,
                  right: 6,
                  child: RubberElasticTap(
                    pressedScale: 0.85,
                    stretchLimit: 12.0,
                    stretchIntensity: 0.30,
                    borderRadius: BorderRadius.circular(flipBtnSize / 2),
                    semanticLabel: 'Switch camera',
                    onTap: _flipCamera,
                    child: Container(
                      width: flipBtnSize,
                      height: flipBtnSize,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: LiquidGlassTheme.emeraldSpruce.withValues(alpha: 0.80),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: LiquidGlassTheme.mintMist.withValues(alpha: 0.48),
                          width: 1.25,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.32),
                            blurRadius: 8,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: AnimatedRotation(
                        turns: _flipTurns,
                        duration: const Duration(milliseconds: 360),
                        curve: Curves.easeOutBack,
                        child: Icon(
                          CupertinoIcons.camera_rotate_fill,
                          color: LiquidGlassTheme.mintMist,
                          size: isWidePip ? 21 : 19,
                        ),
                      ),
                    ),
                  ),
                ),

                // Role badge bottom-left
                Positioned(
                  bottom: 6,
                  left: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(
                      color: LiquidGlassTheme.obsidianPine.withValues(alpha: 0.62),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _isSwapped ? CupertinoIcons.person_fill : CupertinoIcons.videocam_fill,
                          color: LiquidGlassTheme.systemGreen,
                          size: 10,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _isSwapped ? 'Peer' : 'You',
                          style: const TextStyle(color: LiquidGlassTheme.mintMist, fontSize: 9.5, fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildActiveControls(bool isVideo, bool isConnected) {
    final isMuted = widget.callService.isMuted;
    final isVideoEnabled = widget.callService.isVideoEnabled;

    return LiquidGlassSurface(
      borderRadius: 34,
      glassStrength: 0.72,
      liveBlur: false,
      clipBehavior: Clip.none,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _buildControlCircleButton(
              semanticLabel: isMuted ? 'Unmute mic' : 'Mute mic',
              isAlert: isMuted,
              onTap: widget.callService.toggleMute,
              child: Icon(
                isMuted ? CupertinoIcons.mic_slash_fill : CupertinoIcons.mic_fill,
                color: LiquidGlassTheme.mintMist,
                size: 21,
              ),
            ),
            if (isVideo) ...[
              const SizedBox(width: 10),
              _buildControlCircleButton(
                semanticLabel: isVideoEnabled ? 'Turn off camera' : 'Turn on camera',
                isAlert: !isVideoEnabled,
                onTap: () {
                  widget.callService.toggleCamera();
                  if (widget.callService.isVideoEnabled && !widget.callService.isCameraInitialized) {
                    _initCameraAndPermissions();
                  }
                },
                child: IOSAnimatedIcon(
                  kind: IOSSymbolKind.video,
                  color: LiquidGlassTheme.mintMist,
                  size: 21,
                  active: isVideoEnabled,
                  isDark: true,
                ),
              ),
              const SizedBox(width: 10),
              LiquidGlassTapButton(
                onTap: _flipCamera,
                width: 54,
                height: 54,
                borderRadius: 27,
                stretchLimit: 16.0,
                stretchIntensity: 0.32,
                semanticLabel: 'Switch camera',
                tintColor: LiquidGlassTheme.emeraldSpruce.withValues(alpha: 0.45),
                accentWetColor: LiquidGlassTheme.sageLeaf,
                child: AnimatedRotation(
                  turns: _flipTurns,
                  duration: const Duration(milliseconds: 360),
                  curve: Curves.easeOutBack,
                  child: const Icon(
                    CupertinoIcons.camera_rotate_fill,
                    color: LiquidGlassTheme.mintMist,
                    size: 24,
                  ),
                ),
              ),
            ],
            const SizedBox(width: 10),
            _buildControlCircleButton(
              semanticLabel: 'Audio output',
              isHighlighted: widget.callService.selectedAudioOutput != 'earpiece',
              onTap: () => _showAudioOutputSelector(context),
              onLongPress: () => _showAudioOutputSelector(context),
              child: widget.callService.selectedAudioOutput == 'bluetooth'
                  ? const IOSAnimatedIcon(
                      kind: IOSSymbolKind.bluetooth,
                      color: LiquidGlassTheme.mintMist,
                      size: 21,
                      active: true,
                      isDark: true,
                    )
                  : Icon(_getAudioIcon(widget.callService.selectedAudioOutput), color: LiquidGlassTheme.mintMist, size: 21),
            ),
            const SizedBox(width: 10),
            LiquidGlassTapButton(
              onTap: () {
                HapticFeedback.heavyImpact();
                widget.callService.endCall();
              },
              width: 58,
              height: 50,
              borderRadius: 25,
              semanticLabel: 'End call',
              tintColor: LiquidGlassTheme.systemRed,
              accentWetColor: LiquidGlassTheme.systemRed,
              child: Transform.translate(
                offset: const Offset(0, -0.5),
                child: const Icon(CupertinoIcons.phone_down_fill, color: Colors.white, size: 26),
              ),
            ),
          ],
        ),
      ),
    );
  }

  IconData _getAudioIcon(String type) {
    switch (type) {
      case 'bluetooth':
        return CupertinoIcons.bluetooth;
      case 'wired':
        return CupertinoIcons.headphones;
      case 'earpiece':
        return CupertinoIcons.ear;
      case 'speaker':
      default:
        return CupertinoIcons.speaker_2_fill;
    }
  }

  void _showAudioOutputSelector(BuildContext context) {
    HapticFeedback.selectionClick();
    widget.callService.refreshAudioOutputs();

    showLiquidGlassModalSheet(
      context: context,
      builder: (context) {
        return AnimatedBuilder(
          animation: widget.callService,
          builder: (context, _) {
            final outputs = widget.callService.audioOutputs;
            final current = widget.callService.selectedAudioOutput;

            return Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
              child: LiquidGlassSurface(
                borderRadius: 30,
                glassStrength: 0.78,
                liveBlur: false,
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 22),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 38,
                        height: 4,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.35),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        'Select Audio Output',
                        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: LiquidGlassTheme.mintMist),
                      ),
                      const SizedBox(height: 14),
                      if (outputs.isEmpty) ...[
                        _buildAudioOptionTile(
                          context,
                          id: 'speaker',
                          name: 'Speaker',
                          icon: CupertinoIcons.speaker_2_fill,
                          isSelected: current == 'speaker',
                        ),
                        const SizedBox(height: 10),
                        _buildAudioOptionTile(
                          context,
                          id: 'earpiece',
                          name: 'Phone Earpiece',
                          icon: CupertinoIcons.ear,
                          isSelected: current == 'earpiece',
                        ),
                      ] else ...[
                        for (final out in outputs) ...[
                          _buildAudioOptionTile(
                            context,
                            id: out['id'] as String? ?? 'speaker',
                            name: out['name'] as String? ?? 'Speaker',
                            icon: _getAudioIcon(out['type'] as String? ?? 'speaker'),
                            isSelected: current.isNotEmpty
                                ? (out['id'] == current)
                                : (out['isActive'] == true),
                          ),
                          const SizedBox(height: 10),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildAudioOptionTile(
    BuildContext context, {
    required String id,
    required String name,
    required IconData icon,
    required bool isSelected,
  }) {
    return LiquidGlassTapButton(
      onTap: () {
        widget.callService.selectAudioOutput(id);
        Navigator.pop(context);
      },
      height: 50,
      borderRadius: 18,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      tintColor: isSelected ? LiquidGlassTheme.systemGreen.withValues(alpha: 0.28) : null,
      accentWetColor: isSelected ? LiquidGlassTheme.systemGreen : null,
      child: Row(
        children: [
          Icon(icon, color: isSelected ? LiquidGlassTheme.sageLeaf : LiquidGlassTheme.mintMist, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              name,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                color: isSelected ? LiquidGlassTheme.sageLeaf : LiquidGlassTheme.mintMist,
              ),
            ),
          ),
          if (isSelected)
            const Icon(CupertinoIcons.checkmark_alt_circle_fill, color: LiquidGlassTheme.sageLeaf, size: 20),
        ],
      ),
    );
  }

  Widget _buildControlCircleButton({
    required Widget child,
    required VoidCallback onTap,
    required String semanticLabel,
    bool isAlert = false,
    bool isHighlighted = false,
    VoidCallback? onLongPress,
  }) {
    final Color? tint = isAlert
        ? LiquidGlassTheme.systemRed.withValues(alpha: 0.90)
        : (isHighlighted ? LiquidGlassTheme.systemCyan.withValues(alpha: 0.34) : null);

    return LiquidGlassTapButton(
      onTap: onTap,
      onLongPress: onLongPress,
      width: 48,
      height: 48,
      borderRadius: 24,
      stretchLimit: 16.0,
      stretchIntensity: 0.32,
      semanticLabel: semanticLabel,
      tintColor: tint,
      accentWetColor: isAlert
          ? LiquidGlassTheme.systemRed
          : (isHighlighted ? LiquidGlassTheme.systemCyan : null),
      child: child,
    );
  }

  Widget _buildIncomingControls(bool isVideo) {
    return LiquidGlassSurface(
      borderRadius: 34,
      glassStrength: 0.70,
      liveBlur: false,
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LiquidGlassTapButton(
                onTap: () {
                  HapticFeedback.heavyImpact();
                  widget.callService.rejectCall();
                },
                width: 64,
                height: 64,
                borderRadius: 32,
                semanticLabel: 'Decline call',
                tintColor: LiquidGlassTheme.systemRed,
                accentWetColor: LiquidGlassTheme.systemRed,
                child: Transform.translate(
                  offset: const Offset(0, -0.5),
                  child: const Icon(CupertinoIcons.phone_down_fill, color: Colors.white, size: 28),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Decline',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.84),
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LiquidGlassTapButton(
                onTap: () {
                  HapticFeedback.heavyImpact();
                  widget.callService.answerCall();
                  if (isVideo) {
                    _initCameraAndPermissions();
                  }
                },
                width: 64,
                height: 64,
                borderRadius: 32,
                semanticLabel: 'Accept call',
                tintColor: LiquidGlassTheme.systemGreen,
                accentWetColor: LiquidGlassTheme.systemGreen,
                child: Transform.translate(
                  offset: isVideo ? const Offset(-0.5, 0) : const Offset(0.5, 0.5),
                  child: IOSAnimatedIcon(
                    kind: isVideo ? IOSSymbolKind.video : IOSSymbolKind.phone,
                    color: Colors.white,
                    size: 28,
                    active: true,
                    isDark: true,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              const Text('Accept', style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w700)),
            ],
          ),
        ],
      ),
    );
  }

  String _getStatusText(CallState state) {
    switch (state) {
      case CallState.outgoing:
        return 'Calling...';
      case CallState.incoming:
        return 'Incoming Call...';
      case CallState.connected:
        return widget.callService.formattedDuration;
      case CallState.ended:
        return widget.callService.lastEndReason ?? 'Call Ended';
      case CallState.idle:
        return 'Direct P2P Link';
    }
  }
}
