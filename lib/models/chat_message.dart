enum MessageType { text, file, call }
enum MessageStatus { sending, sent, delivered, read, received, failed, cancelled }

class ChatMessage {
  final String id;
  final String senderId;
  final String senderName;
  final String receiverId;
  final MessageType type;
  String content;
  final String? fileName;
  final int? fileSize;
  final String? filePath;
  final DateTime timestamp;
  final bool isMe;
  MessageStatus status;
  double transferProgress;
  String? transferSpeed;
  String? timeRemaining;
  String? cancelReason;
  DateTime? transferStoppedAt;
  double? pausedProgress;
  bool cacheCleared;
  final int? callDuration; // in seconds
  final String? callType; // 'voice' or 'video'
  final String? callStatus; // 'incoming', 'outgoing', 'missed', 'declined'
  bool isRead;
  bool isDeleted;
  String transport; // 'wifi' or 'bluetooth'
  String? sha256;
  bool integrityVerified;
  String? relativePath;
  final String? replyToMessageId;
  final String? replyToSenderName;
  final String? replyToContent;
  final String? replyToType;

  static final RegExp _urlPattern = RegExp(
    r'(https?://[^\s<>]+|www\.[^\s<>]+\.[^\s<>]+)',
    caseSensitive: false,
  );

  static String? sanitizeReplyPreview(String? raw, {int maxLen = 160}) {
    if (raw == null) return null;
    final cleaned = raw.replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ').trim();
    if (cleaned.isEmpty) return null;
    return cleaned.length > maxLen ? '${cleaned.substring(0, maxLen - 1)}…' : cleaned;
  }

  static String? sanitizeReplyType(String? raw) {
    if (raw == 'text' || raw == 'file' || raw == 'call') return raw;
    return null;
  }

  /// Finds safe copiable web links (`http://`, `https://`, or `www.`) in [text]
  /// with trailing sentence punctuation trimmed cleanly.
  static List<({int start, int end, String url})> findLinks(String text) {
    if (text.isEmpty || (!text.contains('://') && !text.toLowerCase().contains('www.'))) {
      return const [];
    }
    final out = <({int start, int end, String url})>[];
    for (final match in _urlPattern.allMatches(text)) {
      var start = match.start;
      var end = match.end;
      // Avoid matching mid-word prefixes like "myhttps://example.com" or "notwww.a.com"
      if (start > 0) {
        final prev = text.codeUnitAt(start - 1);
        final isWordChar = (prev >= 48 && prev <= 57) ||
            (prev >= 65 && prev <= 90) ||
            (prev >= 97 && prev <= 122) ||
            prev == 95;
        if (isWordChar) continue;
      }
      var candidate = text.substring(start, end);
      while (candidate.isNotEmpty) {
        final last = candidate[candidate.length - 1];
        final isTrailingPunct = last == '.' ||
            last == ',' ||
            last == '!' ||
            last == '?' ||
            last == ';' ||
            last == ':' ||
            last == '"' ||
            last == "'" ||
            last == ']' ||
            last == '}';
        final isUnbalancedParen = last == ')' &&
            '('.allMatches(candidate).length < ')'.allMatches(candidate).length;
        if (isTrailingPunct || isUnbalancedParen) {
          candidate = candidate.substring(0, candidate.length - 1);
          end--;
        } else {
          break;
        }
      }
      final lower = candidate.toLowerCase();
      final validScheme = lower.startsWith('https://') || lower.startsWith('http://');
      final validWww = lower.startsWith('www.') && candidate.indexOf('.', 4) > 4;
      if (!validScheme && !validWww) continue;
      if (validScheme) {
        final hostEnd = candidate.indexOf('/', lower.startsWith('https://') ? 8 : 7);
        final host = candidate.substring(
          lower.startsWith('https://') ? 8 : 7,
          hostEnd == -1 ? candidate.length : hostEnd,
        );
        if (host.isEmpty || host.contains(' ')) continue;
      }
      out.add((start: start, end: end, url: candidate));
    }
    return out;
  }

  ChatMessage({
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.receiverId,
    required this.type,
    required this.content,
    this.fileName,
    this.fileSize,
    this.filePath,
    required this.timestamp,
    required this.isMe,
    this.status = MessageStatus.sent,
    this.transferProgress = 1.0,
    this.transferSpeed,
    this.timeRemaining,
    this.cancelReason,
    this.transferStoppedAt,
    this.pausedProgress,
    this.cacheCleared = false,
    this.callDuration,
    this.callType,
    this.callStatus,
    this.isRead = true,
    this.isDeleted = false,
    this.transport = 'wifi',
    this.sha256,
    this.integrityVerified = false,
    this.relativePath,
    this.replyToMessageId,
    this.replyToSenderName,
    this.replyToContent,
    this.replyToType,
  });

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  String get formattedFileSize => fileSize != null ? formatBytes(fileSize!) : '';

  Map<String, dynamic> toJson() => {
        'id': id,
        'senderId': senderId,
        'senderName': senderName,
        'receiverId': receiverId,
        'type': type.name,
        'content': content,
        'fileName': fileName,
        'fileSize': fileSize,
        'filePath': filePath,
        'timestamp': timestamp.toIso8601String(),
        'isMe': isMe,
        'status': status.name,
        'transferProgress': transferProgress,
        'transferSpeed': transferSpeed,
        'timeRemaining': timeRemaining,
        'cancelReason': cancelReason,
        'transferStoppedAt': transferStoppedAt?.toIso8601String(),
        'pausedProgress': pausedProgress,
        'cacheCleared': cacheCleared,
        'callDuration': callDuration,
        'callType': callType,
        'callStatus': callStatus,
        'isRead': isRead,
        'isDeleted': isDeleted,
        'transport': transport,
        'sha256': ?sha256,
        if (integrityVerified) 'integrityVerified': true,
        'relativePath': ?relativePath,
        'replyToMessageId': ?replyToMessageId,
        'replyToSenderName': ?replyToSenderName,
        'replyToContent': ?replyToContent,
        'replyToType': ?replyToType,
      };

  factory ChatMessage.fromJson(Map<String, dynamic> json, {required String myDeviceId}) {
    final senderId = json['senderId']?.toString() ?? '';
    final id = json['id']?.toString() ?? '';
    final receiverId = json['receiverId']?.toString() ?? '';
    final rawProg = (json['transferProgress'] as num?)?.toDouble();
    final safeProg = (rawProg != null && rawProg.isFinite) ? rawProg.clamp(0.0, 1.0).toDouble() : 1.0;
    final rawPaused = (json['pausedProgress'] as num?)?.toDouble();
    final safePaused = (rawPaused != null && rawPaused.isFinite) ? rawPaused.clamp(0.0, 1.0).toDouble() : null;
    return ChatMessage(
      id: id,
      senderId: senderId,
      senderName: json['senderName'] as String? ?? 'Peer',
      receiverId: receiverId,
      type: MessageType.values.firstWhere(
        (e) => e.name == json['type'],
        orElse: () => MessageType.text,
      ),
      content: json['content'] as String? ?? '',
      fileName: json['fileName'] as String?,
      fileSize: (json['fileSize'] as num?)?.toInt(),
      filePath: json['filePath'] as String?,
      timestamp: json['timestamp'] is String
          ? DateTime.tryParse(json['timestamp'] as String) ?? DateTime.now()
          : DateTime.now(),
      isMe: senderId == myDeviceId,
      status: MessageStatus.values.firstWhere(
        (e) => e.name == json['status'],
        orElse: () => MessageStatus.received,
      ),
      transferProgress: safeProg,
      transferSpeed: json['transferSpeed'] as String?,
      timeRemaining: json['timeRemaining'] as String?,
      cancelReason: json['cancelReason'] as String?,
      transferStoppedAt: json['transferStoppedAt'] is String
          ? DateTime.tryParse(json['transferStoppedAt'] as String)
          : null,
      pausedProgress: safePaused,
      cacheCleared: json['cacheCleared'] as bool? ?? false,
      callDuration: (json['callDuration'] as num?)?.toInt(),
      callType: json['callType'] as String?,
      callStatus: json['callStatus'] as String?,
      isRead: json['isRead'] as bool? ?? true,
      isDeleted: json['isDeleted'] as bool? ?? false,
      transport: json['transport'] as String? ?? 'wifi',
      sha256: json['sha256'] as String?,
      integrityVerified: json['integrityVerified'] as bool? ?? false,
      relativePath: json['relativePath'] as String?,
      replyToMessageId: sanitizeReplyPreview(json['replyToMessageId']?.toString(), maxLen: 128),
      replyToSenderName: sanitizeReplyPreview(json['replyToSenderName']?.toString(), maxLen: 64),
      replyToContent: sanitizeReplyPreview(json['replyToContent']?.toString(), maxLen: 160),
      replyToType: sanitizeReplyType(json['replyToType']?.toString()),
    );
  }
}
