import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Uint8List;
import 'package:flutter/foundation.dart';
import '../models/peer_device.dart';
import '../models/app_settings.dart';
import 'storage_service.dart';
import 'native_audio_service.dart';

class NetworkService extends ChangeNotifier {
  final AppSettings settings;
  final StorageService? storageService;

  RawDatagramSocket? _broadcastSocket;
  RawDatagramSocket? _listenSocket;
  StreamSubscription<RawSocketEvent>? _listenSub;
  StreamSubscription<RawSocketEvent>? _broadcastSub;
  Timer? _beaconTimer;
  Timer? _cleanupTimer;
  bool _isStartingListener = false;
  bool _isStartingBroadcaster = false;

  String? _myLocalIp;
  String? get myLocalIp => _myLocalIp;

  final Set<String> _myLocalIps = <String>{};
  Set<String> get myLocalIps => Set.unmodifiable(_myLocalIps);

  /// True when [ip] belongs to loopback or any active network interface on this device.
  bool isSelfIp(String? ip) {
    if (ip == null) return false;
    final trimmed = ip.trim();
    if (trimmed.isEmpty) return false;
    final stripped =
        trimmed.contains('.') ? trimmed.split(':').first.trim() : trimmed;
    return stripped == '127.0.0.1' ||
        stripped == '::1' ||
        stripped == '0.0.0.0' ||
        (_myLocalIp != null &&
            (trimmed == _myLocalIp || stripped == _myLocalIp)) ||
        _myLocalIps.contains(trimmed) ||
        _myLocalIps.contains(stripped);
  }

  /// True when [device] represents this local hardware/instance rather than a peer.
  bool isSelfDevice(PeerDevice device) {
    if (device.id == settings.deviceId || device.id.startsWith('self_')) {
      return true;
    }
    if (isSelfIp(device.ip)) return true;
    final devNorm = device.name.trim().toLowerCase();
    final myNorm = settings.deviceName.trim().toLowerCase();
    if (myNorm.isNotEmpty &&
        devNorm == myNorm &&
        (device.ip.isEmpty || isSelfIp(device.ip))) {
      return true;
    }
    return false;
  }

  @visibleForTesting
  bool skipNetworkIoForTest = false;

  @visibleForTesting
  void setLocalIpsForTest(Iterable<String> ips) {
    _myLocalIps
      ..clear()
      ..addAll(ips.map((e) => e.trim()).where((e) => e.isNotEmpty));
    _myLocalIp = _myLocalIps.isNotEmpty ? _myLocalIps.first : null;
    _isWifiConnected = _myLocalIps.isNotEmpty;
    _lastSubnetScanAt = DateTime.now();
    _peers.removeWhere((_, p) => isSelfDevice(p));
    _nonAppDevices.removeWhere((_, d) => isSelfIp(d.ip));
  }

  @visibleForTesting
  void registerWifiDeviceForTest(
    String ip, {
    String? mac,
    String? customName,
    String? hintPlatform,
  }) =>
      _registerDiscoveredWifiDevice(
        ip,
        mac: mac,
        customName: customName,
        hintPlatform: hintPlatform,
      );

  bool _isWifiConnected = true;
  bool get isWifiConnected => _isWifiConnected;

  final Map<String, PeerDevice> _peers = {};
  final Map<String, PeerDevice> _nonAppDevices = {};
  final Map<String, DateTime> _wifiReachableIps = {};
  final Map<String, String> _deviceNameCache = {};
  final Map<String, DateTime> _genericNameCacheUntil = {};
  int _beaconTick = 0;
  final Map<String, String> _arpTable = {};
  final Map<String, int> _arpFailStreak = {};
  final Map<String, DateTime> _lastBeaconReplyAt = {};
  final Map<String, DateTime> _ssdpXmlFetchedAt = {};
  final Map<String, DateTime> _castInfoFetchedAt = {};
  final Map<String, String> _mdnsDeviceNames = {};
  final Map<String, String> _mdnsDevicePlatforms = {};
  DateTime? _lastMdnsSweepAt;
  bool _isScanningSubnet = false;
  bool _rescanRequested = false;
  bool _isUpdatingLocalIp = false;
  bool _isHarvestingNeighbors = false;
  bool _isRadarRealtimeActive = false;
  bool _isCallActive = false;
  bool _disposed = false;
  String _gatewayIp = '';
  int _prefixLength = 24;
  String _wifiIface = '';
  String _wifiSignature = '';
  int _realtimeTick = 0;
  DateTime? _lastSubnetScanAt;
  DateTime? _lastBtDiscoveryAt;
  DateTime? _lastTcpProbeAt;
  DateTime? _lastWinArpAt;
  Timer? _debounceNotifyTimer;
  Timer? _radarRealtimeTimer;

  /// Suppresses aggressive LAN sweeps, ARP subprocesses, and classic BT discovery
  /// while a voice/video call is active so calls stay rock-steady.
  void setCallActive(bool active) {
    if (_isCallActive == active) return;
    _isCallActive = active;
    if (!active && _isRadarRealtimeActive && _isWifiConnected) {
      broadcastBurst();
    }
  }

  String get gatewayIp => _gatewayIp;
  bool get isRadarRealtimeActive => _isRadarRealtimeActive;

  void _safeNotifyListeners() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  void _pruneDiscoveryCaches() {
    final now = DateTime.now();
    _lastBeaconReplyAt.removeWhere((_, ts) => now.difference(ts).inSeconds > 60);
    _wifiReachableIps.removeWhere((_, ts) => now.difference(ts).inSeconds > 60);
    _nonAppDevices.removeWhere((_, d) => now.difference(d.lastSeen).inSeconds > 45);
    while (_arpTable.length > 512) {
      _arpTable.remove(_arpTable.keys.first);
    }
    while (_arpFailStreak.length > 512) {
      _arpFailStreak.remove(_arpFailStreak.keys.first);
    }
    while (_deviceNameCache.length > 512) {
      _deviceNameCache.remove(_deviceNameCache.keys.first);
    }
    while (_mdnsDeviceNames.length > 512) {
      final k = _mdnsDeviceNames.keys.first;
      _mdnsDeviceNames.remove(k);
      _mdnsDevicePlatforms.remove(k);
    }
    while (_castInfoFetchedAt.length > 256) {
      _castInfoFetchedAt.remove(_castInfoFetchedAt.keys.first);
    }
  }

  String? _lookupArpMac(String ip) => _arpTable[ip];

  void _debouncedNotify() {
    if (_disposed) return;
    if (_debounceNotifyTimer != null) return;
    _debounceNotifyTimer = Timer(const Duration(milliseconds: 120), () {
      _debounceNotifyTimer = null;
      _safeNotifyListeners();
    });
  }

  String? _wifiSsid;
  String? get wifiSsid => _wifiSsid;

  static String? lookupMacVendor(String? mac) => _lookupMacVendor(mac);

  String resolveGatewayName(String? vendor, {String? ssid}) {
    final s = (ssid ?? _wifiSsid ?? '').toLowerCase();

    // 1. Check if connected Wi-Fi SSID indicates the ISP
    if (s.contains('airtel')) {
      if (vendor != null && vendor.isNotEmpty) {
        if (vendor.contains('Nokia')) return 'Airtel Xstream Fiber (Nokia)';
        if (vendor.contains('ZTE')) return 'Airtel Xstream Fiber (ZTE)';
        return 'Airtel Xstream Fiber ($vendor)';
      }
      return 'Airtel Xstream Fiber';
    }

    if (s.contains('jio')) {
      return 'JioFiber Gateway';
    }

    if (s.contains('act') || s.contains('fibernet')) {
      return vendor != null ? 'ACT Fibernet ($vendor)' : 'ACT Fibernet Router';
    }

    if (s.contains('bsnl')) {
      return vendor != null ? 'BSNL Bharat Fiber ($vendor)' : 'BSNL Fiber Gateway';
    }

    if (s.contains('hathway')) {
      return 'Hathway Broadband Router';
    }

    // 2. Hardware Vendor from MAC OUI lookup
    if (vendor != null && vendor.isNotEmpty) {
      if (vendor.contains('Airtel')) {
        if (vendor.contains('Nokia')) return 'Nokia GPON Gateway';
        if (vendor.contains('ZTE')) return 'ZTE Fiber Gateway';
      }
      return vendor;
    }

    // 3. Fallback: NEVER misleadingly say Nokia!
    return 'Wi-Fi Router (Gateway)';
  }

  void Function(PeerDevice peer)? onPeerCameOnline;
  void Function()? onWifiDisconnected;
  void Function(bool connected)? onWifiStateChanged;
  void Function(String peerId)? onPeerWentOffline;
  void Function(String peerId)? onPeerConflictEvicted;

  bool _isLowPowerBackground = false;
  bool get isLowPowerBackground => _isLowPowerBackground;

  int _cleanupElapsedSec = 0;

  void _restartCleanupTimer() {
    _cleanupTimer?.cancel();
    final stepSec = _isLowPowerBackground ? 4 : 1;
    _cleanupTimer = Timer.periodic(Duration(seconds: stepSec), (_) {
      if (_disposed) return;
      _cleanupElapsedSec += stepSec;
      _checkPeerStatuses();
      final ipCheckInterval = _isLowPowerBackground ? 12 : 6;
      if (_cleanupElapsedSec % ipCheckInterval < stepSec) {
        updateLocalIp();
      }
      if (_isWifiConnected && !_isCallActive) {
        if (_listenSocket == null) unawaited(_startListener());
        if (_broadcastSocket == null) unawaited(_startBroadcaster());
      }
      if (!_isLowPowerBackground && !_isRadarRealtimeActive && _cleanupElapsedSec % 12 == 0) {
        _harvestNeighborCache();
      }
    });
  }

  /// Reduces background LAN/ARP polling and slows `_cleanupTimer` (1s -> 4s)
  /// plus UDP presence beacons (3s -> 9s) while app is hidden/paused.
  void setLowPowerBackground(bool active) {
    if (_isLowPowerBackground == active) return;
    _isLowPowerBackground = active;
    if (_cleanupTimer != null && !_disposed) {
      _restartCleanupTimer();
    }
    if (!active && !_disposed && _isWifiConnected) {
      unawaited(updateLocalIp());
      broadcastNow();
      if (_isRadarRealtimeActive) {
        unawaited(scanSubnetForWifiDevices(force: true));
      }
    }
  }

  final Set<String> _currentlyOnlineIds = {};
  final Map<String, String> _lastPeerStatusSig = {};
  String _lastNonAppKeySig = '';

  void markPeerOffline(String peerId) {
    if (_peers.containsKey(peerId)) {
      _peers[peerId]!.lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
      _currentlyOnlineIds.remove(peerId);
      _lastPeerStatusSig.remove(peerId);
      onPeerWentOffline?.call(peerId);
      notifyListeners();
    }
  }

  void handleWifiStateChanged(bool connected) {
    debugPrint('NetworkService handleWifiStateChanged: connected=$connected');
    if (!connected) {
      _onWifiLost();
    } else {
      _onWifiRestored();
    }
  }

  void _resetWifiLanDiscoveryCaches({bool clearPeerWifiIps = false}) {
    _nonAppDevices.clear();
    _wifiReachableIps.clear();
    _arpTable.clear();
    _arpFailStreak.clear();
    _deviceNameCache.clear();
    _genericNameCacheUntil.clear();
    _mdnsDeviceNames.clear();
    _mdnsDevicePlatforms.clear();
    _castInfoFetchedAt.clear();
    _ssdpXmlFetchedAt.clear();
    _lastMdnsSweepAt = null;
    if (clearPeerWifiIps) {
      for (final p in _peers.values) {
        p.ip = '';
        p.lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
      }
      _currentlyOnlineIds.removeWhere((id) {
        final p = _peers[id];
        return p == null || !(settings.isBluetoothHybridEnabled && p.isBleOnline);
      });
    }
  }

  final Set<String> _radarRealtimeOwners = {};

  void setRadarRealtimeActive(bool active, {String owner = 'default'}) {
    if (_disposed) return;
    if (active) {
      _radarRealtimeOwners.add(owner);
    } else {
      _radarRealtimeOwners.remove(owner);
    }
    final shouldBeActive = _radarRealtimeOwners.isNotEmpty;
    if (_isRadarRealtimeActive == shouldBeActive) {
      if (active && shouldBeActive && !_isLowPowerBackground) {
        final allowForce = !Platform.isWindows ||
            _lastTcpProbeAt == null ||
            DateTime.now().difference(_lastTcpProbeAt!) >= const Duration(seconds: 10);
        unawaited(scanSubnetForWifiDevices(force: allowForce));
      }
      return;
    }
    _isRadarRealtimeActive = shouldBeActive;
    _radarRealtimeTimer?.cancel();
    _radarRealtimeTimer = null;
    if (!shouldBeActive) {
      _burstTimer?.cancel();
      _burstTimer = null;
      return;
    }

    _realtimeTick = 0;
    if (!_isLowPowerBackground) {
      broadcastBurst();
      final allowForce = !Platform.isWindows ||
          _lastTcpProbeAt == null ||
          DateTime.now().difference(_lastTcpProbeAt!) >= const Duration(seconds: 10);
      unawaited(scanSubnetForWifiDevices(force: allowForce));
    }

    _radarRealtimeTimer = Timer.periodic(const Duration(milliseconds: 4500), (_) {
      if (_disposed || !_isRadarRealtimeActive || _isCallActive || _isLowPowerBackground) return;
      _realtimeTick++;
      if (!_isWifiConnected) {
        unawaited(updateLocalIp());
        return;
      }
      broadcastBurst();
      if (_realtimeTick % 4 == 1) {
        // Every ~18s: full subnet sweep without bypassing call/background guards.
        unawaited(scanSubnetForWifiDevices(force: false));
      } else if (_realtimeTick % 2 == 0) {
        // Even ticks: lightweight active verification evicts disconnected STALE clients rapidly.
        unawaited(_harvestNeighborCache(activeVerifyStale: true));
      }
    });
  }

  void _onWifiLost() {
    _isWifiConnected = false;
    _myLocalIp = null;
    _myLocalIps.clear();
    _gatewayIp = '';
    _wifiIface = '';
    _wifiSignature = '';
    for (final entry in _peers.entries) {
      entry.value.ip = '';
      entry.value.lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
      if (!(settings.isBluetoothHybridEnabled && entry.value.isBleOnline)) {
        _currentlyOnlineIds.remove(entry.key);
      }
    }
    _resetWifiLanDiscoveryCaches();
    _broadcastSub?.cancel();
    _broadcastSub = null;
    _broadcastSocket?.close();
    _broadcastSocket = null;
    _listenSub?.cancel();
    _listenSub = null;
    _listenSocket?.close();
    _listenSocket = null;
    _beaconTimer?.cancel();
    _beaconTimer = null;
    // Preserve chat history and offline/BLE peers across Wi-Fi transitions.
    onWifiDisconnected?.call();
    onWifiStateChanged?.call(false);
    notifyListeners();
  }

  Future<void> _onWifiRestored() async {
    try {
      final ssid = await NativeAudioService.getWifiSsid();
      if (ssid.isNotEmpty) {
        _wifiSsid = ssid;
      }
    } catch (_) {}
    final ip = await updateLocalIp();
    if (ip != null && ip.isNotEmpty) {
      _isWifiConnected = true;
      onWifiStateChanged?.call(true);
      await _startListener();
      await _startBroadcaster();
      broadcastBurst();
      scanSubnetForWifiDevices();
      notifyListeners();
    }
  }

  Timer? _burstTimer;

  void broadcastBurst() {
    if (_disposed || skipNetworkIoForTest) return;
    _sendBeacon();
    _burstTimer?.cancel();
    _burstTimer = Timer(const Duration(milliseconds: 250), () {
      _burstTimer = null;
      if (!_disposed && _isWifiConnected) _sendBeacon();
    });
  }

  List<PeerDevice> get nonAppDevices {
    if (!_isWifiConnected) return const [];
    final allAppPeerIps = _peers.values.where((p) => p.hasApp && p.ip.isNotEmpty).map((p) => p.ip).toSet();
    final allAppPeerMacs = _peers.values
        .where((p) => p.hasApp && p.mac != null && p.mac!.isNotEmpty)
        .map((p) => p.mac!.toLowerCase())
        .toSet();

    final result = <PeerDevice>[];
    final seenIps = <String>{};
    final seenMacs = <String>{};
    final now = DateTime.now();

    for (final d in _nonAppDevices.values) {
      // Exclude self IPs across all local interfaces
      if (isSelfIp(d.ip) || isSelfDevice(d)) continue;
      if (d.ip.endsWith('.255') || d.ip.endsWith('.0') || d.ip == '255.255.255.255') continue;
      // Exclude any device that has downloaded the app or is a known app peer (by IP or MAC)
      if (allAppPeerIps.contains(d.ip)) continue;
      final macLower = d.mac?.toLowerCase();
      if (macLower != null && macLower.isNotEmpty && allAppPeerMacs.contains(macLower)) continue;
      // Evict stale non-app devices not verified in the last 45 seconds
      if (now.difference(d.lastSeen).inSeconds > 45) continue;
      // Deduplicate strictly by IP and MAC so every unique network device appears once
      if (seenIps.contains(d.ip)) continue;
      if (macLower != null && macLower.isNotEmpty && seenMacs.contains(macLower)) continue;
      seenIps.add(d.ip);
      if (macLower != null && macLower.isNotEmpty) seenMacs.add(macLower);
      result.add(d);
    }
    return result;
  }

  /// Identifies whether a discovered [PeerDevice] represents the Wi-Fi router / gateway
  /// itself rather than a connected user/client device.
  static bool isRouterOrGatewayDevice(
    PeerDevice device, {
    String? myLocalIp,
    String? gatewayIp,
  }) {
    if (device.hasApp) return false;
    final platform = device.platform.toLowerCase().trim();
    if (platform == 'router' || platform == 'gateway') return true;
    final ip = device.ip.trim();
    if (ip.isEmpty) return false;
    if (myLocalIp != null && ip == myLocalIp.trim()) return false;
    final gw = gatewayIp?.trim() ?? '';
    if (gw.isNotEmpty) {
      return ip == gw;
    }
    if (ip.endsWith('.1')) {
      return true;
    }
    final name = device.name.toLowerCase().trim();
    if (name.contains('router') ||
        name.contains('gateway') ||
        name.contains('xstream fiber') ||
        name.contains('jiofiber gateway') ||
        name.contains('fiber gateway')) {
      return true;
    }
    return false;
  }

  /// Connected Wi-Fi devices without Tap Send, excluding the Wi-Fi router/gateway itself.
  List<PeerDevice> get connectedWifiClients => nonAppDevices
      .where((d) => !isRouterOrGatewayDevice(
            d,
            myLocalIp: _myLocalIp,
            gatewayIp: _gatewayIp,
          ))
      .toList();

  /// Discovered Wi-Fi gateway/router entries (excluded from connected device count).
  List<PeerDevice> get gatewayDevices => nonAppDevices
      .where((d) => isRouterOrGatewayDevice(
            d,
            myLocalIp: _myLocalIp,
            gatewayIp: _gatewayIp,
          ))
      .toList();

  /// Total connected nearby/LAN devices (Tap Send peers + Wi-Fi client devices),
  /// strictly excluding self and the Wi-Fi router/gateway itself.
  int get totalConnectedDevicesCount {
    final offlineWifiAppCount = peers
        .where((p) => !isPeerReachableNow(p) && isPeerReachableOnWifi(p))
        .length;
    return onlinePeers.length + connectedWifiClients.length + offlineWifiAppCount;
  }

  bool isPeerReachableOnWifi(PeerDevice peer) {
    if (!_isWifiConnected) return false;
    if (peer.isWifiOnline) return true;
    if (peer.ip.isNotEmpty) {
      final seen = _wifiReachableIps[peer.ip];
      if (seen != null && DateTime.now().difference(seen).inSeconds <= 45) {
        return true;
      }
    }
    final peerMac = peer.mac?.toLowerCase();
    if (peerMac != null && peerMac.isNotEmpty) {
      for (final entry in _arpTable.entries) {
        if (entry.value == peerMac) {
          final seen = _wifiReachableIps[entry.key];
          if (seen != null && DateTime.now().difference(seen).inSeconds <= 45) {
            if (peer.ip != entry.key && !isSelfIp(entry.key)) {
              peer.ip = entry.key;
            }
            return true;
          }
        }
      }
    }
    return false;
  }

  @visibleForTesting
  void markIpReachableOnWifiForTest(String ip) {
    _wifiReachableIps[ip] = DateTime.now();
  }

  bool isPeerReachableNow(PeerDevice peer) {
    final wifiOk = _isWifiConnected && peer.isWifiOnline;
    final bleOk = settings.isBluetoothHybridEnabled && peer.isBleOnline;
    switch (settings.transportMode) {
      case 'bluetooth':
        return bleOk;
      case 'wifi':
        return wifiOk;
      case 'hybrid':
      default:
        return wifiOk || bleOk;
    }
  }

  PeerDevice? findPeerById(String id) => _peers[id];

  void upsertBlePeer(PeerDevice blePeer) {
    if (blePeer.id.isEmpty || isSelfDevice(blePeer)) return;
    final existing = _peers[blePeer.id];
    if (existing != null) {
      if (blePeer.bleAddress != null && blePeer.bleAddress!.isNotEmpty) {
        existing.bleAddress = blePeer.bleAddress;
      }
      existing.bleLastSeen = blePeer.bleLastSeen ?? DateTime.now();
      if (blePeer.rssi != null) {
        existing.rssi = blePeer.rssi;
      }
      final customName = storageService?.getCustomPeerName(blePeer.id);
      if (customName != null && customName.isNotEmpty) {
        existing.name = customName;
      } else if (blePeer.name.isNotEmpty && blePeer.name != 'Nearby Peer') {
        existing.name = blePeer.name;
      }
      final customIcon = storageService?.getCustomPeerIcon(blePeer.id);
      if (customIcon != null) {
        existing.customIcon = customIcon;
      }
      if (blePeer.platform != 'unknown' && existing.platform == 'unknown') {
        existing.platform = blePeer.platform;
      }
      if (blePeer.ip.isNotEmpty &&
          _isWifiConnected &&
          (existing.ip.isEmpty || !existing.isWifiOnline)) {
        existing.ip = blePeer.ip;
      }
      if (blePeer.port > 1024) {
        existing.port = blePeer.port;
      }
      if (settings.isBluetoothHybridEnabled && !_currentlyOnlineIds.contains(existing.id)) {
        _currentlyOnlineIds.add(existing.id);
        onPeerCameOnline?.call(existing);
      }
      _debouncedNotify();
    } else {
      final customName = storageService?.getCustomPeerName(blePeer.id);
      if (customName != null && customName.isNotEmpty) {
        blePeer.name = customName;
      }
      final customIcon = storageService?.getCustomPeerIcon(blePeer.id);
      if (customIcon != null) {
        blePeer.customIcon = customIcon;
      }
      _peers[blePeer.id] = blePeer;
      if (settings.isBluetoothHybridEnabled) {
        _currentlyOnlineIds.add(blePeer.id);
        onPeerCameOnline?.call(blePeer);
      }
      _persistKnownPeers();
      _debouncedNotify();
    }
  }

  List<PeerDevice> get peers {
    final seenIps = <String>{};
    final seenIds = <String>{};
    final list = <PeerDevice>[];

    // Online & most recently seen peers come first
    final sortedPeers = _peers.values.toList()
      ..sort((a, b) {
        final aOnline = isPeerReachableNow(a);
        final bOnline = isPeerReachableNow(b);
        if (aOnline && !bOnline) return -1;
        if (!aOnline && bOnline) return 1;
        final aSeen = a.bleLastSeen != null && a.bleLastSeen!.isAfter(a.lastSeen) ? a.bleLastSeen! : a.lastSeen;
        final bSeen = b.bleLastSeen != null && b.bleLastSeen!.isAfter(b.lastSeen) ? b.bleLastSeen! : b.lastSeen;
        return bSeen.compareTo(aSeen);
      });

    for (final p in sortedPeers) {
      if (isSelfDevice(p)) continue;
      final lowerName = p.name.trim().toLowerCase();
      if (lowerName == 'device' || lowerName == 'peer device') continue;
      if (seenIds.contains(p.id)) continue;
      if (p.ip.isNotEmpty && seenIps.contains(p.ip)) continue;
      seenIds.add(p.id);
      if (p.ip.isNotEmpty) seenIps.add(p.ip);
      list.add(p);
    }
    list.sort((a, b) {
      final aOnline = isPeerReachableNow(a);
      final bOnline = isPeerReachableNow(b);
      if (aOnline && !bOnline) return -1;
      if (!aOnline && bOnline) return 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return list;
  }

  List<PeerDevice> get onlinePeers {
    final seenIps = <String>{};
    final seenIds = <String>{};
    final list = <PeerDevice>[];

    final sortedPeers = _peers.values.toList()
      ..sort((a, b) {
        final aSeen = a.bleLastSeen != null && a.bleLastSeen!.isAfter(a.lastSeen) ? a.bleLastSeen! : a.lastSeen;
        final bSeen = b.bleLastSeen != null && b.bleLastSeen!.isAfter(b.lastSeen) ? b.bleLastSeen! : b.lastSeen;
        return bSeen.compareTo(aSeen);
      });

    for (final p in sortedPeers) {
      if (!isPeerReachableNow(p)) continue;
      if (isSelfDevice(p)) continue;
      final lowerName = p.name.trim().toLowerCase();
      if (lowerName == 'device' || lowerName == 'peer device') continue;
      if (seenIds.contains(p.id)) continue;
      if (p.ip.isNotEmpty && seenIps.contains(p.ip)) continue;
      seenIds.add(p.id);
      if (p.ip.isNotEmpty) seenIps.add(p.ip);
      list.add(p);
    }
    list.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  NetworkService({required this.settings, this.storageService});

  Future<void> start() async {
    await updateLocalIp();

    if (storageService != null) {
      try {
        final known = await storageService!.loadKnownPeers();
        for (final p in known) {
          if (isSelfDevice(p)) continue;
          final customName = storageService?.getCustomPeerName(p.id);
          if (customName != null && customName.isNotEmpty) {
            p.name = customName;
          }
          final customIcon = storageService?.getCustomPeerIcon(p.id);
          if (customIcon != null) {
            p.customIcon = customIcon;
          }
          p.lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
          _peers[p.id] = p;
        }
        notifyListeners();
      } catch (_) {}
    }

    await _startListener();
    await _startBroadcaster();

    // Run initial LAN discovery once (skipped if updateLocalIp already started one)
    scanSubnetForWifiDevices();

    // Check periodically for status changes (online/standby transition) & harvest neighbors
    _cleanupElapsedSec = 0;
    _restartCleanupTimer();
  }

  Future<void> _syncNativeWifiInfo({bool resetOnNetworkChange = true}) async {
    if (!Platform.isAndroid) return;
    try {
      final info = await NativeAudioService.getWifiNetworkInfo();
      if (info == null) return;
      final connected = info['connected'] == true;
      final localIp = (info['localIp'] as String? ?? '').trim();
      final gatewayIp = (info['gatewayIp'] as String? ?? '').trim();
      final prefixLen = (info['prefixLength'] as num?)?.toInt() ?? 24;
      final ssid = (info['ssid'] as String? ?? '').trim();
      final iface = (info['iface'] as String? ?? '').trim();
      final sig = (info['signature'] as String? ?? '').trim();

      if (!connected || localIp.isEmpty) {
        if (_wifiSignature.isNotEmpty) {
          _wifiSignature = '';
        }
        return;
      }

      if (ssid.isNotEmpty) _wifiSsid = ssid;
      _gatewayIp = gatewayIp;
      _prefixLength = prefixLen.clamp(8, 30);
      _wifiIface = iface;
      _myLocalIps.add(localIp);
      _myLocalIp ??= localIp;

      if (resetOnNetworkChange &&
          _wifiSignature.isNotEmpty &&
          sig.isNotEmpty &&
          sig != _wifiSignature) {
        debugPrint('[NetworkService] Wi-Fi network changed ($_wifiSignature -> $sig). Resetting LAN caches.');
        _wifiSignature = sig;
        _resetWifiLanDiscoveryCaches(clearPeerWifiIps: true);
        _myLocalIp = localIp;
        _safeNotifyListeners();
        unawaited(scanSubnetForWifiDevices(force: true));
      } else if (sig.isNotEmpty) {
        _wifiSignature = sig;
      }
    } catch (_) {}
  }

  @visibleForTesting
  void handleWifiNetworkChangeForTest({
    required String localIp,
    required String gatewayIp,
    int prefixLength = 24,
    String ssid = '',
  }) {
    final newSig = '$localIp|$prefixLength|$gatewayIp|$ssid';
    if (_wifiSignature.isNotEmpty && newSig != _wifiSignature) {
      _resetWifiLanDiscoveryCaches(clearPeerWifiIps: true);
    }
    _isWifiConnected = localIp.isNotEmpty;
    _myLocalIp = localIp.isEmpty ? null : localIp;
    _myLocalIps
      ..clear()
      ..addAll(localIp.isEmpty ? const <String>[] : <String>[localIp]);
    _gatewayIp = gatewayIp;
    _prefixLength = prefixLength.clamp(8, 30);
    if (ssid.isNotEmpty) _wifiSsid = ssid;
    _wifiSignature = newSig;
    _safeNotifyListeners();
  }

  Future<String?> updateLocalIp() async {
    if (skipNetworkIoForTest || _isUpdatingLocalIp) return _myLocalIp;
    _isUpdatingLocalIp = true;
    try {
      await _syncNativeWifiInfo();
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );

      String? foundIp;
      String? preferredIp;
      final discoveredIps = <String>{};
      for (var interface in interfaces) {
        final name = interface.name.toLowerCase();
        // Skip virtual, loopback, cellular, and VPN tunnel interfaces
        if (name.contains('vethernet') ||
            name.contains('hyper-v') ||
            name.contains('vmware') ||
            name.contains('vbox') ||
            name.contains('virtualbox') ||
            name.contains('virtual') ||
            name.contains('docker') ||
            name.contains('wsl') ||
            name.contains('bluetooth') ||
            name.contains('rmnet') ||
            name.contains('ccmni') ||
            name.contains('pdp_ip') ||
            name.contains('tun') ||
            name.contains('tap') ||
            name.contains('ppp') ||
            name.contains('wg') ||
            name.contains('ipsec') ||
            name == 'lo' ||
            name.startsWith('lo')) {
          continue;
        }

        final isPreferredLan = name.contains('wlan') ||
            name.contains('wi-fi') ||
            name.contains('wifi') ||
            name.contains('eth') ||
            name.startsWith('en') ||
            name.contains('ap');

        for (var addr in interface.addresses) {
          if (!addr.isLoopback &&
              addr.address != '0.0.0.0' &&
              !addr.address.startsWith('127.') &&
              !addr.address.startsWith('169.254.')) {
            discoveredIps.add(addr.address);
            foundIp ??= addr.address;
            if (isPreferredLan) {
              preferredIp ??= addr.address;
            }
          }
        }
      }
      foundIp = preferredIp ?? foundIp;

      final connected = foundIp != null && foundIp.isNotEmpty;
      final ipChanged = foundIp != _myLocalIp || !setEquals(_myLocalIps, discoveredIps);
      _myLocalIps
        ..clear()
        ..addAll(discoveredIps);
      _myLocalIp = foundIp;
      if (_myLocalIps.isNotEmpty) {
        _peers.removeWhere((_, p) => isSelfDevice(p));
        _nonAppDevices.removeWhere((_, d) => isSelfIp(d.ip));
      }

      if (_isWifiConnected != connected || ipChanged) {
        final wasWifiConnected = _isWifiConnected;
        _isWifiConnected = connected;
        if (connected) {
          if (!wasWifiConnected) {
            onWifiStateChanged?.call(true);
          }
          if (ipChanged) {
            _resetWifiLanDiscoveryCaches(clearPeerWifiIps: true);
          }
          await _startListener();
          await _startBroadcaster();
          broadcastBurst();
          scanSubnetForWifiDevices();
        } else {
          _onWifiLost();
        }
        _safeNotifyListeners();
      }
    } catch (e) {
      debugPrint('Error finding local IP: $e');
      _myLocalIp = null;
      _myLocalIps.clear();
      if (_isWifiConnected) {
        _onWifiLost();
      }
    } finally {
      _isUpdatingLocalIp = false;
    }
    return _myLocalIp;
  }

  Future<void> _startListener() async {
    if (_isStartingListener || _disposed) return;
    _isStartingListener = true;
    try {
      await _listenSub?.cancel();
      _listenSub = null;
      _listenSocket?.close();
      _listenSocket = null;

      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        settings.beaconPort,
        reuseAddress: true,
        reusePort: false,
      );
      _listenSocket = socket;
      socket.broadcastEnabled = true;

      _listenSub = socket.listen(
        (RawSocketEvent event) {
          if (event == RawSocketEvent.read) {
            int count = 0;
            while (count < 128) {
              final datagram = socket.receive();
              if (datagram == null) break;
              count++;
              _handleIncomingBeacon(datagram);
            }
          } else if (event == RawSocketEvent.closed) {
            if (_listenSocket == socket) {
              _listenSocket = null;
            }
          }
        },
        onError: (Object e) {
          debugPrint('Beacon listener stream error: $e');
          if (_listenSocket == socket) {
            _listenSocket?.close();
            _listenSocket = null;
          }
        },
        onDone: () {
          if (_listenSocket == socket) {
            _listenSocket = null;
          }
        },
      );
    } catch (e) {
      debugPrint('Error starting beacon listener on port ${settings.beaconPort}: $e');
    } finally {
      _isStartingListener = false;
    }
  }

  void _handleIncomingBeacon(Datagram datagram) {
    try {
      final raw = utf8.decode(datagram.data);
      final json = jsonDecode(raw) as Map<String, dynamic>;

      if (json['type'] != 'landrop_beacon' && json['type'] != 'aarutalks_beacon' && json['type'] != 'taptosend_beacon' && json['type'] != 'tapsend_beacon') return;

      final id = json['id'] as String;
      if (id == settings.deviceId) return; // Ignore own beacon

      final remoteIp = datagram.address.address;
      // Strictly ignore loopback and beacons originating from any local interface on this host
      if (isSelfIp(remoteIp)) {
        return;
      }

      var name = (json['name'] as String?)?.trim() ?? '';
      final osName = (json['osName'] as String?)?.trim() ?? '';
      final isGenericPeerName = name.isEmpty ||
          name == 'Tap Send Device' ||
          name == 'Tap Send Peer' ||
          name == 'Android Device' ||
          name == 'iOS Device' ||
          name == 'Device' ||
          name == 'I2221' ||
          name == '23043RP34I';
      if (isGenericPeerName && osName.isNotEmpty) {
        name = osName;
      }
      if (name.toLowerCase() == settings.deviceName.toLowerCase() &&
          isSelfIp(remoteIp)) {
        return;
      }

      final action = json['action'] as String?;
      if (action == 'offline') {
        if (_peers.containsKey(id)) {
          _peers[id]!.lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
          _currentlyOnlineIds.remove(id);
          onPeerWentOffline?.call(id);
          notifyListeners();
        }
        return;
      }

      final port = (json['port'] as num).toInt();
      final platform = json['platform'] as String? ?? 'unknown';

      if (name == 'I2221') name = 'iQOO Neo 10R';
      if (name == '23043RP34I') name = 'Xiaomi Pad 6';

      _registerOrUpdateTapSendPeer(
        id: id,
        name: name,
        ip: remoteIp,
        port: port,
        platform: platform,
      );
      // Reply once per peer (with cooldown) and NEVER reply to a reply packet (prevents UDP ping-pong storm!)
      final isReply = json['reply'] == true;
      if (!isReply) {
        final now = DateTime.now();
        final lastReply = _lastBeaconReplyAt[remoteIp];
        if (lastReply == null ||
            now.difference(lastReply) >= const Duration(seconds: 6)) {
          _lastBeaconReplyAt[remoteIp] = now;
          _sendBeaconTo(datagram.address, isReply: true);
        }
      }
    } catch (e) {
      debugPrint('Error handling incoming beacon: $e');
    }
  }

  void _registerOrUpdateTapSendPeer({
    required String id,
    required String name,
    required String ip,
    required int port,
    required String platform,
  }) {
    if (id == settings.deviceId) return;
    if (isSelfIp(ip)) return;
    if (name.toLowerCase() == settings.deviceName.toLowerCase() && isSelfIp(ip)) return;

    // 1. DEDUPLICATE & IP PROTECT: If another device previously held this IP under a different ID,
    // evict Wi-Fi-only peers (preserve BLE-online peers by clearing stale Wi-Fi IP only).
    final evictedIds = <String>[];
    _peers.removeWhere((existingId, existing) {
      if (existingId != id && existing.ip == ip) {
        if (existing.isBleOnline) {
          existing.ip = '';
          existing.lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
          return false;
        }
        evictedIds.add(existingId);
        return true;
      }
      return false;
    });
    for (final evictedId in evictedIds) {
      _currentlyOnlineIds.remove(evictedId);
      _lastPeerStatusSig.remove(evictedId);
      onPeerConflictEvicted?.call(evictedId);
    }

    // 2. Remove from non-app devices immediately so it no longer appears in "Other devices on Wi-Fi"
    _nonAppDevices.remove('wifi_$ip');
    _nonAppDevices.removeWhere((k, v) => v.ip == ip);
    final knownMac = _lookupArpMac(ip)?.toLowerCase();
    final customName = storageService?.getCustomPeerName(id);
    final customIcon = storageService?.getCustomPeerIcon(id);
    final effectiveName =
        (customName != null && customName.isNotEmpty) ? customName : name;

    if (_peers.containsKey(id)) {
      final existing = _peers[id]!;
      bool changed = false;
      if (existing.name != effectiveName || existing.ip != ip) {
        existing.name = effectiveName;
        existing.ip = ip;
        changed = true;
      }
      if (existing.customIcon != customIcon && customIcon != null) {
        existing.customIcon = customIcon;
        changed = true;
      }
      if (knownMac != null && knownMac.isNotEmpty && existing.mac != knownMac) {
        existing.mac = knownMac;
        changed = true;
      }
      if (port > 1024 && existing.port != port) {
        existing.port = port;
        changed = true;
      }
      if (platform != 'unknown' && existing.platform != platform) {
        existing.platform = platform;
        changed = true;
      }
      existing.lastSeen = DateTime.now();
      if (!_currentlyOnlineIds.contains(id)) {
        _currentlyOnlineIds.add(id);
        onPeerCameOnline?.call(existing);
        changed = true;
      }
      if (changed) {
        _safeNotifyListeners();
        _persistKnownPeers();
      }
    } else {
      final safePort = (port >= 1025 && port <= 65535) ? port : settings.httpPort;
      final peer = PeerDevice(
        id: id,
        name: effectiveName,
        ip: ip,
        port: safePort,
        platform: platform,
        lastSeen: DateTime.now(),
        mac: knownMac,
        customIcon: customIcon,
      );
      _peers[id] = peer;
      _currentlyOnlineIds.add(id);
      notifyListeners();
      onPeerCameOnline?.call(peer);
      _persistKnownPeers();
    }
  }

  List<int> _buildBeaconBytes({bool isReply = false}) {
    String currentPlatform = 'unknown';
    if (Platform.isWindows) currentPlatform = 'windows';
    if (Platform.isAndroid) currentPlatform = 'android';
    if (Platform.isIOS) currentPlatform = 'ios';
    if (Platform.isMacOS) currentPlatform = 'macos';
    if (Platform.isLinux) currentPlatform = 'linux';

    final packet = {
      'type': 'tapsend_beacon',
      'id': settings.deviceId,
      'name': settings.deviceName,
      if (settings.osDeviceName.trim().isNotEmpty)
        'osName': settings.osDeviceName.trim(),
      'port': settings.httpPort,
      'platform': currentPlatform,
      if (isReply) 'reply': true,
    };
    return utf8.encode(jsonEncode(packet));
  }

  void _sendBeaconTo(
    InternetAddress targetAddress, {
    bool isReply = false,
    List<int>? preencodedBytes,
  }) {
    if (_broadcastSocket == null) return;
    try {
      final bytes = preencodedBytes ?? _buildBeaconBytes(isReply: isReply);
      _broadcastSocket?.send(bytes, targetAddress, settings.beaconPort);
    } catch (_) {}
  }

  Future<void> _startBroadcaster() async {
    if (_isStartingBroadcaster || _disposed) return;
    _isStartingBroadcaster = true;
    try {
      _beaconTimer?.cancel();
      await _broadcastSub?.cancel();
      _broadcastSub = null;
      _broadcastSocket?.close();
      _broadcastSocket = null;

      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      _broadcastSocket = socket;
      socket.broadcastEnabled = true;

      _broadcastSub = socket.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            int count = 0;
            while (count < 10) {
              final datagram = socket.receive();
              if (datagram == null) break;
              count++;
              _handleBroadcastSocketData(datagram);
            }
          } else if (event == RawSocketEvent.closed) {
            if (_broadcastSocket == socket) {
              _broadcastSocket = null;
            }
          }
        },
        onError: (Object e) {
          debugPrint('Broadcaster stream error: $e');
          if (_broadcastSocket == socket) {
            _broadcastSocket?.close();
            _broadcastSocket = null;
          }
        },
        onDone: () {
          if (_broadcastSocket == socket) {
            _broadcastSocket = null;
          }
        },
      );

      // Send initial beacon immediately
      _sendBeacon();

      _beaconTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        if (_isCallActive) return;
        _beaconTick++;
        // Foreground: every 3s. Low-power background: every 9s (fits 14s isWifiOnline TTL).
        if (_isLowPowerBackground && _beaconTick % 3 != 0) return;
        _sendBeacon();
      });
    } catch (e) {
      debugPrint('Error starting broadcaster: $e');
    } finally {
      _isStartingBroadcaster = false;
    }
  }

  /// Strict RFC1918 private LAN IPv4 check used to guard SSDP/UPnP XML fetches against SSRF.
  @visibleForTesting
  static bool isPrivateLanIpv4(String ip) {
    final parts = ip.trim().split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final p in parts) {
      final n = int.tryParse(p);
      if (n == null || n < 0 || n > 255) return false;
      octets.add(n);
    }
    if (octets[0] == 10) return true;
    if (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) return true;
    if (octets[0] == 192 && octets[1] == 168) return true;
    return false;
  }

  /// Validates an SSDP `LOCATION` URL: must be `http`/`https`, no userinfo, valid port,
  /// private RFC1918 IPv4, and strictly match the responding UDP datagram source IP.
  @visibleForTesting
  static Uri? validateSsdpLocationUrl(String rawLocation, String respondingIp) {
    final trimmed = rawLocation.trim();
    if (trimmed.isEmpty || trimmed.length > 512) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    if (uri.userInfo.isNotEmpty) return null;
    final host = uri.host.trim();
    if (host.isEmpty || host != respondingIp.trim()) return null;
    if (!isPrivateLanIpv4(host)) return null;
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    if (port < 1 || port > 65535) return null;
    return uri;
  }

  static String _decodeBasicXmlEntities(String input) => input
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&#39;', "'");

  /// Safely extracts `<friendlyName>` (fallback `<modelName>`) from a UPnP device description XML.
  /// Pure regex/substring parsing — zero DTD, external entities, or code evaluation.
  @visibleForTesting
  static String? parseSsdpXmlDeviceName(String xml) {
    String? extractTag(String tag) {
      final rx = RegExp(
        '<$tag(?:\\s[^>]*)?>([^<]{1,160})</$tag>',
        caseSensitive: false,
      );
      final match = rx.firstMatch(xml);
      if (match == null) return null;
      final cleaned = _decodeBasicXmlEntities(match.group(1) ?? '')
          .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (cleaned.isEmpty) return null;
      final lower = cleaned.toLowerCase();
      if (lower == 'unknown' ||
          lower == 'generic' ||
          lower == 'linux' ||
          lower == 'upnp' ||
          lower == 'device') {
        return null;
      }
      return cleaned.length > 64 ? cleaned.substring(0, 64).trim() : cleaned;
    }

    return extractTag('friendlyName') ?? extractTag('modelName');
  }

  /// Sanitizes a hostname or friendly name received from mDNS, Cast, SSDP, or reverse DNS.
  @visibleForTesting
  static String? sanitizeDiscoveredHostName(String? raw) {
    if (raw == null) return null;
    var s = raw.trim();
    if (s.isEmpty) return null;
    s = s.replaceAll(RegExp(r'\\ '), ' ');
    s = s.replaceAll(
      RegExp(r'\.(local|in-addr\.arpa|lan|home|home\.arpa|dhcp|internal|net)\.?$', caseSensitive: false),
      '',
    );
    // Strip RAOP hex MAC prefix (e.g. "AABBCCDDEEFF@Living Room")
    s = s.replaceAll(RegExp(r'^[0-9A-Fa-f]{12}@'), '');
    // Strip service suffix if leaked
    s = s.replaceAll(RegExp(r'\._[a-z0-9-]+(\._(tcp|udp))?$', caseSensitive: false), '');
    s = s.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (s.length < 2) return null;
    final lower = s.toLowerCase();
    if (lower.startsWith('_') || lower.endsWith('.in-addr.arpa')) return null;
    if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(s)) return null;
    const junkKeywords = {
      'unknown',
      'generic',
      'localhost',
      'device',
      'router',
      'gateway',
      'dsldevice',
      'dhcp',
      'broadcom',
      'connected',
      'local',
      'linux',
      'upnp',
      'wi-fi device',
      'nearby device',
    };
    if (junkKeywords.contains(lower)) return null;
    return s.length > 64 ? s.substring(0, 64).trim() : s;
  }

  static void _writeDnsName(String domain, BytesBuilder out) {
    final labels = domain.trim().replaceAll(RegExp(r'\.+$'), '').split('.');
    for (final label in labels) {
      final bytes = utf8.encode(label);
      if (bytes.isEmpty || bytes.length > 63) continue;
      out.addByte(bytes.length);
      out.add(bytes);
    }
    out.addByte(0);
  }

  @visibleForTesting
  static Uint8List buildMdnsPtrQuery(String domain, {bool unicastResponse = true}) {
    final out = BytesBuilder(copy: false);
    out.add(const [0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
    _writeDnsName(domain, out);
    out.add(const [0x00, 0x0C]); // QTYPE = PTR
    out.add(unicastResponse ? const [0x80, 0x01] : const [0x00, 0x01]); // QCLASS = IN | QU
    return out.toBytes();
  }

  @visibleForTesting
  static Uint8List? buildMdnsReversePtrQuery(String ip) {
    final parts = ip.trim().split('.');
    if (parts.length != 4) return null;
    for (final p in parts) {
      final n = int.tryParse(p);
      if (n == null || n < 0 || n > 255) return null;
    }
    final rev = '${parts[3]}.${parts[2]}.${parts[1]}.${parts[0]}.in-addr.arpa';
    return buildMdnsPtrQuery(rev);
  }

  @visibleForTesting
  static Uint8List buildMdnsMultiServiceQuery() {
    const services = [
      '_googlecast._tcp.local',
      '_airplay._tcp.local',
      '_raop._tcp.local',
      '_companion-link._tcp.local',
      '_ipp._tcp.local',
      '_printer._tcp.local',
    ];
    final out = BytesBuilder(copy: false);
    out.add([0, 0, 0, 0, 0, services.length, 0, 0, 0, 0, 0, 0]);
    for (final svc in services) {
      _writeDnsName(svc, out);
      out.add(const [0x00, 0x0C, 0x80, 0x01]); // PTR, IN | QU
    }
    return out.toBytes();
  }

  static ({String name, int endPos})? _readDnsName(Uint8List data, int startOffset) {
    final lenTotal = data.length;
    final labels = <String>[];
    var pos = startOffset;
    var endPos = -1;
    var jumps = 0;
    final visited = <int>{};
    while (pos < lenTotal) {
      if (jumps > 16 || !visited.add(pos)) return null;
      final b = data[pos];
      if (b == 0) {
        if (endPos == -1) endPos = pos + 1;
        break;
      }
      if ((b & 0xC0) == 0xC0) {
        if (pos + 1 >= lenTotal) return null;
        final ptr = ((b & 0x3F) << 8) | data[pos + 1];
        if (ptr >= lenTotal) return null;
        if (endPos == -1) endPos = pos + 2;
        pos = ptr;
        jumps++;
      } else if ((b & 0xC0) == 0) {
        pos++;
        if (pos + b > lenTotal) return null;
        labels.add(utf8.decode(data.sublist(pos, pos + b), allowMalformed: true));
        pos += b;
      } else {
        return null;
      }
    }
    if (endPos == -1) endPos = pos;
    return (name: labels.join('.'), endPos: endPos);
  }

  /// Safely parses mDNS/DNS-SD response packets (PTR, SRV, TXT `fn`/`n`/`ty`/`md`/`model`/`am`)
  /// with strict bounds checks and compression-pointer cycle protection.
  @visibleForTesting
  static ({String? name, String? platformHint})? parseMdnsResponse(Uint8List data) {
    final lenTotal = data.length;
    if (lenTotal < 12) return null;
    final flags = (data[2] << 8) | data[3];
    if ((flags & 0x8000) == 0) return null;
    final qdCount = (data[4] << 8) | data[5];
    final anCount = (data[6] << 8) | data[7];
    final nsCount = (data[8] << 8) | data[9];
    final arCount = (data[10] << 8) | data[11];
    var pos = 12;
    for (var i = 0; i < (qdCount > 32 ? 32 : qdCount); i++) {
      final q = _readDnsName(data, pos);
      if (q == null) return null;
      pos = q.endPos + 4;
      if (pos > lenTotal) return null;
    }

    String? friendlyName;
    String? ptrName;
    String? srvTarget;
    String? platformHint;

    void hintFromService(String svcLower) {
      if (platformHint != null) return;
      if (svcLower.contains('_googlecast')) {
        platformHint = 'tv';
      } else if (svcLower.contains('_ipp') || svcLower.contains('_printer')) {
        platformHint = 'printer';
      } else if (svcLower.contains('_raop')) {
        platformHint = 'speaker';
      } else if (svcLower.contains('_airplay') || svcLower.contains('_companion-link')) {
        platformHint = 'ios';
      }
    }

    void hintFromModel(String modelLower) {
      if (modelLower.contains('watch')) {
        platformHint = 'watch';
      } else if (modelLower.contains('appletv') ||
          modelLower.contains('chromecast') ||
          modelLower.contains('tv') ||
          modelLower.contains('bravia')) {
        platformHint = 'tv';
      } else if (modelLower.contains('ipad')) {
        platformHint = 'tablet';
      } else if (modelLower.contains('iphone')) {
        platformHint = 'ios';
      } else if (modelLower.contains('mac')) {
        platformHint = 'laptop';
      } else if (modelLower.contains('homepod') ||
          modelLower.contains('speaker') ||
          modelLower.contains('audio')) {
        platformHint = 'speaker';
      }
    }

    final totalRr = anCount + nsCount + arCount;
    for (var i = 0; i < (totalRr > 64 ? 64 : totalRr); i++) {
      final rr = _readDnsName(data, pos);
      if (rr == null) break;
      final rrNameLower = rr.name.toLowerCase();
      hintFromService(rrNameLower);
      pos = rr.endPos;
      if (pos + 10 > lenTotal) break;
      final rrType = (data[pos] << 8) | data[pos + 1];
      final rdLen = (data[pos + 8] << 8) | data[pos + 9];
      pos += 10;
      final rdEnd = pos + rdLen;
      if (rdEnd > lenTotal) break;

      if (rrType == 12) {
        final target = _readDnsName(data, pos);
        if (target != null) {
          hintFromService(target.name.toLowerCase());
          if (rrNameLower.contains('.in-addr.arpa')) {
            ptrName ??= sanitizeDiscoveredHostName(target.name);
          } else {
            final idx = target.name.indexOf('._');
            final inst = idx > 0 ? target.name.substring(0, idx) : target.name;
            ptrName ??= sanitizeDiscoveredHostName(inst);
          }
        }
      } else if (rrType == 33 && rdLen > 6) {
        final target = _readDnsName(data, pos + 6);
        if (target != null) {
          srvTarget ??= sanitizeDiscoveredHostName(target.name);
        }
      } else if (rrType == 16) {
        var tPos = pos;
        while (tPos < rdEnd) {
          final txtLen = data[tPos];
          tPos++;
          if (txtLen == 0 || tPos + txtLen > rdEnd) break;
          final kv = utf8.decode(data.sublist(tPos, tPos + txtLen), allowMalformed: true);
          tPos += txtLen;
          final eq = kv.indexOf('=');
          if (eq <= 0) continue;
          final k = kv.substring(0, eq).toLowerCase();
          final v = kv.substring(eq + 1);
          if (k == 'fn' || k == 'n' || k == 'ty') {
            friendlyName ??= sanitizeDiscoveredHostName(v);
          } else if (k == 'md' || k == 'model' || k == 'am') {
            hintFromModel(v.toLowerCase());
            friendlyName ??= sanitizeDiscoveredHostName(v);
          }
        }
      }
      pos = rdEnd;
    }

    final bestName = friendlyName ?? ptrName ?? srvTarget;
    if (bestName == null && platformHint == null) return null;
    return (name: bestName, platformHint: platformHint);
  }

  /// Extracts a sanitized friendly device name from a Google Cast `/setup/eureka_info` JSON payload.
  @visibleForTesting
  static String? parseCastEurekaInfoName(String jsonBody) {
    try {
      final decoded = jsonDecode(jsonBody);
      if (decoded is! Map) return null;
      final top = decoded['name'];
      if (top is String) {
        final clean = sanitizeDiscoveredHostName(top);
        if (clean != null) return clean;
      }
      final info = decoded['device_info'];
      if (info is Map && info['name'] is String) {
        return sanitizeDiscoveredHostName(info['name'] as String);
      }
    } catch (_) {}
    return null;
  }

  Future<({String? name, String? platform})?> _fetchCastFriendlyName(String ip) async {
    if (skipNetworkIoForTest || isSelfIp(ip) || _disposed) return null;
    if (!isPrivateLanIpv4(ip)) return null;
    final now = DateTime.now();
    final last = _castInfoFetchedAt[ip];
    if (last != null && now.difference(last) < const Duration(minutes: 10)) {
      return null;
    }
    if (_castInfoFetchedAt.length >= 256) {
      _castInfoFetchedAt.remove(_castInfoFetchedAt.keys.first);
    }
    _castInfoFetchedAt[ip] = now;

    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 450)
        ..autoUncompress = false;
      final uri = Uri(
        scheme: 'http',
        host: ip,
        port: 8008,
        path: '/setup/eureka_info',
        queryParameters: const {'params': 'name,device_info'},
      );
      final req = await client.getUrl(uri).timeout(const Duration(milliseconds: 450));
      req.followRedirects = false;
      final resp = await req.close().timeout(const Duration(milliseconds: 450));
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>().catchError((_) {});
        return null;
      }
      final buf = BytesBuilder(copy: false);
      const maxBytes = 16384;
      await for (final chunk in resp.timeout(const Duration(milliseconds: 600))) {
        final rem = maxBytes - buf.length;
        if (rem <= 0) break;
        if (chunk.length <= rem) {
          buf.add(chunk);
        } else {
          buf.add(chunk.take(rem).toList());
          break;
        }
      }
      final name = parseCastEurekaInfoName(
        utf8.decode(buf.takeBytes(), allowMalformed: true),
      );
      if (name != null) {
        _mdnsDeviceNames[ip] = name;
        _mdnsDevicePlatforms[ip] = 'tv';
        return (name: name, platform: 'tv');
      }
    } catch (_) {
    } finally {
      client?.close(force: true);
    }
    return null;
  }

  Future<({String? name, String? platformHint})?> _queryMdnsReversePtr(String ip) async {
    if (skipNetworkIoForTest || isSelfIp(ip) || _disposed || !isPrivateLanIpv4(ip)) {
      return null;
    }
    final query = buildMdnsReversePtrQuery(ip);
    if (query == null) return null;
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final completer = Completer<({String? name, String? platformHint})?>();
      final sub = sock.listen(
        (event) {
          if (event != RawSocketEvent.read || completer.isCompleted) return;
          final dg = sock?.receive();
          if (dg == null || dg.address.address != ip) return;
          final parsed = parseMdnsResponse(Uint8List.fromList(dg.data));
          if (parsed != null && (parsed.name != null || parsed.platformHint != null)) {
            completer.complete(parsed);
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete(null);
        },
      );
      sock.send(query, InternetAddress(ip), 5353);
      final res = await completer.future.timeout(
        const Duration(milliseconds: 550),
        onTimeout: () => null,
      );
      await sub.cancel();
      if (res != null) {
        if (res.name != null && res.name!.isNotEmpty) {
          _mdnsDeviceNames[ip] = res.name!;
        }
        if (res.platformHint != null && res.platformHint!.isNotEmpty) {
          _mdnsDevicePlatforms[ip] = res.platformHint!;
        }
      }
      return res;
    } catch (_) {
      return null;
    } finally {
      try {
        sock?.close();
      } catch (_) {}
    }
  }

  /// Sends a single multi-service mDNS QU browse packet to `224.0.0.251:5353`
  /// so Chromecast/Google TV, AirPlay, iPhones/iPads/Macs, speakers, and printers
  /// return their real friendly names across Android, Windows, and Linux.
  Future<void> _runMdnsDiscoverySweep({bool force = false}) async {
    if (skipNetworkIoForTest || _disposed || !_isWifiConnected) return;
    final now = DateTime.now();
    if (!force &&
        _lastMdnsSweepAt != null &&
        now.difference(_lastMdnsSweepAt!) < const Duration(seconds: 12)) {
      return;
    }
    _lastMdnsSweepAt = now;
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock.broadcastEnabled = true;
      final sub = sock.listen((event) {
        if (event != RawSocketEvent.read || _disposed) return;
        int count = 0;
        while (count < 128) {
          final dg = sock?.receive();
          if (dg == null) break;
          count++;
          final senderIp = dg.address.address;
          if (isSelfIp(senderIp) || !isPrivateLanIpv4(senderIp)) continue;
          final parsed = parseMdnsResponse(Uint8List.fromList(dg.data));
          if (parsed == null) continue;
          if (parsed.name != null && parsed.name!.isNotEmpty) {
            _mdnsDeviceNames[senderIp] = parsed.name!;
          }
          if (parsed.platformHint != null && parsed.platformHint!.isNotEmpty) {
            _mdnsDevicePlatforms[senderIp] = parsed.platformHint!;
          }
          final inferredPlat = inferNonAppPlatform(
            name: parsed.name,
            hintPlatform: parsed.platformHint,
          );
          _registerDiscoveredWifiDevice(
            senderIp,
            customName: parsed.name,
            hintPlatform: inferredPlat == 'unknown' ? null : inferredPlat,
          );
        }
      });
      sock.send(
        buildMdnsMultiServiceQuery(),
        InternetAddress('224.0.0.251'),
        5353,
      );
      await Future<void>.delayed(const Duration(milliseconds: 650));
      await sub.cancel();
    } catch (_) {
    } finally {
      try {
        sock?.close();
      } catch (_) {}
    }
  }

  Future<void> _fetchAndApplySsdpFriendlyName(String rawLocation, String ip) async {
    if (skipNetworkIoForTest || isSelfIp(ip) || _disposed) return;
    final uri = validateSsdpLocationUrl(rawLocation, ip);
    if (uri == null) return;

    final now = DateTime.now();
    final last = _ssdpXmlFetchedAt[ip];
    if (last != null && now.difference(last) < const Duration(minutes: 10)) {
      return;
    }
    if (_ssdpXmlFetchedAt.length >= 128) {
      _ssdpXmlFetchedAt.remove(_ssdpXmlFetchedAt.keys.first);
    }
    _ssdpXmlFetchedAt[ip] = now;

    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 1500)
        ..autoUncompress = false;
      final req = await client
          .getUrl(uri)
          .timeout(const Duration(milliseconds: 1500));
      req.followRedirects = false;
      final resp = await req.close().timeout(const Duration(milliseconds: 1500));
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>().catchError((_) {});
        return;
      }
      final buffer = <int>[];
      const maxBytes = 16384;
      await for (final chunk in resp.timeout(const Duration(milliseconds: 1500))) {
        final remaining = maxBytes - buffer.length;
        if (remaining <= 0) break;
        if (chunk.length <= remaining) {
          buffer.addAll(chunk);
        } else {
          buffer.addAll(chunk.take(remaining));
          break;
        }
      }
      final xml = utf8.decode(buffer, allowMalformed: true);
      final resolved = parseSsdpXmlDeviceName(xml);
      if (resolved != null && resolved.isNotEmpty && !_disposed) {
        final hint = inferNonAppPlatform(name: resolved);
        _registerDiscoveredWifiDevice(
          ip,
          customName: resolved,
          hintPlatform: hint == 'unknown' ? null : hint,
        );
      }
    } catch (_) {
      // Best-effort LAN device label enrichment
    } finally {
      client?.close(force: true);
    }
  }

  void _handleBroadcastSocketData(Datagram datagram) {
    try {
      final text = utf8.decode(datagram.data);
      final ip = datagram.address.address;
      if (text.startsWith('HTTP/1.1 200 OK') || text.contains('NOTIFY * HTTP/1.1')) {
        // SSDP UPnP Response from Smart TV, Chromecast, router, or PC
        String? friendlyName;
        String? serverName;
        String? locationUrl;
        for (final line in text.split('\r\n')) {
          final lower = line.toLowerCase();
          if (lower.startsWith('friendlyname:') || lower.startsWith('fn:')) {
            friendlyName = line.substring(line.indexOf(':') + 1).trim();
          } else if (lower.startsWith('server:')) {
            serverName = line.substring(line.indexOf(':') + 1).trim();
          } else if (lower.startsWith('location:')) {
            locationUrl = line.substring(line.indexOf(':') + 1).trim();
          }
        }
        final name = friendlyName ?? serverName;
        if (name != null && name.isNotEmpty && !isSelfIp(ip)) {
          final inferred = inferNonAppPlatform(name: name);
          _registerDiscoveredWifiDevice(
            ip,
            customName: name,
            hintPlatform: inferred == 'unknown' ? null : inferred,
          );
        }
        if ((friendlyName == null || friendlyName.isEmpty) &&
            locationUrl != null &&
            locationUrl.isNotEmpty &&
            !isSelfIp(ip)) {
          unawaited(_fetchAndApplySsdpFriendlyName(locationUrl, ip));
        }
      }
    } catch (e) {
      debugPrint('Error handling broadcast data: $e');
    }
  }

  void _sendBeacon() {
    if (_broadcastSocket == null) return;

    String currentPlatform = 'unknown';
    if (Platform.isWindows) currentPlatform = 'windows';
    if (Platform.isAndroid) currentPlatform = 'android';
    if (Platform.isIOS) currentPlatform = 'ios';
    if (Platform.isMacOS) currentPlatform = 'macos';
    if (Platform.isLinux) currentPlatform = 'linux';

    final packet = {
      'type': 'tapsend_beacon',
      'id': settings.deviceId,
      'name': settings.deviceName,
      if (settings.osDeviceName.trim().isNotEmpty)
        'osName': settings.osDeviceName.trim(),
      'port': settings.httpPort,
      'platform': currentPlatform,
    };

    final bytes = utf8.encode(jsonEncode(packet));
    try {
      if (_myLocalIp != null && _myLocalIp!.contains('.')) {
        final parts = _myLocalIp!.split('.');
        if (parts.length == 4) {
          _broadcastSocket?.send(
            bytes,
            InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'),
            settings.beaconPort,
          );
        }
      }
      _broadcastSocket?.send(
        bytes,
        InternetAddress('255.255.255.255'),
        settings.beaconPort,
      );
      // Unicast only to recently seen peers so offline historical entries don't trigger ARP storms.
      final now = DateTime.now();
      for (final p in _peers.values) {
        if (p.ip.isNotEmpty &&
            p.ip != _myLocalIp &&
            now.difference(p.lastSeen).inMinutes < 10) {
          try {
            _broadcastSocket?.send(
              bytes,
              InternetAddress(p.ip),
              settings.beaconPort,
            );
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('Error sending beacon: $e');
    }
  }

  void broadcastOffline() {
    if (_broadcastSocket == null) return;
    final packet = {
      'type': 'tapsend_beacon',
      'action': 'offline',
      'id': settings.deviceId,
    };
    final bytes = utf8.encode(jsonEncode(packet));
    try {
      _broadcastSocket?.send(
        bytes,
        InternetAddress('255.255.255.255'),
        settings.beaconPort,
      );
      if (_myLocalIp != null && _myLocalIp!.contains('.')) {
        final parts = _myLocalIp!.split('.');
        if (parts.length == 4) {
          _broadcastSocket?.send(
            bytes,
            InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'),
            settings.beaconPort,
          );
        }
      }
    } catch (e) {
      debugPrint('Error broadcasting offline: $e');
    }
  }

  Timer? _saveKnownPeersTimer;
  void _persistKnownPeers() {
    _saveKnownPeersTimer?.cancel();
    _saveKnownPeersTimer = Timer(const Duration(seconds: 2), () {
      if (storageService != null) {
        final validPeers = _peers.values.where((p) =>
          p.id != settings.deviceId &&
          p.ip != '127.0.0.1' &&
          p.ip != '::1' &&
          (p.ip != _myLocalIp || _myLocalIp == null)
        ).toList();
        storageService!.saveKnownPeers(validPeers);
      }
    });
  }

  @visibleForTesting
  void checkPeerStatusesForTest() => _checkPeerStatuses();

  @visibleForTesting
  void upsertPeerForTest(PeerDevice peer) {
    _peers[peer.id] = peer;
  }

  void _checkPeerStatuses() {
    _pruneDiscoveryCaches();
    bool changed = false;
    final activeKeys = <String>{};
    for (final entry in _peers.entries) {
      final peer = entry.value;
      activeKeys.add(entry.key);
      final wifiOnline = _isWifiConnected && peer.isWifiOnline;
      final bleOnline = settings.isBluetoothHybridEnabled && peer.isBleOnline;
      final wifiReachable = isPeerReachableOnWifi(peer);
      final isOnline = isPeerReachableNow(peer);
      final sig =
          '${wifiOnline ? 1 : 0}${bleOnline ? 1 : 0}${wifiReachable ? 1 : 0}${isOnline ? 1 : 0}';
      if (_lastPeerStatusSig[entry.key] != sig) {
        _lastPeerStatusSig[entry.key] = sig;
        changed = true;
      }
      if (!isOnline && _currentlyOnlineIds.contains(entry.key)) {
        _currentlyOnlineIds.remove(entry.key);
        onPeerWentOffline?.call(entry.key);
        changed = true;
      } else if (isOnline && !_currentlyOnlineIds.contains(entry.key)) {
        _currentlyOnlineIds.add(entry.key);
        onPeerCameOnline?.call(peer);
        changed = true;
      }
    }
    _lastPeerStatusSig.removeWhere((id, _) => !activeKeys.contains(id));

    final nonAppSig = (_nonAppDevices.keys.toList()..sort()).join(',');
    if (nonAppSig != _lastNonAppKeySig) {
      _lastNonAppKeySig = nonAppSig;
      changed = true;
    }

    if (changed) {
      _safeNotifyListeners();
    }
  }

  @visibleForTesting
  static List<String> buildSubnetCandidateIps(
    String localIp,
    int prefixLength, {
    String? gatewayIp,
    Iterable<String> priorityIps = const [],
  }) {
    final parts = localIp.trim().split('.');
    if (parts.length != 4) return const [];
    final octets = <int>[];
    for (final p in parts) {
      final v = int.tryParse(p);
      if (v == null || v < 0 || v > 255) return const [];
      octets.add(v);
    }

    final out = <String>{};
    for (final ip in priorityIps) {
      final trimmed = ip.trim();
      if (trimmed.isNotEmpty && trimmed != localIp) {
        out.add(trimmed);
      }
    }
    if (gatewayIp != null && gatewayIp.trim().isNotEmpty && gatewayIp.trim() != localIp) {
      out.add(gatewayIp.trim());
    }

    final clampedPrefix = prefixLength.clamp(8, 30);
    final ipInt = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3];
    if (clampedPrefix >= 24) {
      final mask = (0xFFFFFFFF << (32 - clampedPrefix)) & 0xFFFFFFFF;
      final network = ipInt & mask;
      final broadcast = network | (~mask & 0xFFFFFFFF);
      for (var host = network + 1; host < broadcast; host++) {
        final cand = '${(host >> 24) & 0xFF}.${(host >> 16) & 0xFF}.${(host >> 8) & 0xFF}.${host & 0xFF}';
        if (cand != localIp) out.add(cand);
      }
    } else {
      final localPrefix = '${octets[0]}.${octets[1]}.${octets[2]}';
      for (var i = 1; i <= 254; i++) {
        final cand = '$localPrefix.$i';
        if (cand != localIp) out.add(cand);
      }
      if (gatewayIp != null && gatewayIp.trim().isNotEmpty) {
        final gwParts = gatewayIp.trim().split('.');
        if (gwParts.length == 4) {
          final gwPrefix = '${gwParts[0]}.${gwParts[1]}.${gwParts[2]}';
          if (gwPrefix != localPrefix) {
            for (var i = 1; i <= 254 && out.length < 510; i++) {
              final cand = '$gwPrefix.$i';
              if (cand != localIp) out.add(cand);
            }
          }
        }
      }
    }
    return out.take(510).toList();
  }

  Future<void> scanSubnetForWifiDevices({bool force = false}) async {
    if (skipNetworkIoForTest || !isWifiConnected || _myLocalIp == null || _disposed) return;
    if (_isCallActive || _isLowPowerBackground) return;
    if (_isScanningSubnet) {
      if (force) _rescanRequested = true;
      return;
    }
    final now = DateTime.now();
    if (!force &&
        _lastSubnetScanAt != null &&
        now.difference(_lastSubnetScanAt!) < const Duration(milliseconds: 1500)) {
      return;
    }
    _isScanningSubnet = true;
    _lastSubnetScanAt = now;
    try {
      await _syncNativeWifiInfo();
      final myIp = _myLocalIp;
      if (myIp == null || !_isWifiConnected) return;

      try {
        final ssid = await NativeAudioService.getWifiSsid();
        if (ssid.isNotEmpty) {
          _wifiSsid = ssid;
        }
      } catch (_) {}
      if (!_isCallActive &&
          (_lastBtDiscoveryAt == null ||
              DateTime.now().difference(_lastBtDiscoveryAt!) >= const Duration(seconds: 120))) {
        _lastBtDiscoveryAt = DateTime.now();
        NativeAudioService.startBluetoothDiscovery();
      }

      // 1. Initial read of verified ARP neighbors
      await _harvestNeighborCache();
      _debouncedNotify();

      final parts = myIp.split('.');
      if (parts.length == 4) {
        final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';

        // 2. Broadcast fast UDP probe & SSDP across subnet to provoke ARP exchange
        final probeBytes = utf8.encode(jsonEncode({'type': 'ping'}));
        try {
          _broadcastSocket?.send(probeBytes, InternetAddress('255.255.255.255'), settings.beaconPort);
          _broadcastSocket?.send(probeBytes, InternetAddress('$prefix.255'), settings.beaconPort);
        } catch (_) {}

        try {
          final ssdpMsg = utf8.encode(
            'M-SEARCH * HTTP/1.1\r\n'
            'HOST: 239.255.255.250:1900\r\n'
            'MAN: "ssdp:discover"\r\n'
            'MX: 2\r\n'
            'ST: ssdp:all\r\n\r\n',
          );
          _broadcastSocket?.send(ssdpMsg, InternetAddress('239.255.255.250'), 1900);
        } catch (_) {}

        // Multi-service mDNS/Bonjour QU browse (Chromecast, AirPlay, iPhone/iPad/Mac, printers)
        unawaited(_runMdnsDiscoverySweep(force: force));

        if (Platform.isAndroid) {
          // 3. Fast native paced UDP + NIO TCP SYN sweep (no ENOBUFS, works across any CIDR/gateway)
          final priorityIps = <String>[
            ..._nonAppDevices.values.map((d) => d.ip),
            ..._peers.values.where((p) => p.ip.isNotEmpty).map((p) => p.ip),
          ];
          final candidateIps = buildSubnetCandidateIps(
            myIp,
            _prefixLength,
            gatewayIp: _gatewayIp,
            priorityIps: priorityIps,
          );
          final wakeBeaconBytes = _buildBeaconBytes(isReply: false);
          final probeRes = await NativeAudioService.probeSubnetHosts(
            ips: candidateIps,
            port: settings.httpPort,
            beaconPort: settings.beaconPort,
            timeoutMs: 260,
            wakeBytes: wakeBeaconBytes,
            iface: _wifiIface,
          );
          if (probeRes != null) {
            await _processAndroidProbeResult(
              probeRes,
              probedIps: candidateIps,
              pruneMissingFromProbed: true,
            );
          }
        } else {
          // Desktop / non-Android fallback
          final wakeBeaconBytes = _buildBeaconBytes(isReply: false);
          for (var i = 1; i <= 254; i++) {
            final targetIp = '$prefix.$i';
            if (isSelfIp(targetIp)) continue;
            try {
              _sendBeaconTo(
                InternetAddress(targetIp),
                isReply: false,
                preencodedBytes: wakeBeaconBytes,
              );
            } catch (_) {}
            if (i % 48 == 0) {
              await Future<void>.delayed(const Duration(milliseconds: 4));
            }
          }
          await Future.delayed(const Duration(milliseconds: 220));
          await _harvestNeighborCache(forceWinArp: true);
          _debouncedNotify();

          final shouldTcpProbe = !_isCallActive &&
              (force ||
                  _lastTcpProbeAt == null ||
                  DateTime.now().difference(_lastTcpProbeAt!) >= const Duration(seconds: 45));
          if (shouldTcpProbe) {
            _lastTcpProbeAt = DateTime.now();
            await _probeSubnetHosts(prefix);
          }
          await _harvestNeighborCache(forceWinArp: true);
        }
      }

      _debouncedNotify();
    } catch (e) {
      debugPrint('Error scanning subnet: $e');
    } finally {
      _isScanningSubnet = false;
      if (_rescanRequested && !_disposed && _isWifiConnected) {
        _rescanRequested = false;
        unawaited(scanSubnetForWifiDevices());
      }
    }
  }

  Future<bool> _probeTapSendHttpInfo(String ip) async {
    if (isSelfIp(ip)) return false;
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 350);
    try {
      final req = await client.getUrl(Uri.parse('http://$ip:${settings.httpPort}/api/info'));
      final resp = await req.close().timeout(const Duration(milliseconds: 400));
      if (resp.statusCode == 200) {
        final buf = BytesBuilder(copy: false);
        await for (final chunk in resp.timeout(const Duration(milliseconds: 500))) {
          buf.add(chunk);
          if (buf.length > 16384) break;
        }
        final body = utf8.decode(buf.takeBytes(), allowMalformed: true);
        final data = jsonDecode(body) as Map<String, dynamic>;
        final id = data['id'] as String?;
        var name = (data['name'] as String?)?.trim();
        if (id != null &&
            id.isNotEmpty &&
            id != settings.deviceId &&
            name != null &&
            name.isNotEmpty) {
          if (name == 'I2221') name = 'iQOO Neo 10R';
          if (name == '23043RP34I') name = 'Xiaomi Pad 6';
          _registerOrUpdateTapSendPeer(
            id: id,
            name: name,
            ip: ip,
            port: settings.httpPort,
            platform: (data['platform'] as String?) ?? 'unknown',
          );
          return true;
        }
      } else {
        await resp.drain<void>();
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
    return false;
  }

  Future<void> _probeSubnetHosts(String prefix) async {
    // Generate full /24 subnet addresses with modest concurrency so desktop UI stays silky smooth
    final ips = List.generate(254, (i) => '$prefix.${i + 1}');
    final chunkSize = Platform.isWindows ? 16 : 20;
    final yieldDelay = Platform.isWindows
        ? const Duration(milliseconds: 12)
        : const Duration(milliseconds: 6);

    for (var i = 0; i < ips.length; i += chunkSize) {
      if (_isCallActive || _disposed || !_isWifiConnected) return;
      final chunk = ips.sublist(i, (i + chunkSize).clamp(0, ips.length));
      await Future.wait(chunk.map((ip) => _probeHost(ip)));
      await Future<void>.delayed(yieldDelay);
    }
  }

  Future<void> _probeHost(String ip) async {
    if (ip == _myLocalIp || ip == '127.0.0.1' || ip.endsWith('.255') || ip.endsWith('.0')) return;

    // Skip active TCP probes if it's already an online Tap Send peer
    if (_peers.values.any((p) => p.ip == ip && p.hasApp)) return;

    // Lightweight port check (check Tap Send port only if open, then common LAN service ports)
    final isGateway = _gatewayIp.isNotEmpty ? ip == _gatewayIp : ip.endsWith('.1');
    final ports = isGateway
        ? [80]
        : (Platform.isWindows
            ? [settings.httpPort, 80, 445, 8008, 8009, 62078]
            : [settings.httpPort, 80, 445, 5353]);

    if (Platform.isWindows && ports.length > 1) {
      final results = await Future.wait<({int port, bool open, bool refused})>(
        ports.map((port) async {
          try {
            final socket = await Socket.connect(
              ip,
              port,
              timeout: const Duration(milliseconds: 200),
            );
            socket.destroy();
            return (port: port, open: true, refused: false);
          } on SocketException catch (e) {
            final refused = e.osError?.errorCode == 111 ||
                e.osError?.errorCode == 61 ||
                e.osError?.errorCode == 10061 ||
                e.message.toLowerCase().contains('refused');
            return (port: port, open: false, refused: refused);
          } catch (_) {
            return (port: port, open: false, refused: false);
          }
        }),
      );
      final tapSendOpen = results.any((r) => r.port == settings.httpPort && r.open);
      if (tapSendOpen && await _probeTapSendHttpInfo(ip)) {
        return;
      }
      final openHit = results.where((r) => r.open);
      if (openHit.isNotEmpty) {
        final mac = _lookupArpMac(ip);
        final hasSmb = openHit.any((r) => r.port == 445);
        final hasApple = openHit.any((r) => r.port == 62078);
        final hasCast = openHit.any((r) => r.port == 8009 || r.port == 8008);
        final hintPlatform = isGateway
            ? 'router'
            : (hasSmb
                ? 'desktop'
                : (hasApple
                    ? 'ios'
                    : (hasCast ? 'tv' : 'unknown')));
        _registerDiscoveredWifiDevice(ip, mac: mac, hintPlatform: hintPlatform);
        return;
      }
      if (results.any((r) => r.refused)) {
        final mac = _lookupArpMac(ip);
        _registerDiscoveredWifiDevice(
          ip,
          mac: mac,
          hintPlatform: isGateway ? 'router' : 'unknown',
        );
      }
      return;
    }

    for (final port in ports) {
      try {
        final socket = await Socket.connect(ip, port, timeout: const Duration(milliseconds: 90));
        socket.destroy();
        if (port == settings.httpPort) {
          final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 250);
          try {
            final req = await client.getUrl(Uri.parse('http://$ip:${settings.httpPort}/api/info'));
            final resp = await req.close().timeout(const Duration(milliseconds: 300));
            if (resp.statusCode == 200) {
              final buf = BytesBuilder(copy: false);
              await for (final chunk in resp.timeout(const Duration(milliseconds: 450))) {
                buf.add(chunk);
                if (buf.length > 16384) break;
              }
              final body = utf8.decode(buf.takeBytes(), allowMalformed: true);
              final data = jsonDecode(body) as Map<String, dynamic>;
              final id = data['id'] as String?;
              var name = (data['name'] as String?)?.trim();
              if (id != null && id.isNotEmpty && id != settings.deviceId && name != null && name.isNotEmpty) {
                if (name == 'I2221') name = 'iQOO Neo 10R';
                if (name == '23043RP34I') name = 'Xiaomi Pad 6';
                _registerOrUpdateTapSendPeer(
                  id: id,
                  name: name,
                  ip: ip,
                  port: settings.httpPort,
                  platform: (data['platform'] as String?) ?? 'unknown',
                );
                return;
              }
            } else {
              await resp.drain<void>();
            }
          } catch (_) {
          } finally {
            client.close(force: true);
          }
        }
        final mac = _lookupArpMac(ip);
        final hintPlatform = isGateway
            ? 'router'
            : (port == 445)
                ? 'desktop'
                : (port == 62078)
                    ? 'ios'
                    : (port == 5353 || port == 8009 || port == 8008)
                        ? 'tv'
                        : 'unknown';
        _registerDiscoveredWifiDevice(ip, mac: mac, hintPlatform: hintPlatform);
        return;
      } on SocketException catch (e) {
        // TCP RST received: proves an active machine exists at this IP
        if (e.osError?.errorCode == 111 ||
            e.osError?.errorCode == 61 ||
            e.osError?.errorCode == 10061 ||
            e.message.toLowerCase().contains('refused')) {
          final mac = _lookupArpMac(ip);
          final hintPlatform = isGateway ? 'router' : 'unknown';
          _registerDiscoveredWifiDevice(ip, mac: mac, hintPlatform: hintPlatform);
          return;
        }
      } catch (_) {}
    }
  }

  Future<void> _harvestNeighborCache({bool activeVerifyStale = false, bool forceWinArp = false}) async {
    if (skipNetworkIoForTest || _isHarvestingNeighbors) return;
    _isHarvestingNeighbors = true;
    try {
      if (Platform.isAndroid) {
        try {
          final detailed = await NativeAudioService.getArpNeighborsDetailed(
            iface: _wifiIface,
          );
          final staleIps = await _applyDetailedArpNeighbors(
            detailed,
            activeProbePerformed: false,
          );
          final verifyCandidates = <String>{
            ...staleIps,
            if (activeVerifyStale) ..._nonAppDevices.values.map((d) => d.ip),
            if (activeVerifyStale)
              ..._peers.values
                  .where((p) => p.ip.isNotEmpty && !isPeerReachableNow(p))
                  .map((p) => p.ip),
          }.where((ip) => ip.isNotEmpty && !isSelfIp(ip)).toList();

          if (activeVerifyStale && verifyCandidates.isNotEmpty && _isWifiConnected) {
            final probeRes = await NativeAudioService.probeSubnetHosts(
              ips: verifyCandidates,
              port: settings.httpPort,
              beaconPort: settings.beaconPort,
              timeoutMs: 240,
              wakeBytes: _buildBeaconBytes(isReply: false),
              iface: _wifiIface,
            );
            if (probeRes != null) {
              await _processAndroidProbeResult(
                probeRes,
                probedIps: verifyCandidates,
                pruneMissingFromProbed: true,
              );
            }
          }
          _debouncedNotify();
          return;
        } catch (_) {}
      }
      if (Platform.isAndroid || Platform.isLinux) {
        try {
          final arpFile = File('/proc/net/arp');
          if (await arpFile.exists()) {
            final lines = await arpFile.readAsLines();
            for (var i = 1; i < lines.length; i++) {
              final parts = lines[i].trim().split(RegExp(r'\s+'));
              if (parts.length >= 4) {
                final ip = parts[0];
                final flags = parts[2];
                final mac = parts[3];
                if (flags == '0x2' && mac != '00:00:00:00:00:00') {
                  _arpTable[ip] = mac.toLowerCase();
                  _wifiReachableIps[ip] = DateTime.now();
                  _registerDiscoveredWifiDevice(ip, mac: mac);
                }
              }
            }
          }
        } catch (_) {}
      } else if (Platform.isWindows) {
        if (_isCallActive) return;
        final now = DateTime.now();
        if (!forceWinArp &&
            _lastWinArpAt != null &&
            now.difference(_lastWinArpAt!) < const Duration(seconds: 15)) {
          return;
        }
        _lastWinArpAt = now;
        final myParts = _myLocalIp?.split('.');
        final lanPrefix = (myParts != null && myParts.length == 4)
            ? '${myParts[0]}.${myParts[1]}.${myParts[2]}.'
            : null;
        try {
          final result = await Process.run('arp', ['-a']);
          final output = result.stdout as String;
          final lineRegex = RegExp(r'(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\s+([0-9a-fA-F\-]{17})');
          for (final match in lineRegex.allMatches(output)) {
            final ip = match.group(1);
            final rawMac = match.group(2)?.replaceAll('-', ':').toLowerCase();
            if (ip == null || rawMac == null) continue;
            // Filter strictly to active LAN subnet unicast hosts (drops WSL, APIPA, multicast, broadcast)
            if (isSelfIp(ip) ||
                ip.startsWith('169.254.') ||
                ip.startsWith('224.') ||
                ip.startsWith('239.') ||
                ip.endsWith('.255') ||
                ip.endsWith('.0') ||
                rawMac == 'ff:ff:ff:ff:ff:ff' ||
                rawMac == '00:00:00:00:00:00' ||
                rawMac.startsWith('01:00:5e:')) {
              continue;
            }
            if (lanPrefix != null && !ip.startsWith(lanPrefix)) continue;
            _arpTable[ip] = rawMac;
            _wifiReachableIps[ip] = now;
            _registerDiscoveredWifiDevice(ip, mac: rawMac);
          }
        } catch (_) {}
      }
    } finally {
      _isHarvestingNeighbors = false;
    }
  }

  Future<void> _processAndroidProbeResult(
    Map<String, dynamic> probeRes, {
    required List<String> probedIps,
    bool pruneMissingFromProbed = false,
  }) async {
    final provenLiveIps = <String>{};

    final openIpsRaw = probeRes['openTapSendIps'];
    if (openIpsRaw is List) {
      final openIps = openIpsRaw.map((e) => e.toString()).toList();
      if (openIps.isNotEmpty) {
        await Future.wait(openIps.map((ip) async {
          provenLiveIps.add(ip);
          await _probeTapSendHttpInfo(ip);
        }));
      }
    }

    final liveHostsRaw = probeRes['liveHosts'];
    if (liveHostsRaw is List) {
      for (final item in liveHostsRaw.whereType<Map<dynamic, dynamic>>()) {
        final ip = (item['ip'] ?? '').toString().trim();
        if (ip.isEmpty || ip.contains(':') || isSelfIp(ip)) continue;
        final mac = (item['mac'] ?? '').toString().trim().toLowerCase();
        final platformHint = (item['platform'] ?? '').toString().trim();
        final hostname = (item['hostname'] ?? '').toString().trim();

        provenLiveIps.add(ip);
        _arpFailStreak[ip] = 0;
        _wifiReachableIps[ip] = DateTime.now();
        if (mac.isNotEmpty &&
            mac != '00:00:00:00:00:00' &&
            mac != 'ff:ff:ff:ff:ff:ff') {
          _arpTable[ip] = mac;
        }
        final cleanHost = sanitizeDiscoveredHostName(hostname);
        if (cleanHost != null) {
          _mdnsDeviceNames[ip] = cleanHost;
        }
        if (platformHint.isNotEmpty && platformHint != 'unknown') {
          _mdnsDevicePlatforms[ip] = platformHint;
        }
        _registerDiscoveredWifiDevice(
          ip,
          mac: mac.isNotEmpty ? mac : null,
          hintPlatform: (platformHint.isNotEmpty && platformHint != 'unknown')
              ? platformHint
              : null,
          customName: cleanHost,
        );
      }
    }

    final rawNeighbors = probeRes['neighbors'];
    if (rawNeighbors is List) {
      final detailed = rawNeighbors
          .whereType<Map<dynamic, dynamic>>()
          .map((m) => m.map((k, v) => MapEntry(k.toString(), (v ?? '').toString())))
          .toList();
      await _applyDetailedArpNeighbors(
        detailed,
        activeProbePerformed: true,
        verifiedLiveIps: provenLiveIps,
      );
    }

    // Even when /system/bin/ip neigh is restricted on Android 11+ (targetSdk 35),
    // prune known non-app IPs that failed EVERY L3/L4 probe twice in a row.
    if (pruneMissingFromProbed && probedIps.isNotEmpty) {
      final probedSet = probedIps.toSet();
      for (final entry in _nonAppDevices.entries.toList()) {
        final ip = entry.value.ip;
        if (!probedSet.contains(ip) || provenLiveIps.contains(ip)) {
          if (provenLiveIps.contains(ip)) _arpFailStreak[ip] = 0;
          continue;
        }
        final streak = (_arpFailStreak[ip] ?? 0) + 1;
        _arpFailStreak[ip] = streak;
        if (streak >= 2) {
          _evictDisconnectedWifiIp(ip);
        }
      }
    }
  }

  @visibleForTesting
  Future<void> applyProbeResultForTest(
    Map<String, dynamic> probeRes, {
    required List<String> probedIps,
  }) =>
      _processAndroidProbeResult(
        probeRes,
        probedIps: probedIps,
        pruneMissingFromProbed: true,
      );

  @visibleForTesting
  Future<List<String>> applyDetailedArpNeighborsForTest(
    List<Map<String, String>> rows, {
    bool activeProbePerformed = false,
    Set<String> verifiedLiveIps = const {},
  }) =>
      _applyDetailedArpNeighbors(
        rows,
        activeProbePerformed: activeProbePerformed,
        verifiedLiveIps: verifiedLiveIps,
      );

  /// Applies Android `ip neigh show` rows with NUD liveness state validation so
  /// disconnected devices (`FAILED`/`INCOMPLETE`) are evicted immediately and
  /// `STALE` entries must re-verify at Layer 2 rather than lingering as ghosts.
  Future<List<String>> _applyDetailedArpNeighbors(
    List<Map<String, String>> rows, {
    required bool activeProbePerformed,
    Set<String> verifiedLiveIps = const {},
  }) async {
    final staleToVerify = <String>[];
    final seenLiveOrStaleIps = <String>{...verifiedLiveIps};

    for (final row in rows) {
      final ip = (row['ip'] ?? '').trim();
      if (ip.isEmpty || ip.contains(':') || isSelfIp(ip)) continue;
      if (ip.endsWith('.255') || ip.endsWith('.0') || ip.startsWith('224.') || ip.startsWith('239.')) {
        continue;
      }
      final mac = (row['mac'] ?? '').trim().toLowerCase();
      final state = (row['state'] ?? 'UNKNOWN').trim().toUpperCase();

      if ((state == 'FAILED' ||
              state == 'INCOMPLETE' ||
              mac.isEmpty ||
              mac == '00:00:00:00:00:00' ||
              mac == 'ff:ff:ff:ff:ff:ff') &&
          !verifiedLiveIps.contains(ip)) {
        _evictDisconnectedWifiIp(ip);
        continue;
      }

      final isLiveNud = verifiedLiveIps.contains(ip) ||
          state == 'REACHABLE' ||
          state == 'DELAY' ||
          state == 'PROBE' ||
          state == 'PERMANENT' ||
          state == 'NOARP';

      seenLiveOrStaleIps.add(ip);
      if (mac.isNotEmpty && mac != '00:00:00:00:00:00') {
        _arpTable[ip] = mac;
      }

      if (isLiveNud) {
        _arpFailStreak[ip] = 0;
        _wifiReachableIps[ip] = DateTime.now();
        _registerDiscoveredWifiDevice(
          ip,
          mac: mac.isNotEmpty ? mac : null,
        );
      } else if (state == 'STALE') {
        if (activeProbePerformed) {
          final streak = (_arpFailStreak[ip] ?? 0) + 1;
          _arpFailStreak[ip] = streak;
          if (streak >= 2) {
            _evictDisconnectedWifiIp(ip);
          } else if (_nonAppDevices.containsKey('wifi_$ip') || _wifiReachableIps.containsKey(ip)) {
            _registerDiscoveredWifiDevice(
              ip,
              mac: mac.isNotEmpty ? mac : null,
              refreshReachableTimestamp: false,
            );
          } else {
            _wifiReachableIps[ip] = DateTime.now();
            _registerDiscoveredWifiDevice(
              ip,
              mac: mac.isNotEmpty ? mac : null,
            );
          }
        } else {
          staleToVerify.add(ip);
          if (!_wifiReachableIps.containsKey(ip)) {
            _wifiReachableIps[ip] = DateTime.now();
            _registerDiscoveredWifiDevice(
              ip,
              mac: mac.isNotEmpty ? mac : null,
            );
          }
        }
      }
    }

    if (activeProbePerformed && rows.isNotEmpty) {
      final existingKeys = _nonAppDevices.keys.toList();
      for (final k in existingKeys) {
        final dev = _nonAppDevices[k];
        if (dev != null && !seenLiveOrStaleIps.contains(dev.ip)) {
          _evictDisconnectedWifiIp(dev.ip);
        }
      }
    }

    return staleToVerify;
  }

  void _evictDisconnectedWifiIp(String ip) {
    _nonAppDevices.remove('wifi_$ip');
    _nonAppDevices.removeWhere((_, v) => v.ip == ip);
    _wifiReachableIps.remove(ip);
    _arpTable.remove(ip);
    _arpFailStreak.remove(ip);
  }

  /// Infers a realistic platform key for a non-Tap-Send LAN device without
  /// assuming every unknown or randomized-MAC host is an Android smartphone.
  static String inferNonAppPlatform({
    String? name,
    String? vendor,
    String? hintPlatform,
    bool isGateway = false,
  }) {
    if (isGateway) return 'router';

    String? classifyText(String? raw, {required bool allowBroadVendor}) {
      if (raw == null || raw.trim().isEmpty) return null;
      final lower = raw.toLowerCase();
      if (RegExp(r'\b(watch|wear|wearable|fitbit|garmin|amazfit|mi ?band|galaxy ?band)\b')
          .hasMatch(lower)) {
        return 'watch';
      }
      if (RegExp(r'\b(tv|television|bravia|webos|tizen|roku|chromecast|fire ?tv|apple ?tv|mi ?box|shield|mediarenderer|airplay)\b')
          .hasMatch(lower)) {
        return 'tv';
      }
      if (RegExp(r'\b(speaker|homepod|echo|alexa|sonos|soundbar|nest ?audio|nest ?mini)\b')
          .hasMatch(lower)) {
        return 'speaker';
      }
      if (RegExp(r'\b(printer|laserjet|deskjet|officejet|epson|canon|brother|ipp)\b')
          .hasMatch(lower)) {
        return 'printer';
      }
      if (lower.contains('router') ||
          lower.contains('gateway') ||
          lower.contains('xstream') ||
          lower.contains('jiofiber')) {
        return 'router';
      }
      if (RegExp(r'\b(ipad|tablet|mi ?pad|xiaomi ?pad|galaxy ?tab|matepad)\b')
          .hasMatch(lower)) {
        return 'tablet';
      }
      if (RegExp(r'\biphone\b').hasMatch(lower)) {
        return 'ios';
      }
      if (RegExp(r'\b(macbook|laptop|notebook|thinkpad|ideapad|chromebook)\b')
          .hasMatch(lower)) {
        return 'laptop';
      }
      if (lower.contains('windows') ||
          lower.contains('desktop') ||
          lower.contains('raspberry pi') ||
          RegExp(r'\b(pc|intel|lite-on|realtek)\b').hasMatch(lower)) {
        return 'desktop';
      }
      if (!allowBroadVendor &&
          (RegExp(r'\b(android|pixel|redmi|poco|oneplus|oppo|realme|vivo|iqoo|phone|mobile)\b')
              .hasMatch(lower))) {
        return 'phone';
      }
      if (allowBroadVendor &&
          (lower.contains('vivo') ||
              lower.contains('iqoo') ||
              lower.contains('oneplus') ||
              lower.contains('oppo') ||
              lower.contains('phone') ||
              lower.contains('mobile'))) {
        return 'phone';
      }
      return null;
    }

    final fromName = classifyText(name, allowBroadVendor: false);
    if (fromName != null) return fromName;

    final cleanHint = hintPlatform?.trim().toLowerCase() ?? '';
    if (cleanHint.isNotEmpty && cleanHint != 'unknown') {
      return cleanHint;
    }

    final fromVendor = classifyText(vendor, allowBroadVendor: true);
    if (fromVendor != null) return fromVendor;

    return 'unknown';
  }

  static String defaultLabelForPlatform(String platform, {bool hasApp = false}) {
    switch (platform.toLowerCase()) {
      case 'watch':
      case 'wearable':
        return 'Smartwatch';
      case 'tv':
        return 'Smart TV';
      case 'ios':
      case 'iphone':
        return 'iPhone / iPad';
      case 'tablet':
      case 'ipad':
        return 'Tablet';
      case 'desktop':
      case 'windows':
        return 'Windows PC';
      case 'laptop':
      case 'macos':
        return 'Laptop';
      case 'router':
      case 'gateway':
        return 'Wi-Fi Router';
      case 'speaker':
        return 'Smart Speaker';
      case 'printer':
        return 'Printer';
      case 'phone':
      case 'android':
        return 'Smartphone';
      default:
        return hasApp ? 'Tap Send Peer' : 'Wi-Fi Device';
    }
  }

  void _registerDiscoveredWifiDevice(
    String ip, {
    String? mac,
    String? hintPlatform,
    String? customName,
    bool refreshReachableTimestamp = true,
  }) {
    if (isSelfIp(ip) || ip == '255.255.255.255' || ip.endsWith('.255') || ip.endsWith('.0')) return;
    if (ip.startsWith('224.') || ip.startsWith('239.') || ip.startsWith('0.')) return;
    if (mac != null && (mac == 'ff:ff:ff:ff:ff:ff' || mac == '00:00:00:00:00:00' || mac.startsWith('01:00:5e'))) return;

    if (refreshReachableTimestamp) {
      _wifiReachableIps[ip] = DateTime.now();
    }

    final normMac = (mac ?? _lookupArpMac(ip))?.toLowerCase();

    PeerDevice? matchedPeer;
    for (final p in _peers.values) {
      if (!p.hasApp) continue;
      if (p.ip == ip) {
        matchedPeer = p;
        break;
      }
      if (normMac != null &&
          normMac.isNotEmpty &&
          p.mac != null &&
          p.mac!.toLowerCase() == normMac) {
        matchedPeer = p;
        break;
      }
    }
    if (matchedPeer != null) {
      bool changed = false;
      if (matchedPeer.ip != ip && !isSelfIp(ip)) {
        matchedPeer.ip = ip;
        _persistKnownPeers();
        changed = true;
      }
      if (normMac != null && normMac.isNotEmpty && matchedPeer.mac != normMac) {
        matchedPeer.mac = normMac;
        _persistKnownPeers();
        changed = true;
      }
      final removedBefore = _nonAppDevices.length;
      _nonAppDevices.remove('wifi_$ip');
      _nonAppDevices.removeWhere((_, v) => v.ip == ip);
      if (changed || _nonAppDevices.length != removedBefore) {
        _debouncedNotify();
      }
      return;
    }

    if (_peers.values.any((p) => p.name.toLowerCase() == settings.deviceName.toLowerCase() && p.ip == ip)) {
      return;
    }

    mac = normMac;
    final userCustom = storageService?.getCustomDeviceName(ip);
    final userIcon = storageService?.getCustomDeviceIcon(ip);
    final cleanDiscovered = sanitizeDiscoveredHostName(customName);
    if (cleanDiscovered != null) {
      _mdnsDeviceNames[ip] = cleanDiscovered;
      _deviceNameCache[ip] = cleanDiscovered;
      _genericNameCacheUntil.remove(ip);
    }
    final cachedDiscovered = _mdnsDeviceNames[ip];
    final effectiveCustom = (userCustom != null && userCustom.isNotEmpty)
        ? userCustom
        : (cleanDiscovered ?? cachedDiscovered);

    final id = 'wifi_$ip';
    final isGateway = _gatewayIp.isNotEmpty ? (ip == _gatewayIp) : ip.endsWith('.1');
    final vendor = _lookupMacVendor(mac);

    final platform = inferNonAppPlatform(
      name: effectiveCustom,
      vendor: vendor,
      hintPlatform: hintPlatform ?? _mdnsDevicePlatforms[ip],
      isGateway: isGateway,
    );

    String initialName;
    if (effectiveCustom != null && effectiveCustom.isNotEmpty) {
      initialName = effectiveCustom;
    } else if (isGateway) {
      initialName = resolveGatewayName(vendor);
    } else if (vendor != null) {
      initialName = vendor;
    } else {
      initialName = defaultLabelForPlatform(platform);
    }

    final existing = _nonAppDevices[id];
    if (existing == null) {
      _nonAppDevices[id] = PeerDevice(
        id: id,
        name: initialName,
        ip: ip,
        port: 80,
        platform: platform,
        lastSeen: DateTime.now(),
        hasApp: false,
        mac: mac,
        customIcon: userIcon,
      );
      _debouncedNotify();
    } else {
      existing.lastSeen = DateTime.now();
      if (existing.mac == null && mac != null) {
        existing.mac = mac;
      }
      if (userIcon != null && existing.customIcon != userIcon) {
        existing.customIcon = userIcon;
      }
      if (effectiveCustom != null && effectiveCustom.isNotEmpty) {
        existing.name = effectiveCustom;
      } else {
        if (vendor != null &&
            (existing.name == 'Wi-Fi Device' ||
                existing.name == 'Nearby Device' ||
                existing.name == 'Android Smartphone')) {
          existing.name = vendor;
        } else if (initialName != 'Wi-Fi Device' &&
            initialName != 'Nearby Device' &&
            (existing.name == 'Wi-Fi Device' ||
                existing.name == 'Nearby Device' ||
                existing.name == 'Android Smartphone')) {
          existing.name = initialName;
        }
      }
      if (platform != 'unknown') {
        existing.platform = platform;
      }
      _debouncedNotify();
    }

    // Asynchronously resolve exact device DNS hostname / netbios name / HTTP info
    _resolveDeviceName(ip, mac, hintPlatform: platform).then((resolvedName) {
      if (resolvedName != null && resolvedName.isNotEmpty) {
        final current = _nonAppDevices[id];
        if (current != null) {
          bool updated = false;
          final savedCustom = storageService?.getCustomDeviceName(ip);
          final targetName =
              (savedCustom != null && savedCustom.isNotEmpty)
                  ? savedCustom
                  : resolvedName;
          if (current.name != targetName) {
            current.name = targetName;
            updated = true;
          }
          final refinedPlat = inferNonAppPlatform(
            name: targetName,
            vendor: vendor,
            hintPlatform: current.platform,
            isGateway: isGateway,
          );
          if (refinedPlat != 'unknown' && current.platform != refinedPlat) {
            current.platform = refinedPlat;
            updated = true;
          }
          if (updated) _debouncedNotify();
        }
      }
    });
  }

  Future<String?> _resolveDeviceName(String ip, String? mac, {String? hintPlatform}) async {
    // 1. User persistent custom nickname
    final custom = storageService?.getCustomDeviceName(ip);
    if (custom != null && custom.isNotEmpty) {
      _deviceNameCache[ip] = custom;
      return custom;
    }

    // 2. Check memory cache (including TTL-cached generic fallbacks to avoid repeat HTTP/DNS/BT probes)
    final cached = _deviceNameCache[ip];
    if (cached != null) {
      final expiry = _genericNameCacheUntil[ip];
      if (expiry == null || DateTime.now().isBefore(expiry)) {
        return cached;
      }
      _genericNameCacheUntil.remove(ip);
      _deviceNameCache.remove(ip);
    }

    mac ??= _lookupArpMac(ip);

    // 3. Gateway Router
    if (_gatewayIp.isNotEmpty ? ip == _gatewayIp : ip.endsWith('.1')) {
      final vendor = _lookupMacVendor(mac);
      final gName = resolveGatewayName(vendor);
      _deviceNameCache[ip] = gName;
      return gName;
    }

    // 4. Check known peers from storage or peer list
    final known = _peers.values.cast<PeerDevice?>().firstWhere(
      (p) => p != null && p.ip == ip && p.name.isNotEmpty && !p.name.startsWith('Device') && p.name != 'Wi-Fi Device' && p.name != 'Nearby Device',
      orElse: () => null,
    );
    if (known != null) {
      var kName = known.name;
      if (kName == 'I2221') kName = 'iQOO Neo 10R';
      if (kName == '23043RP34I') kName = 'Xiaomi Pad 6';
      _deviceNameCache[ip] = kName;
      return kName;
    }

    // 5. Active probe for TapSend HTTP service on settings.httpPort
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 350);
    try {
      final req = await client.getUrl(Uri(scheme: 'http', host: ip, port: settings.httpPort, path: '/api/info'));
      final res = await req.close().timeout(const Duration(milliseconds: 350));
      if (res.statusCode == 200) {
        final buf = BytesBuilder(copy: false);
        await for (final chunk in res.timeout(const Duration(milliseconds: 450))) {
          buf.add(chunk);
          if (buf.length > 16384) break;
        }
        final body = utf8.decode(buf.takeBytes(), allowMalformed: true);
        final json = jsonDecode(body) as Map<String, dynamic>;
        var pName = json['name'] as String? ?? '';
        if (pName == 'I2221') pName = 'iQOO Neo 10R';
        if (pName == '23043RP34I') pName = 'Xiaomi Pad 6';
        if (pName.isNotEmpty && pName != 'Nearby Device') {
          _deviceNameCache[ip] = pName;
          return pName;
        }
      } else {
        await res.drain<void>();
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }

    // 6. Check MAC vendor & already-discovered protocol name (mDNS / Cast / NetBIOS / SSDP)
    final vendor = _lookupMacVendor(mac);
    final preDiscovered = _mdnsDeviceNames[ip];
    if (preDiscovered != null && preDiscovered.isNotEmpty) {
      _genericNameCacheUntil.remove(ip);
      _deviceNameCache[ip] = preDiscovered;
      return preDiscovered;
    }

    // 7. Run Cast eureka_info (port 8008), mDNS unicast reverse PTR (5353),
    //    and router reverse DNS lookup (900ms timeout) concurrently.
    String? castName;
    String? mdnsName;
    String? cleanHostname;
    bool isWindowsPc = false;

    final castFuture = _fetchCastFriendlyName(ip);
    final mdnsFuture = _queryMdnsReversePtr(ip);
    final dnsFuture = () async {
      try {
        final addr = InternetAddress(ip);
        final reversed = await addr.reverse().timeout(const Duration(milliseconds: 900));
        final raw = reversed.host.trim().toLowerCase();
        if (raw.contains('docker') ||
            raw.contains('wsl') ||
            raw.contains('desktop') ||
            raw.contains('windows')) {
          isWindowsPc = true;
        }
        final sanitized = sanitizeDiscoveredHostName(reversed.host);
        if (sanitized != null && sanitized != ip) {
          if (sanitized.toLowerCase() == 'host.docker' ||
              sanitized.toLowerCase() == 'host') {
            isWindowsPc = true;
            return 'Windows PC';
          }
          return sanitized;
        }
      } catch (_) {}
      return null;
    }();

    final castRes = await castFuture;
    final mdnsRes = await mdnsFuture;
    cleanHostname = await dnsFuture;

    castName = castRes?.name;
    mdnsName = mdnsRes?.name;
    final protocolName = castName ?? mdnsName;
    final protocolPlat = castRes?.platform ?? mdnsRes?.platformHint ?? _mdnsDevicePlatforms[ip];

    // Check paired / bonded Bluetooth devices & discovered Bluetooth devices
    List<Map<String, String>> bondedList = [];
    try {
      bondedList = await NativeAudioService.getBondedDevices();
    } catch (_) {}

    String? bondedPcName;
    String? bondedWatchName;
    for (final b in bondedList) {
      final bType = b['type'] ?? '';
      final bName = b['name'] ?? '';
      final bLower = bName.toLowerCase();
      if (bType == 'desktop' || bLower.contains('desktop') || bLower.contains('pc')) {
        bondedPcName ??= bName;
      } else if (bType == 'watch' || bLower.contains('watch')) {
        bondedWatchName ??= bName;
      }
    }

    final bestHost = protocolName ?? cleanHostname;
    final inferredPlat = inferNonAppPlatform(
      name: bestHost,
      vendor: vendor,
      hintPlatform: isWindowsPc ? 'desktop' : (protocolPlat ?? hintPlatform),
    );
    if (inferredPlat != 'unknown') {
      _mdnsDevicePlatforms[ip] = inferredPlat;
    }

    String resultName;
    if (bestHost != null && bestHost.isNotEmpty && bestHost != 'Windows PC') {
      resultName = (vendor != null && !bestHost.toLowerCase().contains(vendor.toLowerCase().split(' ').first))
          ? '$bestHost ($vendor)'
          : bestHost;
      _mdnsDeviceNames[ip] = resultName;
    } else if (isWindowsPc || (vendor != null && vendor.contains('PC')) || inferredPlat == 'desktop') {
      resultName = bondedPcName != null ? '$bondedPcName (Windows PC)' : (vendor ?? 'Windows PC');
    } else if (inferredPlat == 'watch') {
      resultName = bondedWatchName ?? (vendor ?? 'Smartwatch');
    } else if (vendor != null) {
      resultName = vendor;
    } else {
      resultName = defaultLabelForPlatform(inferredPlat);
    }

    final isGeneric = resultName == 'Wi-Fi Device' ||
        resultName == 'Nearby Device' ||
        resultName.startsWith('Device') ||
        resultName.contains('Client');
    if (isGeneric) {
      if (_genericNameCacheUntil.length > 256) _genericNameCacheUntil.clear();
      _deviceNameCache[ip] = resultName;
      _genericNameCacheUntil[ip] = DateTime.now().add(const Duration(seconds: 120));
    } else {
      _genericNameCacheUntil.remove(ip);
      _deviceNameCache[ip] = resultName;
    }
    return resultName;
  }

  void updateDeviceName(String ip, String newName) {
    final clean = newName.trim();
    if (clean.isEmpty) return;

    storageService?.setCustomDeviceName(ip, clean);
    _deviceNameCache[ip] = clean;

    final id = 'wifi_$ip';
    final nonApp = _nonAppDevices[id];
    if (nonApp != null) {
      nonApp.name = clean;
    }
    for (final peer in _peers.values) {
      if (peer.ip == ip) {
        peer.name = clean;
        storageService?.setCustomPeerName(peer.id, clean, ip: ip);
      }
    }
    _debouncedNotify();
  }

  void updatePeerCustomization(
    PeerDevice device, {
    required String name,
    String? iconKey,
  }) {
    final clean = name.trim();
    final normIcon = PeerDevice.normalizeIconKey(iconKey);
    final isNonApp = !device.hasApp || device.id.startsWith('wifi_');

    if (clean.isNotEmpty) {
      device.name = clean;
      storageService?.setCustomPeerName(
        device.id,
        clean,
        ip: device.ip,
        isNonApp: isNonApp,
      );
      if (isNonApp && device.ip.isNotEmpty) {
        _deviceNameCache[device.ip] = clean;
      }
    }

    device.customIcon = normIcon;
    storageService?.setCustomPeerIcon(
      device.id,
      normIcon,
      ip: device.ip,
      isNonApp: isNonApp,
    );

    if (isNonApp) {
      final nonApp = _nonAppDevices[device.id] ??
          (device.ip.isNotEmpty ? _nonAppDevices['wifi_${device.ip}'] : null);
      if (nonApp != null) {
        if (clean.isNotEmpty) nonApp.name = clean;
        nonApp.customIcon = normIcon;
      }
    } else {
      final peer = _peers[device.id];
      if (peer != null) {
        if (clean.isNotEmpty) peer.name = clean;
        peer.customIcon = normIcon;
      }
      _persistKnownPeers();
    }
    _debouncedNotify();
  }

  static String? _lookupMacVendor(String? mac) {
    if (mac == null || mac.length < 8) return null;
    final prefix = mac.toLowerCase().replaceAll('-', ':').substring(0, 8);
    return _macVendorPrefixes[prefix];
  }

  static final Map<String, String> _macVendorPrefixes = {
    // Airtel Xstream Fiber / Nokia GPON Gateways
    '78:bb:5c': 'Airtel Xstream Fiber (Nokia)',
    '0c:36:23': 'Airtel Xstream Fiber (Nokia)',
    'e4:c3:2a': 'Airtel Xstream Fiber (Nokia)',
    'ec:22:80': 'Airtel Xstream Fiber (Nokia)',
    'f4:8e:38': 'Airtel Xstream Fiber (Nokia)',
    'c8:d7:19': 'Airtel Xstream Fiber (Nokia)',
    '9c:9d:7e': 'Airtel Xstream Fiber (Nokia)',
    '50:d4:f7': 'Airtel Xstream Fiber (Nokia)',
    '74:a5:28': 'Airtel Xstream Fiber (Nokia)',
    '38:1a:52': 'Airtel Xstream Fiber (Nokia)',
    '2c:39:96': 'Airtel Xstream Fiber (Nokia)',
    '10:5f:49': 'Airtel Xstream Fiber (Nokia)',
    'a0:d0:dc': 'Airtel Xstream Fiber (Nokia)',
    '40:4a:03': 'Airtel Xstream Fiber (Nokia)',
    '88:f0:31': 'Airtel Xstream Fiber (Nokia)',

    // Reliance Jio / JioFiber Gateways (Direct & Sercomm/Kaon/Foxconn)
    '48:a9:8a': 'JioFiber Gateway',
    '38:a5:36': 'JioFiber Gateway',
    '70:b3:d5': 'JioFiber Gateway',
    'b8:3a:5a': 'JioFiber Gateway',
    '00:1d:93': 'JioFiber Gateway',
    '3c:84:6a': 'JioFiber Gateway',
    '98:97:d1': 'JioFiber Gateway',
    '00:1f:33': 'JioFiber Gateway',
    'f8:7b:8c': 'JioFiber Gateway',

    // ZTE Gateways (Used by Airtel Xstream Fiber & other FTTH)
    '00:1e:73': 'Airtel Xstream Fiber (ZTE)',
    '34:e0:cf': 'Airtel Xstream Fiber (ZTE)',
    '48:28:2f': 'Airtel Xstream Fiber (ZTE)',
    '70:2e:22': 'Airtel Xstream Fiber (ZTE)',
    '74:b5:7e': 'Airtel Xstream Fiber (ZTE)',
    '98:f5:37': 'Airtel Xstream Fiber (ZTE)',
    'cc:7b:35': 'Airtel Xstream Fiber (ZTE)',
    'e8:65:d4': 'Airtel Xstream Fiber (ZTE)',
    'f8:df:a8': 'Airtel Xstream Fiber (ZTE)',

    // Xiaomi / Redmi / POCO
    '00:9e:c8': 'Xiaomi Device',
    '04:cf:8c': 'Xiaomi Device',
    '0c:1d:af': 'Xiaomi Device',
    '14:f6:5a': 'Xiaomi Device',
    '18:59:36': 'Xiaomi Device',
    '28:6c:07': 'Xiaomi Device',
    '34:ce:00': 'Xiaomi Device',
    '3c:bd:3e': 'Xiaomi Device',
    '4c:49:e3': 'Xiaomi Device',
    '50:64:2b': 'Xiaomi Device',
    '58:44:98': 'Xiaomi Device',
    '64:09:80': 'Xiaomi Device',
    '68:df:dd': 'Xiaomi Device',
    '74:23:44': 'Xiaomi Device',
    '78:02:f8': 'Xiaomi Device',
    '78:11:dc': 'Xiaomi Device',
    '7c:1d:d9': 'Xiaomi Device',
    '80:ad:16': 'Xiaomi Device',
    '8c:be:be': 'Xiaomi Device',
    '98:fa:e3': 'Xiaomi Device',
    'a0:86:c6': 'Xiaomi Device',
    'a4:45:19': 'Xiaomi Device',
    'ac:c1:ee': 'Xiaomi Device',
    'b0:e5:ed': 'Xiaomi Device',
    'b4:0e:de': 'Xiaomi Device',
    'b8:a3:86': 'Xiaomi Device',
    'c4:0b:cb': 'Xiaomi Device',
    'd4:97:0b': 'Xiaomi Device',
    'e4:aa:ea': 'Xiaomi Device',
    'f0:b4:29': 'Xiaomi Device',
    'f4:60:e2': 'Xiaomi Device',
    'f8:a4:5f': 'Xiaomi Device',

    // Vivo / iQOO
    '00:ec:0a': 'iQOO / Vivo Phone',
    '10:2c:6b': 'iQOO / Vivo Phone',
    '1c:77:f6': 'iQOO / Vivo Phone',
    '24:7f:20': 'iQOO / Vivo Phone',
    '38:f9:d3': 'iQOO / Vivo Phone',
    '4c:b9:ea': 'iQOO / Vivo Phone',
    '54:40:ad': 'iQOO / Vivo Phone',
    '5c:e8:eb': 'iQOO / Vivo Phone',
    '64:a2:00': 'iQOO / Vivo Phone',
    '74:a7:22': 'iQOO / Vivo Phone',
    '78:79:3a': 'iQOO / Vivo Phone',
    '80:35:c1': 'iQOO / Vivo Phone',
    '90:94:e4': 'iQOO / Vivo Phone',
    '9c:2e:a1': 'iQOO / Vivo Phone',
    'a8:2b:b9': 'iQOO / Vivo Phone',
    'b4:9c:df': 'iQOO / Vivo Phone',
    'c4:93:d9': 'iQOO / Vivo Phone',
    'd0:37:45': 'iQOO / Vivo Phone',
    'dc:2b:2a': 'iQOO / Vivo Phone',
    'e4:3e:d7': 'iQOO / Vivo Phone',
    'f8:84:f2': 'iQOO / Vivo Phone',

    // Samsung (phones, tablets, watches, TVs)
    '00:07:ab': 'Samsung Device',
    '08:08:c2': 'Samsung Device',
    '14:bb:6e': 'Samsung Device',
    '24:4b:81': 'Samsung Device',
    '34:23:ba': 'Samsung Device',
    '40:40:a7': 'Samsung Device',
    '50:01:d9': 'Samsung Device',
    '60:6b:bd': 'Samsung Device',
    '70:2c:1f': 'Samsung Device',
    '80:5b:65': 'Samsung Device',
    '90:18:7c': 'Samsung Device',
    'a0:82:1f': 'Samsung Device',
    'b0:c4:e7': 'Samsung Device',
    'c0:97:27': 'Samsung Device',
    'd0:22:be': 'Samsung Device',
    'e4:7c:f6': 'Samsung Device',
    'f0:25:b7': 'Samsung Device',

    // OnePlus / Oppo / Realme
    '00:22:a9': 'OnePlus / Oppo Phone',
    '10:f9:6f': 'OnePlus / Oppo Phone',
    '2c:57:31': 'OnePlus / Oppo Phone',
    '5c:02:14': 'OnePlus / Oppo Phone',
    '70:af:6a': 'OnePlus / Oppo Phone',
    '88:08:8c': 'OnePlus / Oppo Phone',
    'a4:c4:94': 'OnePlus / Oppo Phone',
    'c4:6e:7b': 'OnePlus / Oppo Phone',
    'e0:dc:ff': 'OnePlus / Oppo Phone',

    // Lite-On / Realtek PC Wi-Fi & Motherboards
    '14:b5:cd': 'Windows PC (Realtek)',
    '00:15:af': 'Windows PC (Lite-On)',
    '00:1c:23': 'Windows PC (Lite-On)',
    '00:26:5e': 'Windows PC (Lite-On)',
    '00:22:fb': 'Windows PC (Lite-On)',
    '00:1e:65': 'Windows PC (Lite-On)',
    '28:16:a8': 'Windows PC (Lite-On)',
    '3c:97:0e': 'Windows PC (Lite-On)',
    '4c:bb:58': 'Windows PC (Lite-On)',
    '74:c6:3b': 'Windows PC (Lite-On)',
    '80:19:34': 'Windows PC (Lite-On)',
    '9c:b6:d0': 'Windows PC (Lite-On)',
    'b0:c0:90': 'Windows PC (Lite-On)',
    'c4:85:08': 'Windows PC (Lite-On)',
    'f0:76:1c': 'Windows PC (Lite-On)',

    // Intel Wireless / Windows Laptops & Desktops
    '00:02:b3': 'Intel Windows PC',
    '00:03:47': 'Intel Windows PC',
    '00:04:23': 'Intel Windows PC',
    '00:0e:0c': 'Intel Windows PC',
    '00:13:02': 'Intel Windows PC',
    '00:13:e8': 'Intel Windows PC',
    '00:15:00': 'Intel Windows PC',
    '00:16:6f': 'Intel Windows PC',
    '00:16:ea': 'Intel Windows PC',
    '00:18:de': 'Intel Windows PC',
    '00:19:d1': 'Intel Windows PC',
    '00:1b:21': 'Intel Windows PC',
    '00:1c:c0': 'Intel Windows PC',
    '00:1d:e0': 'Intel Windows PC',
    '00:1e:64': 'Intel Windows PC',
    '00:1f:3b': 'Intel Windows PC',
    '00:21:5c': 'Intel Windows PC',
    '00:21:6a': 'Intel Windows PC',
    '00:23:14': 'Intel Windows PC',
    '00:24:d6': 'Intel Windows PC',
    '00:24:d7': 'Intel Windows PC',
    '00:27:0e': 'Intel Windows PC',
    '00:27:10': 'Intel Windows PC',
    '00:db:df': 'Intel Windows PC',
    '04:7d:7b': 'Intel Windows PC',
    '04:d9:f5': 'Intel Windows PC',
    '04:ed:33': 'Intel Windows PC',
    '08:00:46': 'Intel Windows PC',
    '08:11:96': 'Intel Windows PC',
    '08:9e:08': 'Intel Windows PC',
    '0c:8b:fd': 'Intel Windows PC',
    '0c:d2:92': 'Intel Windows PC',
    '10:02:b5': 'Intel Windows PC',
    '14:4f:8a': 'Intel Windows PC',
    '18:1d:ea': 'Intel Windows PC',
    '1c:69:7a': 'Intel Windows PC',
    '24:ee:9a': 'Intel Windows PC',
    '28:70:4e': 'Intel Windows PC',
    '2c:60:0c': 'Intel Windows PC',
    '34:13:e8': 'Intel Windows PC',
    '34:e6:ad': 'Intel Windows PC',
    '3c:fd:fe': 'Intel Windows PC',
    '40:a3:cc': 'Intel Windows PC',
    '48:21:0b': 'Intel Windows PC',
    '48:51:b7': 'Intel Windows PC',
    '4c:79:6e': 'Intel Windows PC',
    '50:7b:9d': 'Intel Windows PC',
    '58:94:6b': 'Intel Windows PC',
    '5c:87:9c': 'Intel Windows PC',
    '60:57:18': 'Intel Windows PC',
    '68:05:ca': 'Intel Windows PC',
    '68:54:5a': 'Intel Windows PC',
    '70:1a:04': 'Intel Windows PC',
    '74:70:fd': 'Intel Windows PC',
    '7c:10:c9': 'Intel Windows PC',
    '7c:21:4a': 'Intel Windows PC',
    '80:86:f2': 'Intel Windows PC',
    '80:9b:20': 'Intel Windows PC',
    '84:a9:38': 'Intel Windows PC',
    '88:75:56': 'Intel Windows PC',
    '8c:8d:28': 'Intel Windows PC',
    '94:65:9c': 'Intel Windows PC',
    '98:4f:ee': 'Intel Windows PC',
    'a0:36:bc': 'Intel Windows PC',
    'a0:c5:89': 'Intel Windows PC',
    'a4:02:b9': 'Intel Windows PC',
    'a4:4e:31': 'Intel Windows PC',
    'ac:67:5f': 'Intel Windows PC',
    'ac:74:b1': 'Intel Windows PC',
    'b4:96:91': 'Intel Windows PC',
    'c8:5b:76': 'Intel Windows PC',
    'd0:57:7b': 'Intel Windows PC',
    'd4:3b:04': 'Intel Windows PC',
    'd8:3b:bf': 'Intel Windows PC',
    'dc:53:60': 'Intel Windows PC',
    'e4:70:b8': 'Intel Windows PC',
    'e8:2a:ea': 'Intel Windows PC',
    'f4:4d:30': 'Intel Windows PC',
    'f8:59:71': 'Intel Windows PC',
    'fc:77:74': 'Intel Windows PC',

    // Realtek / PC Ethernet & Wi-Fi
    '00:07:0e': 'Windows PC',
    '00:e0:4c': 'Windows PC',
    '04:79:b7': 'Windows PC',
    '04:d4:c4': 'Windows PC',
    '0c:5b:8f': 'Windows PC',
    '18:56:80': 'Windows PC',
    '20:76:93': 'Windows PC',
    '24:4b:fe': 'Windows PC',
    '28:28:5d': 'Windows PC',
    '40:8d:5c': 'Windows PC',
    '48:5d:60': 'Windows PC',
    '50:3e:aa': 'Windows PC',
    '54:04:a6': 'Windows PC',
    '54:83:3a': 'Windows PC',
    '70:85:c2': 'Windows PC',
    '74:04:f1': 'Windows PC',
    '74:56:3c': 'Windows PC',
    '80:3f:5d': 'Windows PC',
    '84:3a:4b': 'Windows PC',
    '8c:16:45': 'Windows PC',
    '8c:dc:d4': 'Windows PC',
    '90:06:28': 'Windows PC',
    '9c:53:22': 'Windows PC',
    'b4:2e:99': 'Windows PC',
    'bc:62:0e': 'Windows PC',
    'd8:bb:c1': 'Windows PC',
    'dc:85:de': 'Windows PC',
    'e0:cb:4e': 'Windows PC',
    'ec:f4:bb': 'Windows PC',
    'f4:6d:04': 'Windows PC',
    'f8:75:a4': 'Windows PC',

    // Apple Devices (Mac, iPhone, iPad)
    '00:03:93': 'Apple Device',
    '00:05:02': 'Apple Device',
    '00:0a:27': 'Apple Device',
    '00:0a:95': 'Apple Device',
    '00:0d:93': 'Apple Device',
    '00:10:fa': 'Apple Device',
    '00:11:24': 'Apple Device',
    '00:14:51': 'Apple Device',
    '00:16:cb': 'Apple Device',
    '00:17:f2': 'Apple Device',
    '00:19:e3': 'Apple Device',
    '00:1b:63': 'Apple Device',
    '00:1c:b3': 'Apple Device',
    '00:1d:4f': 'Apple Device',
    '00:1e:52': 'Apple Device',
    '00:1e:c2': 'Apple Device',
    '00:21:e9': 'Apple Device',
    '00:22:41': 'Apple Device',
    '00:23:12': 'Apple Device',
    '00:23:32': 'Apple Device',
    '00:23:6c': 'Apple Device',
    '00:24:36': 'Apple Device',
    '00:25:00': 'Apple Device',
    '00:25:4b': 'Apple Device',
    '00:25:bc': 'Apple Device',
    '00:26:08': 'Apple Device',
    '00:26:4a': 'Apple Device',
    '00:26:b0': 'Apple Device',
    '04:0c:ce': 'Apple Device',
    '04:15:52': 'Apple Device',
    '04:26:65': 'Apple Device',
    '04:4b:ed': 'Apple Device',
    '04:54:53': 'Apple Device',
    '04:69:f8': 'Apple Device',
    '04:d3:cf': 'Apple Device',
    '08:00:07': 'Apple Device',
    '08:66:98': 'Apple Device',
    '08:70:45': 'Apple Device',
    '08:e6:89': 'Apple Device',
    '0c:15:39': 'Apple Device',
    '0c:30:21': 'Apple Device',
    '0c:51:01': 'Apple Device',
    '0c:74:c2': 'Apple Device',
    '0c:bc:9f': 'Apple Device',
    '10:1c:0c': 'Apple Device',
    '10:40:f3': 'Apple Device',
    '10:93:e9': 'Apple Device',
    '10:94:bb': 'Apple Device',
    '10:dd:b1': 'Apple Device',
    '14:10:9f': 'Apple Device',
    '14:20:5e': 'Apple Device',
    '14:5a:05': 'Apple Device',
    '14:99:e2': 'Apple Device',
    '18:34:51': 'Apple Device',
    '18:af:61': 'Apple Device',
    '18:e7:28': 'Apple Device',
    '18:ee:69': 'Apple Device',
    '1c:1a:c0': 'Apple Device',
    '1c:36:bb': 'Apple Device',
    '1c:5c:f2': 'Apple Device',
    '1c:9e:46': 'Apple Device',
    '20:76:8f': 'Apple Device',
    '20:78:f0': 'Apple Device',
    '20:a2:e4': 'Apple Device',
    '20:c9:d0': 'Apple Device',
    '24:24:0e': 'Apple Device',
    '24:5b:a7': 'Apple Device',
    '24:a0:74': 'Apple Device',
    '24:a2:e1': 'Apple Device',
    '24:f0:94': 'Apple Device',
    '28:0b:5c': 'Apple Device',
    '28:5a:eb': 'Apple Device',
    '28:6a:ba': 'Apple Device',
    '28:cf:e9': 'Apple Device',
    '28:cf:da': 'Apple Device',
    '28:ed:6a': 'Apple Device',
    '2c:1f:23': 'Apple Device',
    '2c:20:0b': 'Apple Device',
    '2c:33:61': 'Apple Device',
    '2c:be:08': 'Apple Device',
    '30:10:e4': 'Apple Device',
    '30:75:12': 'Apple Device',
    '30:90:ab': 'Apple Device',
    '34:08:bc': 'Apple Device',
    '34:15:9e': 'Apple Device',
    '34:36:3b': 'Apple Device',
    '34:a3:95': 'Apple Device',
    '34:ab:37': 'Apple Device',
    '34:c0:59': 'Apple Device',
    '38:0f:4a': 'Apple Device',
    '38:48:4c': 'Apple Device',
    '38:66:f0': 'Apple Device',
    '38:ca:da': 'Apple Device',
    '3c:07:54': 'Apple Device',
    '3c:15:c2': 'Apple Device',
    '3c:22:fb': 'Apple Device',
    '3c:ab:8e': 'Apple Device',
    '3c:d0:f8': 'Apple Device',
    '3c:e0:72': 'Apple Device',
    '40:30:04': 'Apple Device',
    '40:3c:fc': 'Apple Device',
    '40:4d:7f': 'Apple Device',
    '40:6c:8f': 'Apple Device',
    '40:a6:d9': 'Apple Device',
    '40:b4:cd': 'Apple Device',
    '40:cb:c0': 'Apple Device',
    '40:d3:2d': 'Apple Device',
    '44:00:10': 'Apple Device',
    '44:2a:60': 'Apple Device',
    '44:4c:0c': 'Apple Device',
    '44:fb:42': 'Apple Device',
    '48:43:7c': 'Apple Device',
    '48:60:5f': 'Apple Device',
    '48:74:6e': 'Apple Device',
    '48:a9:1c': 'Apple Device',
    '48:d7:05': 'Apple Device',
    '4c:32:75': 'Apple Device',
    '4c:57:ca': 'Apple Device',
    '4c:7c:5f': 'Apple Device',
    '4c:b1:99': 'Apple Device',
    '50:bc:96': 'Apple Device',
    '50:ea:d6': 'Apple Device',
    '54:26:96': 'Apple Device',
    '54:4e:90': 'Apple Device',
    '54:72:4f': 'Apple Device',
    '54:9f:13': 'Apple Device',
    '54:e4:3a': 'Apple Device',
    '58:55:ca': 'Apple Device',
    '58:b0:35': 'Apple Device',
    '5c:8d:4e': 'Apple Device',
    '5c:96:9d': 'Apple Device',
    '5c:ad:cf': 'Apple Device',
    '60:03:08': 'Apple Device',
    '60:30:d4': 'Apple Device',
    '60:33:4b': 'Apple Device',
    '60:c5:47': 'Apple Device',
    '60:f4:45': 'Apple Device',
    '60:fb:42': 'Apple Device',
    '64:20:0c': 'Apple Device',
    '64:76:ba': 'Apple Device',
    '64:a3:cb': 'Apple Device',
    '64:b0:a6': 'Apple Device',
    '64:c7:53': 'Apple Device',
    '68:5b:35': 'Apple Device',
    '68:64:4b': 'Apple Device',
    '68:96:7b': 'Apple Device',
    '68:a8:6d': 'Apple Device',
    '68:ae:20': 'Apple Device',
    '68:db:ca': 'Apple Device',
    '6c:3e:6d': 'Apple Device',
    '6c:40:08': 'Apple Device',
    '6c:70:9f': 'Apple Device',
    '6c:8d:c1': 'Apple Device',
    '6c:94:66': 'Apple Device',
    '6c:96:cf': 'Apple Device',
    '70:11:24': 'Apple Device',
    '70:14:a6': 'Apple Device',
    '70:3e:ac': 'Apple Device',
    '70:73:cb': 'Apple Device',
    '70:a2:b3': 'Apple Device',
    '70:cd:60': 'Apple Device',
    '70:de:e2': 'Apple Device',
    '74:1b:b2': 'Apple Device',
    '74:81:14': 'Apple Device',
    '74:b5:87': 'Apple Device',
    '74:e1:b6': 'Apple Device',
    '74:e2:f5': 'Apple Device',
    '78:31:c1': 'Apple Device',
    '78:4f:43': 'Apple Device',
    '78:67:d7': 'Apple Device',
    '78:7b:8a': 'Apple Device',
    '78:88:01': 'Apple Device',
    '78:9f:70': 'Apple Device',
    '78:a3:51': 'Apple Device',
    '78:ca:39': 'Apple Device',
    '7c:01:91': 'Apple Device',
    '7c:04:d0': 'Apple Device',
    '7c:11:be': 'Apple Device',
    '7c:50:49': 'Apple Device',
    '7c:6d:62': 'Apple Device',
    '7c:d1:c3': 'Apple Device',
    '7c:fa:df': 'Apple Device',
    '80:00:6e': 'Apple Device',
    '80:49:71': 'Apple Device',
    '80:92:9f': 'Apple Device',
    '80:b0:3d': 'Apple Device',
    '80:d6:05': 'Apple Device',
    '80:e6:50': 'Apple Device',
    '80:ea:96': 'Apple Device',
    '84:2e:27': 'Apple Device',
    '84:38:35': 'Apple Device',
    '84:41:67': 'Apple Device',
    '84:78:8b': 'Apple Device',
    '84:85:06': 'Apple Device',
    '84:89:ad': 'Apple Device',
    '84:fc:ac': 'Apple Device',
    '88:1f:a1': 'Apple Device',
    '88:63:df': 'Apple Device',
    '88:64:40': 'Apple Device',
    '88:66:5a': 'Apple Device',
    '88:c6:63': 'Apple Device',
    '88:cb:87': 'Apple Device',
    '8c:29:37': 'Apple Device',
    '8c:58:77': 'Apple Device',
    '8c:7b:9d': 'Apple Device',
    '8c:7c:92': 'Apple Device',
    '8c:85:90': 'Apple Device',
    '8c:8e:f2': 'Apple Device',
    '90:27:e4': 'Apple Device',
    '90:72:40': 'Apple Device',
    '90:84:0d': 'Apple Device',
    '90:b0:ed': 'Apple Device',
    '90:b2:1f': 'Apple Device',
    '90:c1:c6': 'Apple Device',
    '90:dd:5d': 'Apple Device',
    '94:10:3e': 'Apple Device',
    '94:e9:79': 'Apple Device',
    '94:ea:32': 'Apple Device',
    '98:01:a7': 'Apple Device',
    '98:03:d8': 'Apple Device',
    '98:10:e8': 'Apple Device',
    '98:9e:63': 'Apple Device',
    '98:b8:e3': 'Apple Device',
    '98:d6:bb': 'Apple Device',
    '98:e0:d9': 'Apple Device',
    '9c:04:eb': 'Apple Device',
    '9c:20:7b': 'Apple Device',
    '9c:29:3f': 'Apple Device',
    '9c:35:eb': 'Apple Device',
    '9c:e6:5e': 'Apple Device',
    '9c:f3:87': 'Apple Device',
    '9c:f4:8e': 'Apple Device',
    'a0:18:28': 'Apple Device',
    'a0:3b:e3': 'Apple Device',
    'a0:99:9b': 'Apple Device',
    'a4:31:35': 'Apple Device',
    'a4:5e:60': 'Apple Device',
    'a4:67:06': 'Apple Device',
    'a4:83:e7': 'Apple Device',
    'a4:b1:97': 'Apple Device',
    'a4:c3:61': 'Apple Device',
    'a4:d1:8c': 'Apple Device',
    'a8:20:66': 'Apple Device',
    'a8:5b:78': 'Apple Device',
    'a8:60:b6': 'Apple Device',
    'a8:66:7f': 'Apple Device',
    'a8:8e:24': 'Apple Device',
    'a8:fa:d8': 'Apple Device',
    'ac:1f:74': 'Apple Device',
    'ac:29:3a': 'Apple Device',
    'ac:3c:0b': 'Apple Device',
    'ac:7f:3e': 'Apple Device',
    'ac:87:a3': 'Apple Device',
    'ac:bc:32': 'Apple Device',
    'ac:cf:5c': 'Apple Device',
    'ac:fd:ce': 'Apple Device',
    'b0:19:c6': 'Apple Device',
    'b0:34:95': 'Apple Device',
    'b0:65:bd': 'Apple Device',
    'b0:70:2d': 'Apple Device',
    'b4:18:d1': 'Apple Device',
    'b4:43:0d': 'Apple Device',
    'b4:4b:d2': 'Apple Device',
    'b4:8b:19': 'Apple Device',
    'b4:99:ba': 'Apple Device',
    'b4:f0:ab': 'Apple Device',
    'b8:09:8a': 'Apple Device',
    'b8:17:c2': 'Apple Device',
    'b8:44:d9': 'Apple Device',
    'b8:78:26': 'Apple Device',
    'b8:8d:12': 'Apple Device',
    'b8:c7:5d': 'Apple Device',
    'b8:e8:56': 'Apple Device',
    'b8:f6:b1': 'Apple Device',
    'b8:ff:61': 'Apple Device',
    'bc:52:b7': 'Apple Device',
    'bc:54:36': 'Apple Device',
    'bc:67:78': 'Apple Device',
    'bc:92:6b': 'Apple Device',
    'bc:a8:a6': 'Apple Device',
    'bc:ec:5d': 'Apple Device',
    'bc:fe:d9': 'Apple Device',
    'c0:1a:da': 'Apple Device',
    'c0:84:7d': 'Apple Device',
    'c0:9f:42': 'Apple Device',
    'c0:a5:3e': 'Apple Device',
    'c0:b6:58': 'Apple Device',
    'c0:cc:f8': 'Apple Device',
    'c0:d0:12': 'Apple Device',
    'c0:f2:fb': 'Apple Device',
    'c4:2c:03': 'Apple Device',
    'c4:84:66': 'Apple Device',
    'c4:98:80': 'Apple Device',
    'c4:b3:01': 'Apple Device',
    'c8:1e:e7': 'Apple Device',
    'c8:2a:14': 'Apple Device',
    'c8:33:4b': 'Apple Device',
    'c8:3c:85': 'Apple Device',
    'c8:6f:1d': 'Apple Device',
    'c8:b5:b7': 'Apple Device',
    'c8:bc:c8': 'Apple Device',
    'c8:e0:eb': 'Apple Device',
    'c8:f6:50': 'Apple Device',
    'cc:08:8d': 'Apple Device',
    'cc:08:e0': 'Apple Device',
    'cc:25:ef': 'Apple Device',
    'cc:29:f5': 'Apple Device',
    'cc:44:63': 'Apple Device',
    'cc:78:5f': 'Apple Device',
    'd0:03:4b': 'Apple Device',
    'd0:23:db': 'Apple Device',
    'd0:4f:7e': 'Apple Device',
    'd0:81:7a': 'Apple Device',
    'd0:a6:37': 'Apple Device',
    'd0:c5:f3': 'Apple Device',
    'd4:61:9d': 'Apple Device',
    'd4:90:9c': 'Apple Device',
    'd4:dc:cd': 'Apple Device',
    'd4:f4:6f': 'Apple Device',
    'd8:00:4d': 'Apple Device',
    'd8:1c:79': 'Apple Device',
    'd8:30:62': 'Apple Device',
    'd8:8f:76': 'Apple Device',
    'd8:96:95': 'Apple Device',
    'd8:9e:3f': 'Apple Device',
    'd8:bb:2c': 'Apple Device',
    'd8:cf:9c': 'Apple Device',
    'dc:2b:61': 'Apple Device',
    'dc:37:14': 'Apple Device',
    'dc:52:85': 'Apple Device',
    'dc:a9:04': 'Apple Device',
    'dc:d3:a2': 'Apple Device',
    'e0:5f:45': 'Apple Device',
    'e0:66:78': 'Apple Device',
    'e0:ac:cb': 'Apple Device',
    'e0:b9:ba': 'Apple Device',
    'e0:c7:67': 'Apple Device',
    'e0:c9:7a': 'Apple Device',
    'e0:f5:c6': 'Apple Device',
    'e0:f8:47': 'Apple Device',
    'e4:25:e7': 'Apple Device',
    'e4:8b:7f': 'Apple Device',
    'e4:98:d6': 'Apple Device',
    'e4:9a:79': 'Apple Device',
    'e4:a7:c5': 'Apple Device',
    'e4:ce:8f': 'Apple Device',
    'e8:04:0b': 'Apple Device',
    'e8:06:88': 'Apple Device',
    'e8:80:2e': 'Apple Device',
    'e8:8d:28': 'Apple Device',
    'ec:35:86': 'Apple Device',
    'ec:85:2f': 'Apple Device',
    'ec:ad:b8': 'Apple Device',
    'f0:18:98': 'Apple Device',
    'f0:24:75': 'Apple Device',
    'f0:76:6f': 'Apple Device',
    'f0:98:9d': 'Apple Device',
    'f0:99:bf': 'Apple Device',
    'f0:b4:79': 'Apple Device',
    'f0:c1:f1': 'Apple Device',
    'f0:c3:71': 'Apple Device',
    'f0:db:f8': 'Apple Device',
    'f0:dc:e2': 'Apple Device',
    'f0:f6:1c': 'Apple Device',
    'f4:0f:24': 'Apple Device',
    'f4:1b:a1': 'Apple Device',
    'f4:31:c3': 'Apple Device',
    'f4:37:b7': 'Apple Device',
    'f4:5c:89': 'Apple Device',
    'f4:f1:5a': 'Apple Device',
    'f4:f9:51': 'Apple Device',
    'f8:1e:df': 'Apple Device',
    'f8:27:93': 'Apple Device',
    'f8:38:80': 'Apple Device',
    'f8:4e:73': 'Apple Device',
    'f8:62:14': 'Apple Device',
    'f8:6f:c1': 'Apple Device',
    'f8:87:f1': 'Apple Device',
    'f8:95:ea': 'Apple Device',
    'f8:a9:d0': 'Apple Device',
    'f8:e9:4e': 'Apple Device',
    'fc:18:3c': 'Apple Device',
    'fc:25:7f': 'Apple Device',
    'fc:e9:98': 'Apple Device',

    // TP-Link Routers
    '00:0a:eb': 'TP-Link Router',
    '00:14:78': 'TP-Link Router',
    '00:19:e0': 'TP-Link Router',
    '00:21:27': 'TP-Link Router',
    '00:23:cd': 'TP-Link Router',
    '00:25:86': 'TP-Link Router',
    '00:27:19': 'TP-Link Router',
    '10:fe:ed': 'TP-Link Router',
    '14:cc:20': 'TP-Link Router',
    '14:cf:92': 'TP-Link Router',
    '18:a6:f7': 'TP-Link Router',
    '18:d6:c7': 'TP-Link Router',
    '1c:3b:f3': 'TP-Link Router',
    '20:dc:e6': 'TP-Link Router',
    '24:69:68': 'TP-Link Router',
    '28:2c:02': 'TP-Link Router',
    '30:b5:c2': 'TP-Link Router',
    '34:e8:94': 'TP-Link Router',
    '3c:46:d8': 'TP-Link Router',
    '40:16:9f': 'TP-Link Router',
    '44:33:4c': 'TP-Link Router',
    '50:c7:bf': 'TP-Link Router',
    '54:e6:fc': 'TP-Link Router',
    '5c:63:bf': 'TP-Link Router',
    '60:32:b1': 'TP-Link Router',
    '64:66:b3': 'TP-Link Router',
    '64:70:02': 'TP-Link Router',
    '6c:5a:b0': 'TP-Link Router',
    '70:4f:57': 'TP-Link Router',
    '74:05:a5': 'TP-Link Router',
    '74:da:88': 'TP-Link Router',
    '78:44:76': 'TP-Link Router',
    '7c:8b:ca': 'TP-Link Router',
    '84:16:f9': 'TP-Link Router',
    '8c:21:0a': 'TP-Link Router',
    '90:f6:52': 'TP-Link Router',
    '98:da:c4': 'TP-Link Router',
    '9c:a2:f4': 'TP-Link Router',
    'a0:f3:c1': 'TP-Link Router',
    'a4:2b:b0': 'TP-Link Router',
    'ac:84:c6': 'TP-Link Router',
    'b0:4e:26': 'TP-Link Router',
    'b0:95:75': 'TP-Link Router',
    'b0:be:76': 'JioFiber Gateway',
    'bc:46:99': 'TP-Link Router',
    'c0:06:c3': 'TP-Link Router',
    'c0:25:e9': 'TP-Link Router',
    'c0:4a:00': 'TP-Link Router',
    'c4:6e:1f': 'TP-Link Router',
    'cc:32:e5': 'TP-Link Router',
    'd4:6e:0e': 'TP-Link Router',
    'd8:07:b6': 'TP-Link Router',
    'dc:fe:18': 'TP-Link Router',
    'e8:48:b8': 'TP-Link Router',
    'ec:08:6b': 'TP-Link Router',
    'f4:ec:38': 'TP-Link Router',
    'f8:1a:67': 'TP-Link Router',

    // Netgear Routers
    '20:e5:2a': 'Netgear Router',
    '28:80:88': 'Netgear Router',
    '44:94:fc': 'Netgear Router',
    '84:1b:5e': 'Netgear Router',
    'a0:04:60': 'Netgear Router',
    'c4:04:15': 'Netgear Router',
    'e0:46:9a': 'Netgear Router',

    // D-Link Routers
    '14:d6:4d': 'D-Link Router',
    '28:10:7b': 'D-Link Router',
    '34:08:04': 'D-Link Router',
    'b0:c5:54': 'D-Link Router',
    'c8:d3:a3': 'D-Link Router',
    'fc:75:16': 'D-Link Router',

    // Asus Routers
    '08:60:6e': 'Asus Router',
    '1c:87:2c': 'Asus Router',
    '2c:fd:a1': 'Asus Router',
    '38:2c:4a': 'Asus Router',
    '74:d0:2b': 'Asus Router',
    'ac:22:0b': 'Asus Router',
    'f0:79:59': 'Asus Router',

    // Huawei Routers
    '00:18:82': 'Huawei Router',
    '00:1e:10': 'Huawei Router',
    '00:25:9e': 'Huawei Router',
    '0c:96:bf': 'Huawei Router',
    '24:db:ac': 'Huawei Router',
    '34:cd:be': 'Huawei Router',
    '48:46:fb': 'Huawei Router',

    // Raspberry Pi
    '28:cd:c1': 'Raspberry Pi',
    'b8:27:eb': 'Raspberry Pi',
    'dc:a6:32': 'Raspberry Pi',
    'e4:5f:01': 'Raspberry Pi',
  };

  void removePeer(String peerId) {
    _peers.remove(peerId);
    _currentlyOnlineIds.remove(peerId);
    _lastPeerStatusSig.remove(peerId);
    storageService?.removeKnownPeer(peerId);
    notifyListeners();
  }

  void broadcastNow() {
    _sendBeacon();
  }

  @override
  void dispose() {
    _disposed = true;
    _saveKnownPeersTimer?.cancel();
    _beaconTimer?.cancel();
    _cleanupTimer?.cancel();
    _radarRealtimeTimer?.cancel();
    _burstTimer?.cancel();
    _debounceNotifyTimer?.cancel();
    _listenSub?.cancel();
    _broadcastSub?.cancel();
    _broadcastSocket?.close();
    _listenSocket?.close();
    super.dispose();
  }
}
