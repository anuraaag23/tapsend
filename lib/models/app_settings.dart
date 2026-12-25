import 'dart:math';

class AppSettings {
  final String deviceId;
  String deviceName;
  /// Detected OS / Bluetooth display name shared alongside [deviceName] for Tap Send peers.
  String osDeviceName;
  bool autoAcceptFiles;
  bool autoAnswerCalls;
  bool mutedRinger;
  String saveDirectory;
  int httpPort;
  int beaconPort;

  // App Lock & Biometrics
  bool isAppLockEnabled;
  String appLockPin; // 6-digit PIN
  bool isBiometricEnabled; // Fingerprint / Face ID
  bool isImmediateLockEnabled; // Lock immediately on background

  // Theme Mode: 'system', 'light', 'dark'
  String themeMode;

  // Accent Color Theme: 'emerald', 'sapphire', 'purple', 'rose', 'amber', 'slate'
  String accentColorKey;

  // iOS 27.3 Liquid Glass optics density (0.20 clear .. 0.92 tinted)
  double glassStrength;

  // Hybrid transport: 'hybrid' (Wi-Fi + BLE fallback), 'wifi', or 'bluetooth'
  String transportMode;

  // Background persistence
  bool runInBackground;

  // Optional Android 24/7 foreground off-grid BLE mesh service (shows quiet ongoing notification)
  bool persistentBleService;

  // Optional Windows startup: launch silently minimized to the system tray on login
  bool startMinimizedAtLogin;

  // Video call quality preferences (all platforms): '480p', '720p', '1080p' and 15 / 30 / 60 FPS
  String videoResolution;
  int videoFps;

  // Per-peer local pairing tokens (deviceId -> 64-hex 256-bit secret):
  // - trustedPeerTokens: incoming tokens I minted when clicking "Accept & Trust" (checked by LocalServer).
  // - outboundPairTokens: outgoing tokens peers minted for me (sent by TransferService).
  // Keeping them separate enforces strict unilateral consent and prevents cross-overwrites.
  Map<String, String> trustedPeerTokens;
  Map<String, String> outboundPairTokens;

  bool get isBluetoothHybridEnabled => transportMode != 'wifi';

  static final RegExp _hexToken64 = RegExp(r'^[0-9a-f]{64}$');

  static bool isValidPairToken(String? token) =>
      token != null && _hexToken64.hasMatch(token);

  static String generatePairToken() {
    final rng = Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < 32; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  bool isPeerTrusted(String peerId) =>
      peerId.isNotEmpty && isValidPairToken(trustedPeerTokens[peerId]);

  void trustPeer(String peerId, String token) {
    if (peerId.isEmpty || !isValidPairToken(token)) return;
    trustedPeerTokens[peerId] = token;
  }

  void untrustPeer(String peerId) {
    trustedPeerTokens.remove(peerId);
  }

  String? outboundPairTokenFor(String peerId) {
    if (peerId.isEmpty) return null;
    final token = outboundPairTokens[peerId];
    return isValidPairToken(token) ? token : null;
  }

  void setOutboundPairToken(String peerId, String token) {
    if (peerId.isEmpty || !isValidPairToken(token)) return;
    outboundPairTokens[peerId] = token;
  }

  AppSettings({
    required this.deviceId,
    required this.deviceName,
    this.osDeviceName = '',
    this.autoAcceptFiles = true,
    this.autoAnswerCalls = false,
    this.mutedRinger = false,
    this.saveDirectory = '',
    this.httpPort = 45456,
    this.beaconPort = 45455,
    this.isAppLockEnabled = false,
    this.appLockPin = '',
    this.isBiometricEnabled = true,
    this.isImmediateLockEnabled = true,
    this.themeMode = 'system',
    this.accentColorKey = 'emerald',
    this.glassStrength = 0.66,
    this.transportMode = 'hybrid',
    this.runInBackground = true,
    this.persistentBleService = false,
    this.startMinimizedAtLogin = false,
    this.videoResolution = '720p',
    this.videoFps = 30,
    Map<String, String>? trustedPeerTokens,
    Map<String, String>? outboundPairTokens,
  })  : trustedPeerTokens = trustedPeerTokens != null
            ? Map<String, String>.from(trustedPeerTokens)
            : <String, String>{},
        outboundPairTokens = outboundPairTokens != null
            ? Map<String, String>.from(outboundPairTokens)
            : <String, String>{};

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'osDeviceName': osDeviceName,
        'autoAcceptFiles': autoAcceptFiles,
        'autoAnswerCalls': autoAnswerCalls,
        'mutedRinger': mutedRinger,
        'saveDirectory': saveDirectory,
        'httpPort': httpPort,
        'beaconPort': beaconPort,
        'isAppLockEnabled': isAppLockEnabled,
        'appLockPin': appLockPin,
        'isBiometricEnabled': isBiometricEnabled,
        'isImmediateLockEnabled': isImmediateLockEnabled,
        'themeMode': themeMode,
        'accentColorKey': accentColorKey,
        'glassStrength': glassStrength,
        'transportMode': transportMode,
        'runInBackground': runInBackground,
        'persistentBleService': persistentBleService,
        'startMinimizedAtLogin': startMinimizedAtLogin,
        'videoResolution': videoResolution,
        'videoFps': videoFps,
        'trustedPeerTokens': trustedPeerTokens,
        'outboundPairTokens': outboundPairTokens,
      };

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    bool readBool(String key, bool fallback) {
      final v = json[key];
      if (v is bool) return v;
      if (v is String) {
        if (v.toLowerCase() == 'true') return true;
        if (v.toLowerCase() == 'false') return false;
      }
      return fallback;
    }

    String readStr(String key, String fallback) {
      final v = json[key];
      return v == null ? fallback : v.toString();
    }

    final rawGlassVal = json['glassStrength'];
    final rawGlass = rawGlassVal is num
        ? rawGlassVal.toDouble()
        : double.tryParse(rawGlassVal?.toString() ?? '');
    final safeGlass = (rawGlass != null && rawGlass.isFinite)
        ? rawGlass.clamp(0.20, 0.95).toDouble()
        : 0.66;
    final rawHttpVal = json['httpPort'];
    final rawHttp = rawHttpVal is num
        ? rawHttpVal.toInt()
        : int.tryParse(rawHttpVal?.toString() ?? '');
    final rawBeaconVal = json['beaconPort'];
    final rawBeacon = rawBeaconVal is num
        ? rawBeaconVal.toInt()
        : int.tryParse(rawBeaconVal?.toString() ?? '');
    final rawVideoRes = readStr('videoResolution', '720p');
    final safeVideoRes = (rawVideoRes == '480p' || rawVideoRes == '720p' || rawVideoRes == '1080p')
        ? rawVideoRes
        : '720p';
    final rawVideoFpsVal = json['videoFps'];
    final rawVideoFps = rawVideoFpsVal is num
        ? rawVideoFpsVal.toInt()
        : int.tryParse(rawVideoFpsVal?.toString() ?? '');
    final safeVideoFps = (rawVideoFps == 15 || rawVideoFps == 30 || rawVideoFps == 60)
        ? rawVideoFps!
        : 30;
    final rawTrusted = json['trustedPeerTokens'];
    final safeTrusted = <String, String>{};
    if (rawTrusted is Map) {
      for (final entry in rawTrusted.entries) {
        final k = entry.key.toString().trim();
        final v = entry.value?.toString().trim().toLowerCase() ?? '';
        if (k.isNotEmpty && isValidPairToken(v)) {
          safeTrusted[k] = v;
        }
      }
    }
    final rawOutbound = json['outboundPairTokens'];
    final safeOutbound = <String, String>{};
    if (rawOutbound is Map) {
      for (final entry in rawOutbound.entries) {
        final k = entry.key.toString().trim();
        final v = entry.value?.toString().trim().toLowerCase() ?? '';
        if (k.isNotEmpty && isValidPairToken(v)) {
          safeOutbound[k] = v;
        }
      }
    }
    final rawId = readStr('deviceId', '');
    return AppSettings(
      deviceId: rawId.isNotEmpty ? rawId : 'tapsend_recovered_device',
      deviceName: readStr('deviceName', 'Tap Send Device'),
      osDeviceName: readStr('osDeviceName', ''),
      autoAcceptFiles: readBool('autoAcceptFiles', true),
      autoAnswerCalls: readBool('autoAnswerCalls', false),
      mutedRinger: readBool('mutedRinger', false),
      saveDirectory: readStr('saveDirectory', ''),
      httpPort: (rawHttp != null && rawHttp >= 1025 && rawHttp <= 65535) ? rawHttp : 45456,
      beaconPort: (rawBeacon != null && rawBeacon >= 1025 && rawBeacon <= 65535) ? rawBeacon : 45455,
      isAppLockEnabled: readBool('isAppLockEnabled', false),
      appLockPin: readStr('appLockPin', ''),
      isBiometricEnabled: readBool('isBiometricEnabled', true),
      isImmediateLockEnabled: readBool('isImmediateLockEnabled', true),
      themeMode: readStr('themeMode', 'system'),
      accentColorKey: readStr('accentColorKey', 'emerald'),
      glassStrength: safeGlass,
      transportMode: readStr('transportMode', 'hybrid'),
      runInBackground: readBool('runInBackground', true),
      persistentBleService: readBool('persistentBleService', false),
      startMinimizedAtLogin: readBool('startMinimizedAtLogin', false),
      videoResolution: safeVideoRes,
      videoFps: safeVideoFps,
      trustedPeerTokens: safeTrusted,
      outboundPairTokens: safeOutbound,
    );
  }
}
