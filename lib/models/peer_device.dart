import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

class PeerIconOption {
  const PeerIconOption({
    required this.key,
    required this.label,
    required this.icon,
  });

  final String key;
  final String label;
  final IconData icon;
}

class PeerDevice {
  static const List<PeerIconOption> iconOptions = [
    PeerIconOption(key: 'auto', label: 'Auto', icon: Icons.auto_awesome_rounded),
    PeerIconOption(key: 'phone', label: 'Phone', icon: CupertinoIcons.device_phone_portrait),
    PeerIconOption(key: 'iphone', label: 'iPhone', icon: Icons.phone_iphone_rounded),
    PeerIconOption(key: 'tablet', label: 'Tablet', icon: CupertinoIcons.device_phone_landscape),
    PeerIconOption(key: 'watch', label: 'Watch', icon: Icons.watch_rounded),
    PeerIconOption(key: 'tv', label: 'TV', icon: CupertinoIcons.tv),
    PeerIconOption(key: 'laptop', label: 'Laptop', icon: CupertinoIcons.device_laptop),
    PeerIconOption(key: 'desktop', label: 'PC', icon: CupertinoIcons.desktopcomputer),
    PeerIconOption(key: 'router', label: 'Router', icon: CupertinoIcons.wifi),
    PeerIconOption(key: 'speaker', label: 'Speaker', icon: CupertinoIcons.speaker_2_fill),
    PeerIconOption(key: 'printer', label: 'Printer', icon: Icons.print_rounded),
    PeerIconOption(key: 'device', label: 'Device', icon: Icons.devices_other_rounded),
  ];

  static IconData? iconForKey(String? key) {
    final norm = key?.trim().toLowerCase();
    if (norm == null || norm.isEmpty || norm == 'auto') return null;
    for (final opt in iconOptions) {
      if (opt.key == norm) return opt.icon;
    }
    return null;
  }

  static String? normalizeIconKey(String? key) {
    final norm = key?.trim().toLowerCase();
    if (norm == null || norm.isEmpty || norm == 'auto') return null;
    for (final opt in iconOptions) {
      if (opt.key == norm) return norm;
    }
    return null;
  }

  final String id;
  String name;
  String ip;
  int port;
  String platform;
  DateTime lastSeen;
  final bool hasApp;
  String? mac;
  String? bleAddress;
  DateTime? bleLastSeen;
  int? rssi;
  String? customIcon;

  PeerDevice({
    required this.id,
    required this.name,
    required this.ip,
    required this.port,
    required this.platform,
    required this.lastSeen,
    this.hasApp = true,
    this.mac,
    this.bleAddress,
    this.bleLastSeen,
    this.rssi,
    this.customIcon,
  });

  bool get isWifiOnline =>
      ip.isNotEmpty &&
      DateTime.now().difference(lastSeen).inMilliseconds < 14000;

  bool get isBleOnline =>
      bleLastSeen != null &&
      DateTime.now().difference(bleLastSeen!).inSeconds < 45;

  bool get isOnline => isWifiOnline || isBleOnline;

  String get transportLabel {
    if (isWifiOnline && isBleOnline) return 'Hybrid';
    if (isBleOnline) return 'Bluetooth';
    if (isWifiOnline) return 'Wi-Fi';
    return 'Offline';
  }

  IconData get autoPlatformIcon {
    final lowerName = name.toLowerCase();
    final lowerPlat = platform.toLowerCase();

    if (lowerPlat == 'watch' ||
        lowerPlat == 'wearable' ||
        RegExp(r'\b(watch|wear|wearable|fitbit|garmin|amazfit|mi ?band|galaxy ?band)\b')
            .hasMatch(lowerName)) {
      return Icons.watch_rounded;
    }
    if (lowerPlat == 'tv' ||
        RegExp(r'\b(tv|television|bravia|webos|tizen|roku|chromecast|fire ?tv|apple ?tv|mi ?box|shield)\b')
            .hasMatch(lowerName)) {
      return CupertinoIcons.tv;
    }
    if (lowerPlat == 'speaker' ||
        RegExp(r'\b(speaker|homepod|echo|alexa|sonos|soundbar|nest ?audio|nest ?mini)\b')
            .hasMatch(lowerName)) {
      return CupertinoIcons.speaker_2_fill;
    }
    if (lowerPlat == 'printer' ||
        RegExp(r'\b(printer|laserjet|deskjet|officejet|epson|canon|brother|hp ?print)\b')
            .hasMatch(lowerName)) {
      return Icons.print_rounded;
    }
    if (lowerPlat == 'router' ||
        lowerPlat == 'gateway' ||
        lowerName.contains('router') ||
        lowerName.contains('gateway') ||
        lowerName.contains('xstream') ||
        lowerName.contains('jiofiber')) {
      return CupertinoIcons.wifi;
    }
    if (lowerPlat == 'tablet' ||
        lowerPlat == 'ipad' ||
        RegExp(r'\b(ipad|tablet|mi ?pad|xiaomi ?pad|galaxy ?tab|matepad)\b')
            .hasMatch(lowerName)) {
      return CupertinoIcons.device_phone_landscape;
    }
    if (lowerPlat == 'ios' ||
        lowerPlat == 'iphone' ||
        RegExp(r'\biphone\b').hasMatch(lowerName)) {
      return Icons.phone_iphone_rounded;
    }
    if (lowerPlat == 'macos' ||
        lowerPlat == 'laptop' ||
        RegExp(r'\b(macbook|laptop|notebook|thinkpad|ideapad|chromebook)\b')
            .hasMatch(lowerName)) {
      return CupertinoIcons.device_laptop;
    }
    switch (lowerPlat) {
      case 'windows':
      case 'desktop':
      case 'linux':
        return CupertinoIcons.desktopcomputer;
      case 'android':
      case 'phone':
        return CupertinoIcons.device_phone_portrait;
      default:
        return hasApp
            ? CupertinoIcons.device_phone_portrait
            : Icons.devices_other_rounded;
    }
  }

  IconData get platformIcon => iconForKey(customIcon) ?? autoPlatformIcon;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'ip': ip,
        'port': port,
        'platform': platform,
        'lastSeen': lastSeen.toIso8601String(),
        'hasApp': hasApp,
        'mac': mac,
        'bleAddress': bleAddress,
        'bleLastSeen': bleLastSeen?.toIso8601String(),
        'rssi': rssi,
        if (customIcon != null && customIcon!.isNotEmpty) 'customIcon': customIcon,
      };

  factory PeerDevice.fromJson(Map<String, dynamic> json) {
    final rawPort = (json['port'] as num?)?.toInt() ?? 0;
    final safePort = (rawPort > 0 && rawPort <= 65535) ? rawPort : 0;
    return PeerDevice(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? 'Tap Send Peer',
      ip: json['ip'] as String? ?? '',
      port: safePort,
      platform: json['platform'] as String? ?? 'unknown',
      lastSeen: json['lastSeen'] is String
          ? DateTime.tryParse(json['lastSeen'] as String) ?? DateTime.now()
          : DateTime.now(),
      hasApp: json['hasApp'] as bool? ?? true,
      mac: json['mac'] as String?,
      bleAddress: json['bleAddress'] as String?,
      bleLastSeen: json['bleLastSeen'] is String
          ? DateTime.tryParse(json['bleLastSeen'] as String)
          : null,
      rssi: (json['rssi'] as num?)?.toInt(),
      customIcon: normalizeIconKey(json['customIcon'] as String?),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PeerDevice && runtimeType == other.runtimeType && id == other.id;

  @override
  int get hashCode => id.hashCode;
}
