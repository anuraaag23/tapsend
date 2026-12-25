import 'dart:async';
import 'dart:io';
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import '../models/app_settings.dart';
import '../models/chat_message.dart';
import '../models/peer_device.dart';
import 'native_audio_service.dart';
import 'notification_service.dart';
import 'transfer_service.dart';

enum CallState { idle, outgoing, incoming, connected, ended }

typedef OnCallLogged = void Function(ChatMessage message);

/// Official Camera2 / CameraX upright quarterTurns for raw YUV sensor frames:
/// - Front camera (`isFront == true`): `(sensorOrientation + deviceRotationDegrees) % 360`
/// - Back camera (`isFront == false`): `(sensorOrientation - deviceRotationDegrees + 360) % 360`
int computeCameraQuarterTurns({
  required int sensorOrientation,
  required int deviceRotationDegrees,
  required bool isFront,
}) {
  final rotationDegrees = isFront
      ? (sensorOrientation + deviceRotationDegrees) % 360
      : (sensorOrientation - deviceRotationDegrees + 360) % 360;
  return ((rotationDegrees ~/ 90) % 4 + 4) % 4;
}

/// Parses natural pixel dimensions (width, height) from a JPEG SOF header when available.
({int width, int height})? parseJpegDimensions(Uint8List bytes) {
  if (bytes.length < 12 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
  int i = 2;
  while (i + 8 < bytes.length) {
    if (bytes[i] != 0xFF) {
      i++;
      continue;
    }
    final marker = bytes[i + 1];
    if (marker == 0xD9 || marker == 0xDA) break;
    if (marker == 0x00 || (marker >= 0xD0 && marker <= 0xD8)) {
      i += 2;
      continue;
    }
    if (i + 3 >= bytes.length) break;
    final segmentLen = (bytes[i + 2] << 8) | bytes[i + 3];
    if (segmentLen < 2 || i + 2 + segmentLen > bytes.length) break;
    // SOF0 (0xC0), SOF1 (0xC1), SOF2 (0xC2)
    if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) {
      if (i + 8 < bytes.length) {
        final h = (bytes[i + 5] << 8) | bytes[i + 6];
        final w = (bytes[i + 7] << 8) | bytes[i + 8];
        if (w > 0 && h > 0) return (width: w, height: h);
      }
      break;
    }
    i += 2 + segmentLen;
  }
  return null;
}

/// Parses natural pixel aspect ratio (width / height) from a JPEG SOF header when available.
double? parseJpegAspectRatio(Uint8List bytes) {
  final dims = parseJpegDimensions(bytes);
  if (dims == null || dims.height <= 0) return null;
  return dims.width / dims.height;
}

class RemoteVideoFrame {
  final Uint8List bytes;
  final int quarterTurns;
  final bool isFrontCamera;
  final double? naturalAspectRatio;
  final int? width;
  final int? height;

  const RemoteVideoFrame({
    required this.bytes,
    this.quarterTurns = 0,
    this.isFrontCamera = false,
    this.naturalAspectRatio,
    this.width,
    this.height,
  });

  /// Effective upright display aspect ratio after applying [quarterTurns].
  double? get uprightAspectRatio {
    final base = naturalAspectRatio;
    if (base == null || base <= 0) return null;
    return (quarterTurns % 2 == 1) ? (1.0 / base) : base;
  }
}

class CallService extends ChangeNotifier with WidgetsBindingObserver {
  static CallService? _activeInstance;

  /// Re-applies video resolution/FPS live if a video call is currently active.
  static void notifyQualitySettingsChanged() {
    final active = _activeInstance;
    if (active != null && !active._disposed) {
      unawaited(active.reconfigureCameraQuality());
    }
  }

  final AppSettings settings;
  final TransferService transferService;

  CallState _state = CallState.idle;
  CallState get state => _state;

  PeerDevice? _activePeer;
  PeerDevice? get activePeer => _activePeer;

  String? _incomingCallerName;
  String? get incomingCallerName => _incomingCallerName;

  String? _lastEndReason;
  String? get lastEndReason => _lastEndReason;

  void Function(bool active)? onCallActiveChanged;
  void Function(String reason)? onCallEnded;

  bool _isVideo = false;
  bool get isVideo => _isVideo;

  bool _isMuted = false;
  bool get isMuted => _isMuted;

  bool _isSpeaker = false; // default to earpiece for authentic phone experience
  bool get isSpeaker => _isSpeaker;

  bool _isFrontCamera = true;
  bool get isFrontCamera => _isFrontCamera;

  bool _isVideoEnabled = true;
  bool get isVideoEnabled => _isVideoEnabled;

  bool _isRemoteMuted = false;
  bool get isRemoteMuted => _isRemoteMuted;

  List<Map<String, dynamic>> _audioOutputs = [];
  List<Map<String, dynamic>> get audioOutputs => _audioOutputs;

  String _selectedAudioOutput = 'speaker';
  String get selectedAudioOutput => _selectedAudioOutput;

  String? get activeBluetoothDeviceName {
    final bt = _audioOutputs.firstWhere(
      (o) => o['type'] == 'bluetooth' || o['id'] == 'bluetooth',
      orElse: () => {},
    );
    if (bt.isNotEmpty && bt['name'] != null && (bt['name'] as String).isNotEmpty) {
      return bt['name'] as String;
    }
    return null;
  }

  int _callDurationSeconds = 0;
  int get callDurationSeconds => _callDurationSeconds;

  bool _isMinimized = false;
  bool get isMinimized => _isMinimized;

  void minimizeCall() {
    if (_state != CallState.idle) {
      _isMinimized = true;
      notifyListeners();
    }
  }

  void restoreCall() {
    _isMinimized = false;
    notifyListeners();
  }

  // Live Camera Streaming Architecture (Persists across in-app & background minimization)
  static const MethodChannel _winCameraChannel =
      MethodChannel('com.tapsend.app/win_camera');
  static const EventChannel _winCameraEvents =
      EventChannel('com.tapsend.app/win_camera_events');

  static List<ResolutionPreset> resolutionFallbackOrder(String resolution) {
    switch (resolution) {
      case '1080p':
        return const [
          ResolutionPreset.veryHigh,
          ResolutionPreset.high,
          ResolutionPreset.medium,
        ];
      case '480p':
        return const [
          ResolutionPreset.medium,
          ResolutionPreset.low,
        ];
      default:
        return const [
          ResolutionPreset.high,
          ResolutionPreset.medium,
        ];
    }
  }

  static ({int width, int height}) targetDimensionsForResolution(String resolution) {
    switch (resolution) {
      case '1080p':
        return (width: 1920, height: 1080);
      case '480p':
        return (width: 640, height: 480);
      default:
        return (width: 1280, height: 720);
    }
  }

  static int frameIntervalMsForFps(int fps) {
    if (fps >= 60) return 16;
    if (fps <= 15) return 66;
    return 33;
  }

  static int jpegQualityForResolution(String resolution) {
    switch (resolution) {
      case '1080p':
        return 85;
      case '480p':
        return 80;
      default:
        return 83;
    }
  }

  /// Resolves the actual FPS to request from CameraX so unsupported [60, 60]
  /// ranges never degrade initialization or force fallback tiers.
  static ({int effectiveFps, int? requestFps, int hwMaxFps}) resolveTargetCameraFps({
    required int requestedFps,
    required int hwMaxFps,
    required List<int> supportedExactFps,
  }) {
    final normalized = (requestedFps == 15 || requestedFps == 60) ? requestedFps : 30;
    final safeMax = hwMaxFps > 0 ? hwMaxFps : 0;
    final effective = safeMax > 0 && normalized > safeMax ? safeMax : normalized;
    if (supportedExactFps.isEmpty) {
      return (effectiveFps: effective, requestFps: effective, hwMaxFps: safeMax);
    }
    if (supportedExactFps.contains(effective)) {
      return (effectiveFps: effective, requestFps: effective, hwMaxFps: safeMax);
    }
    return (effectiveFps: effective, requestFps: null, hwMaxFps: safeMax);
  }

  /// Timing slack preventing normal ±3–5ms camera cadence jitter from halving 30fps to 15fps.
  static int frameWaitSlackMs(int targetIntervalMs) {
    return (targetIntervalMs >= 30) ? 6 : (targetIntervalMs >= 16 ? 3 : 0);
  }

  /// Threshold below which frame encoding is comfortably keeping pace with [targetIntervalMs].
  static int fastEncodeThresholdMs(int targetIntervalMs) {
    return (targetIntervalMs * 0.85).round().clamp(12, 55);
  }

  static String formatShortResolution(int width, int height) {
    if (width <= 0 || height <= 0) return '';
    final shortSide = width < height ? width : height;
    if (shortSide >= 1000) return '1080p';
    if (shortSide >= 680) return '720p';
    if (shortSide >= 420) return '480p';
    return '${shortSide}p';
  }

  static List<(ResolutionPreset, int, int)> buildPresetTiers(
    String resolution,
    int fps, {
    bool isWindowsFallback = false,
  }) {
    final normalizedFps = (fps == 15 || fps == 60) ? fps : 30;
    final intervalMs = isWindowsFallback
        ? (normalizedFps >= 60 ? 66 : (normalizedFps <= 15 ? 160 : 120))
        : frameIntervalMsForFps(normalizedFps);
    final tiers = <(ResolutionPreset, int, int)>[];
    final order = resolutionFallbackOrder(resolution);
    for (int i = 0; i < order.length; i++) {
      final preset = order[i];
      if (i == 0) {
        tiers.add((preset, normalizedFps, intervalMs));
        if (normalizedFps > 30) {
          tiers.add((preset, 30, isWindowsFallback ? 120 : 33));
        }
      } else {
        final fallbackFps = normalizedFps > 30 ? 30 : normalizedFps;
        final fallbackMs = isWindowsFallback
            ? (fallbackFps <= 15 ? 160 : 140)
            : frameIntervalMsForFps(fallbackFps);
        tiers.add((preset, fallbackFps, fallbackMs));
      }
    }
    return tiers;
  }

  CameraController? cameraController;
  bool isCameraInitialized = false;
  bool isWindowsNativeCameraActive = false;
  final ValueNotifier<Uint8List?> localPreviewFrame = ValueNotifier<Uint8List?>(null);
  final ValueNotifier<String> liveQualityLabel = ValueNotifier<String>('');
  double localPreviewAspectRatio = 16.0 / 9.0;
  int windowsCameraCount = 0;
  int actualLocalWidth = 0;
  int actualLocalHeight = 0;
  int actualLocalFps = 0;
  int actualRemoteWidth = 0;
  int actualRemoteHeight = 0;
  int _txFramesThisSecond = 0;
  int _rxFramesThisSecond = 0;
  int liveTxFps = 0;
  int liveRxFps = 0;
  StreamSubscription<dynamic>? _winCameraSub;
  List<CameraDescription> cameras = [];
  int selectedCameraIndex = 0;
  bool isSwitchingCamera = false;
  int _inFlightEncodings = 0;
  bool _isInitializingCamera = false;
  int _cameraGeneration = 0;

  Future<bool> _startWindowsNativeCamera({int cameraIndex = 0}) async {
    if (!Platform.isWindows) return false;
    final generation = ++_cameraGeneration;
    await _stopWindowsNativeCamera();

    final dims = targetDimensionsForResolution(settings.videoResolution);
    final fps = (settings.videoFps == 15 || settings.videoFps == 60)
        ? settings.videoFps
        : 30;
    final quality = jpegQualityForResolution(settings.videoResolution);

    try {
      _winCameraSub = _winCameraEvents.receiveBroadcastStream().listen((event) {
        if (!isWindowsNativeCameraActive || generation != _cameraGeneration) return;
        if (!_isVideo || _state == CallState.idle || _state == CallState.ended) return;
        if (event is! Map) return;
        final rawBytes = event['bytes'];
        if (rawBytes is! Uint8List || rawBytes.isEmpty) return;
        final w = (event['width'] as num?)?.toInt() ?? dims.width;
        final h = (event['height'] as num?)?.toInt() ?? dims.height;
        if (w > 0 && h > 0) {
          actualLocalWidth = w;
          actualLocalHeight = h;
          localPreviewAspectRatio = (w / h).clamp(0.45, 2.2);
        }
        final evFps = (event['fps'] as num?)?.toInt() ?? 0;
        if (evFps > 0) actualLocalFps = evFps;
        if (!_isVideoEnabled) return;
        localPreviewFrame.value = rawBytes;
        if (_state == CallState.connected) {
          final packet = Uint8List(4 + rawBytes.length);
          packet[0] = 0x56;
          packet[1] = 0x46;
          packet[2] = 0;
          packet[3] = 0;
          packet.setRange(4, packet.length, rawBytes);
          sendLocalVideoFrame(packet);
        }
      });

      final res = await _winCameraChannel.invokeMethod<Map<dynamic, dynamic>>(
        'startCamera',
        <String, dynamic>{
          'width': dims.width,
          'height': dims.height,
          'fps': fps,
          'quality': quality,
          'cameraIndex': cameraIndex,
        },
      );
      if (generation != _cameraGeneration ||
          !_isVideo ||
          _state == CallState.idle ||
          _state == CallState.ended) {
        await _stopWindowsNativeCamera();
        return false;
      }
      if (res != null && res['ok'] == true) {
        final aw = (res['width'] as num?)?.toInt() ?? dims.width;
        final ah = (res['height'] as num?)?.toInt() ?? dims.height;
        final afps = (res['fps'] as num?)?.toInt() ?? fps;
        final camCount = (res['cameraCount'] as num?)?.toInt() ?? 1;
        windowsCameraCount = camCount;
        actualLocalWidth = aw;
        actualLocalHeight = ah;
        actualLocalFps = afps;
        if (aw > 0 && ah > 0) {
          localPreviewAspectRatio = (aw / ah).clamp(0.45, 2.2);
        }
        isWindowsNativeCameraActive = true;
        isCameraInitialized = true;
        _isFrontCamera = true;
        _updateLiveQualityLabel();
        debugPrint('[CallService] WinMF camera active: ${aw}x$ah @ $afps FPS (requested ${dims.width}x${dims.height} @ $fps FPS, cams=$camCount)');
        notifyListeners();
        return true;
      }
    } catch (e) {
      debugPrint('[CallService] WinMF camera unavailable, falling back to camera_windows: $e');
    }
    await _stopWindowsNativeCamera();
    return false;
  }

  Future<void> _stopWindowsNativeCamera() async {
    isWindowsNativeCameraActive = false;
    final sub = _winCameraSub;
    _winCameraSub = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (Platform.isWindows) {
      try {
        await _winCameraChannel.invokeMethod<void>('stopCamera');
      } catch (_) {}
    }
    localPreviewFrame.value = null;
  }

  Future<void> initCamera({bool isLandscape = false}) async {
    if (!_isVideo ||
        isCameraInitialized ||
        _isInitializingCamera ||
        cameraController != null ||
        isWindowsNativeCameraActive) {
      return;
    }
    _isInitializingCamera = true;
    try {
      if (Platform.isWindows) {
        final started = await _startWindowsNativeCamera(cameraIndex: selectedCameraIndex);
        if (started) return;
        if (!_isVideo || _state == CallState.idle || _state == CallState.ended) return;
      }

      if (cameras.isEmpty) {
        cameras = await availableCameras();
      }
      if (cameras.isEmpty) return;
      if (!_isVideo || _state == CallState.idle || _state == CallState.ended) return;

      selectedCameraIndex = cameras.indexWhere((c) => c.lensDirection == CameraLensDirection.front);
      if (selectedCameraIndex == -1) selectedCameraIndex = 0;
      _isFrontCamera = cameras[selectedCameraIndex].lensDirection == CameraLensDirection.front;

      await _startCameraController(cameras[selectedCameraIndex], isLandscape: isLandscape);
    } catch (e) {
      debugPrint('Error initializing camera in CallService: $e');
    } finally {
      _isInitializingCamera = false;
    }
  }

  Future<void> _startCameraController(CameraDescription camera, {bool isLandscape = false}) async {
    final generation = ++_cameraGeneration;

    // Ensure any previously allocated controller or surfaces are safely released
    if (cameraController != null) {
      final old = cameraController;
      cameraController = null;
      isCameraInitialized = false;
      try {
        if (old!.value.isStreamingImages) {
          await old.stopImageStream().catchError((_) {});
        }
        await old.dispose().catchError((_) {});
      } catch (_) {}
    }

    final presetTiers = buildPresetTiers(
      settings.videoResolution,
      settings.videoFps,
      isWindowsFallback: Platform.isWindows,
    );
    final jpegQuality = jpegQualityForResolution(settings.videoResolution);

    int hwMaxFps = 0;
    List<int> supportedExactFps = const [];
    if (Platform.isAndroid) {
      final isFront = camera.lensDirection == CameraLensDirection.front;
      final caps = await NativeAudioService.getCameraFpsCaps(
        isFront: isFront,
        cameraName: camera.name,
      );
      hwMaxFps = caps.maxFps;
      supportedExactFps = caps.supportedExactFps;
      if (hwMaxFps > 0) {
        actualLocalFps = hwMaxFps;
      }
    }

    CameraController? controller;
    int targetInterval = 33;

    for (final tier in presetTiers) {
      if (generation != _cameraGeneration ||
          !_isVideo ||
          _state == CallState.idle ||
          _state == CallState.ended) {
        return;
      }
      CameraController? attempt;
      try {
        final preset = tier.$1;
        final resolved = Platform.isAndroid
            ? resolveTargetCameraFps(
                requestedFps: tier.$2,
                hwMaxFps: hwMaxFps,
                supportedExactFps: supportedExactFps,
              )
            : (effectiveFps: tier.$2, requestFps: tier.$2, hwMaxFps: 0);
        final targetFps = resolved.effectiveFps;
        targetInterval = frameIntervalMsForFps(targetFps);

        attempt = CameraController(
          camera,
          preset,
          fps: Platform.isWindows ? null : resolved.requestFps,
          enableAudio: false,
          imageFormatGroup: Platform.isAndroid
              ? ImageFormatGroup.yuv420
              : (Platform.isIOS ? ImageFormatGroup.bgra8888 : ImageFormatGroup.unknown),
        );
        await attempt.initialize();
        if (generation != _cameraGeneration ||
            !_isVideo ||
            _state == CallState.idle ||
            _state == CallState.ended) {
          await attempt.dispose().catchError((_) {});
          return;
        }
        controller = attempt;
        if (hwMaxFps > 0) {
          actualLocalFps = hwMaxFps;
        } else if (actualLocalFps == 0) {
          actualLocalFps = targetFps;
        }
        try {
          await attempt.setFocusMode(FocusMode.auto);
        } catch (_) {}
        try {
          await attempt.setExposureMode(ExposureMode.auto);
        } catch (_) {}
        debugPrint('[CallService] Camera initialized with preset: $preset at ${resolved.requestFps ?? "auto"} FPS (hwMax=${hwMaxFps > 0 ? hwMaxFps : "unknown"})');
        break;
      } catch (e) {
        await attempt?.dispose().catchError((_) {});
        debugPrint('[CallService] Preset ${tier.$1} at ${tier.$2} FPS unsupported, trying next tier: $e');
        continue;
      }
    }

    if (controller == null) {
      debugPrint('[CallService] All camera presets failed');
      return;
    }

    cameraController = controller;
    isCameraInitialized = true;
    _updateLiveQualityLabel();
    notifyListeners();

    if (Platform.isAndroid || Platform.isIOS) {
      try {
        int lastFrameTime = 0;
        int dynamicInterval = targetInterval;
        final maxInFlight = settings.videoFps >= 60 ? 3 : 2;
        final waitSlackMs = frameWaitSlackMs(targetInterval);
        final fastThreshold = fastEncodeThresholdMs(targetInterval);

        controller.startImageStream((CameraImage image) async {
          if (!_isVideo || !_isVideoEnabled || _state != CallState.connected) return;
          if (cameraController != controller) return;
          if (image.width > 0 && image.height > 0) {
            final firstSize = actualLocalWidth == 0 || actualLocalHeight == 0;
            actualLocalWidth = image.width;
            actualLocalHeight = image.height;
            if (firstSize) _updateLiveQualityLabel();
          }
          final now = DateTime.now().millisecondsSinceEpoch;
          final minWait = (dynamicInterval - waitSlackMs).clamp(10, 80);
          if (now - lastFrameTime < minWait) return;
          if (_inFlightEncodings >= maxInFlight) {
            final maxAdaptive = (targetInterval + 14).clamp(22, 85);
            if (dynamicInterval < maxAdaptive) dynamicInterval += 2;
            return;
          }
          _inFlightEncodings++;
          lastFrameTime = now;

          final startEncode = DateTime.now().millisecondsSinceEpoch;
          try {
            if (Platform.isAndroid && image.format.group == ImageFormatGroup.yuv420 && image.planes.length >= 3) {
              if (selectedCameraIndex < cameras.length) {
                final currentCamera = cameras[selectedCameraIndex];
                final sensorOrientation = currentCamera.sensorOrientation;
                final isFront = currentCamera.lensDirection == CameraLensDirection.front;

                final packet = await NativeAudioService.compressYuvToJpeg(
                  y: image.planes[0].bytes,
                  u: image.planes[1].bytes,
                  v: image.planes[2].bytes,
                  width: image.width,
                  height: image.height,
                  yRowStride: image.planes[0].bytesPerRow,
                  uvRowStride: image.planes[1].bytesPerRow,
                  uvPixelStride: image.planes[1].bytesPerPixel ?? 1,
                  quality: jpegQuality,
                  sensorOrientation: sensorOrientation,
                  isFront: isFront,
                );
                if (packet != null &&
                    _isVideoEnabled &&
                    _state == CallState.connected &&
                    cameraController == controller) {
                  sendLocalVideoFrame(packet);
                }
              }
            } else if (Platform.isIOS && image.planes.isNotEmpty) {
              if (selectedCameraIndex < cameras.length) {
                final currentCamera = cameras[selectedCameraIndex];
                final isFront = currentCamera.lensDirection == CameraLensDirection.front;

                final packet = await NativeAudioService.compressBgraToJpeg(
                  bgra: image.planes[0].bytes,
                  width: image.width,
                  height: image.height,
                  bytesPerRow: image.planes[0].bytesPerRow,
                  quality: jpegQuality,
                  isFront: isFront,
                );
                if (packet != null &&
                    _isVideoEnabled &&
                    _state == CallState.connected &&
                    cameraController == controller) {
                  sendLocalVideoFrame(packet);
                }
              }
            }
          } catch (_) {
          } finally {
            _inFlightEncodings--;
            // Fast recovery: if encoding fits comfortably inside frame budget, restore chosen FPS interval
            final encodeDuration = DateTime.now().millisecondsSinceEpoch - startEncode;
            if (encodeDuration < fastThreshold && dynamicInterval > targetInterval) {
              dynamicInterval = (dynamicInterval - 2).clamp(targetInterval, 85);
            }
          }
        });
      } catch (e) {
        debugPrint('Error starting camera stream: $e');
      }
    } else if (Platform.isWindows && _state == CallState.connected) {
      _startWindowsCameraCapture(controller);
    }
  }

  Timer? _windowsCameraTimer;
  bool _isWindowsCapturing = false;
  int _windowsCaptureNextAllowedMs = 0;
  bool _windowsCaptureLoggedError = false;

  void _startWindowsCameraCapture(CameraController controller) {
    _windowsCameraTimer?.cancel();
    _windowsCaptureNextAllowedMs = 0;
    _windowsCaptureLoggedError = false;
    final tickMs = frameIntervalMsForFps(settings.videoFps)
        .clamp(125, 220);
    _windowsCameraTimer = Timer.periodic(Duration(milliseconds: tickMs), (_) async {
      if (_isWindowsCapturing) return;
      if (!_isVideo || !_isVideoEnabled || _state != CallState.connected) return;
      if (cameraController != controller || !controller.value.isInitialized) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nowMs < _windowsCaptureNextAllowedMs) return;

      _isWindowsCapturing = true;
      final startedMs = nowMs;
      try {
        final xfile = await controller.takePicture();
        Uint8List bytes = Uint8List(0);
        try {
          bytes = await xfile.readAsBytes();
        } finally {
          unawaited(File(xfile.path).delete().then((_) {}, onError: (_) {}));
        }

        if (bytes.isNotEmpty &&
            _isVideoEnabled &&
            _state == CallState.connected &&
            cameraController == controller) {
          final header = Uint8List(4)
            ..[0] = 0x56
            ..[1] = 0x46
            ..[2] = 0
            ..[3] = 0;
          final packet = Uint8List(header.length + bytes.length);
          packet.setRange(0, header.length, header);
          packet.setRange(header.length, packet.length, bytes);
          sendLocalVideoFrame(packet);
        }
        final elapsed = DateTime.now().millisecondsSinceEpoch - startedMs;
        // Back off gracefully if a webcam takes >120ms per JPEG snapshot so UI stays smooth.
        _windowsCaptureNextAllowedMs = elapsed > 120
            ? DateTime.now().millisecondsSinceEpoch + elapsed.clamp(120, 450)
            : 0;
      } catch (e) {
        if (!_windowsCaptureLoggedError) {
          _windowsCaptureLoggedError = true;
          debugPrint('[CallService] Windows camera snapshot error: $e');
        }
        _windowsCaptureNextAllowedMs = DateTime.now().millisecondsSinceEpoch + 400;
      } finally {
        _isWindowsCapturing = false;
      }
    });
  }

  void _updateLiveQualityLabel() {
    final parts = <String>[];
    if (_isVideoEnabled && actualLocalWidth > 0 && actualLocalHeight > 0) {
      final res = formatShortResolution(actualLocalWidth, actualLocalHeight);
      final fps = liveTxFps > 0 ? liveTxFps : actualLocalFps;
      parts.add(fps > 0 ? 'TX $res·$fps' : 'TX $res');
    }
    if (actualRemoteWidth > 0 && actualRemoteHeight > 0) {
      final res = formatShortResolution(actualRemoteWidth, actualRemoteHeight);
      parts.add(liveRxFps > 0 ? 'RX $res·$liveRxFps' : 'RX $res');
    }
    if (_isVideoEnabled && actualLocalFps > 0 && settings.videoFps > actualLocalFps + 5) {
      parts.add('HW max ${actualLocalFps}fps');
    }
    final next = parts.join('  ·  ');
    if (liveQualityLabel.value != next) {
      liveQualityLabel.value = next;
    }
  }

  /// Re-initializes the active video stream immediately when the user changes
  /// resolution or FPS inside Settings during a call.
  Future<void> reconfigureCameraQuality({bool isLandscape = false}) async {
    if (!_isVideo || _state != CallState.connected || isSwitchingCamera) return;
    isSwitchingCamera = true;
    try {
      if (Platform.isWindows && isWindowsNativeCameraActive) {
        await _startWindowsNativeCamera(cameraIndex: selectedCameraIndex);
        return;
      }
      if (cameraController != null && selectedCameraIndex < cameras.length) {
        await _startCameraController(
          cameras[selectedCameraIndex],
          isLandscape: isLandscape,
        );
      }
    } finally {
      isSwitchingCamera = false;
    }
  }

  Future<bool> flipCamera({bool isLandscape = false}) async {
    if (isSwitchingCamera) return false;
    if (Platform.isWindows && isWindowsNativeCameraActive) {
      if (windowsCameraCount < 2) return false;
      isSwitchingCamera = true;
      HapticFeedback.selectionClick();
      try {
        selectedCameraIndex = (selectedCameraIndex + 1) % windowsCameraCount;
        return await _startWindowsNativeCamera(cameraIndex: selectedCameraIndex);
      } catch (e) {
        debugPrint('Error flipping Windows camera: $e');
        return false;
      } finally {
        isSwitchingCamera = false;
      }
    }
    if (cameras.length < 2) return false;
    isSwitchingCamera = true;
    HapticFeedback.selectionClick();

    try {
      final currentLens = cameras[selectedCameraIndex].lensDirection;
      final targetLens = currentLens == CameraLensDirection.front
          ? CameraLensDirection.back
          : CameraLensDirection.front;
      var nextIndex = cameras.indexWhere((c) => c.lensDirection == targetLens);
      if (nextIndex == -1) {
        nextIndex = (selectedCameraIndex + 1) % cameras.length;
      }
      selectedCameraIndex = nextIndex;
      final newCamera = cameras[selectedCameraIndex];

      if (cameraController != null) {
        final old = cameraController!;
        cameraController = null;
        isCameraInitialized = false;
        notifyListeners();
        if (old.value.isStreamingImages) {
          await old.stopImageStream().catchError((_) {});
        }
        await old.dispose().catchError((_) {});
      }

      await Future.delayed(const Duration(milliseconds: 120));
      await _startCameraController(newCamera, isLandscape: isLandscape);
      if (cameraController != null && isCameraInitialized) {
        _isFrontCamera = newCamera.lensDirection == CameraLensDirection.front;
        notifyListeners();
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('Error flipping camera: $e');
      return false;
    } finally {
      isSwitchingCamera = false;
    }
  }

  bool _disposed = false;

  Future<void> stopAndDisposeCamera({bool notify = true}) async {
    _cameraGeneration++;
    _windowsCameraTimer?.cancel();
    _windowsCameraTimer = null;
    if (isWindowsNativeCameraActive || _winCameraSub != null) {
      await _stopWindowsNativeCamera();
    }
    final old = cameraController;
    cameraController = null;
    isCameraInitialized = false;
    try {
      if (old != null) {
        if (old.value.isStreamingImages) {
          await old.stopImageStream().catchError((_) {});
        }
        await old.dispose().catchError((_) {});
      }
    } catch (_) {}
    if (notify && !_disposed) notifyListeners();
  }

  Timer? _callTimer;
  Timer? _desktopRingTimer;
  Timer? _videoReconnectTimer;
  Timer? _ringTimeoutTimer;
  Timer? _endResetTimer;
  int _lastPeerHeartbeat = 0;
  int _callAttemptToken = 0;
  bool _activeCallWasIncoming = false;
  String? _activeCallId;
  bool _sentWakeCancelForCurrentCall = false;

  OnCallLogged? onCallLogged;

  final ValueNotifier<RemoteVideoFrame?> remoteVideoFrame = ValueNotifier<RemoteVideoFrame?>(null);
  WebSocket? _outgoingVideoSocket;
  bool _isConnectingVideoSocket = false;

  CallService({
    required this.settings,
    required this.transferService,
  }) {
    _activeInstance = this;
    WidgetsBinding.instance.addObserver(this);
    NativeAudioService.initialize();
    NativeAudioService.onAudioOutputsChanged = (outputs) {
      _audioOutputs = outputs;
      final active = outputs.firstWhere((o) => o['isActive'] == true, orElse: () => {});
      if (active.isNotEmpty && active['id'] != null) {
        _selectedAudioOutput = active['id'] as String;
      }
      notifyListeners();
    };
  }

  String get formattedDuration {
    final minutes = (_callDurationSeconds ~/ 60).toString().padLeft(2, '0');
    final seconds = (_callDurationSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  void _armRingTimeout() {
    _ringTimeoutTimer?.cancel();
    _ringTimeoutTimer = Timer(const Duration(seconds: 45), () {
      if (_state == CallState.outgoing || _state == CallState.incoming) {
        final peer = _activePeer;
        if (_state == CallState.outgoing && peer != null) {
          transferService.sendCallSignal(peer: peer, action: 'end');
          transferService.pulseCallCancelWake(peer: peer);
          _sentWakeCancelForCurrentCall = true;
        }
        _endCallInternal(
          status: _state == CallState.incoming ? 'missed' : 'cancelled',
          reason: 'No Answer',
        );
      }
    });
  }

  Future<void> initiateCall(PeerDevice peer, {bool isVideo = false}) async {
    final attemptToken = ++_callAttemptToken;
    _endResetTimer?.cancel();
    _endResetTimer = null;
    _ringTimeoutTimer?.cancel();
    _ringTimeoutTimer = null;
    _activePeer = peer;
    _incomingCallerName = null;
    _lastEndReason = null;
    _activeCallWasIncoming = false;
    _sentWakeCancelForCurrentCall = false;
    _isVideo = isVideo;
    _isVideoEnabled = isVideo;
    _state = CallState.outgoing;
    _isMuted = false;
    _isRemoteMuted = false;
    _lastPeerHeartbeat = 0;
    _isSpeaker = isVideo; // Video calls default to speaker, voice calls default to earpiece
    _callDurationSeconds = 0;
    _isMinimized = false;
    onCallActiveChanged?.call(true);
    NativeAudioService.setCallActiveState(isActive: true, isVideo: isVideo);
    notifyListeners();

    HapticFeedback.lightImpact();

    final callId = '${settings.deviceId}_${DateTime.now().millisecondsSinceEpoch}';
    _activeCallId = callId;
    var result = await transferService.sendCallSignal(
      peer: peer,
      action: 'offer',
      timeout: const Duration(milliseconds: 2200),
      extra: {
        'mute': _isMuted,
        'isVideo': isVideo,
        'callId': callId,
      },
    );

    if (_state != CallState.outgoing ||
        _activePeer?.id != peer.id ||
        _callAttemptToken != attemptToken) {
      if (result != null) {
        unawaited(transferService.sendCallSignal(peer: peer, action: 'end'));
        transferService.pulseCallCancelWake(peer: peer);
      }
      return;
    }

    // If peer app is currently closed, queue wake call offer & ring for the full 45s window
    // while pulsing BLE Wake periodically until peer opens/answers or caller cancels.
    if (result == null && peer.hasApp && (peer.ip.isNotEmpty || settings.isBluetoothHybridEnabled)) {
      transferService.registerPendingCallOffer(
        peer: peer,
        callId: callId,
        isVideo: isVideo,
      );
      final waitWatch = Stopwatch()..start();
      var lastWakePulseMs = 0;
      while (waitWatch.elapsed.inSeconds < 45) {
        await Future.delayed(const Duration(milliseconds: 900));
        if (_state != CallState.outgoing ||
            _activePeer?.id != peer.id ||
            _callAttemptToken != attemptToken) {
          transferService.clearPendingCallOffer(peer.id);
          return;
        }
        if (waitWatch.elapsedMilliseconds - lastWakePulseMs >= 3200) {
          lastWakePulseMs = waitWatch.elapsedMilliseconds;
          transferService.pulseCallWake(peer: peer, isVideo: isVideo);
        }
        result = await transferService.sendCallSignal(
          peer: peer,
          action: 'offer',
          timeout: const Duration(milliseconds: 1800),
          extra: {
            'mute': _isMuted,
            'isVideo': isVideo,
            'callId': callId,
          },
        );
        if (result != null) break;
      }
      transferService.clearPendingCallOffer(peer.id);
    }

    if (_state != CallState.outgoing ||
        _activePeer?.id != peer.id ||
        _callAttemptToken != attemptToken) {
      if (result != null) {
        unawaited(transferService.sendCallSignal(peer: peer, action: 'end'));
        transferService.pulseCallCancelWake(peer: peer);
      }
      return;
    }

    if (result == null) {
      transferService.pulseCallCancelWake(peer: peer);
      _sentWakeCancelForCurrentCall = true;
      _endCallInternal(status: 'cancelled', reason: 'Peer unreachable or did not answer');
      return;
    }

    if (result['autoAnswered'] == true) {
      _setConnected();
    } else {
      _armRingTimeout();
    }
  }

  Future<void> handleWakeCallLaunch({
    required PeerDevice peer,
    required bool isVideo,
    required bool autoAccept,
    String? callId,
  }) async {
    if (_state == CallState.connected && _activePeer?.id == peer.id) return;

    // Verify caller hasn't already hung up before displaying incoming/connected CallScreen
    if (peer.ip.trim().isNotEmpty) {
      final stillActive = await transferService.isRemoteCallOfferActive(
        peer: peer,
        callId: callId,
      );
      if (stillActive == false) {
        NotificationService().cancelCallNotification();
        return;
      }
      if (_state == CallState.connected ||
          _state == CallState.outgoing ||
          _state == CallState.incoming) {
        return;
      }
    }

    _callAttemptToken++;
    _endResetTimer?.cancel();
    _endResetTimer = null;
    _activePeer = peer;
    _incomingCallerName = peer.name;
    _lastEndReason = null;
    _activeCallWasIncoming = true;
    _activeCallId = callId;
    _sentWakeCancelForCurrentCall = false;
    _isVideo = isVideo;
    _isVideoEnabled = isVideo;
    _isMuted = false;
    _isRemoteMuted = false;
    _lastPeerHeartbeat = 0;
    _isSpeaker = isVideo;
    _callDurationSeconds = 0;
    _isMinimized = false;
    onCallActiveChanged?.call(true);
    NativeAudioService.setCallActiveState(isActive: true, isVideo: isVideo);

    if (autoAccept) {
      _setConnected();
      unawaited(() async {
        final resp = await transferService.sendCallSignal(
          peer: peer,
          action: 'answer',
          extra: {if (callId != null && callId.isNotEmpty) 'callId': callId},
        );
        if (resp != null && resp['status'] == 'ended' && _activePeer?.id == peer.id) {
          _endCallInternal(status: 'ended', reason: 'Call already ended');
        }
      }());
    } else {
      _state = CallState.incoming;
      _startRinging();
      _armRingTimeout();
      notifyListeners();
    }
  }

  void handleIncomingSignal(Map<String, dynamic> signal, List<PeerDevice> knownPeers) {
    final action = signal['action'] as String? ?? '';
    final callerId = signal['callerId'] as String? ?? '';
    final callerName = signal['callerName'] as String? ?? 'Wi-Fi Peer';
    final isVideo = signal['isVideo'] as bool? ?? false;
    final remoteIp = signal['remoteIp'] as String?;

    // Find peer object
    PeerDevice? caller = knownPeers.cast<PeerDevice?>().firstWhere(
          (p) => p?.id == callerId,
          orElse: () => null,
        );
    final isKnownCaller = caller != null;
    final parsedPort = (signal['callerPort'] as num?)?.toInt();
    if (caller == null && remoteIp != null && remoteIp.isNotEmpty) {
      caller = PeerDevice(
        id: callerId.isNotEmpty ? callerId : 'caller',
        name: callerName,
        ip: remoteIp,
        port: (parsedPort != null && parsedPort >= 1024 && parsedPort <= 65535)
            ? parsedPort
            : settings.httpPort,
        platform: 'android',
        lastSeen: DateTime.now(),
      );
    } else if (caller != null &&
        action == 'offer' &&
        remoteIp != null &&
        remoteIp.isNotEmpty &&
        (caller.ip.isEmpty || !caller.isWifiOnline)) {
      // Fill missing/stale IP for known offline peers (handles DHCP renewals across laptop/phone);
      // never hijack an actively online peer's IP/port via unverified signals.
      caller.ip = remoteIp;
      if (parsedPort != null && parsedPort >= 1024 && parsedPort <= 65535) {
        caller.port = parsedPort;
      }
    }

    bool matchesActivePeer() {
      if (_activePeer == null) return false;
      if (callerId.isNotEmpty) {
        return _activePeer!.id == callerId;
      }
      return remoteIp != null && remoteIp.isNotEmpty && _activePeer!.ip == remoteIp;
    }

    if (action == 'ping') {
      if (matchesActivePeer()) {
        _lastPeerHeartbeat = DateTime.now().millisecondsSinceEpoch;
      }
      return;
    }

    if (action == 'mute') {
      if (matchesActivePeer()) {
        _isRemoteMuted = signal['isMuted'] as bool? ?? false;
        notifyListeners();
      }
      return;
    }

    if (action == 'offer') {
      if (caller == null || caller.ip.isEmpty) return;
      if (_state == CallState.connected ||
          _state == CallState.outgoing ||
          _state == CallState.incoming) {
        transferService.sendCallSignal(peer: caller, action: 'busy');
        return;
      }

      _endResetTimer?.cancel();
      _endResetTimer = null;
      _activePeer = caller;
      _incomingCallerName = callerName;
      _lastEndReason = null;
      _isMinimized = false;
      _activeCallWasIncoming = true;
      _activeCallId = signal['callId']?.toString();
      _sentWakeCancelForCurrentCall = false;
      _isVideo = isVideo;
      _isVideoEnabled = isVideo;
      _isMuted = false;
      _isRemoteMuted = false;
      _lastPeerHeartbeat = 0;
      _isSpeaker = isVideo;
      onCallActiveChanged?.call(true);

      if (settings.autoAnswerCalls &&
          !isVideo &&
          isKnownCaller &&
          signal['_isTrustedCaller'] != false) {
        _setConnected();
        if (signal['_autoAnswerAckSent'] != true) {
          transferService.sendCallSignal(peer: caller, action: 'answer');
        }
      } else {
        _state = CallState.incoming;
        _startRinging();
        _armRingTimeout();
        notifyListeners();
      }
    } else if (action == 'answer') {
      final incomingCallId = signal['callId']?.toString() ?? '';
      if (_activeCallId != null &&
          _activeCallId!.isNotEmpty &&
          incomingCallId.isNotEmpty &&
          incomingCallId != _activeCallId) {
        return;
      }
      transferService.clearPendingCallOffer(_activePeer?.id);
      if ((_state == CallState.outgoing || _state == CallState.connected) &&
          matchesActivePeer()) {
        if (_state == CallState.outgoing) {
          _setConnected();
        }
      } else if (caller != null && caller.ip.isNotEmpty) {
        // Late answer after caller already cancelled/ended: tell peer to hang up immediately
        unawaited(transferService.sendCallSignal(peer: caller, action: 'end'));
      }
    } else if (action == 'reject' || action == 'decline' || action == 'busy') {
      transferService.clearPendingCallOffer(_activePeer?.id);
      if ((_state == CallState.outgoing || _state == CallState.incoming) &&
          matchesActivePeer()) {
        _stopRinging();
        _endCallInternal(
          status: 'declined',
          reason: action == 'busy' ? 'Peer is busy on another call' : 'Call declined by peer',
        );
      }
    } else if (action == 'end') {
      if (_state != CallState.idle &&
          _state != CallState.ended &&
          matchesActivePeer()) {
        _stopRinging();
        _endCallInternal(status: 'ended', reason: 'Peer ended the call');
      }
    }
  }

  void answerCall() {
    if (_state != CallState.incoming) return;
    _stopRinging();
    NotificationService().cancelCallNotification();
    _setConnected();
    if (_activePeer != null) {
      final peer = _activePeer!;
      final cid = _activeCallId;
      unawaited(() async {
        final resp = await transferService.sendCallSignal(
          peer: peer,
          action: 'answer',
          extra: {if (cid != null && cid.isNotEmpty) 'callId': cid},
        );
        if (resp != null && resp['status'] == 'ended' && _activePeer?.id == peer.id) {
          _endCallInternal(status: 'ended', reason: 'Call already ended');
        }
      }());
    }
  }

  void restartAudioIfConnected() {
    if (_state == CallState.connected && _activePeer != null) {
      NativeAudioService.startVoiceStream(_activePeer!.ip);
      NativeAudioService.setVoiceMute(_isMuted);
    }
  }

  void rejectCall() {
    _stopRinging();
    NotificationService().cancelCallNotification();
    if (_activePeer != null) {
      transferService.sendCallSignal(peer: _activePeer!, action: 'reject');
    }
    _endCallInternal(status: 'declined', reason: 'You declined the call');
  }

  void endCall() {
    _stopRinging();
    NotificationService().cancelCallNotification();
    final peer = _activePeer;
    final wasOutgoing = _state == CallState.outgoing;
    if (peer != null) {
      transferService.sendCallSignal(peer: peer, action: 'end');
      if (wasOutgoing) {
        transferService.pulseCallCancelWake(peer: peer);
        _sentWakeCancelForCurrentCall = true;
      }
    }
    _endCallInternal(
      status: 'ended',
      reason: wasOutgoing ? 'Call cancelled' : 'You ended the call',
    );
  }

  void toggleMute() {
    _isMuted = !_isMuted;
    HapticFeedback.selectionClick();
    NativeAudioService.setVoiceMute(_isMuted);
    notifyListeners();
    if (_activePeer != null) {
      transferService.sendCallSignal(
        peer: _activePeer!,
        action: 'mute',
        extra: {'isMuted': _isMuted},
      );
    }
  }

  Future<void> refreshAudioOutputs() async {
    try {
      final outputs = await NativeAudioService.getAudioOutputs();
      _audioOutputs = outputs;
      final active = outputs.firstWhere((o) => o['isActive'] == true, orElse: () => {});
      if (active.isNotEmpty && active['id'] != null) {
        _selectedAudioOutput = active['id'] as String;
        _isSpeaker = (_selectedAudioOutput == 'speaker');
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> selectAudioOutput(String type) async {
    _selectedAudioOutput = type;
    _isSpeaker = (type == 'speaker');
    HapticFeedback.selectionClick();
    notifyListeners();
    unawaited(NativeAudioService.setAudioOutput(type).then((_) {
      if (_state == CallState.connected && !_isVideo) {
        NativeAudioService.setProximityScreenOff(type == 'earpiece');
      }
    }).catchError((_) {}));
  }

  void toggleSpeaker() {
    HapticFeedback.selectionClick();
    final hasBt = _audioOutputs.any((o) => o['type'] == 'bluetooth' || o['id'] == 'bluetooth');
    final hasWired = _audioOutputs.any((o) => o['type'] == 'wired' || o['id'] == 'wired');
    final hasEarpiece = _audioOutputs.any((o) => o['type'] == 'earpiece' || o['id'] == 'earpiece');

    // Cycle smoothly through connected outputs: speaker -> bluetooth -> wired -> earpiece -> speaker
    if (_selectedAudioOutput == 'speaker') {
      if (hasBt) {
        selectAudioOutput('bluetooth');
      } else if (hasWired) {
        selectAudioOutput('wired');
      } else if (hasEarpiece) {
        selectAudioOutput('earpiece');
      } else {
        selectAudioOutput('speaker');
      }
    } else if (_selectedAudioOutput == 'bluetooth') {
      if (hasWired) {
        selectAudioOutput('wired');
      } else if (hasEarpiece) {
        selectAudioOutput('earpiece');
      } else {
        selectAudioOutput('speaker');
      }
    } else if (_selectedAudioOutput == 'wired') {
      if (hasEarpiece) {
        selectAudioOutput('earpiece');
      } else {
        selectAudioOutput('speaker');
      }
    } else { // earpiece
      selectAudioOutput('speaker');
    }
  }

  void toggleCamera() {
    _isVideoEnabled = !_isVideoEnabled;
    HapticFeedback.selectionClick();
    if (isWindowsNativeCameraActive) {
      unawaited(_winCameraChannel.invokeMethod<void>(
        'setEnabled',
        <String, dynamic>{'enabled': _isVideoEnabled},
      ).catchError((_) {}));
      if (!_isVideoEnabled) {
        localPreviewFrame.value = null;
      }
    }
    if (!_isVideoEnabled) {
      // Notify peer immediately that camera was disabled so remote video drops instantly
      sendLocalVideoFrame(Uint8List.fromList([0x56, 0x46, 0xFF, 0x00]));
    }
    notifyListeners();
  }

  void switchCamera() {
    _isFrontCamera = !_isFrontCamera;
    HapticFeedback.selectionClick();
    notifyListeners();
  }

  void _startRinging() {
    if (settings.mutedRinger) return;
    NativeAudioService.playRingtone();
    _desktopRingTimer?.cancel();
    _desktopRingTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      SystemSound.play(SystemSoundType.alert);
    });
  }

  void _stopRinging() {
    NativeAudioService.stopRingtone();
    _desktopRingTimer?.cancel();
    _desktopRingTimer = null;
  }

  void _setConnected() {
    _stopRinging();
    _ringTimeoutTimer?.cancel();
    _ringTimeoutTimer = null;
    _endResetTimer?.cancel();
    _endResetTimer = null;
    NotificationService().cancelCallNotification();
    _state = CallState.connected;
    _callDurationSeconds = 0;
    _lastPeerHeartbeat = DateTime.now().millisecondsSinceEpoch;
    _callTimer?.cancel();
    NativeAudioService.setCallActiveState(isActive: true, isVideo: _isVideo);

    // Query and configure audio routing & proximity
    refreshAudioOutputs().then((_) {
      if (_state != CallState.connected) return;
      final hasBt = _audioOutputs.any((o) => o['type'] == 'bluetooth' || o['id'] == 'bluetooth');
      final hasWired = _audioOutputs.any((o) => o['type'] == 'wired' || o['id'] == 'wired');
      if (hasBt) {
        selectAudioOutput('bluetooth');
      } else if (hasWired) {
        selectAudioOutput('wired');
      } else if (_isVideo) {
        selectAudioOutput('speaker');
      } else {
        selectAudioOutput(_isSpeaker ? 'speaker' : 'earpiece');
      }
    }).catchError((_) {
      if (_state != CallState.connected) return;
      if (_isVideo) {
        selectAudioOutput('speaker');
      } else {
        selectAudioOutput(_isSpeaker ? 'speaker' : 'earpiece');
      }
    });

    // Start live bidirectional P2P voice streaming over UDP
    if (_activePeer != null) {
      NativeAudioService.startVoiceStream(_activePeer!.ip);
      NativeAudioService.setVoiceMute(_isMuted);
      if (_isVideo) {
        initCamera();
        if (Platform.isWindows && cameraController != null && isCameraInitialized) {
          _startWindowsCameraCapture(cameraController!);
        }
        _connectOutgoingVideoSocket(_activePeer!);
        _videoReconnectTimer?.cancel();
        _videoReconnectTimer = Timer.periodic(const Duration(seconds: 2), (_) {
          if (_state == CallState.connected && _isVideo && _activePeer != null) {
            if (_outgoingVideoSocket == null || _outgoingVideoSocket!.readyState != WebSocket.open) {
              _connectOutgoingVideoSocket(_activePeer!);
            }
          }
        });
      }
    }

    _callTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _callDurationSeconds++;
      liveTxFps = _txFramesThisSecond;
      liveRxFps = _rxFramesThisSecond;
      _txFramesThisSecond = 0;
      _rxFramesThisSecond = 0;
      if (_isVideo) {
        _updateLiveQualityLabel();
      }
      if (_callDurationSeconds % 3 == 0 && _activePeer != null) {
        transferService.sendCallSignal(peer: _activePeer!, action: 'ping');
      }
      if (_lastPeerHeartbeat > 0 && DateTime.now().millisecondsSinceEpoch - _lastPeerHeartbeat > 15000) {
        debugPrint('[CallService] Heartbeat timeout: peer connection lost');
        final peer = _activePeer;
        if (peer != null) {
          unawaited(transferService.sendCallSignal(peer: peer, action: 'end'));
        }
        _endCallInternal(status: 'ended', reason: 'Connection lost');
        return;
      }
      notifyListeners();
    });
    notifyListeners();
  }

  Future<void> _connectOutgoingVideoSocket(PeerDevice peer) async {
    if (_isConnectingVideoSocket) return;
    if (_outgoingVideoSocket != null && _outgoingVideoSocket!.readyState == WebSocket.open) {
      return;
    }
    _isConnectingVideoSocket = true;
    try {
      _closeOutgoingVideoSocket();
      final port = (peer.port > 1024 && peer.port <= 65535)
          ? peer.port
          : settings.httpPort;
      final wsUrl = Uri(scheme: 'ws', host: peer.ip, port: port, path: '/api/video_ws');
      for (int attempt = 0; attempt < 5; attempt++) {
        if (_state != CallState.connected || !_isVideo || _activePeer?.ip != peer.ip) {
          return;
        }
        try {
          var timedOut = false;
          final connectFuture = WebSocket.connect(wsUrl.toString());
          unawaited(connectFuture.then((lateWs) {
            if (timedOut) {
              lateWs.close().catchError((_) {});
            }
          }).catchError((_) {}));
          final ws = await connectFuture.timeout(
            const Duration(seconds: 2),
            onTimeout: () {
              timedOut = true;
              throw TimeoutException('Video WebSocket connect timed out');
            },
          );
          if (_state != CallState.connected || !_isVideo || _activePeer?.ip != peer.ip) {
            await ws.close().catchError((_) {});
            return;
          }
          _outgoingVideoSocket = ws;
          ws.done.then((_) {
            if (_outgoingVideoSocket == ws) {
              _outgoingVideoSocket = null;
            }
          });
          debugPrint('Connected bidirectional video WebSocket to ${peer.ip}:$port');
          return;
        } catch (e) {
          debugPrint('Attempt ${attempt + 1}: Error connecting video WebSocket: $e');
          await Future.delayed(const Duration(milliseconds: 400));
        }
      }
    } finally {
      _isConnectingVideoSocket = false;
    }
  }

  void sendLocalVideoFrame(Uint8List frameBytes) {
    final ws = _outgoingVideoSocket;
    if (ws == null || ws.readyState != WebSocket.open) return;
    if (frameBytes.isEmpty || frameBytes.length > 2097152) return;
    try {
      ws.add(frameBytes);
      if (!(frameBytes.length >= 4 &&
          frameBytes[0] == 0x56 &&
          frameBytes[1] == 0x46 &&
          frameBytes[2] == 0xFF)) {
        _txFramesThisSecond++;
      }
    } catch (_) {
      _closeOutgoingVideoSocket();
    }
  }

  void handleRemoteVideoFrame(Uint8List frameBytes) {
    _lastPeerHeartbeat = DateTime.now().millisecondsSinceEpoch;
    if (frameBytes.length >= 4 && frameBytes[0] == 0x56 && frameBytes[1] == 0x46) {
      if (frameBytes[2] == 0xFF) {
        // Peer turned off camera
        remoteVideoFrame.value = null;
        actualRemoteWidth = 0;
        actualRemoteHeight = 0;
        liveRxFps = 0;
        _updateLiveQualityLabel();
        return;
      }
      final quarterTurns = frameBytes[2];
      final isFront = frameBytes[3] == 1;
      final jpeg = Uint8List.sublistView(frameBytes, 4);
      final dims = parseJpegDimensions(jpeg);
      if (dims != null) {
        final firstRemote = actualRemoteWidth == 0 || actualRemoteHeight == 0;
        actualRemoteWidth = dims.width;
        actualRemoteHeight = dims.height;
        if (firstRemote) _updateLiveQualityLabel();
      }
      _rxFramesThisSecond++;
      remoteVideoFrame.value = RemoteVideoFrame(
        bytes: jpeg,
        quarterTurns: quarterTurns,
        isFrontCamera: isFront,
        naturalAspectRatio: dims == null ? null : dims.width / dims.height,
        width: dims?.width,
        height: dims?.height,
      );
    } else {
      final dims = parseJpegDimensions(frameBytes);
      if (dims != null) {
        final firstRemote = actualRemoteWidth == 0 || actualRemoteHeight == 0;
        actualRemoteWidth = dims.width;
        actualRemoteHeight = dims.height;
        if (firstRemote) _updateLiveQualityLabel();
      }
      _rxFramesThisSecond++;
      remoteVideoFrame.value = RemoteVideoFrame(
        bytes: frameBytes,
        quarterTurns: 0,
        isFrontCamera: false,
        naturalAspectRatio: dims == null ? null : dims.width / dims.height,
        width: dims?.width,
        height: dims?.height,
      );
    }
  }

  void _closeOutgoingVideoSocket() {
    try {
      _outgoingVideoSocket?.close();
    } catch (_) {}
    _outgoingVideoSocket = null;
  }

  void _endCallInternal({required String status, String? reason}) {
    if (_state == CallState.idle || _state == CallState.ended) return;
    _callAttemptToken++;
    transferService.clearPendingCallOffer(_activePeer?.id);
    _stopRinging();
    _ringTimeoutTimer?.cancel();
    _ringTimeoutTimer = null;
    _endResetTimer?.cancel();
    _endResetTimer = null;
    NotificationService().cancelCallNotification();
    _callTimer?.cancel();
    _callTimer = null;
    _videoReconnectTimer?.cancel();
    _videoReconnectTimer = null;
    _windowsCameraTimer?.cancel();
    _windowsCameraTimer = null;
    _isRemoteMuted = false;
    _closeOutgoingVideoSocket();
    remoteVideoFrame.value = null;
    actualLocalWidth = 0;
    actualLocalHeight = 0;
    actualLocalFps = 0;
    actualRemoteWidth = 0;
    actualRemoteHeight = 0;
    _txFramesThisSecond = 0;
    _rxFramesThisSecond = 0;
    liveTxFps = 0;
    liveRxFps = 0;
    liveQualityLabel.value = '';
    _isMinimized = false;
    onCallActiveChanged?.call(false);
    NativeAudioService.setCallActiveState(isActive: false, isVideo: false);
    stopAndDisposeCamera();

    // Release live voice stream, audio routing and proximity screen-off (stopAudioStream resets speaker & MODE_NORMAL)
    NativeAudioService.stopVoiceStream();
    NativeAudioService.setProximityScreenOff(false);

    final priorState = _state;
    final wasIncoming = _activeCallWasIncoming;
    final duration = _callDurationSeconds;
    final peer = _activePeer;
    final isVid = _isVideo;
    final alreadySentCancel = _sentWakeCancelForCurrentCall;

    if (priorState == CallState.outgoing && peer != null && !alreadySentCancel) {
      transferService.pulseCallCancelWake(peer: peer);
    }
    _sentWakeCancelForCurrentCall = false;
    _activeCallWasIncoming = false;
    _activeCallId = null;

    _lastEndReason = (reason != null && reason.trim().isNotEmpty) ? reason.trim() : 'Call ended';
    _state = CallState.ended;
    notifyListeners();
    onCallEnded?.call(_lastEndReason!);

    // Log call event into chat with accurate caller/callee direction (including auto-answered calls)
    if (peer != null) {
      String callStatus;
      if (priorState == CallState.connected) {
        callStatus = wasIncoming ? 'incoming' : 'outgoing';
      } else if (wasIncoming) {
        callStatus = status == 'declined' ? 'declined' : 'missed';
      } else {
        callStatus = duration > 0 ? 'outgoing' : 'cancelled';
      }

      final callMsg = ChatMessage(
        id: 'call_${DateTime.now().microsecondsSinceEpoch}',
        senderId: wasIncoming ? peer.id : settings.deviceId,
        senderName: wasIncoming ? peer.name : settings.deviceName,
        receiverId: wasIncoming ? settings.deviceId : peer.id,
        type: MessageType.call,
        content: isVid ? 'Video Call' : 'Voice Call',
        timestamp: DateTime.now(),
        isMe: !wasIncoming,
        status: MessageStatus.read,
        callDuration: duration,
        callType: isVid ? 'video' : 'voice',
        callStatus: callStatus,
      );

      onCallLogged?.call(callMsg);
    }

    _endResetTimer = Timer(const Duration(milliseconds: 2200), () {
      if (_state != CallState.ended) return;
      _state = CallState.idle;
      _activePeer = null;
      _incomingCallerName = null;
      _lastEndReason = null;
      _callDurationSeconds = 0;
      notifyListeners();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_state == CallState.connected && _isVideo && _isVideoEnabled) {
        final needsRestart = isWindowsNativeCameraActive
            ? false
            : (cameraController == null ||
                !isCameraInitialized ||
                !cameraController!.value.isInitialized ||
                ((Platform.isAndroid || Platform.isIOS) && !cameraController!.value.isStreamingImages));
        if (needsRestart) {
          stopAndDisposeCamera().then((_) {
            if (_state == CallState.connected && _isVideo && _isVideoEnabled) {
              initCamera();
            }
          });
        }
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (identical(_activeInstance, this)) {
      _activeInstance = null;
    }
    WidgetsBinding.instance.removeObserver(this);
    NativeAudioService.onAudioOutputsChanged = null;
    stopAndDisposeCamera(notify: false);
    _stopRinging();
    _ringTimeoutTimer?.cancel();
    _endResetTimer?.cancel();
    _videoReconnectTimer?.cancel();
    _windowsCameraTimer?.cancel();
    _desktopRingTimer?.cancel();
    _callTimer?.cancel();
    _closeOutgoingVideoSocket();
    NativeAudioService.stopVoiceStream();
    NativeAudioService.setProximityScreenOff(false);
    localPreviewFrame.dispose();
    liveQualityLabel.dispose();
    remoteVideoFrame.dispose();
    super.dispose();
  }
}
