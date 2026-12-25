import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../models/app_settings.dart';
import '../models/chat_message.dart';
import 'native_audio_service.dart';

typedef OnMessageReceived = void Function(ChatMessage message);
typedef OnFileReceived = void Function(ChatMessage message);
typedef OnFileTransferStarted = void Function(ChatMessage message);
typedef OnTransferCancelled = void Function(String messageId, String reason, double? pausedProgress, DateTime? stoppedAt);
typedef OnFileProgress = void Function(String messageId, double progress, String speedStr, String timeRemaining);
typedef OnCallSignal = void Function(Map<String, dynamic> signal);
typedef OnReceiptReceived = void Function(String readerId, List<String> messageIds);
typedef OnMessageDeleted = void Function(String messageId, String senderId);

class _SingleDigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

class FileTransferRequest {
  final String messageId;
  final String fileName;
  final int fileSize;
  final String senderId;
  final String senderName;
  final String senderIp;
  final String? relativePath;
  bool shouldTrustSender = false;
  final Completer<bool> _completer = Completer<bool>();

  FileTransferRequest({
    required this.messageId,
    required this.fileName,
    required this.fileSize,
    required this.senderId,
    required this.senderName,
    required this.senderIp,
    this.relativePath,
  });

  Future<bool> get response => _completer.future;
  bool get isCompleted => _completer.isCompleted;

  void accept() {
    if (!_completer.isCompleted) _completer.complete(true);
  }

  void acceptAndTrust() {
    shouldTrustSender = true;
    if (!_completer.isCompleted) _completer.complete(true);
  }

  void decline() {
    if (!_completer.isCompleted) _completer.complete(false);
  }
}

typedef OnFileRequestReceived = void Function(FileTransferRequest request);

class _ApprovedTransfer {
  const _ApprovedTransfer({
    required this.senderIp,
    required this.senderId,
    required this.fileName,
    required this.fileSize,
    required this.expiresAt,
    this.relativePath,
  });

  final String senderIp;
  final String senderId;
  final String fileName;
  final int fileSize;
  final DateTime expiresAt;
  final String? relativePath;
}

class _PayloadTooLargeException implements Exception {
  const _PayloadTooLargeException();
}

class _ResolvedCacheEntry {
  final String cacheKey;
  final File partFile;
  final File metaFile;
  final int validOffset;

  _ResolvedCacheEntry({
    required this.cacheKey,
    required this.partFile,
    required this.metaFile,
    required this.validOffset,
  });
}

class LocalServer {
  static const String appVersion = '1.0.48';
  static const int _maxJsonBodyBytes = 256 * 1024; // 256 KB
  static const int _maxVideoFrameBytes = 2 * 1024 * 1024; // 2 MB for crisp 1080p frames
  static const int _cacheTtlMs = 30 * 60 * 1000; // 30 minutes
  static const int _storageSafetyReserveBytes = 32 * 1024 * 1024; // 32 MB reserve
  static const int _uploadFlushIntervalBytes = 8 * 1024 * 1024; // 8 MB backpressure flush
  static const Duration _approvalTtl = Duration(minutes: 5);
  static const Duration _uploadIdleTimeout = Duration(seconds: 45);
  static final RegExp _windowsReservedName = RegExp(
    r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$',
    caseSensitive: false,
  );

  final AppSettings settings;
  HttpServer? _server;
  bool _isRunning = false;
  bool get isRunning => _isRunning;
  int get boundPort => _server?.port ?? settings.httpPort;

  OnMessageReceived? onMessageReceived;
  OnFileReceived? onFileReceived;
  OnFileTransferStarted? onFileTransferStarted;
  void Function(ChatMessage failedMessage, String reason)? onFileTransferRejected;
  OnTransferCancelled? onTransferCancelled;
  void Function(
    String messageId,
    String reason,
    String senderId,
    String fileName,
    int fileSize,
  )? onTransferCacheDiscarded;
  @visibleForTesting
  Future<int?> Function(String path)? availableStorageProviderForTest;
  OnFileProgress? onFileProgress;
  OnFileRequestReceived? onFileRequestReceived;
  OnCallSignal? onCallSignal;
  bool Function(Map<String, dynamic> signal)? shouldRejectLateAnswer;
  bool Function(Map<String, dynamic> signal)? canAutoAnswerOffer;
  bool Function(String callerId)? isTrustedCaller;
  String? Function()? activeCallPeerIp;
  OnReceiptReceived? onReceiptReceived;
  void Function(String peerId, List<String> messageIds)? onPendingMessagesAcked;
  OnMessageDeleted? onMessageDeleted;
  void Function(String senderId, bool isTyping, String? remoteIp)? onTypingStatusChanged;
  void Function(Uint8List frameBytes)? onRemoteVideoFrame;
  void Function(String peerId, String pairToken)? onPeerTrusted;
  final Set<WebSocket> _activeVideoSockets = {};

  final Map<String, _ApprovedTransfer> _approvedTransfers = {};
  final Map<String, FileTransferRequest> _pendingFileRequests = {};

  // Peer-scoped pending outbox for closed-app BLE wake pull (/api/pending_sync & /api/pending_ack)
  final Map<String, List<Map<String, dynamic>>> _pendingOutboxByPeer = {};
  final Map<String, List<Map<String, dynamic>>> _pendingFileOffersByPeer = {};
  Map<String, dynamic>? _activeOutgoingCallOffer;

  final Map<String, IOSink> _activeDownloadSinks = {};
  final Map<String, File> _activeDownloadFiles = {};
  final Map<String, HttpRequest> _activeDownloadRequests = {};
  final Set<String> _activeCacheKeys = {};
  final Map<String, String> _messageCacheKey = {};
  final Map<String, Future<void>> _pendingSinkCloses = {};
  final Map<String, ({String messageId, DateTime at})> _lastUploadActivityByIp = {};
  Timer? _cacheCleanupTimer;

  LocalServer({required this.settings});

  void enqueuePendingMessage({
    required String targetPeerId,
    required ChatMessage message,
  }) {
    final pid = targetPeerId.trim();
    if (pid.isEmpty) return;
    final list = _pendingOutboxByPeer.putIfAbsent(pid, () => []);
    if (list.any((m) => m['id'] == message.id)) return;
    list.add({
      'id': message.id,
      'senderId': message.senderId,
      'senderName': message.senderName,
      'receiverId': pid,
      'type': message.type.name,
      'content': message.content,
      'timestamp': message.timestamp.toIso8601String(),
      if (message.replyToMessageId != null && message.replyToContent != null) ...{
        'replyToMessageId': message.replyToMessageId,
        'replyToSenderName': ?message.replyToSenderName,
        'replyToContent': message.replyToContent,
        'replyToType': ?message.replyToType,
      },
    });
    while (list.length > 60) {
      list.removeAt(0);
    }
  }

  void removePendingMessage(String targetPeerId, String messageId) {
    final pid = targetPeerId.trim();
    if (pid.isEmpty || messageId.isEmpty) return;
    final list = _pendingOutboxByPeer[pid];
    if (list == null) return;
    list.removeWhere((m) => m['id']?.toString() == messageId);
    if (list.isEmpty) _pendingOutboxByPeer.remove(pid);
  }

  void enqueuePendingFileOffer({
    required String targetPeerId,
    required String messageId,
    required String fileName,
    required int fileSize,
  }) {
    final pid = targetPeerId.trim();
    if (pid.isEmpty) return;
    final list = _pendingFileOffersByPeer.putIfAbsent(pid, () => []);
    list.removeWhere((f) => f['messageId'] == messageId);
    list.add({
      'messageId': messageId,
      'fileName': fileName,
      'fileSize': fileSize,
      'createdAtMs': DateTime.now().millisecondsSinceEpoch,
    });
    while (list.length > 20) {
      list.removeAt(0);
    }
  }

  void setActiveOutgoingCallOffer({
    required String targetPeerId,
    required String callId,
    required String senderId,
    required String senderName,
    required bool isVideo,
  }) {
    if (targetPeerId.trim().isEmpty) return;
    _activeOutgoingCallOffer = {
      'targetPeerId': targetPeerId.trim(),
      'callId': callId,
      'senderId': senderId,
      'senderName': senderName,
      'isVideo': isVideo,
      'createdAtMs': DateTime.now().millisecondsSinceEpoch,
    };
  }

  void clearActiveOutgoingCallOffer([String? targetPeerId]) {
    if (targetPeerId == null ||
        _activeOutgoingCallOffer?['targetPeerId'] == targetPeerId) {
      _activeOutgoingCallOffer = null;
    }
  }

  static String formatBytesCompact(int bytes) {
    if (bytes < 0) bytes = 0;
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes < 1024 * 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    }
    return '${(bytes / (1024 * 1024 * 1024 * 1024)).toStringAsFixed(2)} TB';
  }

  static bool isDiskFullError(Object err) {
    if (err is FileSystemException) {
      final code = err.osError?.errorCode;
      if (code == 27 || code == 28 || code == 39 || code == 69 || code == 112 || code == 122) return true;
      final msg = '${err.message} ${err.osError?.message ?? ''}'.toLowerCase();
      if (msg.contains('no space') ||
          msg.contains('disk full') ||
          msg.contains('not enough space') ||
          msg.contains('disk quota') ||
          msg.contains('enospc') ||
          msg.contains('edquot')) {
        return true;
      }
    }
    final text = err.toString().toLowerCase();
    return text.contains('no space left') ||
        text.contains('disk full') ||
        text.contains('not enough space') ||
        text.contains('disk quota') ||
        text.contains('enospc') ||
        text.contains('edquot');
  }

  Future<String?> _checkStorageForBytes({
    required Directory targetDir,
    required int bytesNeeded,
    required String fileName,
  }) async {
    if (bytesNeeded <= 0) return null;
    int? freeBytes;
    try {
      final provider = availableStorageProviderForTest;
      freeBytes = provider != null
          ? await provider(targetDir.path)
          : await NativeAudioService.getAvailableStorageBytes(targetDir.path);
    } catch (_) {
      return null;
    }
    if (freeBytes == null || freeBytes < 0) return null;
    final requiredWithReserve = bytesNeeded + _storageSafetyReserveBytes;
    if (freeBytes < requiredWithReserve) {
      return 'Not enough storage on ${settings.deviceName} for "$fileName": '
          'need ${formatBytesCompact(bytesNeeded)}, only ${formatBytesCompact(freeBytes)} free';
    }
    return null;
  }

  void _emitRejectedTransfer({
    required String messageId,
    required String senderId,
    required String senderName,
    required String fileName,
    required int fileSize,
    required String reason,
  }) {
    onFileTransferRejected?.call(
      ChatMessage(
        id: messageId,
        senderId: senderId,
        senderName: senderName,
        receiverId: settings.deviceId,
        type: MessageType.file,
        content: fileName,
        fileName: fileName,
        fileSize: fileSize,
        timestamp: DateTime.now(),
        isMe: false,
        status: MessageStatus.failed,
        cancelReason: reason,
        pausedProgress: 0.0,
        transferStoppedAt: DateTime.now(),
        isRead: false,
      ),
      reason,
    );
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

  static String _safeDecodeHeader(String raw, String fallback) {
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      return fallback;
    }
  }

  /// Constant-time comparison for pairing tokens & SHA-256 digests.
  static bool constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    int diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// Validates a folder-relative subpath (forward slashes only, no traversal, no reserved names).
  /// Returns `null` when empty/omitted; throws [FormatException] when malicious/invalid.
  static String? sanitizeRelativePath(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final decoded = _safeDecodeHeader(raw.trim(), raw.trim());
    if (decoded.length > 240) {
      throw const FormatException('Relative path too long');
    }
    if (decoded.contains('\\') ||
        decoded.contains(':') ||
        decoded.startsWith('/') ||
        decoded.endsWith('/') ||
        RegExp(r'[\x00-\x1F<>:"|?*]').hasMatch(decoded)) {
      throw const FormatException('Invalid relative path');
    }
    final parts = decoded.split('/');
    if (parts.isEmpty || parts.length > 8) {
      throw const FormatException('Relative path depth exceeded');
    }
    final cleanedParts = <String>[];
    for (final part in parts) {
      if (part.endsWith('.') || part.endsWith(' ')) {
        throw const FormatException('Traversal segment blocked');
      }
      final p = part.trim();
      if (p.isEmpty || p == '.' || p == '..') {
        throw const FormatException('Traversal segment blocked');
      }
      if (_windowsReservedName.hasMatch(p)) {
        cleanedParts.add('_$p');
      } else {
        cleanedParts.add(p);
      }
    }
    return cleanedParts.join('/');
  }

  bool _isTokenTrustedForSender(String senderId, String? providedToken) {
    if (senderId.isEmpty || providedToken == null || providedToken.isEmpty) {
      return false;
    }
    final expected = settings.trustedPeerTokens[senderId];
    if (!AppSettings.isValidPairToken(expected)) return false;
    final candidate = providedToken.trim().toLowerCase();
    if (!AppSettings.isValidPairToken(candidate)) return false;
    return constantTimeEquals(expected!, candidate);
  }

  /// Creates and returns the safe subdirectory inside [rootDir] for a validated [relativePath],
  /// refusing symlink segments and verifying canonical containment.
  Future<Directory> _resolveSafeSubdir(Directory rootDir, String? relativePath) async {
    if (relativePath == null || relativePath.isEmpty) return rootDir;
    final parts = relativePath.split('/');
    if (parts.length <= 1) return rootDir;
    final rootCanonical = await rootDir.resolveSymbolicLinks();
    final rootPrefix = rootCanonical.endsWith(Platform.pathSeparator)
        ? rootCanonical
        : '$rootCanonical${Platform.pathSeparator}';
    Directory cur = rootDir;
    for (var i = 0; i < parts.length - 1; i++) {
      final seg = parts[i];
      cur = Directory('${cur.path}${Platform.pathSeparator}$seg');
      if (await FileSystemEntity.type(cur.path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FileSystemException('Symlink directory blocked');
      }
      if (!await cur.exists()) {
        await cur.create(recursive: false);
      }
      final curCanonical = await cur.resolveSymbolicLinks();
      if (!curCanonical.startsWith(rootPrefix)) {
        throw const FileSystemException('Directory traversal blocked');
      }
    }
    return cur;
  }

  static String sanitizeFileName(String rawName) {
    final decoded = _safeDecodeHeader(rawName, rawName);
    var cleaned = decoded.split(RegExp(r'[/\\]')).last;
    cleaned = cleaned.replaceAll(RegExp(r'[\x00-\x1F<>:"/\\|?*]'), '_').trim();
    // Strip trailing dots/spaces which break Windows NTFS file creation
    cleaned = cleaned.replaceAll(RegExp(r'[. ]+$'), '');
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
      return 'received_file_${DateTime.now().millisecondsSinceEpoch}';
    }
    if (_windowsReservedName.hasMatch(cleaned)) {
      cleaned = '_$cleaned';
    }
    if (cleaned.length > 200) {
      final dotIdx = cleaned.lastIndexOf('.');
      final ext = (dotIdx > 0 && cleaned.length - dotIdx <= 16)
          ? cleaned.substring(dotIdx)
          : '';
      cleaned = '${cleaned.substring(0, 200 - ext.length)}$ext';
    }
    return cleaned;
  }

  static String _swapSuffix(String path, String oldSuffix, String newSuffix) {
    if (path.endsWith(oldSuffix)) {
      return '${path.substring(0, path.length - oldSuffix.length)}$newSuffix';
    }
    return '$path$newSuffix';
  }

  Directory get _saveDir {
    final configured = settings.saveDirectory.trim();
    final path = configured.isNotEmpty
        ? configured
        : Directory.systemTemp.path;
    final d = Directory(path);
    if (!d.existsSync()) {
      try {
        d.createSync(recursive: true);
      } catch (_) {}
    }
    return d;
  }

  Directory get _cacheDir {
    final d = Directory('${_saveDir.path}${Platform.pathSeparator}.tapsend_cache');
    if (!d.existsSync()) {
      try {
        d.createSync(recursive: true);
      } catch (_) {}
    }
    return d;
  }

  @visibleForTesting
  static String buildCacheKey({
    required String senderId,
    required String fileName,
    required int fileSize,
    String? fileId,
  }) {
    final material = '$senderId|${sanitizeFileName(fileName)}|$fileSize|${fileId ?? ''}';
    return sha256.convert(utf8.encode(material)).toString();
  }

  File _safeCacheFile(String cacheKey, String suffix) {
    final dirPath = _cacheDir.path;
    final safeKey = cacheKey.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final file = File('$dirPath${Platform.pathSeparator}$safeKey$suffix');
    final prefix = dirPath.endsWith(Platform.pathSeparator)
        ? dirPath
        : '$dirPath${Platform.pathSeparator}';
    if (!file.path.startsWith(prefix)) {
      throw const FileSystemException('Cache path traversal blocked');
    }
    return file;
  }

  File _getPartFile(String cacheKey) => _safeCacheFile(cacheKey, '.part');
  File _getMetaFile(String cacheKey) => _safeCacheFile(cacheKey, '.meta');

  void _pruneExpiredApprovals() {
    final now = DateTime.now();
    _approvedTransfers.removeWhere((_, a) => now.isAfter(a.expiresAt));
  }

  Future<void> cleanExpiredCache() async {
    try {
      if (!await _cacheDir.exists()) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final files = await _cacheDir.list().toList();
      final activeMetaNames = _activeCacheKeys.map((k) => '$k.meta').toSet();
      final activePartNames = _activeCacheKeys.map((k) => '$k.part').toSet();
      final validPartNames = <String>{};
      for (final entity in files) {
        if (entity is File && entity.path.endsWith('.meta')) {
          final name = entity.uri.pathSegments.last;
          if (activeMetaNames.contains(name)) {
            validPartNames.add(_swapSuffix(name, '.meta', '.part'));
            continue;
          }
          try {
            final content = await entity.readAsString();
            final json = jsonDecode(content);
            final updatedAt = (json is Map<String, dynamic>)
                ? ((json['updatedAt'] as num?)?.toInt() ?? 0)
                : 0;
            if (now - updatedAt > _cacheTtlMs) {
              final partPath = _swapSuffix(entity.path, '.meta', '.part');
              final partFile = File(partPath);
              if (await partFile.exists()) await partFile.delete();
              await entity.delete();
              debugPrint('[LocalServer] Cleaned expired cache (>30m): ${entity.path}');
            } else {
              validPartNames.add(_swapSuffix(name, '.meta', '.part'));
            }
          } catch (_) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
      // Remove orphaned .part and crashed .meta.tmp files older than cache TTL.
      for (final entity in files) {
        if (entity is! File) continue;
        if (entity.path.endsWith('.meta.tmp')) {
          try {
            final mtime = (await entity.lastModified()).millisecondsSinceEpoch;
            if (now - mtime > _cacheTtlMs) {
              await entity.delete();
            }
          } catch (_) {}
        } else if (entity.path.endsWith('.part')) {
          final name = entity.uri.pathSegments.last;
          if (activePartNames.contains(name) || validPartNames.contains(name)) continue;
          try {
            final mtime = (await entity.lastModified()).millisecondsSinceEpoch;
            if (now - mtime > _cacheTtlMs) {
              await entity.delete();
            }
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('[LocalServer] Error cleaning cache: $e');
    }
  }

  Future<Map<String, dynamic>> _readJsonBody(HttpRequest request) async {
    final contentLen = request.contentLength;
    if (contentLen > _maxJsonBodyBytes) {
      throw const _PayloadTooLargeException();
    }
    final builder = BytesBuilder(copy: false);
    int total = 0;
    await for (final chunk in request.timeout(const Duration(seconds: 15))) {
      total += chunk.length;
      if (total > _maxJsonBodyBytes) {
        throw const _PayloadTooLargeException();
      }
      builder.add(chunk);
    }
    final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected JSON object');
    }
    return decoded;
  }

  Future<void> _sendJson(
    HttpRequest request,
    Map<String, dynamic> payload, {
    int statusCode = HttpStatus.ok,
  }) async {
    try {
      request.response.statusCode = statusCode;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(payload));
      await request.response.close();
    } catch (_) {}
  }

  Future<void> start() async {
    if (_isRunning) return;
    unawaited(cleanExpiredCache());
    _cacheCleanupTimer?.cancel();
    _cacheCleanupTimer = Timer.periodic(const Duration(minutes: 5), (_) {
      unawaited(cleanExpiredCache());
      _pruneExpiredApprovals();
    });

    try {
      _server = await HttpServer.bind(
        InternetAddress.anyIPv4,
        settings.httpPort,
      );
      _server?.autoCompress = false;
      _server?.idleTimeout = const Duration(seconds: 30);
      _isRunning = true;
      debugPrint('Local HTTP server listening on port $boundPort');
      _server?.listen(_handleRequest);
    } catch (e) {
      debugPrint('Failed to bind local server on anyIPv4: $e, attempting 0.0.0.0');
      try {
        _server = await HttpServer.bind(
          '0.0.0.0',
          settings.httpPort,
        );
        _server?.autoCompress = false;
        _server?.idleTimeout = const Duration(seconds: 30);
        _isRunning = true;
        _server?.listen(_handleRequest);
      } catch (e2) {
        _isRunning = false;
        _cacheCleanupTimer?.cancel();
        _cacheCleanupTimer = null;
        debugPrint('Failed to bind local server on 0.0.0.0: $e2');
      }
    }
  }

  void _handleRequest(HttpRequest request) async {
    // Reject cross-origin browser requests (CSRF / localhost-drive-by defense).
    final origin = request.headers.value('origin');
    if (origin != null && origin.isNotEmpty) {
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close().catchError((_) {});
      return;
    }

    if (request.method == 'OPTIONS') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close().catchError((_) {});
      return;
    }

    final path = request.uri.path;

    try {
      if (path == '/api/info' && request.method == 'GET') {
        await _handleInfo(request);
      } else if (path == '/api/resume_check' && request.method == 'GET') {
        await _handleResumeCheck(request);
      } else if (path == '/api/file_request' && request.method == 'POST') {
        await _handleFileRequest(request);
      } else if (path == '/api/message' && request.method == 'POST') {
        await _handleMessage(request);
      } else if (path == '/api/upload' && request.method == 'POST') {
        await _handleUpload(request);
      } else if (path == '/api/call' && request.method == 'POST') {
        await _handleCallSignal(request);
      } else if (path == '/api/receipt' && request.method == 'POST') {
        await _handleReceipt(request);
      } else if (path == '/api/delete_message' && request.method == 'POST') {
        await _handleDeleteMessage(request);
      } else if (path == '/api/cancel_transfer' && request.method == 'POST') {
        await _handleCancelTransfer(request);
      } else if (path == '/api/typing' && request.method == 'POST') {
        await _handleTyping(request);
      } else if (path == '/api/pending_sync' && request.method == 'GET') {
        await _handlePendingSync(request);
      } else if (path == '/api/pending_ack' && request.method == 'POST') {
        await _handlePendingAck(request);
      } else if (path == '/api/video_ws') {
        await _handleVideoWebSocket(request);
      } else {
        request.response.statusCode = HttpStatus.notFound;
        request.response.write('Not Found');
        await request.response.close();
      }
    } on _PayloadTooLargeException {
      await _sendJson(
        request,
        {'error': 'Payload too large'},
        statusCode: HttpStatus.requestEntityTooLarge,
      );
    } catch (e) {
      debugPrint('Error handling request $path: $e');
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        request.response.write('Internal Error');
        await request.response.close();
      } catch (_) {}
    }
  }

  /// Strips IPv4-mapped IPv6 `::ffff:` prefix so LAN IP comparisons stay consistent across dual-stack sockets.
  static String normalizeIp(String raw) {
    final trimmed = raw.trim();
    if (trimmed.toLowerCase().startsWith('::ffff:')) {
      return trimmed.substring(7);
    }
    return trimmed;
  }

  Future<void> _handleInfo(HttpRequest request) async {
    await _sendJson(request, {
      'id': settings.deviceId,
      'name': settings.deviceName,
      'platform': Platform.operatingSystem,
      'autoAcceptFiles': settings.autoAcceptFiles,
      'autoAnswerCalls': settings.autoAnswerCalls,
      'version': appVersion,
    });
  }

  Future<void> _handleMessage(HttpRequest request) async {
    try {
      final json = await _readJsonBody(request);
      final senderId = json['senderId']?.toString() ?? '';
      if (senderId.isEmpty || senderId == settings.deviceId) {
        await _sendJson(request, {'error': 'Invalid senderId'}, statusCode: HttpStatus.badRequest);
        return;
      }

      final safeReplyId = ChatMessage.sanitizeReplyPreview(json['replyToMessageId']?.toString(), maxLen: 128);
      final safeReplyContent = ChatMessage.sanitizeReplyPreview(json['replyToContent']?.toString(), maxLen: 160);
      final safeReplySender = ChatMessage.sanitizeReplyPreview(json['replyToSenderName']?.toString(), maxLen: 64);
      final safeReplyType = ChatMessage.sanitizeReplyType(json['replyToType']?.toString());
      final message = ChatMessage(
        id: json['id']?.toString() ?? const Uuid().v4(),
        senderId: senderId,
        senderName: json['senderName']?.toString() ?? 'Peer',
        receiverId: settings.deviceId,
        type: MessageType.text,
        content: json['content']?.toString() ?? '',
        timestamp: DateTime.now(),
        isMe: false,
        status: MessageStatus.received,
        isRead: false,
        replyToMessageId: safeReplyId != null && safeReplyContent != null ? safeReplyId : null,
        replyToSenderName: safeReplyId != null && safeReplyContent != null ? safeReplySender : null,
        replyToContent: safeReplyId != null && safeReplyContent != null ? safeReplyContent : null,
        replyToType: safeReplyId != null && safeReplyContent != null ? safeReplyType : null,
      );

      onMessageReceived?.call(message);
      await _sendJson(request, {'status': 'delivered', 'id': message.id});
    } on _PayloadTooLargeException {
      rethrow;
    } catch (e) {
      debugPrint('Error handling message: $e');
      await _sendJson(request, {'error': 'Bad request'}, statusCode: HttpStatus.badRequest);
    }
  }

  Future<void> _handleReceipt(HttpRequest request) async {
    try {
      final json = await _readJsonBody(request);
      final readerId = json['readerId']?.toString() ?? '';
      final messageIds = (json['messageIds'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          <String>[];

      if (readerId.isNotEmpty) {
        onReceiptReceived?.call(readerId, messageIds);
      }
      await _sendJson(request, {'status': 'ok'});
    } on _PayloadTooLargeException {
      rethrow;
    } catch (e) {
      debugPrint('Error handling receipt: $e');
      await _sendJson(request, {'error': 'Bad request'}, statusCode: HttpStatus.badRequest);
    }
  }

  Future<void> _handleDeleteMessage(HttpRequest request) async {
    try {
      final json = await _readJsonBody(request);
      final messageId = json['messageId']?.toString() ?? '';
      final senderId = json['senderId']?.toString() ?? '';

      if (messageId.isNotEmpty && senderId.isNotEmpty) {
        onMessageDeleted?.call(messageId, senderId);
      }
      await _sendJson(request, {'status': 'ok'});
    } on _PayloadTooLargeException {
      rethrow;
    } catch (e) {
      debugPrint('Error handling delete message request: $e');
      await _sendJson(request, {'error': 'Bad request'}, statusCode: HttpStatus.badRequest);
    }
  }

  Future<void> _awaitPendingSinkCloses([String? specificPartPath]) async {
    if (specificPartPath != null) {
      final pending = _pendingSinkCloses[specificPartPath];
      if (pending != null) {
        try {
          await pending.timeout(const Duration(seconds: 3));
        } catch (_) {
          if (identical(_pendingSinkCloses[specificPartPath], pending)) {
            _pendingSinkCloses.remove(specificPartPath);
          }
        }
      }
      return;
    }
    if (_pendingSinkCloses.isEmpty) return;
    final entries = _pendingSinkCloses.entries.toList();
    for (final entry in entries) {
      try {
        await entry.value.timeout(const Duration(seconds: 3));
      } catch (_) {
        if (identical(_pendingSinkCloses[entry.key], entry.value)) {
          _pendingSinkCloses.remove(entry.key);
        }
      }
    }
  }

  Future<_ResolvedCacheEntry?> _resolvePartialCacheEntry({
    required String senderId,
    required String fileName,
    required int fileSize,
    String? fileId,
    bool skipActive = true,
  }) async {
    if (fileName.trim().isEmpty || fileSize <= 0) return null;
    await _awaitPendingSinkCloses();

    final normalizedName = sanitizeFileName(fileName);
    final now = DateTime.now().millisecondsSinceEpoch;

    Future<int?> inspectEntry(String cacheKey, File partFile, File metaFile) async {
      if (skipActive && _activeCacheKeys.contains(cacheKey)) return null;
      if (!await partFile.exists() || !await metaFile.exists()) return null;
      try {
        final decoded = jsonDecode(await metaFile.readAsString());
        if (decoded is! Map<String, dynamic>) return null;
        final updatedAt = (decoded['updatedAt'] as num?)?.toInt() ?? 0;
        if (now - updatedAt > _cacheTtlMs) return null;
        final recordedTotal = (decoded['totalSize'] as num?)?.toInt() ?? 0;
        if (recordedTotal > 0 && recordedTotal != fileSize) return null;
        final partLen = await partFile.length();
        if (partLen > 0 && partLen < fileSize) {
          return partLen;
        }
      } catch (_) {}
      return null;
    }

    final exactKey = buildCacheKey(
      senderId: senderId,
      fileName: normalizedName,
      fileSize: fileSize,
      fileId: fileId,
    );
    final exactPart = _getPartFile(exactKey);
    final exactMeta = _getMetaFile(exactKey);
    final exactOffset = await inspectEntry(exactKey, exactPart, exactMeta);
    if (exactOffset != null) {
      return _ResolvedCacheEntry(
        cacheKey: exactKey,
        partFile: exactPart,
        metaFile: exactMeta,
        validOffset: exactOffset,
      );
    }

    if (senderId.isNotEmpty) {
      final compatKey = buildCacheKey(
        senderId: '',
        fileName: normalizedName,
        fileSize: fileSize,
        fileId: fileId,
      );
      final compatPart = _getPartFile(compatKey);
      final compatMeta = _getMetaFile(compatKey);
      final compatOffset = await inspectEntry(compatKey, compatPart, compatMeta);
      if (compatOffset != null) {
        return _ResolvedCacheEntry(
          cacheKey: compatKey,
          partFile: compatPart,
          metaFile: compatMeta,
          validOffset: compatOffset,
        );
      }
    }

    // Fallback: match the same sender + sanitized file name + byte size across a fresh send (new fileId/messageId).
    try {
      if (!await _cacheDir.exists()) return null;
      _ResolvedCacheEntry? bestMatch;
      int bestUpdatedAt = -1;
      await for (final entity in _cacheDir.list()) {
        if (entity is! File || !entity.path.endsWith('.meta')) continue;
        final base = entity.uri.pathSegments.last;
        final candidateKey = base.substring(0, base.length - '.meta'.length);
        if (skipActive && _activeCacheKeys.contains(candidateKey)) continue;
        try {
          final decoded = jsonDecode(await entity.readAsString());
          if (decoded is! Map<String, dynamic>) continue;
          final updatedAt = (decoded['updatedAt'] as num?)?.toInt() ?? 0;
          if (now - updatedAt > _cacheTtlMs) continue;
          final recordedTotal = (decoded['totalSize'] as num?)?.toInt() ?? 0;
          if (recordedTotal != fileSize) continue;
          final recordedName = sanitizeFileName(decoded['fileName']?.toString() ?? '');
          if (decoded['fileName'] == null || recordedName != normalizedName) continue;
          final recordedSender = decoded['senderId']?.toString() ?? '';
          if (senderId.isNotEmpty &&
              recordedSender.isNotEmpty &&
              recordedSender != senderId) {
            continue;
          }
          final partFile = _getPartFile(candidateKey);
          if (!await partFile.exists()) continue;
          final partLen = await partFile.length();
          if (partLen > 0 && partLen < fileSize && updatedAt > bestUpdatedAt) {
            bestUpdatedAt = updatedAt;
            bestMatch = _ResolvedCacheEntry(
              cacheKey: candidateKey,
              partFile: partFile,
              metaFile: entity,
              validOffset: partLen,
            );
          }
        } catch (_) {}
      }
      return bestMatch;
    } catch (_) {
      return null;
    }
  }

  Future<void> _clearPartialCachesForCompletedFile({
    required String senderId,
    required String fileName,
    required int fileSize,
  }) async {
    if (fileSize <= 0 || !await _cacheDir.exists()) return;
    final normalizedName = sanitizeFileName(fileName);
    try {
      await for (final entity in _cacheDir.list()) {
        if (entity is! File || !entity.path.endsWith('.meta')) continue;
        final base = entity.uri.pathSegments.last;
        final key = base.substring(0, base.length - '.meta'.length);
        if (_activeCacheKeys.contains(key)) continue;
        try {
          final decoded = jsonDecode(await entity.readAsString());
          if (decoded is! Map<String, dynamic>) continue;
          final recordedTotal = (decoded['totalSize'] as num?)?.toInt() ?? 0;
          final recordedName = sanitizeFileName(decoded['fileName']?.toString() ?? '');
          final recordedSender = decoded['senderId']?.toString() ?? '';
          if (recordedTotal == fileSize &&
              recordedName == normalizedName &&
              (senderId.isEmpty || recordedSender.isEmpty || recordedSender == senderId)) {
            final part = _getPartFile(key);
            if (await part.exists()) {
              try {
                await part.delete();
              } catch (_) {}
            }
            if (await entity.exists()) {
              try {
                await entity.delete();
              } catch (_) {}
            }
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _handleResumeCheck(HttpRequest request) async {
    final fileName = request.uri.queryParameters['fileName'] ?? '';
    final fileSize = int.tryParse(request.uri.queryParameters['fileSize'] ?? '0') ?? 0;
    final fileId = request.uri.queryParameters['fileId'];
    final senderId = request.uri.queryParameters['senderId'] ??
        request.headers.value('x-sender-id') ??
        '';

    int validOffset = 0;
    if (fileName.isNotEmpty && fileSize > 0) {
      final resolved = await _resolvePartialCacheEntry(
        senderId: senderId,
        fileName: fileName,
        fileSize: fileSize,
        fileId: fileId,
      );
      if (resolved != null) {
        validOffset = resolved.validOffset;
        debugPrint('[LocalServer] Found valid 30m cache (${resolved.cacheKey}) at byte offset: $validOffset');
      }
    }

    await _sendJson(request, {'offset': validOffset});
  }

  Future<int> _deleteMatchingPartialCaches({
    String? messageId,
    String? senderId,
    String? fileName,
    int fileSize = 0,
    File? explicitPartFile,
    bool awaitPending = true,
  }) async {
    int deleted = 0;
    if (awaitPending) {
      await _awaitPendingSinkCloses(explicitPartFile?.path);
    }

    Future<void> tryDeletePair(File part, File meta) async {
      try {
        if (await part.exists()) {
          await part.delete();
          deleted++;
        }
      } catch (e) {
        debugPrint('[LocalServer] Failed to delete part file: $e');
      }
      try {
        if (await meta.exists()) {
          await meta.delete();
        }
      } catch (_) {}
    }

    if (explicitPartFile != null) {
      await tryDeletePair(
        explicitPartFile,
        File(_swapSuffix(explicitPartFile.path, '.part', '.meta')),
      );
    }

    final safeSender = (senderId ?? '').trim();
    final safeName = (fileName ?? '').trim().isNotEmpty ? sanitizeFileName(fileName!) : '';
    if (messageId != null && messageId.isNotEmpty && safeName.isNotEmpty && fileSize > 0) {
      final key = buildCacheKey(
        senderId: safeSender,
        fileName: safeName,
        fileSize: fileSize,
        fileId: messageId,
      );
      await tryDeletePair(_getPartFile(key), _getMetaFile(key));
    }

    if (safeName.isNotEmpty && fileSize > 0 && await _cacheDir.exists()) {
      bool otherActiveMatches = _pendingFileRequests.entries.any((e) {
            if (e.key == messageId) return false;
            return sanitizeFileName(e.value.fileName) == safeName &&
                e.value.fileSize == fileSize &&
                (safeSender.isEmpty || e.value.senderId.isEmpty || e.value.senderId == safeSender);
          }) ||
          _approvedTransfers.entries.any((e) {
            if (e.key == messageId) return false;
            return sanitizeFileName(e.value.fileName) == safeName &&
                e.value.fileSize == fileSize &&
                (safeSender.isEmpty || e.value.senderId.isEmpty || e.value.senderId == safeSender);
          });
      if (!otherActiveMatches) {
        for (final e in _activeDownloadFiles.entries.toList()) {
          if (e.key == messageId) continue;
          final meta = File(_swapSuffix(e.value.path, '.part', '.meta'));
          if (!await meta.exists()) continue;
          try {
            final d = jsonDecode(await meta.readAsString());
            if (d is! Map<String, dynamic>) continue;
            final nm = sanitizeFileName(d['fileName']?.toString() ?? '');
            final sz = (d['totalSize'] as num?)?.toInt() ?? 0;
            final sd = d['senderId']?.toString() ?? '';
            if (nm == safeName &&
                sz == fileSize &&
                (safeSender.isEmpty || sd.isEmpty || sd == safeSender)) {
              otherActiveMatches = true;
              break;
            }
          } catch (_) {}
        }
      }
      if (otherActiveMatches) {
        return deleted;
      }
      try {
        await for (final entity in _cacheDir.list()) {
          if (entity is! File || !entity.path.endsWith('.meta')) continue;
          final base = entity.uri.pathSegments.last;
          final key = base.substring(0, base.length - '.meta'.length);
          if (_activeCacheKeys.contains(key)) continue;
          try {
            final decoded = jsonDecode(await entity.readAsString());
            if (decoded is! Map<String, dynamic>) continue;
            final recordedTotal = (decoded['totalSize'] as num?)?.toInt() ?? 0;
            final recordedName = sanitizeFileName(decoded['fileName']?.toString() ?? '');
            final recordedSender = decoded['senderId']?.toString() ?? '';
            if (recordedTotal == fileSize &&
                recordedName == safeName &&
                (safeSender.isEmpty || recordedSender.isEmpty || recordedSender == safeSender)) {
              await tryDeletePair(_getPartFile(key), entity);
            }
          } catch (_) {}
        }
      } catch (_) {}
    }
    return deleted;
  }

  /// Permanently cancels any active transfer and deletes its partial 30-min cache files.
  Future<int> purgePartialCache({
    required String messageId,
    String? senderId,
    String? fileName,
    int fileSize = 0,
    String reason = 'Cancelled · partial file deleted',
  }) async {
    final activePart = _activeDownloadFiles[messageId];
    if (_activeDownloadSinks.containsKey(messageId) ||
        activePart != null ||
        _pendingFileRequests.containsKey(messageId)) {
      cancelIncomingTransfer(
        messageId,
        reason: reason,
        discardCache: true,
        senderId: senderId,
        fileName: fileName,
        fileSize: fileSize,
      );
      await _awaitPendingSinkCloses(activePart?.path);
    }
    return _deleteMatchingPartialCaches(
      messageId: messageId,
      senderId: senderId,
      fileName: fileName,
      fileSize: fileSize,
      explicitPartFile: activePart,
    );
  }

  Future<void> _handleCancelTransfer(HttpRequest request) async {
    try {
      final json = await _readJsonBody(request);
      final messageId = json['messageId']?.toString() ?? '';
      final senderId = json['senderId']?.toString() ?? '';
      final fileName = json['fileName']?.toString();
      final fileSize = (json['fileSize'] as num?)?.toInt() ?? 0;
      final discardCache = json['discardCache'] == true;
      final reason = json['reason']?.toString() ??
          (discardCache ? 'Cancelled by peer · cache deleted' : 'Cancelled by peer');

      if (messageId.isNotEmpty) {
        final remoteIp = normalizeIp(request.connectionInfo?.remoteAddress.address ?? '');
        final expectedReq = _activeDownloadRequests[messageId];
        final expectedIp = normalizeIp(expectedReq?.connectionInfo?.remoteAddress.address ?? '');
        if (expectedReq == null || expectedIp.isEmpty || remoteIp == expectedIp) {
          cancelIncomingTransfer(
            messageId,
            reason: reason,
            discardCache: discardCache,
            senderId: senderId,
            fileName: fileName,
            fileSize: fileSize,
          );
          if (discardCache) {
            await _awaitPendingSinkCloses();
          }
        } else {
          await _sendJson(request, {'error': 'Forbidden'}, statusCode: HttpStatus.forbidden);
          return;
        }
      }
      await _sendJson(request, {
        'status': 'cancelled',
        if (discardCache) 'cacheDiscarded': true,
      });
    } on _PayloadTooLargeException {
      rethrow;
    } catch (e) {
      debugPrint('Error handling cancel transfer request: $e');
      await _sendJson(request, {'error': 'Bad request'}, statusCode: HttpStatus.badRequest);
    }
  }

  Future<void> _handleTyping(HttpRequest request) async {
    try {
      final json = await _readJsonBody(request);
      final senderId = json['senderId']?.toString() ?? '';
      final isTyping = json['isTyping'] == true;
      final remoteIp = request.connectionInfo?.remoteAddress.address;

      onTypingStatusChanged?.call(senderId, isTyping, remoteIp);
      await _sendJson(request, {'status': 'ok'});
    } on _PayloadTooLargeException {
      rethrow;
    } catch (e) {
      debugPrint('Error handling typing request: $e');
      await _sendJson(request, {'error': 'Bad request'}, statusCode: HttpStatus.badRequest);
    }
  }

  Future<void> _handlePendingSync(HttpRequest request) async {
    final peerId = request.uri.queryParameters['peerId']?.trim() ?? '';
    if (peerId.isEmpty) {
      await _sendJson(
        request,
        {'error': 'Missing peerId'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_activeOutgoingCallOffer != null) {
      final createdAt = (_activeOutgoingCallOffer!['createdAtMs'] as num?)?.toInt() ?? 0;
      if (nowMs - createdAt > 45000) {
        _activeOutgoingCallOffer = null;
      }
    }

    final fileOffers = _pendingFileOffersByPeer[peerId];
    if (fileOffers != null) {
      fileOffers.removeWhere((f) {
        final createdAt = (f['createdAtMs'] as num?)?.toInt() ?? 0;
        return nowMs - createdAt > 10 * 60 * 1000;
      });
    }

    final matchingCall = (_activeOutgoingCallOffer != null &&
            _activeOutgoingCallOffer!['targetPeerId'] == peerId)
        ? Map<String, dynamic>.from(_activeOutgoingCallOffer!)
        : null;

    await _sendJson(request, {
      'senderId': settings.deviceId,
      'senderName': settings.deviceName,
      'senderPort': boundPort,
      'messages': List<Map<String, dynamic>>.from(
        _pendingOutboxByPeer[peerId] ?? const [],
      ),
      'pendingFiles': List<Map<String, dynamic>>.from(
        fileOffers ?? const [],
      ),
      'activeCall': matchingCall,
    });
  }

  Future<void> _handlePendingAck(HttpRequest request) async {
    try {
      final json = await _readJsonBody(request);
      final peerId = json['peerId']?.toString().trim() ?? '';
      final rawIds = (json['messageIds'] as List<dynamic>?) ?? const [];
      final ackIds = rawIds
          .map((e) => e.toString())
          .where((id) => id.isNotEmpty)
          .toList();

      if (peerId.isNotEmpty && ackIds.isNotEmpty) {
        final ackSet = ackIds.toSet();
        final outbox = _pendingOutboxByPeer[peerId];
        if (outbox != null) {
          outbox.removeWhere((m) => ackSet.contains(m['id']?.toString()));
          if (outbox.isEmpty) _pendingOutboxByPeer.remove(peerId);
        }
        final files = _pendingFileOffersByPeer[peerId];
        if (files != null) {
          files.removeWhere((f) => ackSet.contains(f['messageId']?.toString()));
          if (files.isEmpty) _pendingFileOffersByPeer.remove(peerId);
        }
        onPendingMessagesAcked?.call(peerId, ackIds);
      }
      await _sendJson(request, {'status': 'ok', 'acked': ackIds.length});
    } on _PayloadTooLargeException {
      rethrow;
    } catch (e) {
      debugPrint('Error handling pending_ack: $e');
      await _sendJson(request, {'error': 'Bad request'}, statusCode: HttpStatus.badRequest);
    }
  }

  void cancelIncomingTransfer(
    String messageId, {
    String reason = 'Cancelled by receiver',
    int statusCode = HttpStatus.requestTimeout,
    bool discardCache = false,
    String? senderId,
    String? fileName,
    int fileSize = 0,
  }) {
    final sink = _activeDownloadSinks.remove(messageId);
    final partFile = _activeDownloadFiles.remove(messageId);
    final req = _activeDownloadRequests.remove(messageId);
    final cacheKey = _messageCacheKey.remove(messageId);
    if (cacheKey != null) {
      _activeCacheKeys.remove(cacheKey);
    }

    final pendingReq = _pendingFileRequests.remove(messageId);
    pendingReq?.decline();

    try {
      req?.response.statusCode = statusCode;
      unawaited(req?.response.close().catchError((_) {}));
    } catch (_) {}

    final stoppedAt = DateTime.now();

    final closeFuture = () async {
      if (sink != null) {
        try {
          await sink.flush().timeout(const Duration(seconds: 3));
        } catch (_) {}
        try {
          await sink.close().timeout(const Duration(seconds: 3));
        } catch (_) {}
      }

      if (discardCache) {
        String resolvedSender = senderId ?? '';
        String resolvedName = fileName ?? '';
        int resolvedSize = fileSize;
        if (partFile != null) {
          final metaFile = File(_swapSuffix(partFile.path, '.part', '.meta'));
          if (await metaFile.exists()) {
            try {
              final existingMeta = jsonDecode(await metaFile.readAsString());
              if (existingMeta is Map<String, dynamic>) {
                if (resolvedSize <= 0) resolvedSize = (existingMeta['totalSize'] as num?)?.toInt() ?? 0;
                if (resolvedName.isEmpty) resolvedName = existingMeta['fileName']?.toString() ?? '';
                if (resolvedSender.isEmpty) resolvedSender = existingMeta['senderId']?.toString() ?? '';
              }
            } catch (_) {}
          }
        }
        // CRITICAL: pass awaitPending: false because this closure itself is stored in
        // _pendingSinkCloses[trackKey]; awaiting it would self-deadlock the entire server.
        await _deleteMatchingPartialCaches(
          messageId: messageId,
          senderId: resolvedSender,
          fileName: resolvedName,
          fileSize: resolvedSize,
          explicitPartFile: partFile,
          awaitPending: false,
        );
        onTransferCacheDiscarded?.call(
          messageId,
          reason,
          resolvedSender,
          resolvedName,
          resolvedSize,
        );
        return;
      }

      double? pausedProgress;
      if (partFile != null && await partFile.exists()) {
        try {
          final currentLen = await partFile.length();
          final metaFile = File(_swapSuffix(partFile.path, '.part', '.meta'));
          int totalSize = 0;
          String preservedFileName = '';
          String preservedSenderId = '';
          if (await metaFile.exists()) {
            try {
              final existingMeta = jsonDecode(await metaFile.readAsString());
              if (existingMeta is Map<String, dynamic>) {
                totalSize = (existingMeta['totalSize'] as num?)?.toInt() ?? 0;
                preservedFileName = existingMeta['fileName']?.toString() ?? '';
                preservedSenderId = existingMeta['senderId']?.toString() ?? '';
              }
            } catch (_) {}
          }
          if (totalSize > 0) {
            pausedProgress = (currentLen / totalSize).clamp(0.0, 1.0);
          }
          await metaFile.writeAsString(jsonEncode({
            'bytesReceived': currentLen,
            'totalSize': totalSize,
            'updatedAt': stoppedAt.millisecondsSinceEpoch,
            if (preservedFileName.isNotEmpty) 'fileName': preservedFileName,
            if (preservedSenderId.isNotEmpty) 'senderId': preservedSenderId,
            'reason': reason,
          }));
        } catch (e) {
          debugPrint('[LocalServer] Error writing cache meta: $e');
        }
      }

      onTransferCancelled?.call(messageId, reason, pausedProgress, stoppedAt);
    }();
    final trackKey = partFile?.path ?? '_purge_$messageId';
    _pendingSinkCloses[trackKey] = closeFuture;
    unawaited(closeFuture.whenComplete(() {
      if (_pendingSinkCloses[trackKey] == closeFuture) {
        _pendingSinkCloses.remove(trackKey);
      }
    }));
  }

  Future<void> _handleFileRequest(HttpRequest request) async {
    try {
      _pruneExpiredApprovals();
      final json = await _readJsonBody(request);
      final messageId = json['messageId']?.toString() ?? '';
      final fileName = sanitizeFileName(json['fileName']?.toString() ?? '');
      final fileSize = (json['fileSize'] as num?)?.toInt() ?? 0;
      final senderId = json['senderId']?.toString() ?? 'unknown';
      final senderName = json['senderName']?.toString() ?? 'Peer';
      final pairToken = json['pairToken']?.toString();
      final senderIp = request.connectionInfo?.remoteAddress.address ?? '';
      String? relativePath;
      try {
        relativePath = sanitizeRelativePath(json['relativePath']?.toString());
      } on FormatException catch (fe) {
        await _sendJson(
          request,
          {'status': 'rejected', 'reason': fe.message},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }

      if (messageId.isEmpty || fileSize < 0) {
        await _sendJson(request, {'error': 'Invalid file request'}, statusCode: HttpStatus.badRequest);
        return;
      }

      // Check remaining writable space up front (subtracting any valid cached resume bytes)
      // so both sender and receiver immediately get a clear reason before transferring GBs.
      if (fileSize > 0) {
        int alreadyCached = 0;
        final resolved = await _resolvePartialCacheEntry(
          senderId: senderId,
          fileName: fileName,
          fileSize: fileSize,
          fileId: messageId,
        );
        if (resolved != null) {
          alreadyCached = resolved.validOffset;
        }
        final remainingNeeded = fileSize > alreadyCached ? fileSize - alreadyCached : 0;
        final storageErr = await _checkStorageForBytes(
          targetDir: _saveDir,
          bytesNeeded: remainingNeeded,
          fileName: fileName,
        );
        if (storageErr != null) {
          _emitRejectedTransfer(
            messageId: messageId,
            senderId: senderId,
            senderName: senderName,
            fileName: fileName,
            fileSize: fileSize,
            reason: storageErr,
          );
          await _sendJson(
            request,
            {
              'status': 'rejected',
              'code': 'insufficient_storage',
              'reason': storageErr,
            },
            statusCode: HttpStatus.insufficientStorage,
          );
          return;
        }
      }

      if (settings.autoAcceptFiles || _isTokenTrustedForSender(senderId, pairToken)) {
        _approvedTransfers[messageId] = _ApprovedTransfer(
          senderIp: senderIp,
          senderId: senderId,
          fileName: fileName,
          fileSize: fileSize,
          relativePath: relativePath,
          expiresAt: DateTime.now().add(_approvalTtl),
        );
        await _sendJson(request, {'status': 'accepted', 'trusted': !settings.autoAcceptFiles});
        return;
      }

      final transferReq = FileTransferRequest(
        messageId: messageId,
        fileName: fileName,
        fileSize: fileSize,
        senderId: senderId,
        senderName: senderName,
        senderIp: senderIp,
        relativePath: relativePath,
      );
      _pendingFileRequests[messageId] = transferReq;
      onFileRequestReceived?.call(transferReq);

      final accepted = await transferReq.response.timeout(
        const Duration(seconds: 60),
        onTimeout: () => false,
      );
      _pendingFileRequests.remove(messageId);

      if (accepted) {
        _approvedTransfers[messageId] = _ApprovedTransfer(
          senderIp: senderIp,
          senderId: senderId,
          fileName: fileName,
          fileSize: fileSize,
          relativePath: relativePath,
          expiresAt: DateTime.now().add(_approvalTtl),
        );
        String? mintedToken;
        if (transferReq.shouldTrustSender && senderId.isNotEmpty && senderId != 'unknown') {
          mintedToken = AppSettings.generatePairToken();
          settings.trustPeer(senderId, mintedToken);
          onPeerTrusted?.call(senderId, mintedToken);
        }
        await _sendJson(request, {
          'status': 'accepted',
          'pairToken': ?mintedToken,
        });
      } else {
        await _sendJson(
          request,
          {
            'status': 'rejected',
            'reason': 'Declined or timed out',
          },
          statusCode: HttpStatus.forbidden,
        );
      }
    } on _PayloadTooLargeException {
      rethrow;
    } catch (e) {
      debugPrint('[LocalServer] Error handling file request: $e');
      await _sendJson(request, {'error': 'Bad request'}, statusCode: HttpStatus.badRequest);
    }
  }

  Future<void> _handleUpload(HttpRequest request) async {
    _pruneExpiredApprovals();
    final headers = request.headers;
    final rawFileName = headers.value('x-file-name') ?? 'received_file_${DateTime.now().millisecondsSinceEpoch}';
    final fileName = sanitizeFileName(rawFileName);
    final rawFileSizeHeader = headers.value('x-file-size');
    final fileSize = int.tryParse(rawFileSizeHeader ?? '0') ?? 0;
    final senderId = headers.value('x-sender-id') ?? 'unknown';
    final senderName = _safeDecodeHeader(headers.value('x-sender-name') ?? 'Peer', 'Peer');
    final rawMsgId = headers.value('x-message-id')?.trim() ?? '';
    final messageId = rawMsgId.isNotEmpty ? rawMsgId : const Uuid().v4();
    final requestedOffset = int.tryParse(headers.value('x-start-offset') ?? '0') ?? 0;
    final pairTokenHeader = headers.value('x-pair-token');
    final remoteIp = request.connectionInfo?.remoteAddress.address ?? '';
    String? relativePath;
    try {
      relativePath = sanitizeRelativePath(headers.value('x-relative-path'));
    } on FormatException catch (fe) {
      await _sendJson(
        request,
        {'status': 'rejected', 'reason': fe.message},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    if (fileSize < 0 ||
        requestedOffset < 0 ||
        (fileSize == 0 && requestedOffset > 0) ||
        (fileSize > 0 && requestedOffset > fileSize)) {
      await _sendJson(
        request,
        {'status': 'rejected', 'reason': 'Invalid file size or offset'},
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    if (_activeDownloadSinks.containsKey(messageId)) {
      await _sendJson(
        request,
        {'status': 'rejected', 'reason': 'Transfer already active'},
        statusCode: HttpStatus.conflict,
      );
      return;
    }

    // Bind upload strictly to prior approval (IP + senderId + fileName + fileSize + relativePath)
    // or a matching 256-bit trusted pairing token when auto-accept is OFF.
    final approval = _approvedTransfers.remove(messageId);
    if (!settings.autoAcceptFiles && !_isTokenTrustedForSender(senderId, pairTokenHeader)) {
      final matchesApproval = approval != null &&
          approval.senderIp == remoteIp &&
          approval.senderId == senderId &&
          sanitizeFileName(approval.fileName) == fileName &&
          approval.fileSize == fileSize &&
          approval.relativePath == relativePath;
      if (!matchesApproval) {
        await _sendJson(
          request,
          {
            'status': 'rejected',
            'reason': 'File transfer rejected: not approved for this sender/file/size.',
          },
          statusCode: HttpStatus.forbidden,
        );
        return;
      }
    }

    final targetDir = _saveDir;
    final fileId = headers.value('x-file-id') ?? request.uri.queryParameters['fileId'];
    String cacheKey = buildCacheKey(
      senderId: senderId,
      fileName: fileName,
      fileSize: fileSize,
      fileId: fileId,
    );
    File partFile = _getPartFile(cacheKey);
    File metaFile = _getMetaFile(cacheKey);

    if (requestedOffset > 0 && fileSize > 0) {
      final resolved = await _resolvePartialCacheEntry(
        senderId: senderId,
        fileName: fileName,
        fileSize: fileSize,
        fileId: fileId,
      );
      if (resolved != null) {
        cacheKey = resolved.cacheKey;
        partFile = resolved.partFile;
        metaFile = resolved.metaFile;
      }
    } else {
      await _awaitPendingSinkCloses(partFile.path);
    }

    if (_activeCacheKeys.contains(cacheKey)) {
      await _sendJson(
        request,
        {'status': 'rejected', 'reason': 'Another upload for this file is active'},
        statusCode: HttpStatus.conflict,
      );
      return;
    }

    // Clamp resume offset strictly against actual on-disk bytes (prevents offset spoofing/corruption).
    int verifiedOffset = 0;
    final existingLen = await partFile.exists() ? await partFile.length() : 0;
    if (requestedOffset > 0) {
      if (existingLen < requestedOffset) {
        await _sendJson(
          request,
          {'status': 'reset', 'offset': existingLen, 'reason': 'Resume cache expired or shrunk'},
          statusCode: HttpStatus.conflict,
        );
        return;
      }
      verifiedOffset = requestedOffset;
      if (existingLen > verifiedOffset) {
        RandomAccessFile? raf;
        try {
          raf = await partFile.open(mode: FileMode.writeOnlyAppend);
          await raf.truncate(verifiedOffset);
        } catch (_) {
          verifiedOffset = 0;
        } finally {
          try {
            await raf?.close();
          } catch (_) {}
        }
      }
    }
    final bool isResuming = verifiedOffset > 0 && await partFile.exists();

    // Re-check remaining storage right before writing (covers legacy peers and space changes).
    if (fileSize > 0) {
      final remainingNeeded = fileSize > verifiedOffset ? fileSize - verifiedOffset : 0;
      final storageErr = await _checkStorageForBytes(
        targetDir: targetDir,
        bytesNeeded: remainingNeeded,
        fileName: fileName,
      );
      if (storageErr != null) {
        _emitRejectedTransfer(
          messageId: messageId,
          senderId: senderId,
          senderName: senderName,
          fileName: fileName,
          fileSize: fileSize,
          reason: storageErr,
        );
        await _sendJson(
          request,
          {
            'status': 'rejected',
            'code': 'insufficient_storage',
            'reason': storageErr,
          },
          statusCode: HttpStatus.insufficientStorage,
        );
        return;
      }
    }

    try {
      final tmpMeta = File('${metaFile.path}.tmp');
      await tmpMeta.writeAsString(jsonEncode({
        'bytesReceived': verifiedOffset,
        'totalSize': fileSize,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
        'fileName': fileName,
        'senderId': senderId,
      }));
      await tmpMeta.rename(metaFile.path);
    } catch (_) {}

    final sink = partFile.openWrite(mode: isResuming ? FileMode.append : FileMode.write);
    _activeDownloadSinks[messageId] = sink;
    _activeDownloadFiles[messageId] = partFile;
    _activeDownloadRequests[messageId] = request;
    _activeCacheKeys.add(cacheKey);
    _messageCacheKey[messageId] = cacheKey;

    int receivedBytes = verifiedOffset;
    final _SingleDigestSink? digestSink = isResuming ? null : _SingleDigestSink();
    final ByteConversionSink? hashSink =
        digestSink != null ? sha256.startChunkedConversion(digestSink) : null;
    final initialProgress = fileSize > 0 ? (receivedBytes / fileSize).clamp(0.0, 1.0) : 0.01;

    final initialMessage = ChatMessage(
      id: messageId,
      senderId: senderId,
      senderName: senderName,
      receiverId: settings.deviceId,
      type: MessageType.file,
      content: fileName,
      fileName: fileName,
      fileSize: fileSize,
      filePath: partFile.path,
      timestamp: DateTime.now(),
      isMe: false,
      status: MessageStatus.sending,
      transferProgress: initialProgress,
      isRead: false,
    );
    onFileTransferStarted?.call(initialMessage);

    request.response.bufferOutput = false;
    final metaStopwatch = Stopwatch()..start();
    final progressStopwatch = Stopwatch()..start();
    final idleStopwatch = Stopwatch()..start();
    int lastSpeedElapsedMs = 0;
    int lastProgressElapsedMs = -150;
    int lastMetaElapsedMs = 0;
    Future<void>? pendingMetaWrite;
    int speedSampleBytes = 0;
    double smoothedBps = 0.0;
    String currentSpeedStr = '';
    String currentTimeRemaining = '';
    int bytesSinceFlush = 0;
    bool sizeExceeded = false;
    bool diskFull = false;
    String? diskFullReason;
    bool transferClosed = false;

    final senderIpKey = normalizeIp(remoteIp);
    final completer = Completer<void>();
    final idleTimer = Timer.periodic(const Duration(seconds: 5), (t) {
      if (idleStopwatch.elapsed >= _uploadIdleTimeout) {
        final peerActivity =
            senderIpKey.isNotEmpty ? _lastUploadActivityByIp[senderIpKey] : null;
        final peerHasLiveSibling = _activeDownloadSinks.length > 1 &&
            peerActivity != null &&
            peerActivity.messageId != messageId &&
            DateTime.now().difference(peerActivity.at) < _uploadIdleTimeout;
        if (peerHasLiveSibling) {
          idleStopwatch.reset();
          return;
        }
        t.cancel();
        if (!completer.isCompleted) {
          cancelIncomingTransfer(messageId, reason: 'Upload timed out');
          completer.completeError(TimeoutException('Upload idle timeout'));
        }
      }
    });

    Future<void> abortForDiskFull(Object err) async {
      if (diskFull) return;
      diskFull = true;
      transferClosed = true;
      idleTimer.cancel();
      diskFullReason =
          'Not enough storage on ${settings.deviceName} while receiving "$fileName"';
      _activeDownloadSinks.remove(messageId);
      _activeDownloadFiles.remove(messageId);
      _activeDownloadRequests.remove(messageId);
      _activeCacheKeys.remove(cacheKey);
      _messageCacheKey.remove(messageId);
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
      try {
        if (await metaFile.exists()) await metaFile.delete();
      } catch (_) {}
      onTransferCancelled?.call(messageId, diskFullReason!, null, DateTime.now());
      if (!completer.isCompleted) {
        completer.completeError(err);
      }
    }

    late final StreamSubscription<Uint8List> sub;
    sub = request.listen(
      (chunk) async {
        if (diskFull || !_activeDownloadSinks.containsKey(messageId)) return;
        idleStopwatch.reset();
        if (senderIpKey.isNotEmpty) {
          if (_lastUploadActivityByIp.length > 64 &&
              !_lastUploadActivityByIp.containsKey(senderIpKey)) {
            _lastUploadActivityByIp.clear();
          }
          _lastUploadActivityByIp[senderIpKey] = (messageId: messageId, at: DateTime.now());
        }
        if (fileSize > 0 && receivedBytes + chunk.length > fileSize) {
          sizeExceeded = true;
          idleTimer.cancel();
          cancelIncomingTransfer(
            messageId,
            reason: 'Uploaded bytes exceeded declared size',
            statusCode: HttpStatus.requestEntityTooLarge,
          );
          if (!completer.isCompleted) {
            completer.completeError(const HttpException('Payload exceeds declared size'));
          }
          return;
        }
        try {
          sink.add(chunk);
          hashSink?.add(chunk);
        } catch (err) {
          if (isDiskFullError(err)) {
            unawaited(sub.cancel());
            await abortForDiskFull(err);
          } else {
            cancelIncomingTransfer(messageId, reason: 'Storage write error');
            if (!completer.isCompleted) completer.completeError(err);
          }
          return;
        }
        receivedBytes += chunk.length;
        bytesSinceFlush += chunk.length;
        speedSampleBytes += chunk.length;

        // Apply backpressure every 8 MB so multi-GB LAN transfers stay flat in RAM
        // and surface out-of-space errors immediately instead of silently buffering.
        if (bytesSinceFlush >= _uploadFlushIntervalBytes) {
          bytesSinceFlush = 0;
          sub.pause();
          try {
            await sink.flush();
          } catch (err) {
            unawaited(sub.cancel());
            if (isDiskFullError(err)) {
              await abortForDiskFull(err);
            } else {
              cancelIncomingTransfer(messageId, reason: 'Storage write error');
              if (!completer.isCompleted) completer.completeError(err);
            }
            return;
          } finally {
            if (!diskFull && !sizeExceeded && !transferClosed) {
              sub.resume();
            }
          }
        }

        final elapsedMs = progressStopwatch.elapsedMilliseconds;
        final speedDelta = elapsedMs - lastSpeedElapsedMs;
        if (speedDelta >= 260) {
          final instantBps = speedSampleBytes / (speedDelta / 1000.0);
          smoothedBps = smoothedBps <= 0 ? instantBps : (0.28 * instantBps + 0.72 * smoothedBps);
          currentSpeedStr = formatSpeed(smoothedBps);
          if (smoothedBps > 0 && fileSize > receivedBytes) {
            final remainingSec = (fileSize - receivedBytes) / smoothedBps;
            currentTimeRemaining = formatEta(remainingSec);
          } else {
            currentTimeRemaining = '';
          }
          speedSampleBytes = 0;
          lastSpeedElapsedMs = elapsedMs;
        }

        final metaElapsed = metaStopwatch.elapsedMilliseconds;
        if (!transferClosed &&
            pendingMetaWrite == null &&
            (metaElapsed - lastMetaElapsedMs >= 1000)) {
          lastMetaElapsedMs = metaElapsed;
          final payload = jsonEncode({
            'bytesReceived': receivedBytes,
            'totalSize': fileSize,
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
            'fileName': fileName,
            'senderId': senderId,
          });
          pendingMetaWrite = () async {
            try {
              final tmpMeta = File('${metaFile.path}.tmp');
              await tmpMeta.writeAsString(payload);
              await tmpMeta.rename(metaFile.path);
            } catch (_) {}
          }().whenComplete(() => pendingMetaWrite = null);
        }

        if (fileSize > 0 &&
            (elapsedMs - lastProgressElapsedMs >= 120 || receivedBytes >= fileSize)) {
          lastProgressElapsedMs = elapsedMs;
          final progress = (receivedBytes / fileSize).clamp(0.0, 1.0);
          onFileProgress?.call(messageId, progress, currentSpeedStr, currentTimeRemaining);
        }
      },
      onDone: () async {
        if (diskFull) return;
        final wasActive = _activeDownloadSinks.containsKey(messageId);
        transferClosed = true;
        idleTimer.cancel();
        Object? flushError;
        try {
          await sink.flush();
          await sink.close();
        } catch (err) {
          if (isDiskFullError(err)) {
            await abortForDiskFull(err);
            return;
          }
          flushError = err;
        } finally {
          _activeDownloadSinks.remove(messageId);
          _activeDownloadFiles.remove(messageId);
          _activeDownloadRequests.remove(messageId);
          _activeCacheKeys.remove(cacheKey);
          _messageCacheKey.remove(messageId);
        }
        if (pendingMetaWrite != null) {
          try {
            await pendingMetaWrite;
          } catch (_) {}
        }
        if (!completer.isCompleted) {
          if (flushError != null) {
            completer.completeError(flushError);
          } else if (!wasActive) {
            completer.completeError(const HttpException('Transfer cancelled'));
          } else {
            completer.complete();
          }
        }
      },
      onError: (err) async {
        if (diskFull) return;
        transferClosed = true;
        idleTimer.cancel();
        if (isDiskFullError(err)) {
          await abortForDiskFull(err);
          return;
        }
        cancelIncomingTransfer(messageId, reason: 'Connection interrupted');
        if (!completer.isCompleted) {
          completer.completeError(err);
        }
      },
      cancelOnError: true,
    );

    try {
      await completer.future;

      if (sizeExceeded || diskFull) return;
      if (fileSize > 0 && receivedBytes < fileSize) {
        cancelIncomingTransfer(messageId, reason: 'Transfer incomplete ($receivedBytes / $fileSize bytes)');
        return;
      }

      Directory destDir = targetDir;
      try {
        destDir = await _resolveSafeSubdir(targetDir, relativePath);
      } catch (_) {
        cancelIncomingTransfer(messageId, reason: 'Invalid target folder path');
        await _sendJson(
          request,
          {'status': 'error', 'reason': 'Invalid target folder path'},
          statusCode: HttpStatus.badRequest,
        );
        return;
      }
      final finalSaveFile = await _reserveNonCollidingFile(destDir.path, fileName);
      try {
        if (!(await partFile.exists())) {
          throw FileSystemException('Partial transfer file missing', partFile.path);
        }
        try {
          await partFile.rename(finalSaveFile.path);
        } catch (_) {
          // Check space before cross-volume fallback copy (briefly holds 2x size).
          final partLen = await partFile.length();
          final spaceErr = await _checkStorageForBytes(
            targetDir: destDir,
            bytesNeeded: partLen,
            fileName: fileName,
          );
          if (spaceErr != null) {
            throw FileSystemException(spaceErr, finalSaveFile.path, const OSError('No space left on device', 28));
          }
          await partFile.copy(finalSaveFile.path);
          await partFile.delete();
        }
      } catch (e) {
        try {
          if (await finalSaveFile.exists()) await finalSaveFile.delete();
        } catch (_) {}
        final full = isDiskFullError(e);
        final errReason = full
            ? 'Not enough storage on ${settings.deviceName} to save "$fileName"'
            : 'Failed to finalize received file';
        onTransferCancelled?.call(messageId, errReason, null, DateTime.now());
        await _sendJson(
          request,
          {
            'status': 'error',
            if (full) 'code': 'insufficient_storage',
            'reason': errReason,
          },
          statusCode: full
              ? HttpStatus.insufficientStorage
              : HttpStatus.internalServerError,
        );
        return;
      }
      if (pendingMetaWrite != null) {
        try {
          await pendingMetaWrite;
        } catch (_) {}
      }
      if (await metaFile.exists()) {
        try {
          await metaFile.delete();
        } catch (_) {}
      }
      await _clearPartialCachesForCompletedFile(
        senderId: senderId,
        fileName: fileName,
        fileSize: fileSize,
      );

      String? computedSha256;
      if (hashSink != null && digestSink != null) {
        try {
          hashSink.close();
          computedSha256 = digestSink.value?.toString();
        } catch (_) {}
      }

      final fileMessage = ChatMessage(
        id: messageId,
        senderId: senderId,
        senderName: senderName,
        receiverId: settings.deviceId,
        type: MessageType.file,
        content: fileName,
        fileName: fileName,
        fileSize: fileSize > 0 ? fileSize : receivedBytes,
        filePath: finalSaveFile.path,
        timestamp: DateTime.now(),
        isMe: false,
        status: MessageStatus.received,
        transferProgress: 1.0,
        isRead: false,
        sha256: computedSha256,
        integrityVerified: computedSha256 != null,
        relativePath: relativePath,
      );

      onFileReceived?.call(fileMessage);
      await _sendJson(request, {
        'status': 'delivered',
        'path': finalSaveFile.path,
        'sha256': ?computedSha256,
      });
    } catch (e) {
      debugPrint('Upload error or cancelled: $e');
      if (diskFull) {
        await _sendJson(
          request,
          {
            'status': 'error',
            'code': 'insufficient_storage',
            'reason': diskFullReason ?? 'Not enough storage on ${settings.deviceName}',
          },
          statusCode: HttpStatus.insufficientStorage,
        );
      } else {
        await _sendJson(
          request,
          {'status': 'error', 'reason': 'Upload aborted'},
          statusCode: HttpStatus.internalServerError,
        );
      }
    } finally {
      transferClosed = true;
      idleTimer.cancel();
    }
  }

  Future<void> _handleCallSignal(HttpRequest request) async {
    try {
      final json = await _readJsonBody(request);
      if (request.connectionInfo?.remoteAddress != null) {
        json['remoteIp'] = normalizeIp(request.connectionInfo!.remoteAddress.address);
      }
      final callerId = (json['callerId'] ?? '').toString();
      final isKnown = isTrustedCaller?.call(callerId) ?? (callerId.isNotEmpty);
      json['_isTrustedCaller'] = isKnown;

      final isLateAnswer = json['action'] == 'answer' &&
          (shouldRejectLateAnswer?.call(json) ?? false);
      final autoAnswer = settings.autoAnswerCalls &&
          json['action'] == 'offer' &&
          json['isVideo'] != true &&
          isKnown &&
          (canAutoAnswerOffer?.call(json) ?? true);
      // Let CallService know the HTTP response already carries autoAnswered: true
      // so it skips sending a redundant 'answer' POST that could race with caller state.
      json['_autoAnswerAckSent'] = autoAnswer;
      onCallSignal?.call(json);

      await _sendJson(request, {
        'status': isLateAnswer ? 'ended' : 'received',
        'autoAnswered': autoAnswer,
      });
    } on _PayloadTooLargeException {
      rethrow;
    } catch (e) {
      debugPrint('Error handling call signal: $e');
      await _sendJson(request, {'error': 'Bad request'}, statusCode: HttpStatus.badRequest);
    }
  }

  /// Atomically reserves a unique file path on disk to eliminate TOCTOU overwrites.
  Future<File> _reserveNonCollidingFile(String dirPath, String originalName) async {
    final safeName = sanitizeFileName(originalName);
    final dotIndex = safeName.lastIndexOf('.');
    final baseName = dotIndex > 0 ? safeName.substring(0, dotIndex) : safeName;
    final ext = dotIndex > 0 ? safeName.substring(dotIndex) : '';

    for (int counter = 0; counter < 10000; counter++) {
      final candidateName = counter == 0 ? safeName : '${baseName}_$counter$ext';
      final candidate = File('$dirPath${Platform.pathSeparator}$candidateName');
      try {
        await candidate.create(exclusive: true);
        return candidate;
      } on PathExistsException {
        continue;
      } catch (_) {
        if (!await candidate.exists()) return candidate;
      }
    }
    return File('$dirPath${Platform.pathSeparator}${baseName}_${DateTime.now().microsecondsSinceEpoch}$ext');
  }

  Future<void> _handleVideoWebSocket(HttpRequest request) async {
    final remoteIp = normalizeIp(request.connectionInfo?.remoteAddress.address ?? '');
    final expectedIp = normalizeIp(activeCallPeerIp?.call() ?? '');
    if (expectedIp.isEmpty || remoteIp != expectedIp) {
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close().catchError((_) {});
      return;
    }
    try {
      final socket = await WebSocketTransformer.upgrade(request);
      _activeVideoSockets.add(socket);
      socket.listen(
        (data) {
          if (data is Uint8List) {
            if (data.length <= _maxVideoFrameBytes) {
              onRemoteVideoFrame?.call(data);
            }
          } else if (data is List<int>) {
            if (data.length <= _maxVideoFrameBytes) {
              onRemoteVideoFrame?.call(Uint8List.fromList(data));
            }
          }
        },
        onDone: () => _activeVideoSockets.remove(socket),
        onError: (_) => _activeVideoSockets.remove(socket),
      );
    } catch (e) {
      debugPrint('Error upgrading video WebSocket: $e');
    }
  }

  Future<void> stop() async {
    _cacheCleanupTimer?.cancel();
    _cacheCleanupTimer = null;
    for (final req in _pendingFileRequests.values.toList()) {
      req.decline();
    }
    _pendingFileRequests.clear();
    for (final msgId in _activeDownloadSinks.keys.toList()) {
      cancelIncomingTransfer(msgId, reason: 'Server stopped');
    }
    for (final ws in _activeVideoSockets.toList()) {
      try {
        await ws.close();
      } catch (_) {}
    }
    _activeVideoSockets.clear();
    _approvedTransfers.clear();
    _pendingOutboxByPeer.clear();
    _pendingFileOffersByPeer.clear();
    _activeOutgoingCallOffer = null;
    await _server?.close(force: true);
    _isRunning = false;
  }
}
