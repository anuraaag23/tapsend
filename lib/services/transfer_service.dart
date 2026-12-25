import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../models/app_settings.dart';
import '../models/chat_message.dart';
import '../models/peer_device.dart';
import 'hybrid_ble_service.dart';
import 'local_server.dart';
import 'native_audio_service.dart';

class _UploadDigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

class _UploadSlot {
  _UploadSlot({
    required this.messageId,
    required this.peerId,
    required this.fileName,
  });

  final String messageId;
  final String peerId;
  final String fileName;
  bool isHighPriority = false;
  bool queuedNotified = false;
  double smoothedBps = 0.0;
}

class TransferService {
  static const Duration _controlTimeout = Duration(seconds: 6);
  static const Duration _approvalTimeout = Duration(seconds: 65);
  static const Duration _uploadChunkTimeout = Duration(seconds: 30);

  final AppSettings settings;
  HybridBleService? bleService;
  LocalServer? localServer;
  String? Function()? localIpProvider;
  bool Function()? isLocalWifiConnected;
  PeerDevice? Function(String peerId)? livePeerLookup;
  final HttpClient _httpClient = HttpClient()
    ..connectionTimeout = const Duration(milliseconds: 3000)
    ..idleTimeout = const Duration(seconds: 20)
    ..maxConnectionsPerHost = 12;
  final Map<String, HttpClientRequest> _activeUploads = {};
  final Set<String> _activeContentUploadIds = {};
  final Set<String> _cancelledIds = {};
  final Map<String, _UploadSlot> _uploadSlots = {};
  final List<String> _uploadTurnQueue = [];
  final List<Completer<void>> _schedulerWaiters = [];

  VoidCallback? onTransferQueueChanged;
  void Function(String peerId, String pairToken)? onPairTokenReceived;

  int get activeUploadCount => _uploadSlots.length;
  bool get hasPriorityUpload => _uploadSlots.values.any((s) => s.isHighPriority);
  bool isHighPriority(String messageId) => _uploadSlots[messageId]?.isHighPriority ?? false;
  bool isQueuedBehindPriority(String messageId) {
    final slot = _uploadSlots[messageId];
    if (slot == null || slot.isHighPriority) return false;
    return _uploadSlots.values.any((s) => s.messageId != messageId && s.isHighPriority);
  }

  /// Test/scheduler helper to inspect or promote priority transfers cleanly.
  @visibleForTesting
  void registerUploadSlotForTest(String messageId, {String peerId = '', String fileName = ''}) {
    _uploadSlots[messageId] = _UploadSlot(messageId: messageId, peerId: peerId, fileName: fileName);
    if (!_uploadTurnQueue.contains(messageId)) _uploadTurnQueue.add(messageId);
  }

  @visibleForTesting
  void unregisterUploadSlotForTest(String messageId) {
    _removeUploadSlot(messageId);
  }

  void _wakeScheduler() {
    if (_schedulerWaiters.isEmpty) return;
    final waiters = List<Completer<void>>.from(_schedulerWaiters);
    _schedulerWaiters.clear();
    for (final c in waiters) {
      if (!c.isCompleted) c.complete();
    }
  }

  void _removeUploadSlot(String messageId) {
    _uploadSlots.remove(messageId);
    _uploadTurnQueue.remove(messageId);
    _wakeScheduler();
    onTransferQueueChanged?.call();
  }

  void setTransferPriority(String messageId, bool high) {
    final slot = _uploadSlots[messageId];
    if (slot == null || slot.isHighPriority == high) return;
    slot.isHighPriority = high;
    if (high) {
      slot.queuedNotified = false;
      _uploadTurnQueue.remove(messageId);
      _uploadTurnQueue.insert(0, messageId);
    }
    if (_activeContentUploadIds.contains(messageId)) {
      unawaited(NativeAudioService.setContentUploadPriority(messageId, high));
    }
    _wakeScheduler();
    onTransferQueueChanged?.call();
  }

  void toggleTransferPriority(String messageId) {
    setTransferPriority(messageId, !isHighPriority(messageId));
  }

  Future<void> _waitSchedulerTick(Duration maxDelay) async {
    final c = Completer<void>();
    _schedulerWaiters.add(c);
    final timer = Timer(maxDelay, () {
      _schedulerWaiters.remove(c);
      if (!c.isCompleted) c.complete();
    });
    await c.future;
    timer.cancel();
  }

  Future<void> _acquireUploadTurn(
    String messageId,
    int fileSize,
    int uploadedBytes,
    ChatMessage updatedMsg,
    PeerDevice targetPeer,
    String originalFileName,
    void Function(double progress, String speedStr, String timeRemaining)? onProgress,
  ) async {
    if (_uploadSlots.length <= 1) return;
    bool yieldedOnce = false;
    while (!_cancelledIds.contains(messageId)) {
      final slot = _uploadSlots[messageId];
      if (slot == null) return;
      final otherHigh = _uploadSlots.values.any(
        (s) => s.messageId != messageId && s.isHighPriority,
      );
      if (otherHigh && !slot.isHighPriority) {
        yieldedOnce = false;
        if (!slot.queuedNotified) {
          slot.queuedNotified = true;
          final prog = fileSize > 0 ? (uploadedBytes / fileSize).clamp(0.0, 1.0) : 0.0;
          updatedMsg.transferSpeed = 'Queued · Priority active';
          updatedMsg.timeRemaining = '';
          onProgress?.call(prog, 'Queued · Priority active', '');
          onUploadProgress?.call(
            messageId,
            targetPeer.id,
            originalFileName,
            prog,
            'Queued · Priority active',
            '',
          );
        }
        await _waitSchedulerTick(const Duration(milliseconds: 140));
        continue;
      }

      if (slot.queuedNotified) {
        slot.queuedNotified = false;
        slot.smoothedBps = 0.0;
      }

      final eligible = _uploadTurnQueue.where((id) {
        final s = _uploadSlots[id];
        if (s == null) return false;
        return slot.isHighPriority ? s.isHighPriority : true;
      }).toList();

      if (eligible.length <= 1 || eligible.first == messageId || yieldedOnce) {
        _uploadTurnQueue.remove(messageId);
        _uploadTurnQueue.add(messageId);
        _wakeScheduler();
        return;
      }
      yieldedOnce = true;
      await _waitSchedulerTick(const Duration(milliseconds: 12));
    }
  }

  static bool isContentUri(String? path) =>
      path != null && path.startsWith('content://');

  int _targetPort(PeerDevice peer) =>
      (peer.port > 1024 && peer.port <= 65535) ? peer.port : settings.httpPort;

  Uri _buildUri(
    PeerDevice peer,
    String path, {
    Map<String, String>? queryParameters,
  }) {
    final host = peer.ip.trim();
    if (host.isEmpty) {
      throw const SocketException('Peer IP address is empty');
    }
    return Uri(
      scheme: 'http',
      host: host,
      port: _targetPort(peer),
      path: path,
      queryParameters: queryParameters,
    );
  }

  void Function(String peerId)? onPeerUnreachable;
  @visibleForTesting
  void Function(String peerId, int kind)? onBleWakeTriggeredForTest;
  final Map<String, DateTime> _lastBleWakeByPeer = {};
  void Function(
    String messageId,
    String peerId,
    String fileName,
    double progress,
    String speedStr,
    String timeRemaining,
  )? onUploadProgress;

  TransferService({
    required this.settings,
    this.bleService,
    this.localServer,
    this.localIpProvider,
    this.isLocalWifiConnected,
    this.livePeerLookup,
  });

  bool _canUseWifi(PeerDevice peer) =>
      settings.transportMode != 'bluetooth' &&
      (isLocalWifiConnected?.call() ?? true) &&
      peer.ip.trim().isNotEmpty;

  PeerDevice _resolvePeer(PeerDevice peer) => livePeerLookup?.call(peer.id) ?? peer;

  int get _wakePort => localServer?.boundPort ?? settings.httpPort;

  void _triggerBleWake(String peerId, int kind, {int durationMs = 2200}) {
    final myIp = localIpProvider?.call()?.trim() ?? '';
    final pid = peerId.trim();
    if (myIp.isEmpty || pid.isEmpty) return;
    // Cooldown message/file wakes (kinds 1/4) so offline peers never trigger nonstop high-power BLE pulses.
    if (kind == 1 || kind == 4) {
      final prev = _lastBleWakeByPeer['$pid|$kind'];
      if (prev != null && DateTime.now().difference(prev) < const Duration(seconds: 15)) {
        return;
      }
      if (_lastBleWakeByPeer.length > 64) _lastBleWakeByPeer.clear();
      _lastBleWakeByPeer['$pid|$kind'] = DateTime.now();
    }
    onBleWakeTriggeredForTest?.call(pid, kind);
    unawaited(NativeAudioService.sendBleWakePulse(
      targetPeerId: pid,
      kind: kind,
      senderIp: myIp,
      senderPort: _wakePort,
      durationMs: durationMs,
    ));
  }

  void registerPendingCallOffer({
    required PeerDevice peer,
    required String callId,
    required bool isVideo,
  }) {
    localServer?.setActiveOutgoingCallOffer(
      targetPeerId: peer.id,
      callId: callId,
      senderId: settings.deviceId,
      senderName: settings.deviceName,
      isVideo: isVideo,
    );
    _triggerBleWake(peer.id, isVideo ? 3 : 2, durationMs: 2800);
  }

  void pulseCallWake({
    required PeerDevice peer,
    required bool isVideo,
  }) {
    _triggerBleWake(peer.id, isVideo ? 3 : 2, durationMs: 2600);
  }

  void pulseCallCancelWake({
    required PeerDevice peer,
  }) {
    _triggerBleWake(peer.id, 5, durationMs: 2800);
  }

  /// Queries a calling peer's `/api/pending_sync` to verify an incoming wake call
  /// is still ringing before launching/answering `CallScreen`.
  /// Returns `true` if active, `false` if ended/cancelled, `null` if unreachable.
  Future<bool?> isRemoteCallOfferActive({
    required PeerDevice peer,
    String? callId,
  }) async {
    final targetPeer = _resolvePeer(peer);
    if (targetPeer.ip.trim().isEmpty) return null;
    try {
      final uri = _buildUri(
        targetPeer,
        '/api/pending_sync',
        queryParameters: {'peerId': settings.deviceId},
      );
      final req = await _httpClient
          .getUrl(uri)
          .timeout(const Duration(milliseconds: 2200));
      final resp = await req.close().timeout(const Duration(milliseconds: 2200));
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>().catchError((_) {});
        return null;
      }
      final body = await utf8
          .decodeStream(resp)
          .timeout(const Duration(milliseconds: 2200));
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) return null;
      final activeCall = decoded['activeCall'];
      if (activeCall is! Map<String, dynamic>) return false;
      if (callId != null && callId.isNotEmpty) {
        final remoteCallId = activeCall['callId']?.toString() ?? '';
        if (remoteCallId.isNotEmpty && remoteCallId != callId) {
          return false;
        }
      }
      return true;
    } catch (_) {
      return null;
    }
  }

  void clearPendingCallOffer([String? peerId]) {
    localServer?.clearActiveOutgoingCallOffer(peerId);
  }

  void registerPendingFileOffer({
    required PeerDevice peer,
    required String messageId,
    required String fileName,
    required int fileSize,
  }) {
    localServer?.enqueuePendingFileOffer(
      targetPeerId: peer.id,
      messageId: messageId,
      fileName: fileName,
      fileSize: fileSize,
    );
    _triggerBleWake(peer.id, 4);
  }

  Future<ChatMessage> sendTextMessage({
    required PeerDevice peer,
    required String content,
    String? messageId,
    String? replyToMessageId,
    String? replyToSenderName,
    String? replyToContent,
    String? replyToType,
  }) async {
    final targetPeer = _resolvePeer(peer);
    final id = messageId ?? const Uuid().v4();
    final safeReplyId = ChatMessage.sanitizeReplyPreview(replyToMessageId, maxLen: 128);
    final safeReplySender = ChatMessage.sanitizeReplyPreview(replyToSenderName, maxLen: 64);
    final safeReplyContent = ChatMessage.sanitizeReplyPreview(replyToContent, maxLen: 160);
    final safeReplyType = ChatMessage.sanitizeReplyType(replyToType);
    final message = ChatMessage(
      id: id,
      senderId: settings.deviceId,
      senderName: settings.deviceName,
      receiverId: targetPeer.id,
      type: MessageType.text,
      content: content,
      timestamp: DateTime.now(),
      isMe: true,
      status: MessageStatus.sending,
      isRead: true,
      replyToMessageId: safeReplyId,
      replyToSenderName: safeReplyId != null ? safeReplySender : null,
      replyToContent: safeReplyId != null ? safeReplyContent : null,
      replyToType: safeReplyId != null ? safeReplyType : null,
    );

    // Strict Wi-Fi priority: always try Wi-Fi first whenever local Wi-Fi is connected
    // and the peer has an IP; fall back to BLE only if Wi-Fi is unavailable or fails.
    final canWifi = _canUseWifi(targetPeer);
    final canBle = settings.isBluetoothHybridEnabled && bleService != null;
    bool sent = false;

    Future<bool> tryWifi() async {
      if (!canWifi) return false;
      final timeout = targetPeer.isBleOnline
          ? const Duration(milliseconds: 2200)
          : _controlTimeout;
      try {
        final uri = _buildUri(targetPeer, '/api/message');
        final request = await _httpClient.postUrl(uri).timeout(timeout);
        request.headers.contentType = ContentType.json;

        final body = jsonEncode({
          'id': id,
          'senderId': settings.deviceId,
          'senderName': settings.deviceName,
          'receiverId': targetPeer.id,
          'content': content,
          if (safeReplyId != null && safeReplyContent != null) ...{
            'replyToMessageId': safeReplyId,
            'replyToSenderName': ?safeReplySender,
            'replyToContent': safeReplyContent,
            'replyToType': ?safeReplyType,
          },
        });

        request.write(body);
        final response = await request.close().timeout(timeout);
        await response.drain<void>().timeout(timeout).catchError((_) {});

        if (response.statusCode == HttpStatus.ok) {
          message.status = MessageStatus.delivered;
          message.transport = 'wifi';
          return true;
        }
      } catch (e) {
        debugPrint('Error sending HTTP message: $e');
        if ((e is SocketException || e is TimeoutException) &&
            !targetPeer.isBleOnline) {
          onPeerUnreachable?.call(targetPeer.id);
        }
      }
      return false;
    }

    sent = await tryWifi();
    bool bleQueued = false;
    if (!sent && canBle) {
      final ackFuture = bleService!.waitForBleAck(
        peerId: targetPeer.id,
        messageId: id,
        timeout: const Duration(milliseconds: 900),
      );
      bleQueued = await bleService!.sendTextMessage(
        peer: targetPeer,
        content: content,
        messageId: id,
        replyToMessageId: safeReplyId,
        replyToSenderName: safeReplySender,
        replyToContent: safeReplyContent,
        replyToType: safeReplyType,
      );
      if (bleQueued) {
        final bleAcked = await ackFuture;
        if (bleAcked) {
          message.transport = 'bluetooth';
          message.status = MessageStatus.delivered;
          sent = true;
        }
      } else {
        bleService!.cancelBleAckWaiter(peerId: targetPeer.id, messageId: id);
      }
    }

    if (!sent) {
      if (!canWifi && bleQueued) {
        // Off-grid BLE-only mode (no local Wi-Fi): keep queued BLE message as sent
        // and let a late `ack` upgrade it to delivered.
        message.transport = 'bluetooth';
        message.status = MessageStatus.sent;
      } else if (localServer != null) {
        // Local Wi-Fi is up and peer did not confirm via HTTP or end-to-end BLE ACK
        // (e.g. app is closed): keep queued in /api/pending_sync and fire BLE wake
        // so BleWakeReceiver posts the push notification & caches the message.
        message.transport = 'wifi';
        localServer!.enqueuePendingMessage(
          targetPeerId: targetPeer.id,
          message: message,
        );
        _triggerBleWake(targetPeer.id, 1);
        message.status = MessageStatus.sending;
      } else if (bleQueued) {
        message.transport = 'bluetooth';
        message.status = MessageStatus.sent;
      } else {
        message.status = MessageStatus.failed;
      }
    }

    return message;
  }

  static String formatSpeed(double bytesPerSec) {
    if (bytesPerSec <= 0) return '';
    if (bytesPerSec < 1024) return '${bytesPerSec.toStringAsFixed(0)} B/s';
    if (bytesPerSec < 1024 * 1024) return '${(bytesPerSec / 1024).toStringAsFixed(1)} KB/s';
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }

  static String formatEta(double seconds) {
    if (seconds <= 0 || seconds.isInfinite || seconds.isNaN) return '';
    if (seconds < 1) return '< 1s left';
    final sec = seconds.round();
    if (sec < 60) return '${sec}s left';
    final m = sec ~/ 60;
    final s = sec % 60;
    if (m < 60) {
      return s > 0 ? '${m}m ${s}s left' : '${m}m left';
    }
    final h = m ~/ 60;
    final remM = m % 60;
    return remM > 0 ? '${h}h ${remM}m left' : '${h}h left';
  }

  Future<int> checkResumeOffset({
    required PeerDevice peer,
    required String fileName,
    required int fileSize,
    String? fileId,
  }) async {
    if (peer.ip.trim().isEmpty || fileSize <= 0) return 0;
    try {
      final uri = _buildUri(
        peer,
        '/api/resume_check',
        queryParameters: {
          'fileName': fileName,
          'fileSize': fileSize.toString(),
          'senderId': settings.deviceId,
          if (fileId != null && fileId.isNotEmpty) 'fileId': fileId,
        },
      );
      final request = await _httpClient.getUrl(uri).timeout(_controlTimeout);
      final response = await request.close().timeout(_controlTimeout);
      if (response.statusCode == HttpStatus.ok) {
        final body = await utf8.decodeStream(response).timeout(_controlTimeout);
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          final offset = (decoded['offset'] as num?)?.toInt() ?? 0;
          if (offset > 0 && offset < fileSize) {
            debugPrint(
                '[TransferService] Resuming $fileName from byte $offset (${(offset / (1024 * 1024)).toStringAsFixed(1)} MB cached)');
            return offset;
          }
        }
      } else {
        await response.drain<void>().catchError((_) {});
      }
    } catch (e) {
      debugPrint('[TransferService] Resume check failed (will start fresh): $e');
    }
    return 0;
  }

  Future<ChatMessage> sendFile({
    required PeerDevice peer,
    required File file,
    required String originalFileName,
    String? messageId,
    int? knownFileSize,
    String? relativePath,
    void Function(double progress, String speedStr, String timeRemaining)? onProgress,
  }) async {
    final targetPeer = _resolvePeer(peer);
    final id = messageId ?? const Uuid().v4();
    _cancelledIds.remove(id);

    ChatMessage activeMsg = ChatMessage(
      id: id,
      senderId: settings.deviceId,
      senderName: settings.deviceName,
      receiverId: targetPeer.id,
      type: MessageType.file,
      content: originalFileName,
      fileName: originalFileName,
      fileSize: 0,
      filePath: file.path,
      timestamp: DateTime.now(),
      isMe: true,
      status: MessageStatus.sending,
      transferProgress: 0.0,
      isRead: true,
    );

    if (targetPeer.ip.trim().isEmpty) {
      activeMsg.status = MessageStatus.failed;
      activeMsg.cancelReason = 'Peer is not reachable over Wi-Fi LAN';
      activeMsg.transferStoppedAt = DateTime.now();
      return activeMsg;
    }

    bool wasCancelled = false;
    try {
      final useContentUri = Platform.isAndroid && isContentUri(file.path);
      final fileSize = useContentUri
          ? ((knownFileSize != null && knownFileSize > 0)
              ? knownFileSize
              : await NativeAudioService.getContentUriLength(file.path))
          : ((knownFileSize != null && knownFileSize > 0)
              ? knownFileSize
              : await file.length());
      final resumeOffset = await checkResumeOffset(
        peer: targetPeer,
        fileName: originalFileName,
        fileSize: fileSize,
        fileId: id,
      );

      final initialProgress = fileSize > 0 ? (resumeOffset / fileSize).clamp(0.0, 1.0) : 0.0;
      activeMsg = ChatMessage(
        id: id,
        senderId: settings.deviceId,
        senderName: settings.deviceName,
        receiverId: targetPeer.id,
        type: MessageType.file,
        content: originalFileName,
        fileName: originalFileName,
        fileSize: fileSize,
        filePath: file.path,
        timestamp: activeMsg.timestamp,
        isMe: true,
        status: MessageStatus.sending,
        transferProgress: initialProgress,
        isRead: true,
      );
      if (resumeOffset > 0 && initialProgress > 0) {
        onProgress?.call(initialProgress, 'Resuming', '');
        onUploadProgress?.call(
          id,
          targetPeer.id,
          originalFileName,
          initialProgress,
          'Resuming',
          '',
        );
      }
      final updatedMsg = activeMsg;

      if (_cancelledIds.remove(id)) {
        wasCancelled = true;
        updatedMsg.status = MessageStatus.cancelled;
        updatedMsg.cancelReason = 'Cancelled by sender';
        updatedMsg.transferStoppedAt = DateTime.now();
        return updatedMsg;
      }

      final outgoingPairToken = settings.outboundPairTokenFor(targetPeer.id);
      String? safeRelativePath;
      if (relativePath != null && relativePath.trim().isNotEmpty) {
        safeRelativePath = LocalServer.sanitizeRelativePath(relativePath);
      }
      // 1. Verify permission if recipient requires manual approval (wake closed peer if unreachable).
      final reqUri = _buildUri(targetPeer, '/api/file_request');
      HttpClientResponse? reqResponse;
      for (var attempt = 0; attempt < 4; attempt++) {
        if (_cancelledIds.contains(id)) break;
        try {
          final reqRequest = await _httpClient.postUrl(reqUri).timeout(_controlTimeout);
          _activeUploads[id] = reqRequest;
          if (_cancelledIds.contains(id)) {
            _activeUploads.remove(id);
            try {
              reqRequest.abort();
            } catch (_) {}
            break;
          }
          reqRequest.headers.contentType = ContentType.json;
          reqRequest.write(jsonEncode({
            'messageId': id,
            'fileName': originalFileName,
            'fileSize': fileSize,
            'senderId': settings.deviceId,
            'senderName': settings.deviceName,
            if (AppSettings.isValidPairToken(outgoingPairToken)) 'pairToken': outgoingPairToken,
            'relativePath': ?safeRelativePath,
          }));
          try {
            reqResponse = await reqRequest.close().timeout(_approvalTimeout);
          } finally {
            if (identical(_activeUploads[id], reqRequest)) {
              _activeUploads.remove(id);
            }
          }
          break;
        } on SocketException {
          if (_cancelledIds.contains(id) || !targetPeer.hasApp || attempt >= 3) rethrow;
          if (attempt == 0) {
            registerPendingFileOffer(
              peer: targetPeer,
              messageId: id,
              fileName: originalFileName,
              fileSize: fileSize,
            );
          } else if (attempt == 2) {
            _triggerBleWake(targetPeer.id, 4);
          }
          await Future.delayed(const Duration(milliseconds: 1400));
        }
      }
      if (_cancelledIds.remove(id)) {
        wasCancelled = true;
        updatedMsg.status = MessageStatus.cancelled;
        updatedMsg.cancelReason = 'Cancelled by sender';
        updatedMsg.pausedProgress = 0.0;
        updatedMsg.transferProgress = 0.0;
        updatedMsg.transferStoppedAt = DateTime.now();
        return updatedMsg;
      }
      if (reqResponse == null) {
        throw const SocketException('Peer unreachable');
      }
      if (reqResponse.statusCode == HttpStatus.ok) {
        final reqBody = await utf8.decodeStream(reqResponse).timeout(_controlTimeout);
        final decoded = jsonDecode(reqBody);
        final accepted = decoded is Map<String, dynamic> && decoded['status'] == 'accepted';
        if (!accepted) {
          final reason = (decoded is Map<String, dynamic> ? decoded['reason']?.toString() : null) ??
              'Recipient declined file transfer';
          updatedMsg.status = MessageStatus.failed;
          updatedMsg.cancelReason = reason;
          updatedMsg.transferStoppedAt = DateTime.now();
          updatedMsg.pausedProgress = 0.0;
          onProgress?.call(0.0, '', '');
          onUploadProgress?.call(id, peer.id, originalFileName, 0.0, '', '');
          return updatedMsg;
        }
        final returnedToken = decoded['pairToken']?.toString().trim().toLowerCase();
        if (AppSettings.isValidPairToken(returnedToken)) {
          settings.setOutboundPairToken(targetPeer.id, returnedToken!);
          onPairTokenReceived?.call(targetPeer.id, returnedToken);
        }
      } else if (reqResponse.statusCode == HttpStatus.forbidden ||
          reqResponse.statusCode == HttpStatus.insufficientStorage) {
        final reqBody = await utf8.decodeStream(reqResponse).timeout(_controlTimeout);
        String reason = reqResponse.statusCode == HttpStatus.insufficientStorage
            ? 'Not enough storage on ${targetPeer.name}'
            : 'Recipient declined the file transfer';
        try {
          final decoded = jsonDecode(reqBody);
          if (decoded is Map<String, dynamic> && decoded['reason'] != null) {
            reason = decoded['reason'].toString();
          }
        } catch (_) {}
        updatedMsg.status = MessageStatus.failed;
        updatedMsg.cancelReason = reason;
        updatedMsg.transferStoppedAt = DateTime.now();
        updatedMsg.pausedProgress = 0.0;
        onProgress?.call(0.0, '', '');
        onUploadProgress?.call(id, peer.id, originalFileName, 0.0, '', '');
        return updatedMsg;
      } else if (reqResponse.statusCode == HttpStatus.notFound) {
        // Legacy peer without /api/file_request endpoint: fall through cleanly.
        await reqResponse.drain<void>().catchError((_) {});
      } else {
        await reqResponse.drain<void>().catchError((_) {});
        throw HttpException('File request rejected with status ${reqResponse.statusCode}');
      }

      if (_cancelledIds.remove(id)) {
        updatedMsg.status = MessageStatus.cancelled;
        updatedMsg.cancelReason = 'Cancelled by sender';
        updatedMsg.transferStoppedAt = DateTime.now();
        return updatedMsg;
      }

      final uri = _buildUri(targetPeer, '/api/upload');

      // Zero-copy realtime streaming directly from Android content:// URI (uses 0 B phone storage!).
      if (useContentUri) {
        final slot = _UploadSlot(
          messageId: id,
          peerId: targetPeer.id,
          fileName: originalFileName,
        );
        _uploadSlots[id] = slot;
        _uploadTurnQueue.add(id);
        onTransferQueueChanged?.call();
        _activeContentUploadIds.add(id);
        Map<String, dynamic> res;
        try {
          res = await NativeAudioService.streamContentUriUpload(
            messageId: id,
            uri: file.path,
            uploadUrl: uri.toString(),
            fileName: originalFileName,
            fileSize: fileSize,
            startOffset: resumeOffset,
            senderId: settings.deviceId,
            senderName: settings.deviceName,
            pairToken: outgoingPairToken,
            relativePath: safeRelativePath,
            onProgress: (bytesSent, bytesPerSec) {
              if (fileSize <= 0) return;
              final progress = (bytesSent / fileSize).clamp(0.0, 1.0);
              final isQueued = bytesPerSec < 0;
              final String speedStr;
              final String etaStr;
              if (isQueued) {
                speedStr = 'Queued · Priority active';
                etaStr = '';
              } else {
                if (bytesPerSec > 0) {
                  slot.smoothedBps = slot.smoothedBps <= 0
                      ? bytesPerSec
                      : (0.28 * bytesPerSec + 0.72 * slot.smoothedBps);
                }
                final labelBase = formatSpeed(slot.smoothedBps);
                speedStr = slot.isHighPriority && labelBase.isNotEmpty
                    ? 'Priority · $labelBase'
                    : (slot.isHighPriority ? 'Priority First' : labelBase);
                etaStr = (slot.smoothedBps > 0 && fileSize > bytesSent)
                    ? formatEta((fileSize - bytesSent) / slot.smoothedBps)
                    : '';
              }
              updatedMsg.transferProgress = progress;
              updatedMsg.transferSpeed = speedStr;
              updatedMsg.timeRemaining = etaStr;
              onProgress?.call(progress, speedStr, etaStr);
              onUploadProgress?.call(
                id,
                targetPeer.id,
                originalFileName,
                progress,
                speedStr,
                etaStr,
              );
            },
          );
        } finally {
          _activeContentUploadIds.remove(id);
          _removeUploadSlot(id);
        }
        final statusCode = (res['statusCode'] as num?)?.toInt() ?? 0;
        final nativeCancelled = res['cancelled'] == true || _cancelledIds.remove(id);
        final sentBytes = (res['bytesSent'] as num?)?.toInt() ?? resumeOffset;
        final lastProg = fileSize > 0
            ? (sentBytes / fileSize).clamp(0.0, 1.0)
            : updatedMsg.transferProgress;
        if (nativeCancelled) {
          wasCancelled = true;
          updatedMsg.status = MessageStatus.cancelled;
          updatedMsg.cancelReason = 'Cancelled by sender';
          updatedMsg.pausedProgress = lastProg;
          updatedMsg.transferStoppedAt = DateTime.now();
          updatedMsg.transferSpeed = null;
          updatedMsg.timeRemaining = null;
          return updatedMsg;
        }
        if (statusCode == HttpStatus.ok) {
          final localSha = res['sha256']?.toString().trim().toLowerCase();
          String? remoteSha;
          final rawBody = res['body']?.toString() ?? '';
          if (rawBody.isNotEmpty) {
            try {
              final okJson = jsonDecode(rawBody);
              if (okJson is Map<String, dynamic> && okJson['sha256'] != null) {
                remoteSha = okJson['sha256'].toString().trim().toLowerCase();
              }
            } catch (_) {}
          }
          if (localSha != null &&
              localSha.isNotEmpty &&
              remoteSha != null &&
              remoteSha.isNotEmpty &&
              !LocalServer.constantTimeEquals(localSha, remoteSha)) {
            updatedMsg.status = MessageStatus.failed;
            updatedMsg.cancelReason = 'Integrity check failed (SHA-256 mismatch)';
            updatedMsg.pausedProgress = 0.0;
            updatedMsg.transferStoppedAt = DateTime.now();
            updatedMsg.transferSpeed = null;
            updatedMsg.timeRemaining = null;
            onProgress?.call(0.0, '', '');
            onUploadProgress?.call(id, targetPeer.id, originalFileName, 0.0, '', '');
            return updatedMsg;
          }
          final verified = localSha != null &&
              localSha.isNotEmpty &&
              remoteSha != null &&
              remoteSha.isNotEmpty;
          updatedMsg.sha256 = verified ? remoteSha : (remoteSha ?? localSha);
          updatedMsg.integrityVerified = verified;
          updatedMsg.relativePath = safeRelativePath;
          updatedMsg.status = MessageStatus.delivered;
          updatedMsg.transferProgress = 1.0;
          updatedMsg.transferSpeed = null;
          updatedMsg.timeRemaining = null;
          onProgress?.call(1.0, '', '');
          onUploadProgress?.call(id, targetPeer.id, originalFileName, 1.0, '', '');
          return updatedMsg;
        }
        String errReason = res['error']?.toString().trim() ?? '';
        final rawBody = res['body']?.toString() ?? '';
        if (rawBody.isNotEmpty) {
          try {
            final errJson = jsonDecode(rawBody);
            if (errJson is Map<String, dynamic> && errJson['reason'] != null) {
              errReason = errJson['reason'].toString();
            }
          } catch (_) {}
        }
        if (errReason.isEmpty) {
          errReason = statusCode > 0
              ? 'Peer returned status $statusCode'
              : 'Connection interrupted';
        }
        updatedMsg.status = MessageStatus.failed;
        updatedMsg.cancelReason = errReason;
        updatedMsg.pausedProgress = lastProg;
        updatedMsg.transferStoppedAt = DateTime.now();
        updatedMsg.transferSpeed = null;
        updatedMsg.timeRemaining = null;
        onProgress?.call(lastProg, '', '');
        onUploadProgress?.call(id, targetPeer.id, originalFileName, lastProg, '', '');
        return updatedMsg;
      }

      final request = await _httpClient.postUrl(uri).timeout(_controlTimeout);
      _activeUploads[id] = request;

      if (_cancelledIds.remove(id)) {
        _activeUploads.remove(id);
        try {
          request.abort();
        } catch (_) {}
        updatedMsg.status = MessageStatus.cancelled;
        updatedMsg.cancelReason = 'Cancelled by sender';
        updatedMsg.transferStoppedAt = DateTime.now();
        return updatedMsg;
      }

      request.headers.set('x-file-name', Uri.encodeComponent(originalFileName));
      request.headers.set('x-file-size', fileSize.toString());
      request.headers.set('x-file-id', id);
      request.headers.set('x-sender-id', settings.deviceId);
      request.headers.set('x-sender-name', Uri.encodeComponent(settings.deviceName));
      request.headers.set('x-message-id', id);
      if (resumeOffset > 0) {
        request.headers.set('x-start-offset', resumeOffset.toString());
      }
      if (AppSettings.isValidPairToken(outgoingPairToken)) {
        request.headers.set('x-pair-token', outgoingPairToken!);
      }
      if (safeRelativePath != null) {
        request.headers.set('x-relative-path', Uri.encodeComponent(safeRelativePath));
      }

      final remainingBytes = fileSize > resumeOffset ? fileSize - resumeOffset : 0;
      if (fileSize > 0) {
        request.contentLength = remainingBytes;
      }
      request.persistentConnection = true;
      request.bufferOutput = false;

      final slot = _UploadSlot(
        messageId: id,
        peerId: targetPeer.id,
        fileName: originalFileName,
      );
      _uploadSlots[id] = slot;
      _uploadTurnQueue.add(id);
      onTransferQueueChanged?.call();

      final raf = await file.open(mode: FileMode.read);
      final activityWatch = Stopwatch()..start();
      final emitWatch = Stopwatch()..start();
      int lastSpeedElapsedMs = 0;
      int lastEmitElapsedMs = -120;
      int uploadedBytes = resumeOffset;
      int speedSampleBytes = 0;
      String currentSpeedStr = '';
      String currentTimeRemaining = '';
      bool uploadTimedOut = false;

      final watchdog = Timer.periodic(const Duration(seconds: 5), (_) {
        if (slot.queuedNotified) {
          activityWatch.reset();
          return;
        }
        if (activityWatch.elapsed >= _uploadChunkTimeout) {
          uploadTimedOut = true;
          try {
            request.abort();
          } catch (_) {}
        }
      });

      const int chunkSize = 512 * 1024;
      final _UploadDigestSink? digestSink = resumeOffset == 0 ? _UploadDigestSink() : null;
      final ByteConversionSink? hashSink =
          digestSink != null ? sha256.startChunkedConversion(digestSink) : null;
      Stream<List<int>> fastFileStream() async* {
        try {
          if (resumeOffset > 0) {
            await raf.setPosition(resumeOffset);
          }
          while (!_cancelledIds.contains(id) && !uploadTimedOut) {
            await _acquireUploadTurn(
              id,
              fileSize,
              uploadedBytes,
              updatedMsg,
              targetPeer,
              originalFileName,
              onProgress,
            );
            if (_cancelledIds.contains(id) || uploadTimedOut) break;
            final bytes = await raf.read(chunkSize);
            if (bytes.isEmpty) break;
            hashSink?.add(bytes);
            activityWatch.reset();
            uploadedBytes += bytes.length;
            speedSampleBytes += bytes.length;

            final elapsedMs = emitWatch.elapsedMilliseconds;
            final speedDelta = elapsedMs - lastSpeedElapsedMs;
            if (speedDelta >= 260) {
              final instantBps = speedSampleBytes / (speedDelta / 1000.0);
              slot.smoothedBps = slot.smoothedBps <= 0
                  ? instantBps
                  : (0.28 * instantBps + 0.72 * slot.smoothedBps);
              final baseSpeed = formatSpeed(slot.smoothedBps);
              currentSpeedStr = slot.isHighPriority && baseSpeed.isNotEmpty
                  ? 'Priority · $baseSpeed'
                  : (slot.isHighPriority ? 'Priority First' : baseSpeed);
              if (slot.smoothedBps > 0 && fileSize > uploadedBytes) {
                currentTimeRemaining = formatEta((fileSize - uploadedBytes) / slot.smoothedBps);
              } else {
                currentTimeRemaining = '';
              }
              speedSampleBytes = 0;
              lastSpeedElapsedMs = elapsedMs;
            }

            if (fileSize > 0 && (elapsedMs - lastEmitElapsedMs >= 120 || uploadedBytes >= fileSize)) {
              lastEmitElapsedMs = elapsedMs;
              final progress = (uploadedBytes / fileSize).clamp(0.0, 1.0);
              updatedMsg.transferProgress = progress;
              updatedMsg.transferSpeed = currentSpeedStr;
              updatedMsg.timeRemaining = currentTimeRemaining;
              onProgress?.call(progress, currentSpeedStr, currentTimeRemaining);
              onUploadProgress?.call(
                id, targetPeer.id, originalFileName, progress, currentSpeedStr, currentTimeRemaining,
              );
            }
            yield bytes;
          }
        } finally {
          try {
            await raf.close();
          } catch (_) {}
          _removeUploadSlot(id);
        }
      }

      try {
        await request.addStream(fastFileStream());
      } finally {
        watchdog.cancel();
      }
      if (uploadTimedOut) {
        throw TimeoutException('Transfer timed out');
      }
      if (_cancelledIds.remove(id)) {
        wasCancelled = true;
        _activeUploads.remove(id);
        try {
          request.abort();
        } catch (_) {}
        updatedMsg.status = MessageStatus.cancelled;
        updatedMsg.cancelReason = 'Cancelled by sender';
        updatedMsg.pausedProgress = updatedMsg.transferProgress;
        updatedMsg.transferStoppedAt = DateTime.now();
        updatedMsg.transferSpeed = null;
        updatedMsg.timeRemaining = null;
        return updatedMsg;
      }

      final response = await request.close().timeout(const Duration(seconds: 60));
      _activeUploads.remove(id);

      if (response.statusCode == HttpStatus.ok) {
        String? localSha;
        if (hashSink != null && digestSink != null) {
          try {
            hashSink.close();
            localSha = digestSink.value?.toString().toLowerCase();
          } catch (_) {}
        }
        String? remoteSha;
        try {
          final okBody = await utf8.decodeStream(response).timeout(_controlTimeout);
          if (okBody.isNotEmpty) {
            final okJson = jsonDecode(okBody);
            if (okJson is Map<String, dynamic> && okJson['sha256'] != null) {
              remoteSha = okJson['sha256'].toString().trim().toLowerCase();
            }
          }
        } catch (_) {}
        if (localSha != null &&
            localSha.isNotEmpty &&
            remoteSha != null &&
            remoteSha.isNotEmpty &&
            !LocalServer.constantTimeEquals(localSha, remoteSha)) {
          updatedMsg.status = MessageStatus.failed;
          updatedMsg.cancelReason = 'Integrity check failed (SHA-256 mismatch)';
          updatedMsg.pausedProgress = 0.0;
          updatedMsg.transferStoppedAt = DateTime.now();
          updatedMsg.transferSpeed = null;
          updatedMsg.timeRemaining = null;
          onProgress?.call(0.0, '', '');
          onUploadProgress?.call(id, targetPeer.id, originalFileName, 0.0, '', '');
          return updatedMsg;
        }
        final verified = localSha != null &&
            localSha.isNotEmpty &&
            remoteSha != null &&
            remoteSha.isNotEmpty;
        updatedMsg.sha256 = verified ? remoteSha : (remoteSha ?? localSha);
        updatedMsg.integrityVerified = verified;
        updatedMsg.relativePath = safeRelativePath;
        updatedMsg.status = MessageStatus.delivered;
        updatedMsg.transferProgress = 1.0;
        updatedMsg.transferSpeed = null;
        updatedMsg.timeRemaining = null;
        onProgress?.call(1.0, '', '');
        onUploadProgress?.call(id, targetPeer.id, originalFileName, 1.0, '', '');
      } else {
        updatedMsg.status = MessageStatus.failed;
        try {
          final errBody = await utf8.decodeStream(response).timeout(_controlTimeout);
          final errJson = jsonDecode(errBody);
          updatedMsg.cancelReason = (errJson is Map<String, dynamic> ? errJson['reason']?.toString() : null) ??
              'Peer returned status ${response.statusCode}';
        } catch (_) {
          updatedMsg.cancelReason = 'Peer returned status ${response.statusCode}';
        }
        updatedMsg.pausedProgress = updatedMsg.transferProgress;
        updatedMsg.transferStoppedAt = DateTime.now();
        onProgress?.call(updatedMsg.transferProgress, '', '');
        onUploadProgress?.call(
            id, targetPeer.id, originalFileName, updatedMsg.transferProgress, '', '');
      }
      return updatedMsg;
    } catch (e) {
      _activeUploads.remove(id);
      _activeContentUploadIds.remove(id);
      _removeUploadSlot(id);
      if (_cancelledIds.remove(id)) wasCancelled = true;
      debugPrint('Error sending file: $e');
      if (wasCancelled || activeMsg.status == MessageStatus.cancelled) {
        activeMsg.status = MessageStatus.cancelled;
        activeMsg.cancelReason = 'Cancelled by sender';
      } else {
        activeMsg.status = MessageStatus.failed;
        activeMsg.cancelReason = e is TimeoutException ? 'Transfer timed out' : 'Connection interrupted';
      }
      activeMsg.pausedProgress = activeMsg.transferProgress;
      activeMsg.transferStoppedAt = DateTime.now();
      activeMsg.transferSpeed = null;
      activeMsg.timeRemaining = null;
      if (!wasCancelled && (e is SocketException || e is TimeoutException)) {
        onPeerUnreachable?.call(targetPeer.id);
      }
      return activeMsg;
    }
  }

  void cancelUploadLocally(String messageId) {
    _cancelledIds.add(messageId);
    _removeUploadSlot(messageId);
    if (_activeContentUploadIds.remove(messageId)) {
      unawaited(NativeAudioService.cancelContentUriUpload(messageId));
    }
    final req = _activeUploads.remove(messageId);
    if (req != null) {
      try {
        req.abort();
      } catch (_) {}
    }
  }

  Future<bool> cancelTransfer({
    required String messageId,
    required PeerDevice peer,
    String reason = 'Cancelled by sender',
    bool discardCache = false,
    String? fileName,
    int? fileSize,
  }) async {
    cancelUploadLocally(messageId);
    final targetPeer = _resolvePeer(peer);
    if (targetPeer.ip.trim().isEmpty) return false;

    try {
      final uri = _buildUri(targetPeer, '/api/cancel_transfer');
      final request = await _httpClient.postUrl(uri).timeout(_controlTimeout);
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({
        'messageId': messageId,
        'senderId': settings.deviceId,
        'reason': reason,
        'discardCache': discardCache,
        if (fileName != null && fileName.isNotEmpty) 'fileName': fileName,
        if (fileSize != null && fileSize > 0) 'fileSize': fileSize,
      }));
      final response = await request.close().timeout(_controlTimeout);
      await response.drain<void>().catchError((_) {});
      return response.statusCode == HttpStatus.ok;
    } catch (e) {
      debugPrint('Error sending cancel transfer signal: $e');
      return false;
    }
  }

  Future<void> sendTypingStatus({
    required PeerDevice peer,
    required bool isTyping,
  }) async {
    final targetPeer = _resolvePeer(peer);
    bool sentOverWifi = false;
    if (_canUseWifi(targetPeer)) {
      final timeout = targetPeer.isBleOnline
          ? const Duration(milliseconds: 2200)
          : _controlTimeout;
      try {
        final uri = _buildUri(targetPeer, '/api/typing');
        final request = await _httpClient.postUrl(uri).timeout(timeout);
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({
          'senderId': settings.deviceId,
          'isTyping': isTyping,
        }));
        final response = await request.close().timeout(timeout);
        await response.drain<void>().catchError((_) {});
        sentOverWifi = response.statusCode == HttpStatus.ok;
      } catch (_) {}
    }
    if (!sentOverWifi && settings.isBluetoothHybridEnabled && bleService != null) {
      await bleService!.sendTypingStatus(peerId: targetPeer.id, isTyping: isTyping);
    }
  }

  Future<void> sendReadReceipt({
    required PeerDevice peer,
    List<String>? messageIds,
  }) async {
    final targetPeer = _resolvePeer(peer);
    bool sentOverWifi = false;
    if (_canUseWifi(targetPeer)) {
      final timeout = targetPeer.isBleOnline
          ? const Duration(milliseconds: 2200)
          : _controlTimeout;
      try {
        final uri = _buildUri(targetPeer, '/api/receipt');
        final request = await _httpClient.postUrl(uri).timeout(timeout);
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({
          'readerId': settings.deviceId,
          'messageIds': messageIds ?? [],
          'timestamp': DateTime.now().toIso8601String(),
        }));
        final response = await request.close().timeout(timeout);
        await response.drain<void>().catchError((_) {});
        sentOverWifi = response.statusCode == HttpStatus.ok;
      } catch (e) {
        debugPrint('Error sending read receipt: $e');
        if ((e is SocketException || e is TimeoutException) &&
            !targetPeer.isBleOnline) {
          onPeerUnreachable?.call(targetPeer.id);
        }
      }
    }
    if (!sentOverWifi && settings.isBluetoothHybridEnabled && bleService != null) {
      await bleService!.sendReadReceipt(
        peerId: targetPeer.id,
        messageIds: messageIds ?? const [],
      );
    }
  }

  Future<Map<String, dynamic>?> sendCallSignal({
    required PeerDevice peer,
    required String action,
    Map<String, dynamic>? extra,
    Duration? timeout,
  }) async {
    final targetPeer = _resolvePeer(peer);
    if (targetPeer.ip.trim().isEmpty) return null;
    final effTimeout = timeout ?? _controlTimeout;
    try {
      final uri = _buildUri(targetPeer, '/api/call');
      final request = await _httpClient.postUrl(uri).timeout(effTimeout);
      request.headers.contentType = ContentType.json;

      final payload = {
        'action': action,
        'callerId': settings.deviceId,
        'callerName': settings.deviceName,
        'callerPort': settings.httpPort,
        'targetId': targetPeer.id,
        'timestamp': DateTime.now().toIso8601String(),
        ...?extra,
      };

      request.write(jsonEncode(payload));
      final response = await request.close().timeout(effTimeout);
      if (response.statusCode == HttpStatus.ok) {
        final body = await utf8.decodeStream(response).timeout(effTimeout);
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) return decoded;
      } else {
        await response.drain<void>().catchError((_) {});
      }
    } catch (e) {
      debugPrint('Error sending call signal: $e');
      if (e is SocketException || e is TimeoutException) {
        onPeerUnreachable?.call(targetPeer.id);
      }
    }
    return null;
  }

  Future<bool> sendDeleteMessage({
    required PeerDevice peer,
    required String messageId,
  }) async {
    final targetPeer = _resolvePeer(peer);
    if (targetPeer.ip.trim().isEmpty) return false;
    try {
      final uri = _buildUri(targetPeer, '/api/delete_message');
      final request = await _httpClient.postUrl(uri).timeout(_controlTimeout);
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({
        'messageId': messageId,
        'senderId': settings.deviceId,
      }));
      final response = await request.close().timeout(_controlTimeout);
      await response.drain<void>().catchError((_) {});
      return response.statusCode == HttpStatus.ok;
    } catch (e) {
      debugPrint('Error sending delete message: $e');
      return false;
    }
  }

  void dispose() {
    for (final req in _activeUploads.values) {
      try {
        req.abort();
      } catch (_) {}
    }
    _activeUploads.clear();
    _uploadSlots.clear();
    _uploadTurnQueue.clear();
    _wakeScheduler();
    _cancelledIds.clear();
    _httpClient.close(force: true);
  }
}
