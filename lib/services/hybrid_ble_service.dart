import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../models/app_settings.dart';
import '../models/chat_message.dart';
import '../models/peer_device.dart';
import 'ble_chunker.dart';
import 'native_audio_service.dart';

enum BleMeshStatus {
  idle,
  starting,
  active,
  poweredOff,
  unauthorized,
  unsupported,
}

/// Optional Bitchat-style Bluetooth LE dual-role mesh service for Hybrid Mode:
/// discovers nearby Tap Send devices & delivers/relays text messages + receipts
/// up to 3 hops over BLE GATT even when Wi-Fi is unavailable.
class HybridBleService extends ChangeNotifier {
  HybridBleService({required this.settings});

  final AppSettings settings;

  static const MethodChannel _method = MethodChannel('com.tapsend.app/ble_mesh');
  static const EventChannel _events = EventChannel('com.tapsend.app/ble_mesh_events');

  final BleChunkReassembler _reassembler = BleChunkReassembler();
  final LinkedHashMap<String, DateTime> _seenFrameIds =
      LinkedHashMap<String, DateTime>();
  final Map<String, String> _addressByPeerId = <String, String>{};
  final Set<String> _connectedAddresses = <String>{};
  final Map<String, int> _mtuByAddress = <String, int>{};
  final List<Timer> _settleTimers = <Timer>[];
  final Map<String, Completer<bool>> _ackWaiters = <String, Completer<bool>>{};
  final Map<String, Set<String>> _pendingReadReceiptsByPeer = <String, Set<String>>{};
  final Map<String, DateTime> _receiptRetryAfterByPeer = <String, DateTime>{};

  StreamSubscription<dynamic>? _eventSub;
  Timer? _announceTimer;
  int _nextFrameId = 0;
  int _nextFrameSeq = 0;
  String _lastLocalIp = '';

  BleMeshStatus _status = BleMeshStatus.idle;
  BleMeshStatus get status => _status;

  bool get isRunning => _status == BleMeshStatus.active;
  int get connectedLinkCount => _connectedAddresses.length;

  void Function(PeerDevice peer, {int? rssi})? onBlePeerAnnounced;
  void Function(ChatMessage message)? onBleMessageReceived;
  void Function(String readerId, List<String> messageIds)? onBleReceiptReceived;
  void Function(String senderId, bool isTyping)? onBleTypingReceived;
  void Function(String messageId)? onBleDeliveryAck;
  void Function(String messageId, String peerId)? onBleDeliveryAckFromPeer;

  String get _nativePowerMode {
    if (_isCallActive) return 'call_quiet';
    if (settings.transportMode == 'bluetooth') return 'performance';
    if (_isLowPowerBackground && _isWifiConnected) return 'background_standby';
    return 'auto';
  }

  @visibleForTesting
  String get effectivePowerModeForTest => _nativePowerMode;

  bool _isCallActive = false;
  bool _isLowPowerBackground = false;
  bool _isWifiConnected = true;

  /// Suppresses BLE scan/radio fluctuations during active calls without dropping the GATT mesh link.
  void setCallActive(bool active) {
    if (_isCallActive == active) return;
    _isCallActive = active;
    if (active) {
      _announceTimer?.cancel();
      _announceTimer = null;
      _cancelSettleTimers();
    } else {
      _syncAnnounceTimer();
    }
    unawaited(syncConfiguration());
  }

  /// Drops active BLE scanning while hidden in the desktop tray on Wi-Fi,
  /// keeping the GATT server listening for incoming BLE connections at near-zero power.
  void setLowPowerBackground(bool active) {
    if (_isLowPowerBackground == active) return;
    _isLowPowerBackground = active;
    _syncAnnounceTimer();
    unawaited(syncConfiguration());
  }

  /// Automatically resumes active BLE scanning & announces immediately when Wi-Fi disconnects.
  void setWifiConnected(bool connected) {
    if (_isWifiConnected == connected) return;
    _isWifiConnected = connected;
    _syncAnnounceTimer();
    unawaited(syncConfiguration());
    if (!connected && isRunning) {
      unawaited(broadcastAnnouncement());
    }
  }

  @visibleForTesting
  int chunkPayloadBytesForAddress(String address) {
    final mtu = (_mtuByAddress[address] ?? 23).clamp(23, 512);
    return (mtu - 3 - BleChunker.headerBytes).clamp(16, 400);
  }

  bool get _isMobilePlatform =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS || Platform.isWindows);

  String _shortPeerHex() {
    final clean = settings.deviceId.replaceAll('-', '').toLowerCase();
    if (clean.length >= 16) return clean.substring(0, 16);
    return clean.padRight(16, '0');
  }

  Future<void> start({bool requestPermissions = false}) async {
    if (!settings.isBluetoothHybridEnabled) {
      await stop();
      return;
    }
    if (Platform.isAndroid) {
      unawaited(
        NativeAudioService.setBleMeshPersistent(
          settings.persistentBleService && settings.isBluetoothHybridEnabled,
        ),
      );
    }
    if (!_isMobilePlatform) {
      _status = BleMeshStatus.unsupported;
      notifyListeners();
      return;
    }

    if (requestPermissions && Platform.isAndroid) {
      try {
        final statuses = await [
          Permission.bluetoothScan,
          Permission.bluetoothAdvertise,
          Permission.bluetoothConnect,
        ].request();
        final scanDenied = statuses[Permission.bluetoothScan]?.isDenied == true ||
            statuses[Permission.bluetoothScan]?.isPermanentlyDenied == true;
        final connDenied =
            statuses[Permission.bluetoothConnect]?.isDenied == true ||
                statuses[Permission.bluetoothConnect]?.isPermanentlyDenied ==
                    true;
        if (scanDenied && connDenied) {
          _status = BleMeshStatus.unauthorized;
          notifyListeners();
          return;
        }
      } catch (e) {
        debugPrint('[HybridBLE] Permission request failed: $e');
      }
    }

    _status = BleMeshStatus.starting;
    notifyListeners();

    _eventSub ??= _events.receiveBroadcastStream().listen(
      _onNativeEvent,
      onError: (Object e) {
        debugPrint('[HybridBLE] Event stream error: $e');
        _eventSub?.cancel();
        _eventSub = null;
        _status = BleMeshStatus.unsupported;
        _announceTimer?.cancel();
        _announceTimer = null;
        notifyListeners();
      },
    );

    try {
      await _method.invokeMethod<void>('configureBle', <String, dynamic>{
        'peerIdHex': _shortPeerHex(),
        'powerMode': _nativePowerMode,
      });
      final res = await _method.invokeMethod<String>('startMesh');
      _applyNativeState(res ?? 'unknown');
    } on PlatformException catch (e) {
      _announceTimer?.cancel();
      _announceTimer = null;
      if (e.code == 'UNAUTHORIZED') {
        _status = BleMeshStatus.unauthorized;
      } else if (e.code == 'UNSUPPORTED') {
        _status = BleMeshStatus.unsupported;
      } else {
        _status = BleMeshStatus.poweredOff;
      }
      notifyListeners();
    } on MissingPluginException {
      _announceTimer?.cancel();
      _announceTimer = null;
      _status = BleMeshStatus.unsupported;
      notifyListeners();
    }
  }

  void _syncAnnounceTimer() {
    final pauseInBackgroundWifi = _isLowPowerBackground &&
        _isWifiConnected &&
        settings.transportMode != 'bluetooth';
    if (!isRunning || _isCallActive || pauseInBackgroundWifi) {
      _announceTimer?.cancel();
      _announceTimer = null;
      return;
    }
    _announceTimer ??= Timer.periodic(const Duration(seconds: 12), (_) {
      if (isRunning) {
        unawaited(broadcastAnnouncement());
      }
    });
  }

  Future<void> syncConfiguration() async {
    if (!_isMobilePlatform) return;
    try {
      await _method.invokeMethod<void>('configureBle', <String, dynamic>{
        'peerIdHex': _shortPeerHex(),
        'powerMode': _nativePowerMode,
      });
    } catch (_) {}
  }

  void _cancelSettleTimers() {
    for (final t in _settleTimers) {
      t.cancel();
    }
    _settleTimers.clear();
  }

  void _scheduleSettleAnnouncement(Duration delay) {
    late final Timer timer;
    timer = Timer(delay, () {
      _settleTimers.remove(timer);
      if (isRunning && _connectedAddresses.isNotEmpty) {
        unawaited(broadcastAnnouncement());
      }
    });
    _settleTimers.add(timer);
  }

  Future<void> stop() async {
    _announceTimer?.cancel();
    _announceTimer = null;
    _cancelSettleTimers();
    await _eventSub?.cancel();
    _eventSub = null;
    _connectedAddresses.clear();
    _mtuByAddress.clear();
    _addressByPeerId.clear();
    _seenFrameIds.clear();
    _reassembler.clear();
    _completeAllAckWaiters(false);
    if (Platform.isAndroid) {
      unawaited(NativeAudioService.setBleMeshPersistent(false));
    }
    try {
      await _method.invokeMethod<void>('stopMesh');
    } catch (_) {}
    _status = BleMeshStatus.idle;
    notifyListeners();
  }

  String? _currentPlatform() {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    return 'linux';
  }

  Future<void> broadcastAnnouncement({String? localIp}) async {
    if (localIp != null && localIp.isNotEmpty) {
      _lastLocalIp = localIp;
    }
    if (!isRunning) return;
    await _broadcastJson({
      'k': 'ann',
      'fid': '${settings.deviceId}:${DateTime.now().millisecondsSinceEpoch}_${_nextFrameSeq++}',
      'ttl': 2,
      'id': settings.deviceId,
      'name': settings.deviceName,
      if (settings.osDeviceName.trim().isNotEmpty) 'osName': settings.osDeviceName.trim(),
      'plat': _currentPlatform() ?? 'android',
      'ip': localIp ?? _lastLocalIp,
      'port': settings.httpPort,
    });
  }

  Future<bool> sendTextMessage({
    required PeerDevice peer,
    required String content,
    required String messageId,
    String? replyToMessageId,
    String? replyToSenderName,
    String? replyToContent,
    String? replyToType,
  }) async {
    if (!isRunning) return false;
    final safeReplyId = ChatMessage.sanitizeReplyPreview(replyToMessageId, maxLen: 128);
    final safeReplySender = ChatMessage.sanitizeReplyPreview(replyToSenderName, maxLen: 48);
    final safeReplyContent = ChatMessage.sanitizeReplyPreview(replyToContent, maxLen: 96);
    final safeReplyType = ChatMessage.sanitizeReplyType(replyToType);
    final payload = <String, dynamic>{
      'k': 'msg',
      'fid': messageId,
      'ttl': 3,
      'id': messageId,
      'sid': settings.deviceId,
      'sname': settings.deviceName,
      'rid': peer.id,
      'txt': content,
      'ts': DateTime.now().toIso8601String(),
      if (safeReplyId != null && safeReplyContent != null) ...{
        'rtid': safeReplyId,
        'rts': ?safeReplySender,
        'rtc': safeReplyContent,
        'rtt': ?safeReplyType,
      },
    };
    _markSeen(messageId);
    final addr = peer.bleAddress ?? _addressByPeerId[peer.id];
    if (addr != null && addr.isNotEmpty) {
      final sentDirect = await _sendJsonToAddress(addr, payload);
      if (sentDirect) return true;
    }
    if (_connectedAddresses.isEmpty) return false;
    return _broadcastJson(payload);
  }

  String _ackKey(String peerId, String messageId) => '$peerId|$messageId';

  /// Waits for a real end-to-end BLE `ack` frame from [peerId] confirming [messageId]
  /// was received by the peer's app (not merely queued in the local OS GATT buffer).
  Future<bool> waitForBleAck({
    required String peerId,
    required String messageId,
    Duration timeout = const Duration(milliseconds: 900),
  }) {
    final key = _ackKey(peerId, messageId);
    _ackWaiters.remove(key)?.complete(false);
    final completer = Completer<bool>();
    _ackWaiters[key] = completer;
    Timer? timer;
    timer = Timer(timeout, () {
      if (identical(_ackWaiters[key], completer)) {
        _ackWaiters.remove(key);
        if (!completer.isCompleted) completer.complete(false);
      }
    });
    return completer.future.whenComplete(() => timer?.cancel());
  }

  void cancelBleAckWaiter({
    required String peerId,
    required String messageId,
  }) {
    final waiter = _ackWaiters.remove(_ackKey(peerId, messageId));
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(false);
    }
  }

  void _completeAllAckWaiters(bool value) {
    final waiters = _ackWaiters.values.toList();
    _ackWaiters.clear();
    for (final w in waiters) {
      if (!w.isCompleted) w.complete(value);
    }
  }

  void _queueReadReceipts(String peerId, Iterable<String> messageIds) {
    final pid = peerId.trim();
    if (pid.isEmpty) return;
    final set = _pendingReadReceiptsByPeer.putIfAbsent(pid, () => <String>{});
    for (final id in messageIds) {
      if (id.isNotEmpty) set.add(id);
    }
    while (set.length > 100) {
      set.remove(set.first);
    }
    if (set.isEmpty) _pendingReadReceiptsByPeer.remove(pid);
  }

  Future<void> _flushPendingReadReceipts([String? onlyPeerId]) async {
    if (!isRunning || _connectedAddresses.isEmpty) return;
    final keys = onlyPeerId != null
        ? [if (_pendingReadReceiptsByPeer.containsKey(onlyPeerId)) onlyPeerId]
        : _pendingReadReceiptsByPeer.keys.toList();
    for (final peerId in keys) {
      final retryAfter = _receiptRetryAfterByPeer[peerId];
      if (retryAfter != null && DateTime.now().isBefore(retryAfter)) continue;
      final pending = _pendingReadReceiptsByPeer.remove(peerId);
      if (pending == null || pending.isEmpty) continue;
      final ok = await _sendReadReceiptNow(peerId, pending.toList());
      if (!ok) {
        _queueReadReceipts(peerId, pending);
        _receiptRetryAfterByPeer[peerId] = DateTime.now().add(const Duration(seconds: 25));
      } else {
        _receiptRetryAfterByPeer.remove(peerId);
      }
    }
  }

  Future<bool> _sendReadReceiptNow(String peerId, List<String> messageIds) async {
    final payload = <String, dynamic>{
      'k': 'rcp',
      'fid': 'r:${settings.deviceId}:${DateTime.now().millisecondsSinceEpoch}_${_nextFrameSeq++}',
      'ttl': 2,
      'sid': settings.deviceId,
      'rid': peerId,
      'mids': messageIds,
    };
    final addr = _addressByPeerId[peerId];
    if (addr != null && addr.isNotEmpty && _connectedAddresses.contains(addr)) {
      if (await _sendJsonToAddress(addr, payload)) return true;
    }
    return _broadcastJson(payload);
  }

  Future<void> sendTypingStatus({
    required String peerId,
    required bool isTyping,
  }) async {
    if (!isRunning || _connectedAddresses.isEmpty) return;
    final payload = <String, dynamic>{
      'k': 'typ',
      'fid': 't:${settings.deviceId}:${DateTime.now().millisecondsSinceEpoch}_${_nextFrameSeq++}',
      'ttl': 1,
      'sid': settings.deviceId,
      'rid': peerId,
      'on': isTyping,
    };
    final addr = _addressByPeerId[peerId];
    if (addr != null) {
      final ok = await _sendJsonToAddress(addr, payload);
      if (ok) return;
    }
    await _broadcastJson(payload);
  }

  Future<void> sendReadReceipt({
    required String peerId,
    required List<String> messageIds,
  }) async {
    final cleanIds = messageIds.where((id) => id.isNotEmpty).toList();
    if (peerId.trim().isEmpty || cleanIds.isEmpty) return;
    if (!isRunning || _connectedAddresses.isEmpty) {
      _queueReadReceipts(peerId, cleanIds);
      return;
    }
    final ok = await _sendReadReceiptNow(peerId, cleanIds);
    if (!ok) {
      _queueReadReceipts(peerId, cleanIds);
    }
  }

  Future<bool> _broadcastJson(
    Map<String, dynamic> data, {
    String? excludeAddress,
  }) async {
    if (_connectedAddresses.isEmpty) return false;
    var anySent = false;
    for (final addr in _connectedAddresses.toList()) {
      if (excludeAddress != null && addr == excludeAddress) continue;
      if (await _sendJsonToAddress(addr, data)) {
        anySent = true;
      }
    }
    return anySent;
  }

  Future<bool> _sendJsonToAddress(
    String addr,
    Map<String, dynamic> data, {
    bool allowMtuDowngradeRetry = true,
  }) async {
    try {
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode(data)));
      final maxChunkPayload = chunkPayloadBytesForAddress(addr);
      if ((bytes.length + maxChunkPayload - 1) ~/ maxChunkPayload > 255) {
        return false;
      }
      final fid = (_nextFrameId++) & 0xFF;
      final chunks = BleChunker.chunk(
        bytes,
        frameId: fid,
        maxChunkPayloadBytes: maxChunkPayload,
      );
      for (final chunk in chunks) {
        final ok = await _method.invokeMethod<bool>(
          'sendPacketToPeer',
          <String, dynamic>{'address': addr, 'data': chunk},
        );
        if (ok != true) {
          if (allowMtuDowngradeRetry && (_mtuByAddress[addr] ?? 23) > 23) {
            _mtuByAddress[addr] = 23;
            return await _sendJsonToAddress(
              addr,
              data,
              allowMtuDowngradeRetry: false,
            );
          }
          return false;
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  @visibleForTesting
  void handleNativeEventForTest(Map<String, dynamic> raw) {
    _status = BleMeshStatus.active;
    _onNativeEvent(raw);
  }

  void _onNativeEvent(dynamic raw) {
    if (raw is! Map) return;
    final event = raw['event'] as String?;
    switch (event) {
      case 'stateChanged':
        _applyNativeState(raw['state'] as String? ?? 'unknown');
      case 'peerConnected':
        final addr = raw['peerAddress'] as String?;
        final mtu = (raw['mtu'] as num?)?.toInt();
        if (addr != null && addr.isNotEmpty) {
          _connectedAddresses.add(addr);
          if (mtu != null && mtu >= 23) {
            _mtuByAddress[addr] = mtu;
          } else {
            _mtuByAddress.putIfAbsent(addr, () => 23);
          }
          notifyListeners();
          unawaited(broadcastAnnouncement());
          final mappedPeerId = _addressByPeerId.entries
              .where((e) => e.value == addr)
              .map((e) => e.key)
              .firstOrNull;
          unawaited(_flushPendingReadReceipts(mappedPeerId));
          _cancelSettleTimers();
          _scheduleSettleAnnouncement(const Duration(milliseconds: 1100));
        }
      case 'mtuChanged':
        final addr = raw['peerAddress'] as String?;
        final mtu = (raw['mtu'] as num?)?.toInt();
        if (addr != null && addr.isNotEmpty && mtu != null && mtu >= 23) {
          _mtuByAddress[addr] = mtu;
        }
      case 'peerDisconnected':
        final addr = raw['peerAddress'] as String?;
        if (addr != null) {
          _connectedAddresses.remove(addr);
          _mtuByAddress.remove(addr);
          _addressByPeerId.removeWhere((_, v) => v == addr);
          notifyListeners();
        }
      case 'packetReceived':
        final addr = raw['peerAddress'] as String?;
        final data = raw['data'];
        final rssi = (raw['rssi'] as num?)?.toInt();
        if (addr != null && data is Uint8List) {
          final frame = _reassembler.accept(addr, data);
          if (frame != null) {
            _handleDecodedFrame(addr, frame, rssi: rssi);
          }
        }
    }
  }

  void _applyNativeState(String state) {
    final prev = _status;
    switch (state) {
      case 'poweredOn':
        _status = BleMeshStatus.active;
        _syncAnnounceTimer();
        if (prev != BleMeshStatus.active) {
          unawaited(broadcastAnnouncement());
        }
      case 'poweredOff':
        _status = BleMeshStatus.poweredOff;
        _announceTimer?.cancel();
        _announceTimer = null;
        _cancelSettleTimers();
        _connectedAddresses.clear();
        _mtuByAddress.clear();
      case 'unauthorized':
        _status = BleMeshStatus.unauthorized;
        _announceTimer?.cancel();
        _announceTimer = null;
        _cancelSettleTimers();
        _connectedAddresses.clear();
        _mtuByAddress.clear();
      case 'unsupported':
        _status = BleMeshStatus.unsupported;
        _announceTimer?.cancel();
        _announceTimer = null;
        _cancelSettleTimers();
        _connectedAddresses.clear();
        _mtuByAddress.clear();
      default:
        _status = BleMeshStatus.idle;
        _announceTimer?.cancel();
        _announceTimer = null;
    }
    notifyListeners();
  }

  void _markSeen(String frameId) {
    if (_seenFrameIds.length > 400) {
      _seenFrameIds.remove(_seenFrameIds.keys.first);
    }
    _seenFrameIds[frameId] = DateTime.now();
  }

  void _handleDecodedFrame(String fromAddress, Uint8List frameBytes, {int? rssi}) {
    try {
      final decoded = jsonDecode(utf8.decode(frameBytes));
      if (decoded is! Map<String, dynamic>) return;

      final fid = decoded['fid'] as String? ?? '';
      if (fid.isNotEmpty && _seenFrameIds.containsKey(fid)) return;
      if (fid.isNotEmpty) _markSeen(fid);

      final kind = decoded['k'] as String? ?? '';
      final ttl = (decoded['ttl'] as num?)?.toInt() ?? 0;

      if (kind == 'ann') {
        final peerId = decoded['id'] as String? ?? '';
        if (peerId.isEmpty || peerId == settings.deviceId) return;
        _addressByPeerId[peerId] = fromAddress;
        unawaited(_flushPendingReadReceipts(peerId));
        final decodedRssi = rssi ?? (decoded['rssi'] as num?)?.toInt();
        var rawName = (decoded['name'] as String?)?.trim() ?? '';
        final osName = (decoded['osName'] as String?)?.trim() ?? '';
        final isGeneric = rawName.isEmpty ||
            rawName == 'Tap Send Peer' ||
            rawName == 'Tap Send Device' ||
            rawName == 'Android Device' ||
            rawName == 'iOS Device' ||
            rawName == 'Device' ||
            rawName == 'I2221' ||
            rawName == '23043RP34I';
        if (isGeneric && osName.isNotEmpty) {
          rawName = osName;
        }
        final peer = PeerDevice(
          id: peerId,
          name: rawName.isNotEmpty ? rawName : 'Tap Send Peer',
          ip: decoded['ip'] as String? ?? '',
          port: (decoded['port'] as num?)?.toInt() ?? settings.httpPort,
          platform: decoded['plat'] as String? ?? 'android',
          lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
          hasApp: true,
          bleAddress: fromAddress,
          bleLastSeen: DateTime.now(),
          rssi: decodedRssi,
        );
        onBlePeerAnnounced?.call(peer, rssi: decodedRssi);
        if (ttl > 1) {
          final forward = Map<String, dynamic>.from(decoded)..['ttl'] = ttl - 1;
          unawaited(_broadcastJson(forward, excludeAddress: fromAddress));
        }
      } else if (kind == 'msg') {
        final senderId = decoded['sid'] as String? ?? '';
        final receiverId = decoded['rid'] as String? ?? '';
        if (senderId.isEmpty || senderId == settings.deviceId) return;
        _addressByPeerId[senderId] = fromAddress;
        unawaited(_flushPendingReadReceipts(senderId));

        if (receiverId == settings.deviceId || receiverId == 'broadcast') {
          final msgId = decoded['id'] as String? ?? fid;
          final msgDedupKey = 'm:$msgId';
          if (msgId.isNotEmpty && _seenFrameIds.containsKey(msgDedupKey)) return;
          if (msgId.isNotEmpty) _markSeen(msgDedupKey);
          final rawSenderName = (decoded['sname'] as String?)?.trim() ?? '';
          final msg = ChatMessage(
            id: msgId,
            senderId: senderId,
            senderName: rawSenderName.isNotEmpty ? rawSenderName : 'Bluetooth Peer',
            receiverId: receiverId,
            type: MessageType.text,
            content: decoded['txt'] as String? ?? '',
            timestamp: DateTime.tryParse(decoded['ts'] as String? ?? '') ??
                DateTime.now(),
            isMe: false,
            status: MessageStatus.received,
            isRead: false,
            transport: 'bluetooth',
            replyToMessageId: ChatMessage.sanitizeReplyPreview(decoded['rtid']?.toString(), maxLen: 128),
            replyToSenderName: ChatMessage.sanitizeReplyPreview(decoded['rts']?.toString(), maxLen: 64),
            replyToContent: ChatMessage.sanitizeReplyPreview(decoded['rtc']?.toString(), maxLen: 160),
            replyToType: ChatMessage.sanitizeReplyType(decoded['rtt']?.toString()),
          );
          onBleMessageReceived?.call(msg);
          unawaited(_sendJsonToAddress(fromAddress, {
            'k': 'ack',
            'fid': 'a:$msgId',
            'ttl': 2,
            'mid': msgId,
            'sid': settings.deviceId,
            'rid': senderId,
          }));
        } else if (ttl > 1) {
          // Multi-hop Bitchat-style mesh relay for indirect peers
          final forward = Map<String, dynamic>.from(decoded)..['ttl'] = ttl - 1;
          unawaited(_broadcastJson(forward, excludeAddress: fromAddress));
        }
      } else if (kind == 'ack') {
        final sid = decoded['sid'] as String? ?? '';
        final rid = decoded['rid'] as String? ?? '';
        if (sid == settings.deviceId) return;
        final mid = decoded['mid'] as String?;
        if ((rid.isEmpty || rid == settings.deviceId) && mid != null) {
          if (sid.isNotEmpty) {
            final waiter = _ackWaiters.remove(_ackKey(sid, mid));
            if (waiter != null && !waiter.isCompleted) {
              waiter.complete(true);
            }
          }
          onBleDeliveryAck?.call(mid);
          if (sid.isNotEmpty) {
            onBleDeliveryAckFromPeer?.call(mid, sid);
          }
        }
        if ((rid.isEmpty || rid != settings.deviceId) && ttl > 1) {
          final forward = Map<String, dynamic>.from(decoded)..['ttl'] = ttl - 1;
          unawaited(_broadcastJson(forward, excludeAddress: fromAddress));
        }
      } else if (kind == 'rcp') {
        final sid = decoded['sid'] as String? ?? '';
        final rid = decoded['rid'] as String? ?? '';
        if (sid.isEmpty || sid == settings.deviceId) return;
        if (rid == settings.deviceId) {
          final mids = (decoded['mids'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .toList();
          onBleReceiptReceived?.call(sid, mids);
        } else if (ttl > 1) {
          final forward = Map<String, dynamic>.from(decoded)..['ttl'] = ttl - 1;
          unawaited(_broadcastJson(forward, excludeAddress: fromAddress));
        }
      } else if (kind == 'typ') {
        final sid = decoded['sid'] as String? ?? '';
        final rid = decoded['rid'] as String? ?? '';
        if (sid.isEmpty || sid == settings.deviceId) return;
        if (rid == settings.deviceId) {
          onBleTypingReceived?.call(sid, decoded['on'] as bool? ?? false);
        } else if (ttl > 1) {
          final forward = Map<String, dynamic>.from(decoded)..['ttl'] = ttl - 1;
          unawaited(_broadcastJson(forward, excludeAddress: fromAddress));
        }
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _announceTimer?.cancel();
    _cancelSettleTimers();
    _completeAllAckWaiters(false);
    _eventSub?.cancel();
    _eventSub = null;
    if (_isMobilePlatform) {
      unawaited(_method.invokeMethod<void>('stopMesh').catchError((_) {}));
    }
    super.dispose();
  }
}
