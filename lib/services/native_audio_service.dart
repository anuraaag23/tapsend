import 'dart:io';
import 'package:flutter/services.dart';

class NativeAudioService {
  static const MethodChannel _channel = MethodChannel('com.tapsend.app/audio');
  static const MethodChannel _winAudioChannel = MethodChannel('com.tapsend.app/win_audio');
  static bool _isInitialized = false;
  static void Function(List<Map<String, dynamic>> outputs)? onAudioOutputsChanged;
  static void Function(bool inPip)? onPipModeChanged;
  static void Function(bool isWifiConnected)? onWifiStateChanged;
  static void Function(Map<String, dynamic> payload)? onSharedContentReceived;
  static final Map<String, void Function(int bytesSent, double bytesPerSec)>
      _contentUploadProgressListeners = {};

  static void initialize() {
    if (_isInitialized) return;
    _isInitialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onAudioOutputsChanged') {
        final args = call.arguments;
        if (args is List) {
          final list = args.map((e) => Map<String, dynamic>.from(e as Map)).toList();
          onAudioOutputsChanged?.call(list);
        }
      } else if (call.method == 'onPipModeChanged') {
        final inPip = call.arguments as bool? ?? false;
        onPipModeChanged?.call(inPip);
      } else if (call.method == 'onWifiStateChanged') {
        final connected = (call.arguments is Map)
            ? ((call.arguments as Map)['connected'] as bool? ?? false)
            : false;
        onWifiStateChanged?.call(connected);
      } else if (call.method == 'onContentUploadProgress') {
        final args = call.arguments;
        if (args is Map) {
          final id = args['messageId']?.toString() ?? '';
          final bytesSent = (args['bytesSent'] as num?)?.toInt() ?? 0;
          final speedBps = (args['speedBps'] as num?)?.toDouble() ?? 0.0;
          _contentUploadProgressListeners[id]?.call(bytesSent, speedBps);
        }
      } else if (call.method == 'onSharedContentReceived') {
        final args = call.arguments;
        if (args is Map) {
          onSharedContentReceived?.call(Map<String, dynamic>.from(args));
        }
      }
    });
  }

  static Future<List<Map<String, dynamic>>> getAudioOutputs() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final result = await _channel.invokeMethod<List<dynamic>>('getAudioOutputs');
        if (result != null) {
          return result.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        }
      } catch (_) {}
    }
    return [
      {'id': 'speaker', 'name': 'Speaker', 'type': 'speaker', 'isActive': true},
      {'id': 'earpiece', 'name': 'Phone Earpiece', 'type': 'earpiece', 'isActive': false},
    ];
  }

  static Future<bool> setAudioOutput(String type) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final result = await _channel.invokeMethod<bool>('setAudioOutput', {'type': type});
        return result ?? false;
      } catch (e) {
        assert(() {
          // ignore: avoid_print
          print('NativeAudioService.setAudioOutput($type) failed: $e');
          return true;
        }());
        return false;
      }
    }
    return false;
  }

  static Future<double> enableMaxRefreshRate() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final rate = await _channel.invokeMethod<double>('enableMaxRefreshRate');
        return rate ?? 60.0;
      } catch (_) {}
    }
    return 60.0;
  }

  static Future<Map<String, String>> getArpNeighbors() async {
    if (Platform.isAndroid) {
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>('getArpNeighbors');
        if (res != null) {
          return res.map((k, v) => MapEntry(k.toString(), v.toString()));
        }
      } catch (_) {}
    }
    return {};
  }

  static Future<String> getWifiSsid() async {
    if (Platform.isAndroid) {
      try {
        final res = await _channel.invokeMethod<String>('getWifiSsid');
        return res ?? '';
      } catch (_) {}
    }
    return '';
  }

  static Future<bool> enterPipMode({bool isVideo = false, int width = 16, int height = 9}) async {
    if (Platform.isAndroid) {
      try {
        final res = await _channel.invokeMethod<bool>('enterPipMode', {
          'isVideo': isVideo,
          'width': width,
          'height': height,
        });
        return res ?? false;
      } catch (_) {}
    }
    return false;
  }

  static Future<void> cancelWakeCallNotifications() async {
    if (Platform.isAndroid) {
      try {
        await _channel.invokeMethod('cancelWakeCallNotifications');
      } catch (_) {}
    }
  }

  static Future<void> setCallActiveState({required bool isActive, required bool isVideo}) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('setCallActiveState', {
          'isActive': isActive,
          'isVideo': isVideo,
        });
      } catch (_) {}
    }
  }

  static Future<void> playRingtone() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('playRingtone');
      } catch (_) {}
    } else {
      SystemSound.play(SystemSoundType.alert);
    }
  }

  static Future<void> stopRingtone() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('stopRingtone');
      } catch (_) {}
    }
  }

  static Future<void> setSpeakerphoneOn(bool on) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('setSpeakerphoneOn', {'on': on});
      } catch (_) {}
    }
  }

  static Future<void> setProximityScreenOff(bool enabled) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('setProximityScreenOff', {'enabled': enabled});
      } catch (_) {}
    }
  }

  static Future<void> startVoiceStream(String targetIp, {int port = 45457}) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('startVoiceStream', {'targetIp': targetIp, 'port': port});
      } catch (e) {
        assert(() {
          // ignore: avoid_print
          print('NativeAudioService.startVoiceStream failed: $e');
          return true;
        }());
      }
    } else if (Platform.isWindows) {
      try {
        await _winAudioChannel.invokeMethod('startVoiceStream', {'targetIp': targetIp, 'port': port});
      } catch (_) {}
    }
  }

  static Future<void> stopVoiceStream() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('stopVoiceStream');
      } catch (_) {}
    } else if (Platform.isWindows) {
      try {
        await _winAudioChannel.invokeMethod('stopVoiceStream');
      } catch (_) {}
    }
  }

  static Future<void> setVoiceMute(bool muted) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('setVoiceMute', {'muted': muted});
      } catch (_) {}
    } else if (Platform.isWindows) {
      try {
        await _winAudioChannel.invokeMethod('setVoiceMute', {'muted': muted});
      } catch (_) {}
    }
  }

  /// Native Android SAF file picker returning direct paths when available or
  /// the raw `content://` URI immediately with ZERO storage copying.
  static Future<({String path, String name, int size, bool isContentUri})?> pickFileNative({
    bool isImage = false,
  }) async {
    if (!Platform.isAndroid) return null;
    final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
      'pickFileNative',
      {'isImage': isImage},
    );
    if (raw == null) return null;
    final path = (raw['path'] ?? '').toString();
    if (path.isEmpty) return null;
    final name = (raw['name'] ?? '').toString();
    final size = (raw['size'] as num?)?.toInt() ?? 0;
    final isContentUri = raw['isContentUri'] == true || path.startsWith('content://');
    return (
      path: path,
      name: name.isNotEmpty ? name : path.split('/').last,
      size: size,
      isContentUri: isContentUri,
    );
  }

  /// Native Android SAF multi-file picker returning zero-copy `content://` URIs immediately.
  static Future<List<({String path, String name, int size, bool isContentUri})>> pickFilesNative({
    bool isImage = false,
  }) async {
    if (!Platform.isAndroid) return const [];
    final rawList = await _channel.invokeMethod<List<dynamic>>(
      'pickFilesNative',
      {'isImage': isImage, 'allowMultiple': true},
    );
    if (rawList == null) return const [];
    final out = <({String path, String name, int size, bool isContentUri})>[];
    for (final item in rawList) {
      if (item is! Map) continue;
      final path = (item['path'] ?? '').toString();
      if (path.isEmpty) continue;
      final name = (item['name'] ?? '').toString();
      final size = (item['size'] as num?)?.toInt() ?? 0;
      final isContentUri = item['isContentUri'] == true || path.startsWith('content://');
      out.add((
        path: path,
        name: name.isNotEmpty ? name : path.split('/').last,
        size: size,
        isContentUri: isContentUri,
      ));
    }
    return out;
  }

  static Future<Map<String, dynamic>?> consumePendingSharedContent() async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'consumePendingSharedContent',
      );
      if (raw == null) return null;
      return Map<String, dynamic>.from(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<bool> checkContentUriExists(String uri) async {
    if (!Platform.isAndroid || !uri.startsWith('content://')) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('checkContentUriExists', {'uri': uri});
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<int> getContentUriLength(String uri) async {
    if (!Platform.isAndroid || !uri.startsWith('content://')) return 0;
    try {
      final len = await _channel.invokeMethod<num>('getContentUriLength', {'uri': uri});
      return len?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<bool> openContentUri(String uri) async {
    if (!Platform.isAndroid || !uri.startsWith('content://')) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('openContentUri', {'uri': uri});
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Streams an Android `content://` URI directly over HTTP with zero local copy or extra storage usage.
  static Future<Map<String, dynamic>> streamContentUriUpload({
    required String messageId,
    required String uri,
    required String uploadUrl,
    required String fileName,
    required int fileSize,
    required int startOffset,
    required String senderId,
    required String senderName,
    String? pairToken,
    String? relativePath,
    void Function(int bytesSent, double bytesPerSec)? onProgress,
  }) async {
    if (!Platform.isAndroid) {
      return {'statusCode': 0, 'cancelled': false, 'error': 'Unsupported platform'};
    }
    initialize();
    if (onProgress != null) {
      _contentUploadProgressListeners[messageId] = onProgress;
    }
    try {
      final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'streamContentUriUpload',
        <String, dynamic>{
          'messageId': messageId,
          'uri': uri,
          'url': uploadUrl,
          'fileName': fileName,
          'fileSize': fileSize,
          'startOffset': startOffset,
          'senderId': senderId,
          'senderName': senderName,
          if (pairToken != null && pairToken.isNotEmpty) 'pairToken': pairToken,
          if (relativePath != null && relativePath.isNotEmpty) 'relativePath': relativePath,
        },
      );
      if (res == null) {
        return {'statusCode': 0, 'cancelled': false, 'error': 'No response from native uploader'};
      }
      return res.map((k, v) => MapEntry(k.toString(), v));
    } finally {
      _contentUploadProgressListeners.remove(messageId);
    }
  }

  static Future<void> cancelContentUriUpload(String messageId) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('cancelContentUriUpload', {'messageId': messageId});
    } catch (_) {}
  }

  static Future<void> setContentUploadPriority(String messageId, bool high) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('setContentUploadPriority', {
        'messageId': messageId,
        'high': high,
      });
    } catch (_) {}
  }

  static Future<void> startBackgroundService() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('startBackgroundService');
      } catch (_) {}
    }
  }

  static Future<bool> isBatteryOptimizationIgnored() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final result = await _channel.invokeMethod<bool>('isBatteryOptimizationIgnored');
        return result ?? false;
      } catch (_) {}
    }
    return true;
  }

  static Future<bool> requestIgnoreBatteryOptimizations() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final launched = await _channel.invokeMethod<bool>('requestIgnoreBatteryOptimizations');
        return launched ?? false;
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  static Future<void> moveAppToBackground() async {
    if (Platform.isAndroid) {
      try {
        await _channel.invokeMethod('moveTaskToBack');
      } catch (_) {}
    }
  }

  static Future<({int maxFps, List<int> supportedExactFps})> getCameraFpsCaps({
    required bool isFront,
    String? cameraName,
  }) async {
    if (Platform.isAndroid) {
      try {
        final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'getCameraFpsCaps',
          <String, dynamic>{
            'isFront': isFront,
            if (cameraName != null && cameraName.isNotEmpty) 'cameraName': cameraName,
          },
        );
        if (raw != null) {
          final maxFps = (raw['maxFps'] as num?)?.toInt() ?? 0;
          final list = (raw['supportedExactFps'] as List<dynamic>? ?? const [])
              .map((e) => (e as num).toInt())
              .toList();
          return (maxFps: maxFps, supportedExactFps: list);
        }
      } catch (_) {}
    }
    return (maxFps: 0, supportedExactFps: const <int>[]);
  }

  static Future<Uint8List?> compressYuvToJpeg({
    required Uint8List y,
    required Uint8List u,
    required Uint8List v,
    required int width,
    required int height,
    required int yRowStride,
    required int uvRowStride,
    required int uvPixelStride,
    int quality = 65,
    int sensorOrientation = 0,
    bool isFront = false,
  }) async {
    if (Platform.isAndroid) {
      try {
        final result = await _channel.invokeMethod<Uint8List>('compressYuvToJpeg', {
          'y': y,
          'u': u,
          'v': v,
          'width': width,
          'height': height,
          'yRowStride': yRowStride,
          'uvRowStride': uvRowStride,
          'uvPixelStride': uvPixelStride,
          'quality': quality,
          'sensorOrientation': sensorOrientation,
          'isFront': isFront,
        });
        return result;
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  static Future<Uint8List?> compressBgraToJpeg({
    required Uint8List bgra,
    required int width,
    required int height,
    required int bytesPerRow,
    int quality = 75,
    bool isFront = false,
  }) async {
    if (Platform.isIOS) {
      try {
        final result = await _channel.invokeMethod<Uint8List>('compressBgraToJpeg', {
          'bgra': bgra,
          'width': width,
          'height': height,
          'bytesPerRow': bytesPerRow,
          'quality': quality,
          'isFront': isFront,
        });
        return result;
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  static Future<String> getDeviceName() async {
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        final name = await _channel.invokeMethod<String>('getDeviceName');
        if (name != null && name.trim().isNotEmpty) return name.trim();
      } else if (Platform.isWindows) {
        return Platform.environment['COMPUTERNAME'] ?? 'Windows PC';
      } else if (Platform.isMacOS) {
        final user = Platform.environment['USER'];
        return user != null ? "$user's Mac" : 'Mac';
      } else if (Platform.isLinux) {
        final host = Platform.localHostname.trim();
        if (host.isNotEmpty && host != 'localhost') return host;
        final user = Platform.environment['USER'];
        return user != null ? "$user's Linux" : 'Linux PC';
      }
    } catch (_) {}
    return 'Tap Send Device';
  }

  /// Reads the user-configured OS / Bluetooth device name (e.g. "Anurag's iQOO Neo 10R")
  /// without mutating or overriding the user's Tap Send Settings name.
  static Future<String> getOsDeviceName() async {
    try {
      if (Platform.isAndroid) {
        final name = await _channel.invokeMethod<String>('getOsDeviceName');
        if (name != null && name.trim().isNotEmpty) return name.trim();
      } else if (Platform.isWindows) {
        return Platform.environment['COMPUTERNAME']?.trim() ?? '';
      } else if (Platform.isMacOS) {
        final user = Platform.environment['USER']?.trim();
        return (user != null && user.isNotEmpty) ? "$user's Mac" : '';
      } else if (Platform.isLinux) {
        final host = Platform.localHostname.trim();
        return (host.isNotEmpty && host != 'localhost') ? host : '';
      }
    } catch (_) {}
    return '';
  }

  static Future<bool> startBluetoothDiscovery() async {
    try {
      if (Platform.isAndroid) {
        final ok = await _channel.invokeMethod<bool>('startBluetoothDiscovery');
        return ok ?? false;
      }
    } catch (_) {}
    return false;
  }

  static Future<List<Map<String, String>>> getBondedDevices() async {
    try {
      if (Platform.isAndroid) {
        final list = await _channel.invokeMethod<List<dynamic>>('getBondedDevices');
        if (list != null) {
          return list.map((item) => Map<String, String>.from(item as Map)).toList();
        }
      }
    } catch (_) {}
    return [];
  }

  static Future<void> stopBackgroundService() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('stopBackgroundService');
      } catch (_) {}
    }
  }

  static Future<void> stopBackgroundServiceIfIdle() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('stopBackgroundServiceIfIdle');
      } catch (_) {}
    }
  }

  static Future<void> setBleMeshPersistent(bool enabled) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setBleMeshPersistent', {'enabled': enabled});
    } catch (_) {}
  }

  static Future<void> setTransferActive(bool active) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('setTransferActive', {'active': active});
      } catch (_) {}
    }
  }

  static Future<Map<String, dynamic>?> getWifiNetworkInfo() async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>('getWifiNetworkInfo');
      if (raw == null) return null;
      return raw.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }

  static Future<List<Map<String, String>>> getArpNeighborsDetailed({String? iface}) async {
    if (!Platform.isAndroid) return const [];
    try {
      final list = await _channel.invokeMethod<List<dynamic>>(
        'getArpNeighborsDetailed',
        <String, dynamic>{if (iface != null && iface.isNotEmpty) 'iface': iface},
      );
      if (list == null) return const [];
      return list
          .whereType<Map<dynamic, dynamic>>()
          .map((m) => m.map((k, v) => MapEntry(k.toString(), (v ?? '').toString())))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<Map<String, dynamic>?> probeSubnetHosts({
    required List<String> ips,
    required int port,
    int? beaconPort,
    int timeoutMs = 280,
    List<int>? wakeBytes,
    String? iface,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'probeSubnetHosts',
        <String, dynamic>{
          'ips': ips,
          'port': port,
          'beaconPort': ?beaconPort,
          'timeoutMs': timeoutMs,
          if (wakeBytes != null) 'wakeBytes': Uint8List.fromList(wakeBytes),
          if (iface != null && iface.isNotEmpty) 'iface': iface,
        },
      );
      if (raw == null) return null;
      return raw.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }

  static Future<bool> registerBleWake({
    required String deviceId,
    required String deviceName,
    required int httpPort,
    Map<String, String>? peers,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>(
        'registerBleWake',
        <String, dynamic>{
          'deviceId': deviceId,
          'deviceName': deviceName,
          'httpPort': httpPort,
          if (peers != null && peers.isNotEmpty) 'peers': peers,
        },
      );
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> unregisterBleWake() async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>('unregisterBleWake');
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  static const MethodChannel _bleMeshChannel =
      MethodChannel('com.tapsend.app/ble_mesh');

  static Future<bool> sendBleWakePulse({
    required String targetPeerId,
    required int kind,
    required String senderIp,
    required int senderPort,
    int durationMs = 2200,
  }) async {
    if (!Platform.isAndroid && !Platform.isWindows) return false;
    try {
      final ch = Platform.isWindows ? _bleMeshChannel : _channel;
      final res = await ch.invokeMethod<bool>(
        'sendBleWakePulse',
        <String, dynamic>{
          'targetPeerId': targetPeerId,
          'kind': kind,
          'senderIp': senderIp,
          'senderPort': senderPort,
          'durationMs': durationMs,
        },
      );
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>?> consumePendingWakeLaunch() async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>('consumePendingWakeLaunch');
      if (raw == null) return null;
      return raw.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }

  static Future<List<Map<String, dynamic>>> consumeCachedWakeMessages() async {
    if (!Platform.isAndroid) return const [];
    try {
      final list = await _channel.invokeMethod<List<dynamic>>('consumeCachedWakeMessages');
      if (list == null) return const [];
      return list
          .whereType<Map<dynamic, dynamic>>()
          .map((m) => m.map((k, v) => MapEntry(k.toString(), v)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static const MethodChannel _winDesktopChannel =
      MethodChannel('com.tapsend.app/win_desktop');

  /// Returns free writable bytes on the filesystem backing [path], or `null` if unavailable.
  static Future<int?> getAvailableStorageBytes(String path) async {
    try {
      if (Platform.isAndroid) {
        final v = await _channel.invokeMethod<num>(
          'getAvailableStorageBytes',
          <String, dynamic>{'path': path},
        );
        return v?.toInt();
      }
      if (Platform.isWindows) {
        final v = await _winDesktopChannel.invokeMethod<num>(
          'getAvailableStorageBytes',
          <String, dynamic>{'path': path},
        );
        return v?.toInt();
      }
    } catch (_) {}
    return null;
  }

  /// Updates the Android home-screen widget with live peer count & connectivity status.
  static Future<bool> updateHomeWidget({
    required String statusText,
    required int peerCount,
    required bool wifiConnected,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'updateHomeWidget',
        <String, dynamic>{
          'statusText': statusText,
          'peerCount': peerCount,
          'wifiConnected': wifiConnected,
        },
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Consumes a pending quick-action (`radar` or `chats`) from tapping the Android home-screen widget.
  static Future<String?> consumePendingWidgetAction() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('consumePendingWidgetAction');
    } catch (_) {
      return null;
    }
  }

  /// Opens an `https://` or `mailto:` link using the OS handler.
  /// Returns `false` when unsupported or no handler app is installed so the caller can copy to clipboard.
  static Future<bool> openExternalUrl(String rawUrl) async {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty || RegExp(r'''[\r\n\0"'`$;|&<>]''').hasMatch(trimmed)) {
      return false;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'mailto') return false;
    if (scheme == 'https' && uri.host.isEmpty) return false;
    if (scheme == 'mailto' && uri.path.isEmpty) return false;

    try {
      if (Platform.isAndroid) {
        final ok = await _channel.invokeMethod<bool>(
          'openExternalUrl',
          {'url': uri.toString()},
        );
        return ok ?? false;
      }
      if (Platform.isWindows) {
        await Process.start(
          'rundll32.exe',
          ['url.dll,FileProtocolHandler', uri.toString()],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      if (Platform.isMacOS) {
        final res = await Process.run('open', [uri.toString()]);
        return res.exitCode == 0;
      }
      if (Platform.isLinux) {
        final res = await Process.run('xdg-open', [uri.toString()]);
        return res.exitCode == 0;
      }
    } catch (_) {
      return false;
    }
    return false;
  }
}
