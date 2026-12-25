import '../models/chat_message.dart';
import 'native_audio_service.dart';

class ActiveTransferState {
  final String messageId;
  final String peerId;
  final String fileName;
  final int fileSize;
  final String? filePath;
  final bool isUpload;
  final DateTime startedAt;
  double progress;
  String speed;
  String timeRemaining;
  MessageStatus status;
  String? cancelReason;
  DateTime? transferStoppedAt;
  double pausedProgress;
  bool cacheCleared;
  DateTime lastUpdated;

  ActiveTransferState({
    required this.messageId,
    required this.peerId,
    required this.fileName,
    required this.fileSize,
    this.filePath,
    required this.isUpload,
    DateTime? startedAt,
    this.progress = 0.0,
    this.speed = '',
    this.timeRemaining = '',
    this.status = MessageStatus.sending,
    this.cancelReason,
    this.transferStoppedAt,
    this.pausedProgress = 0.0,
    this.cacheCleared = false,
    DateTime? lastUpdated,
  })  : startedAt = startedAt ?? DateTime.now(),
        lastUpdated = lastUpdated ?? DateTime.now();
}

/// Central singleton tracking all ongoing file uploads and downloads across the app.
/// Ensures that when a user switches screens or navigates away and returns to a chat,
/// the current progress percentage, transfer speed, and time remaining are instantly
/// restored instead of reverting to 0% or 1%, and the sending message is guaranteed
/// to appear immediately upon entering the chat.
class ActiveTransferTracker {
  static final Map<String, ActiveTransferState> _transfers = {};
  static bool _lastReportedActive = false;

  static bool get hasActiveTransfers => _transfers.values.any(
        (t) => t.status == MessageStatus.sending && t.progress < 1.0,
      );

  static void _syncNativeTransferState() {
    final active = hasActiveTransfers;
    if (active == _lastReportedActive) return;
    _lastReportedActive = active;
    NativeAudioService.setTransferActive(active);
  }

  static void updateProgress({
    required String messageId,
    required String peerId,
    required String fileName,
    int fileSize = 0,
    String? filePath,
    required bool isUpload,
    required double progress,
    required String speed,
    String timeRemaining = '',
  }) {
    final existing = _transfers[messageId];
    if (existing != null) {
      existing.progress = progress;
      existing.speed = speed;
      existing.timeRemaining = timeRemaining;
      existing.lastUpdated = DateTime.now();
    } else {
      _transfers[messageId] = ActiveTransferState(
        messageId: messageId,
        peerId: peerId,
        fileName: fileName,
        fileSize: fileSize,
        filePath: filePath,
        isUpload: isUpload,
        progress: progress,
        speed: speed,
        timeRemaining: timeRemaining,
        status: MessageStatus.sending,
      );
    }
    _syncNativeTransferState();
  }

  static void markCompleted(String messageId) {
    _transfers.remove(messageId);
    _syncNativeTransferState();
  }

  static void markCancelled(
    String messageId, {
    String? reason,
    double? pausedProgress,
    DateTime? stoppedAt,
    bool cacheCleared = false,
  }) {
    _markStopped(
      messageId,
      MessageStatus.cancelled,
      reason: reason,
      pausedProgress: pausedProgress,
      stoppedAt: stoppedAt,
      cacheCleared: cacheCleared,
    );
  }

  static void markFailed(String messageId, {String? reason, double? pausedProgress, DateTime? stoppedAt}) {
    _markStopped(messageId, MessageStatus.failed, reason: reason, pausedProgress: pausedProgress, stoppedAt: stoppedAt);
  }

  static const int _maxRetainedStopped = 40;
  static const Duration _stoppedRetention = Duration(minutes: 35);

  static void _pruneStopped() {
    final cutoff = DateTime.now().subtract(_stoppedRetention);
    _transfers.removeWhere((_, t) =>
        (t.status == MessageStatus.cancelled || t.status == MessageStatus.failed) &&
        t.transferStoppedAt != null &&
        t.transferStoppedAt!.isBefore(cutoff));
    if (_transfers.length > _maxRetainedStopped) {
      final stoppedKeys = _transfers.entries
          .where((e) => e.value.status == MessageStatus.cancelled || e.value.status == MessageStatus.failed)
          .map((e) => e.key)
          .toList();
      for (final k in stoppedKeys) {
        if (_transfers.length <= _maxRetainedStopped) break;
        _transfers.remove(k);
      }
    }
  }

  static void _markStopped(
    String messageId,
    MessageStatus status, {
    String? reason,
    double? pausedProgress,
    DateTime? stoppedAt,
    bool cacheCleared = false,
  }) {
    _pruneStopped();
    final now = stoppedAt ?? DateTime.now();
    final existing = _transfers[messageId];
    if (existing != null) {
      existing.status = status;
      existing.cancelReason = reason;
      existing.pausedProgress = cacheCleared ? 0.0 : (pausedProgress ?? existing.progress);
      existing.cacheCleared = cacheCleared || existing.cacheCleared;
      existing.transferStoppedAt = now;
      existing.progress = cacheCleared ? 0.0 : existing.progress;
      existing.timeRemaining = '';
      existing.speed = '';
    } else {
      _transfers[messageId] = ActiveTransferState(
        messageId: messageId,
        peerId: '',
        fileName: '',
        fileSize: 0,
        isUpload: false,
        status: status,
        cancelReason: reason,
        pausedProgress: cacheCleared ? 0.0 : (pausedProgress ?? 0.0),
        cacheCleared: cacheCleared,
        transferStoppedAt: now,
      );
    }
    _syncNativeTransferState();
  }

  static ActiveTransferState? get(String messageId) {
    return _transfers[messageId];
  }

  static List<ActiveTransferState> getTransfersForPeer(String peerId) {
    return _transfers.values.where((t) => t.peerId == peerId).toList();
  }

  static double? getProgress(String messageId) {
    return _transfers[messageId]?.progress;
  }

  static String? getSpeed(String messageId) {
    return _transfers[messageId]?.speed;
  }

  static String? getTimeRemaining(String messageId) {
    return _transfers[messageId]?.timeRemaining;
  }

  static bool isTransferActive(String messageId) {
    final t = _transfers[messageId];
    return t != null && t.status == MessageStatus.sending && t.progress < 1.0;
  }

  static void clear() {
    _transfers.clear();
    _syncNativeTransferState();
  }
}
